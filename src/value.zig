const std = @import("std");

pub const ParseErrorInfo = struct {
    line: usize = 1,
    column: usize = 1,
    message: []const u8 = "",
};

pub const Date = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    has_time: bool = false,
    tz_offset_minutes: ?i16 = null, // null = local/unspecified, 0 = UTC

    pub fn parseIso8601(raw: []const u8) ?Date {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (s.len < 10) return null;
        if (s[4] != '-' or s[7] != '-') return null;
        for (s[0..4]) |c| if (!std.ascii.isDigit(c)) return null;
        for (s[5..7]) |c| if (!std.ascii.isDigit(c)) return null;
        for (s[8..10]) |c| if (!std.ascii.isDigit(c)) return null;

        const year = std.fmt.parseInt(i32, s[0..4], 10) catch return null;
        const month = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
        const day = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
        if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month)) return null;

        if (s.len == 10) {
            return .{ .year = year, .month = month, .day = day };
        }

        const sep = s[10];
        if (sep != 'T' and sep != 't' and sep != ' ') return null;
        const rest = s[11..];
        if (rest.len < 5) return null; // HH:MM minimum
        if (rest[2] != ':') return null;
        if (!std.ascii.isDigit(rest[0]) or !std.ascii.isDigit(rest[1]) or !std.ascii.isDigit(rest[3]) or !std.ascii.isDigit(rest[4])) return null;

        const hour = std.fmt.parseInt(u8, rest[0..2], 10) catch return null;
        const minute = std.fmt.parseInt(u8, rest[3..5], 10) catch return null;
        if (hour > 23 or minute > 59) return null;

        var pos: usize = 5;
        var second: u8 = 0;
        if (pos < rest.len and rest[pos] == ':') {
            if (pos + 3 > rest.len) return null;
            if (!std.ascii.isDigit(rest[pos + 1]) or !std.ascii.isDigit(rest[pos + 2])) return null;
            second = std.fmt.parseInt(u8, rest[pos + 1 .. pos + 3], 10) catch return null;
            if (second > 60) return null;
            pos += 3;
            // Optional fractional seconds
            if (pos < rest.len and rest[pos] == '.') {
                pos += 1;
                const frac_start = pos;
                while (pos < rest.len and std.ascii.isDigit(rest[pos])) : (pos += 1) {}
                if (pos == frac_start) return null;
            }
        }

        var tz_offset: ?i16 = null;
        if (pos < rest.len) {
            const tz = rest[pos..];
            if (tz.len == 1 and (tz[0] == 'Z' or tz[0] == 'z')) {
                tz_offset = 0;
            } else if (tz.len == 6 and (tz[0] == '+' or tz[0] == '-') and tz[3] == ':') {
                if (!std.ascii.isDigit(tz[1]) or !std.ascii.isDigit(tz[2]) or !std.ascii.isDigit(tz[4]) or !std.ascii.isDigit(tz[5])) return null;
                const tzh = std.fmt.parseInt(i16, tz[1..3], 10) catch return null;
                const tzm = std.fmt.parseInt(i16, tz[4..6], 10) catch return null;
                if (tzh > 23 or tzm > 59) return null;
                const total = tzh * 60 + tzm;
                tz_offset = if (tz[0] == '-') -total else total;
            } else {
                return null;
            }
        }

        return .{
            .year = year,
            .month = month,
            .day = day,
            .hour = hour,
            .minute = minute,
            .second = second,
            .has_time = true,
            .tz_offset_minutes = tz_offset,
        };
    }

    pub fn formatDate(self: Date, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(@max(0, self.year))), self.month, self.day });
    }

    pub fn toIso8601(self: Date, allocator: std.mem.Allocator) ![]u8 {
        const y: u32 = @intCast(@max(0, self.year));
        if (!self.has_time) {
            return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", .{ y, self.month, self.day });
        }
        if (self.tz_offset_minutes) |off| {
            if (off == 0) {
                return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
                    y, self.month, self.day, self.hour, self.minute, self.second,
                });
            }
            const sign: u8 = if (off < 0) '-' else '+';
            const abs_off: u16 = @intCast(if (off < 0) -off else off);
            return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}", .{
                y, self.month, self.day, self.hour, self.minute, self.second, sign, abs_off / 60, abs_off % 60,
            });
        }
        return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
            y, self.month, self.day, self.hour, self.minute, self.second,
        });
    }

    pub fn toRfc822(self: Date, allocator: std.mem.Allocator) ![]u8 {
        const days = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        const wd = self.weekday();
        const month_str = if (self.month >= 1 and self.month <= 12) months[self.month - 1] else "Jan";
        const y: u32 = @intCast(@max(0, self.year));
        if (self.tz_offset_minutes) |off| {
            const sign: u8 = if (off < 0) '-' else '+';
            const abs_off: u16 = @intCast(if (off < 0) -off else off);
            return std.fmt.allocPrint(allocator, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} {c}{d:0>2}{d:0>2}", .{
                days[wd], self.day, month_str, y, self.hour, self.minute, self.second, sign, abs_off / 60, abs_off % 60,
            });
        }
        return std.fmt.allocPrint(allocator, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} +0000", .{
            days[wd], self.day, month_str, y, self.hour, self.minute, self.second,
        });
    }

    pub fn formatStrftime(self: Date, allocator: std.mem.Allocator, fmt: []const u8) ![]u8 {
        const full_months = [_][]const u8{
            "January", "February", "March",     "April",   "May",      "June",
            "July",    "August",   "September", "October", "November", "December",
        };
        const short_months = [_][]const u8{
            "Jan", "Feb", "Mar", "Apr", "May", "Jun",
            "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        };
        const full_days = [_][]const u8{
            "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
        };
        const short_days = [_][]const u8{
            "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat",
        };

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const y: u32 = @intCast(@max(0, self.year));
        const m_idx: usize = if (self.month >= 1 and self.month <= 12) self.month - 1 else 0;
        const wd = self.weekday();

        var i: usize = 0;
        while (i < fmt.len) {
            if (fmt[i] == '%' and i + 1 < fmt.len) {
                i += 1;
                switch (fmt[i]) {
                    'Y' => try out.print(allocator, "{d:0>4}", .{y}),
                    'y' => try out.print(allocator, "{d:0>2}", .{y % 100}),
                    'm' => try out.print(allocator, "{d:0>2}", .{self.month}),
                    'd' => try out.print(allocator, "{d:0>2}", .{self.day}),
                    'e' => try out.print(allocator, "{d}", .{self.day}),
                    'B' => try out.appendSlice(allocator, full_months[m_idx]),
                    'b', 'h' => try out.appendSlice(allocator, short_months[m_idx]),
                    'A' => try out.appendSlice(allocator, full_days[wd]),
                    'a' => try out.appendSlice(allocator, short_days[wd]),
                    'H' => try out.print(allocator, "{d:0>2}", .{self.hour}),
                    'I' => {
                        const h12: u8 = if (self.hour % 12 == 0) 12 else self.hour % 12;
                        try out.print(allocator, "{d:0>2}", .{h12});
                    },
                    'M' => try out.print(allocator, "{d:0>2}", .{self.minute}),
                    'S' => try out.print(allocator, "{d:0>2}", .{self.second}),
                    'p' => try out.appendSlice(allocator, if (self.hour < 12) "AM" else "PM"),
                    '%' => try out.append(allocator, '%'),
                    else => {
                        try out.append(allocator, '%');
                        try out.append(allocator, fmt[i]);
                    },
                }
                i += 1;
            } else {
                try out.append(allocator, fmt[i]);
                i += 1;
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// 0 = Sunday .. 6 = Saturday (Sakamoto's algorithm)
    pub fn weekday(self: Date) u8 {
        const t = [_]i32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
        var y = self.year;
        if (self.month < 3) y -= 1;
        const m_idx: usize = if (self.month >= 1 and self.month <= 12) self.month - 1 else 0;
        const val = @mod(y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + t[m_idx] + self.day, 7);
        return @intCast(val);
    }

    pub fn toEpochSeconds(self: Date) i64 {
        const days = daysFromCivil(self.year, self.month, self.day);
        var secs: i64 = days * 86400 +
            @as(i64, self.hour) * 3600 +
            @as(i64, self.minute) * 60 +
            @as(i64, self.second);
        if (self.tz_offset_minutes) |off| {
            secs -= @as(i64, off) * 60;
        }
        return secs;
    }

    pub fn fromEpochSeconds(epoch_secs: i64) Date {
        const days = @divFloor(epoch_secs, 86400);
        const rem: u32 = @intCast(@mod(epoch_secs, 86400));
        const civil = civilFromDays(days);
        return .{
            .year = civil.year,
            .month = civil.month,
            .day = civil.day,
            .hour = @intCast(rem / 3600),
            .minute = @intCast((rem % 3600) / 60),
            .second = @intCast(rem % 60),
            .has_time = true,
            .tz_offset_minutes = 0,
        };
    }

    pub fn nowUtc(io: std.Io) Date {
        const ts = std.Io.Clock.real.now(io);
        const secs: i64 = @intCast(@divFloor(ts.nanoseconds, std.time.ns_per_s));
        return fromEpochSeconds(secs);
    }

    pub fn compare(a: Date, b: Date) std.math.Order {
        return std.math.order(a.toEpochSeconds(), b.toEpochSeconds());
    }

    pub fn eql(a: Date, b: Date) bool {
        return a.year == b.year and a.month == b.month and a.day == b.day and
            a.hour == b.hour and a.minute == b.minute and a.second == b.second and
            a.has_time == b.has_time and a.tz_offset_minutes == b.tz_offset_minutes;
    }
};

pub fn daysInMonth(year: i32, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

pub fn isLeapYear(year: i32) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or (@mod(year, 400) == 0);
}

fn daysFromCivil(year: i32, month: u8, day: u8) i64 {
    var y: i64 = year;
    const m: i64 = month;
    const d: i64 = day;
    if (m <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy: i64 = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(z_in: i64) struct { year: i32, month: u8, day: u8 } {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp: i64 = @divFloor(5 * doy + 2, 153);
    const d: i64 = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m: i64 = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    return .{ .year = @intCast(y), .month = @intCast(m), .day = @intCast(d) };
}

pub const List = std.ArrayListUnmanaged(Value);
pub const Map = std.StringArrayHashMapUnmanaged(Value);

pub const Value = union(enum) {
    null_val,
    bool_val: bool,
    int_val: i64,
    float_val: f64,
    string: []const u8,
    safe_string: []const u8,
    date: Date,
    list: List,
    map: Map,

    pub fn emptyMap() Value {
        return .{ .map = .empty };
    }

    pub fn emptyList() Value {
        return .{ .list = .empty };
    }

    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .null_val => false,
            .bool_val => |b| b,
            .int_val => |i| i != 0,
            .float_val => |f| f != 0.0 and !std.math.isNan(f),
            .string => |s| s.len > 0,
            .safe_string => |s| s.len > 0,
            .date => true,
            .list => |l| l.items.len > 0,
            .map => |m| m.count() > 0,
        };
    }

    pub fn isSafe(self: Value) bool {
        return self == .safe_string;
    }

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            .safe_string => |s| s,
            else => null,
        };
    }

    /// Like `asString`, but also renders scalars (numbers, booleans, dates) as text.
    /// Front matter such as `title: 2024` or `tags: [2024]` should not silently vanish.
    pub fn coerceString(self: Value, allocator: std.mem.Allocator) !?[]const u8 {
        return switch (self) {
            .string, .safe_string => |s| s,
            .int_val, .float_val, .bool_val, .date => try self.toDisplayString(allocator),
            .null_val, .list, .map => null,
        };
    }

    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .bool_val => |b| b,
            else => null,
        };
    }

    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .int_val => |i| i,
            else => null,
        };
    }

    pub fn asFloat(self: Value) ?f64 {
        return switch (self) {
            .float_val => |f| f,
            .int_val => |i| @floatFromInt(i),
            else => null,
        };
    }

    pub fn asDate(self: Value) ?Date {
        return switch (self) {
            .date => |d| d,
            .string => |s| Date.parseIso8601(s),
            else => null,
        };
    }

    pub fn asList(self: Value) ?[]const Value {
        return switch (self) {
            .list => |l| l.items,
            else => null,
        };
    }

    pub fn asMap(self: Value) ?Map {
        return switch (self) {
            .map => |m| m,
            else => null,
        };
    }

    pub fn get(self: Value, key: []const u8) ?Value {
        return switch (self) {
            .map => |m| m.get(key),
            else => null,
        };
    }

    pub fn getPath(self: Value, dotted_path: []const u8) ?Value {
        var cur = self;
        var it = std.mem.splitScalar(u8, dotted_path, '.');
        while (it.next()) |seg| {
            if (seg.len == 0) return null;
            cur = cur.get(seg) orelse return null;
        }
        return cur;
    }

    pub fn put(self: *Value, allocator: std.mem.Allocator, key: []const u8, val: Value) !void {
        if (self.* != .map) return error.NotAMap;
        const owned_key = try allocator.dupe(u8, key);
        try self.map.put(allocator, owned_key, val);
    }

    pub fn append(self: *Value, allocator: std.mem.Allocator, val: Value) !void {
        if (self.* != .list) return error.NotAList;
        try self.list.append(allocator, val);
    }

    pub fn toDisplayString(self: Value, allocator: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .null_val => allocator.dupe(u8, ""),
            .bool_val => |b| allocator.dupe(u8, if (b) "true" else "false"),
            .int_val => |i| std.fmt.allocPrint(allocator, "{d}", .{i}),
            .float_val => |f| std.fmt.allocPrint(allocator, "{d}", .{f}),
            .string => |s| allocator.dupe(u8, s),
            .safe_string => |s| allocator.dupe(u8, s),
            .date => |d| d.toIso8601(allocator),
            .list => |l| {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.append(allocator, '[');
                for (l.items, 0..) |item, idx| {
                    if (idx > 0) try out.appendSlice(allocator, ", ");
                    const s = try item.toDisplayString(allocator);
                    defer allocator.free(s);
                    try out.appendSlice(allocator, s);
                }
                try out.append(allocator, ']');
                return out.toOwnedSlice(allocator);
            },
            .map => |m| {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.append(allocator, '{');
                var it = m.iterator();
                var idx: usize = 0;
                while (it.next()) |entry| : (idx += 1) {
                    if (idx > 0) try out.appendSlice(allocator, ", ");
                    try out.appendSlice(allocator, entry.key_ptr.*);
                    try out.appendSlice(allocator, ": ");
                    const s = try entry.value_ptr.toDisplayString(allocator);
                    defer allocator.free(s);
                    try out.appendSlice(allocator, s);
                }
                try out.append(allocator, '}');
                return out.toOwnedSlice(allocator);
            },
        };
    }

    pub fn eql(a: Value, b: Value) bool {
        if (a.asString()) |sa| {
            if (b.asString()) |sb| return std.mem.eql(u8, sa, sb);
            return false;
        }
        return switch (a) {
            .null_val => b == .null_val,
            .bool_val => |av| b == .bool_val and av == b.bool_val,
            .int_val => |av| switch (b) {
                .int_val => |bv| av == bv,
                .float_val => |bv| @as(f64, @floatFromInt(av)) == bv,
                else => false,
            },
            .float_val => |av| switch (b) {
                .float_val => |bv| av == bv,
                .int_val => |bv| av == @as(f64, @floatFromInt(bv)),
                else => false,
            },
            .date => |av| b == .date and av.compare(b.date) == .eq,
            .list => |al| {
                if (b != .list) return false;
                if (al.items.len != b.list.items.len) return false;
                for (al.items, b.list.items) |ai, bi| {
                    if (!ai.eql(bi)) return false;
                }
                return true;
            },
            .map => |am| {
                if (b != .map) return false;
                if (am.count() != b.map.count()) return false;
                var it = am.iterator();
                while (it.next()) |entry| {
                    const bv = b.map.get(entry.key_ptr.*) orelse return false;
                    if (!entry.value_ptr.eql(bv)) return false;
                }
                return true;
            },
            .string, .safe_string => unreachable,
        };
    }

    pub fn compareOrder(a: Value, b: Value) std.math.Order {
        if (a == .null_val and b == .null_val) return .eq;
        if (a == .null_val) return .lt;
        if (b == .null_val) return .gt;

        if (a == .date and b == .date) return a.date.compare(b.date);
        if (a == .int_val and b == .int_val) return std.math.order(a.int_val, b.int_val);
        if (a.asFloat()) |fa| {
            if (b.asFloat()) |fb| return std.math.order(fa, fb);
        }
        if (a == .bool_val and b == .bool_val) {
            return std.math.order(@intFromBool(a.bool_val), @intFromBool(b.bool_val));
        }
        if (a.asString()) |sa| {
            if (b.asString()) |sb| return std.mem.order(u8, sa, sb);
        }
        return std.math.order(@intFromEnum(a), @intFromEnum(b));
    }

    pub fn clone(self: Value, allocator: std.mem.Allocator) !Value {
        return switch (self) {
            .null_val => .null_val,
            .bool_val => |b| .{ .bool_val = b },
            .int_val => |i| .{ .int_val = i },
            .float_val => |f| .{ .float_val = f },
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .safe_string => |s| .{ .safe_string = try allocator.dupe(u8, s) },
            .date => |d| .{ .date = d },
            .list => |l| {
                var out: List = .empty;
                try out.ensureTotalCapacity(allocator, l.items.len);
                for (l.items) |item| {
                    out.appendAssumeCapacity(try item.clone(allocator));
                }
                return .{ .list = out };
            },
            .map => |m| {
                var out: Map = .empty;
                try out.ensureTotalCapacity(allocator, m.count());
                var it = m.iterator();
                while (it.next()) |entry| {
                    const k = try allocator.dupe(u8, entry.key_ptr.*);
                    const v = try entry.value_ptr.clone(allocator);
                    out.putAssumeCapacity(k, v);
                }
                return .{ .map = out };
            },
        };
    }
};

