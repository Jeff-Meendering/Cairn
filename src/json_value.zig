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

/// Bytes that cannot appear verbatim inside a JSON string.
const json_needs_escape: [256]bool = blk: {
    var table = [_]bool{false} ** 256;
    for (0..0x20) |c| table[c] = true;
    table['"'] = true;
    table['\\'] = true;
    break :blk table;
};

pub fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.ensureUnusedCapacity(allocator, s.len + 2);
    out.appendAssumeCapacity('"');
    var start: usize = 0;
    for (s, 0..) |ch, i| {
        if (!json_needs_escape[ch]) continue;
        // Copy the clean run before this byte in one go.
        if (i > start) try out.appendSlice(allocator, s[start..i]);
        start = i + 1;
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            else => try out.print(allocator, "\\u{x:0>4}", .{ch}),
        }
    }
    if (start < s.len) try out.appendSlice(allocator, s[start..]);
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

test "json string escaping" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try appendJsonString(&out, gpa, "a\"b\\c\nd\x01e é");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001e é\"", out.items);
}
