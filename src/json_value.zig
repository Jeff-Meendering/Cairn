const std = @import("std");
const value_mod = @import("value.zig");
const Value = value_mod.Value;

pub fn parse(allocator: std.mem.Allocator, source: []const u8) !Value {
    const clean = if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) source[3..] else source;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, clean, .{});
    return fromStdJson(allocator, parsed);
}

fn fromStdJson(allocator: std.mem.Allocator, jv: std.json.Value) !Value {
    return switch (jv) {
        .null => .null_val,
        .bool => |b| .{ .bool_val = b },
        .integer => |i| .{ .int_val = i },
        .float => |f| .{ .float_val = f },
        .number_string => |s| blk: {
            if (std.fmt.parseInt(i64, s, 10)) |i| break :blk .{ .int_val = i } else |_| {}
            if (std.fmt.parseFloat(f64, s)) |f| break :blk .{ .float_val = f } else |_| {}
            break :blk .{ .string = try allocator.dupe(u8, s) };
        },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            var list = Value.emptyList();
            try list.list.ensureTotalCapacity(allocator, arr.items.len);
            for (arr.items) |item| {
                list.list.appendAssumeCapacity(try fromStdJson(allocator, item));
            }
            break :blk list;
        },
        .object => |obj| blk: {
            var map = Value.emptyMap();
            try map.map.ensureTotalCapacity(allocator, obj.count());
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = try allocator.dupe(u8, entry.key_ptr.*);
                const v = try fromStdJson(allocator, entry.value_ptr.*);
                map.map.putAssumeCapacity(k, v);
            }
            break :blk map;
        },
    };
}

pub fn stringify(allocator: std.mem.Allocator, val: Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendJson(&out, allocator, val);
    return out.toOwnedSlice(allocator);
}

pub fn appendJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, val: Value) !void {
    switch (val) {
        .null_val => try out.appendSlice(allocator, "null"),
        .bool_val => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .int_val => |i| try out.print(allocator, "{d}", .{i}),
        .float_val => |f| {
            if (std.math.isNan(f) or std.math.isInf(f)) {
                try out.appendSlice(allocator, "null");
            } else {
                try out.print(allocator, "{d}", .{f});
            }
        },
        .string => |s| try appendJsonString(out, allocator, s),
        .safe_string => |s| try appendJsonString(out, allocator, s),
        .date => |d| {
            const iso = try d.toIso8601(allocator);
            defer allocator.free(iso);
            try appendJsonString(out, allocator, iso);
        },
        .list => |l| {
            try out.append(allocator, '[');
            for (l.items, 0..) |item, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendJson(out, allocator, item);
            }
            try out.append(allocator, ']');
        },
        .map => |m| {
            try out.append(allocator, '{');
            var it = m.iterator();
            var i: usize = 0;
            while (it.next()) |entry| : (i += 1) {
                if (i > 0) try out.append(allocator, ',');
                try appendJsonString(out, allocator, entry.key_ptr.*);
                try out.append(allocator, ':');
                try appendJson(out, allocator, entry.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
    }
}

pub fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            else => {
                if (ch < 0x20) {
                    try out.print(allocator, "\\u{x:0>4}", .{ch});
                } else {
                    try out.append(allocator, ch);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

test "json parse and stringify round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const val = try parse(a, "{\"name\":\"Cairn\",\"tags\":[\"fast\",\"zig\"],\"count\":42,\"ok\":true}");
    try std.testing.expectEqualStrings("Cairn", val.get("name").?.asString().?);
    try std.testing.expectEqual(@as(i64, 42), val.get("count").?.asInt().?);
    try std.testing.expectEqual(true, val.get("ok").?.asBool().?);
    try std.testing.expectEqualStrings("zig", val.get("tags").?.asList().?[1].asString().?);

    const out = try stringify(a, val);
    try std.testing.expectEqualStrings("{\"name\":\"Cairn\",\"tags\":[\"fast\",\"zig\"],\"count\":42,\"ok\":true}", out);
}