test "date parsing and formatting" {
    const gpa = std.testing.allocator;
    const d1 = Date.parseIso8601("2025-07-04").?;
    try std.testing.expectEqual(@as(i32, 2025), d1.year);
    try std.testing.expectEqual(@as(u8, 7), d1.month);
    try std.testing.expectEqual(@as(u8, 4), d1.day);
    try std.testing.expect(!d1.has_time);

    const fmt = try d1.formatStrftime(gpa, "%B %e, %Y (%a)");
    defer gpa.free(fmt);
    try std.testing.expectEqualStrings("July 4, 2025 (Fri)", fmt);

    const d2 = Date.parseIso8601("2025-07-04T14:30:15-05:00").?;
    try std.testing.expect(d2.has_time);
    try std.testing.expectEqual(@as(i16, -300), d2.tz_offset_minutes.?);

    const iso = try d2.toIso8601(gpa);
    defer gpa.free(iso);
    try std.testing.expectEqualStrings("2025-07-04T14:30:15-05:00", iso);

    const rfc = try d2.toRfc822(gpa);
    defer gpa.free(rfc);
    try std.testing.expectEqualStrings("Fri, 04 Jul 2025 14:30:15 -0500", rfc);

    // Invalid leap day rejected
    try std.testing.expect(Date.parseIso8601("2025-02-29") == null);
    try std.testing.expect(Date.parseIso8601("2024-02-29") != null);

    // Epoch round-trip
    const epoch = d2.toEpochSeconds();
    const back = Date.fromEpochSeconds(epoch);
    try std.testing.expectEqual(@as(u8, 19), back.hour);
    try std.testing.expectEqual(@as(u8, 30), back.minute);
}
