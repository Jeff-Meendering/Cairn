const std = @import("std");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Date = value_mod.Date;
pub const ErrorInfo = value_mod.ParseErrorInfo;

pub const TomlError = error{
    UnexpectedToken,
    UnexpectedEof,
    UnterminatedString,
    InvalidEscape,
    InvalidNumber,
    InvalidDate,
    DuplicateKey,
    TypeConflict,
    InvalidKey,
    OutOfMemory,
};

pub fn parse(allocator: std.mem.Allocator, source: []const u8, err_info: ?*ErrorInfo) TomlError!Value {
    var p = Parser{
        .allocator = allocator,
        .src = value_mod.stripBom(source),
        .err_info = err_info,
    };
    return p.parseDocument();
}

const max_depth = 128;

const Parser = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    col: usize = 1,
    depth: usize = 0,
    err_info: ?*ErrorInfo = null,

    fn fail(self: *Parser, comptime err: TomlError, msg: []const u8) TomlError {
        if (self.err_info) |info| {
            info.* = .{ .line = self.line, .column = self.col, .message = msg };
        }
        return err;
    }

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) ?u8 {
        if (self.pos + offset >= self.src.len) return null;
        return self.src[self.pos + offset];
    }

    fn advance(self: *Parser) ?u8 {
        if (self.pos >= self.src.len) return null;
        const ch = self.src[self.pos];
        self.pos += 1;
        if (ch == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return ch;
    }

    fn skipInlineWs(self: *Parser) void {
        while (self.peek()) |ch| {
            if (ch == ' ' or ch == '\t') {
                _ = self.advance();
            } else break;
        }
    }

    fn skipComment(self: *Parser) void {
        if (self.peek() == '#') {
            while (self.peek()) |ch| {
                if (ch == '\n') break;
                _ = self.advance();
            }
        }
    }

    fn skipWsAndComments(self: *Parser) void {
        while (self.peek()) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
                _ = self.advance();
            } else if (ch == '#') {
                self.skipComment();
            } else break;
        }
    }

    fn expectLineEndOrEof(self: *Parser) TomlError!void {
        self.skipInlineWs();
        self.skipComment();
        if (self.peek()) |ch| {
            if (ch == '\r') {
                _ = self.advance();
                if (self.peek() == '\n') _ = self.advance();
                return;
            }
            if (ch == '\n') {
                _ = self.advance();
                return;
            }
            return self.fail(error.UnexpectedToken, "Expected end of line");
        }
    }

    fn parseDocument(self: *Parser) TomlError!Value {
        var root = Value.emptyMap();
        var current_table_path: std.ArrayList([]const u8) = .empty;
        defer current_table_path.deinit(self.allocator);

        while (true) {
            self.skipWsAndComments();
            const ch = self.peek() orelse break;

            if (ch == '[') {
                _ = self.advance();
                const is_array_table = self.peek() == '[';
                if (is_array_table) _ = self.advance();

                self.skipInlineWs();
                const keys = try self.parseKeyPath();
                defer self.allocator.free(keys);
                self.skipInlineWs();

                if (self.peek() != ']') return self.fail(error.UnexpectedToken, "Expected ']' in table header");
                _ = self.advance();
                if (is_array_table) {
                    if (self.peek() != ']') return self.fail(error.UnexpectedToken, "Expected ']]' in array table header");
                    _ = self.advance();
                }
                try self.expectLineEndOrEof();

                if (is_array_table) {
                    try self.ensureArrayTable(&root, keys);
                } else {
                    _ = try self.ensureTable(&root, keys);
                }
                current_table_path.clearRetainingCapacity();
                try current_table_path.appendSlice(self.allocator, keys);
            } else {
                const keys = try self.parseKeyPath();
                defer self.allocator.free(keys);
                self.skipInlineWs();
                if (self.peek() != '=') return self.fail(error.UnexpectedToken, "Expected '=' after key");
                _ = self.advance();
                self.skipInlineWs();
                const val = try self.parseValue();
                try self.expectLineEndOrEof();

                const target = try self.resolveTablePtr(&root, current_table_path.items);
                try self.assignNested(target, keys, val);
            }
        }
        return root;
    }

    fn resolveTablePtr(self: *Parser, root: *Value, path: []const []const u8) TomlError!*Value {
        var cur = root;
        for (path) |seg| {
            if (cur.* != .map) return self.fail(error.TypeConflict, "Expected table");
            const ptr = cur.map.getPtr(seg) orelse return self.fail(error.TypeConflict, "Missing table");
            if (ptr.* == .list) {
                if (ptr.list.items.len == 0) return self.fail(error.TypeConflict, "Empty array of tables");
                cur = &ptr.list.items[ptr.list.items.len - 1];
                if (cur.* != .map) return self.fail(error.TypeConflict, "Array element is not a table");
            } else if (ptr.* == .map) {
                cur = ptr;
            } else {
                return self.fail(error.TypeConflict, "Key is not a table");
            }
        }
        return cur;
    }

    fn ensureTable(self: *Parser, root: *Value, path: []const []const u8) TomlError!*Value {
        var cur = root;
        for (path) |seg| {
            if (cur.* != .map) return self.fail(error.TypeConflict, "Cannot define table inside non-table");
            if (cur.map.getPtr(seg)) |existing| {
                if (existing.* == .list) {
                    if (existing.list.items.len == 0) return self.fail(error.TypeConflict, "Empty array table");
                    cur = &existing.list.items[existing.list.items.len - 1];
                    if (cur.* != .map) return self.fail(error.TypeConflict, "Key already defined as non-table array");
                } else if (existing.* == .map) {
                    cur = existing;
                } else {
                    return self.fail(error.TypeConflict, "Key already defined as non-table");
                }
            } else {
                const owned_seg = try self.allocator.dupe(u8, seg);
                try cur.map.put(self.allocator, owned_seg, Value.emptyMap());
                cur = cur.map.getPtr(owned_seg).?;
            }
        }
        return cur;
    }

    fn ensureArrayTable(self: *Parser, root: *Value, path: []const []const u8) TomlError!void {
        if (path.len == 0) return self.fail(error.InvalidKey, "Empty array table key");
        var cur = root;
        if (path.len > 1) {
            cur = try self.ensureTable(root, path[0 .. path.len - 1]);
        }
        const last = path[path.len - 1];
        if (cur.* != .map) return self.fail(error.TypeConflict, "Cannot define array table in non-table");
        if (cur.map.getPtr(last)) |existing| {
            if (existing.* != .list) return self.fail(error.TypeConflict, "Key already defined as non-array");
            if (existing.list.items.len > 0 and existing.list.items[0] != .map) {
                return self.fail(error.TypeConflict, "Cannot append table to non-table array");
            }
            try existing.list.append(self.allocator, Value.emptyMap());
        } else {
            const owned_last = try self.allocator.dupe(u8, last);
            var list = Value.emptyList();
            try list.list.append(self.allocator, Value.emptyMap());
            try cur.map.put(self.allocator, owned_last, list);
        }
    }

    fn assignNested(self: *Parser, table: *Value, keys: []const []const u8, val: Value) TomlError!void {
        if (keys.len == 0) return self.fail(error.InvalidKey, "Empty key");
        var cur = table;
        for (keys[0 .. keys.len - 1]) |seg| {
            if (cur.* != .map) return self.fail(error.TypeConflict, "Cannot traverse non-table");
            if (cur.map.getPtr(seg)) |existing| {
                if (existing.* != .map) return self.fail(error.TypeConflict, "Key already defined as non-table");
                cur = existing;
            } else {
                const owned = try self.allocator.dupe(u8, seg);
                try cur.map.put(self.allocator, owned, Value.emptyMap());
                cur = cur.map.getPtr(owned).?;
            }
        }
        const last = keys[keys.len - 1];
        if (cur.* != .map) return self.fail(error.TypeConflict, "Expected table");
        if (cur.map.contains(last)) return self.fail(error.DuplicateKey, "Duplicate key in table");
        try cur.map.put(self.allocator, try self.allocator.dupe(u8, last), val);
    }

    fn parseKeyPath(self: *Parser) TomlError![]const []const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        errdefer keys.deinit(self.allocator);
        while (true) {
            self.skipInlineWs();
            const key = try self.parseSingleKey();
            try keys.append(self.allocator, key);
            self.skipInlineWs();
            if (self.peek() == '.') {
                _ = self.advance();
                continue;
            }
            break;
        }
        return keys.toOwnedSlice(self.allocator);
    }

    fn parseSingleKey(self: *Parser) TomlError![]const u8 {
        const ch = self.peek() orelse return self.fail(error.UnexpectedEof, "Expected key");
        if (ch == '"') return self.parseBasicString(false);
        if (ch == '\'') return self.parseLiteralString(false);

        const start = self.pos;
        while (self.peek()) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
                _ = self.advance();
            } else break;
        }
        if (self.pos == start) return self.fail(error.InvalidKey, "Invalid bare key");
        return self.allocator.dupe(u8, self.src[start..self.pos]);
    }

    fn parseValue(self: *Parser) TomlError!Value {
        const ch = self.peek() orelse return self.fail(error.UnexpectedEof, "Expected value");
        if (ch == '"') {
            if (self.peekAt(1) == '"' and self.peekAt(2) == '"') {
                return .{ .string = try self.parseBasicString(true) };
            }
            return .{ .string = try self.parseBasicString(false) };
        }
        if (ch == '\'') {
            if (self.peekAt(1) == '\'' and self.peekAt(2) == '\'') {
                return .{ .string = try self.parseLiteralString(true) };
            }
            return .{ .string = try self.parseLiteralString(false) };
        }
        if (ch == '[') return self.parseArray();
        if (ch == '{') return self.parseInlineTable();

        // Read raw scalar token up to delimiter
        const start = self.pos;
        // Special check for ISO-8601 datetime with space separator: YYYY-MM-DD HH:MM:SS
        if (self.pos + 15 <= self.src.len and
            std.ascii.isDigit(self.src[self.pos]) and
            self.src[self.pos + 4] == '-' and self.src[self.pos + 7] == '-')
        {
            while (self.peek()) |c| {
                if (c == '#' or c == ',' or c == ']' or c == '}' or c == '\r' or c == '\n') break;
                _ = self.advance();
            }
            const raw_dt = std.mem.trimEnd(u8, self.src[start..self.pos], " \t");
            if (Date.parseIso8601(raw_dt)) |d| return .{ .date = d };
            return self.fail(error.InvalidDate, "Invalid ISO-8601 date/datetime");
        }

        while (self.peek()) |c| {
            if (c == ' ' or c == '\t' or c == '#' or c == ',' or c == ']' or c == '}' or c == '\r' or c == '\n') break;
            _ = self.advance();
        }
        const raw = self.src[start..self.pos];
        if (raw.len == 0) return self.fail(error.UnexpectedToken, "Expected value");

        if (std.mem.eql(u8, raw, "true")) return .{ .bool_val = true };
        if (std.mem.eql(u8, raw, "false")) return .{ .bool_val = false };
        if (Date.parseIso8601(raw)) |d| return .{ .date = d };
        return self.parseNumber(raw);
    }

    fn parseNumber(self: *Parser, raw: []const u8) TomlError!Value {
        if (std.mem.eql(u8, raw, "inf") or std.mem.eql(u8, raw, "+inf")) return .{ .float_val = std.math.inf(f64) };
        if (std.mem.eql(u8, raw, "-inf")) return .{ .float_val = -std.math.inf(f64) };
        if (std.mem.eql(u8, raw, "nan") or std.mem.eql(u8, raw, "+nan") or std.mem.eql(u8, raw, "-nan")) return .{ .float_val = std.math.nan(f64) };

        const is_hex = std.mem.startsWith(u8, raw, "0x");
        const is_oct = std.mem.startsWith(u8, raw, "0o");
        const is_bin = std.mem.startsWith(u8, raw, "0b");

        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.allocator);
        for (raw, 0..) |c, idx| {
            if (c == '_') {
                if (idx == 0 or idx + 1 >= raw.len) return self.fail(error.InvalidNumber, "Leading or trailing underscore in number");
                const prev = raw[idx - 1];
                const next = raw[idx + 1];
                const valid = if (is_hex)
                    std.ascii.isHex(prev) and std.ascii.isHex(next) and idx >= 2
                else
                    std.ascii.isDigit(prev) and std.ascii.isDigit(next);
                if (!valid) return self.fail(error.InvalidNumber, "Underscore must be surrounded by digits");
                continue;
            }
            try clean.append(self.allocator, c);
        }
        const s = clean.items;
        if (s.len == 0) return self.fail(error.InvalidNumber, "Empty number");

        if (is_hex or is_oct or is_bin) {
            const digits = s[2..];
            if (digits.len == 0 or digits[0] == '+' or digits[0] == '-') return self.fail(error.InvalidNumber, "Invalid base-prefixed integer");
            const base: u8 = if (is_hex) 16 else if (is_oct) 8 else 2;
            const v = std.fmt.parseInt(i64, digits, base) catch return self.fail(error.InvalidNumber, "Invalid base-prefixed integer");
            return .{ .int_val = v };
        }

        const is_float = std.mem.indexOfAny(u8, s, ".eE") != null;
        if (is_float) {
            const f = std.fmt.parseFloat(f64, s) catch return self.fail(error.InvalidNumber, "Invalid float");
            return .{ .float_val = f };
        }
        const i = std.fmt.parseInt(i64, s, 10) catch return self.fail(error.InvalidNumber, "Invalid integer");
        return .{ .int_val = i };
    }

    fn trimOpeningNewline(self: *Parser) void {
        if (self.peek() == '\r' and self.peekAt(1) == '\n') {
            _ = self.advance();
            _ = self.advance();
        } else if (self.peek() == '\n') {
            _ = self.advance();
        }
    }

    fn parseBasicString(self: *Parser, multiline: bool) TomlError![]const u8 {
        if (multiline) {
            _ = self.advance();
            _ = self.advance();
            _ = self.advance();
            self.trimOpeningNewline();
        } else {
            _ = self.advance();
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.peek()) |ch| {
            if (multiline and ch == '"' and self.peekAt(1) == '"' and self.peekAt(2) == '"') {
                var qcount: usize = 0;
                while (self.peekAt(qcount) == '"') : (qcount += 1) {}
                if (qcount > 5) return self.fail(error.UnexpectedToken, "Too many consecutive quotes in multiline string");
                for (0..qcount - 3) |_| {
                    try out.append(self.allocator, '"');
                    _ = self.advance();
                }
                _ = self.advance();
                _ = self.advance();
                _ = self.advance();
                return out.toOwnedSlice(self.allocator);
            }
            if (!multiline and ch == '"') {
                _ = self.advance();
                return out.toOwnedSlice(self.allocator);
            }
            if (!multiline and (ch == '\n' or ch == '\r')) {
                return self.fail(error.UnterminatedString, "Unterminated basic string");
            }
            if (ch == '\\') {
                _ = self.advance();
                const esc = self.peek() orelse return self.fail(error.UnterminatedString, "Unterminated escape");
                if (multiline and (esc == ' ' or esc == '\t' or esc == '\r' or esc == '\n')) {
                    // Line-ending backslash trims whitespace and newlines.
                    var saw_nl = false;
                    while (self.peek()) |wc| {
                        if (wc == '\n') {
                            saw_nl = true;
                            _ = self.advance();
                        } else if (wc == ' ' or wc == '\t' or wc == '\r') {
                            _ = self.advance();
                        } else break;
                    }
                    if (!saw_nl) return self.fail(error.InvalidEscape, "Invalid escape sequence");
                    continue;
                }
                _ = self.advance();
                switch (esc) {
                    'b' => try out.append(self.allocator, 0x08),
                    't' => try out.append(self.allocator, '\t'),
                    'n' => try out.append(self.allocator, '\n'),
                    'f' => try out.append(self.allocator, 0x0C),
                    'r' => try out.append(self.allocator, '\r'),
                    '"' => try out.append(self.allocator, '"'),
                    '\\' => try out.append(self.allocator, '\\'),
                    'u' => try self.appendUnicodeEscape(&out, 4),
                    'U' => try self.appendUnicodeEscape(&out, 8),
                    else => return self.fail(error.InvalidEscape, "Unknown escape sequence"),
                }
            } else {
                _ = self.advance();
                try out.append(self.allocator, ch);
            }
        }
        return self.fail(error.UnterminatedString, "Unterminated string literal");
    }

    fn appendUnicodeEscape(self: *Parser, out: *std.ArrayList(u8), digits: usize) TomlError!void {
        if (self.pos + digits > self.src.len) return self.fail(error.InvalidEscape, "Truncated unicode escape");
        const hex = self.src[self.pos .. self.pos + digits];
        for (hex) |c| if (!std.ascii.isHex(c)) return self.fail(error.InvalidEscape, "Invalid unicode scalar");
        for (0..digits) |_| _ = self.advance();
        const cp = std.fmt.parseInt(u21, hex, 16) catch return self.fail(error.InvalidEscape, "Invalid unicode scalar");
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return self.fail(error.InvalidEscape, "Invalid unicode codepoint");
        try out.appendSlice(self.allocator, buf[0..len]);
    }

    fn parseLiteralString(self: *Parser, multiline: bool) TomlError![]const u8 {
        if (multiline) {
            _ = self.advance();
            _ = self.advance();
            _ = self.advance();
            self.trimOpeningNewline();
        } else {
            _ = self.advance();
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.peek()) |ch| {
            if (multiline and ch == '\'' and self.peekAt(1) == '\'' and self.peekAt(2) == '\'') {
                var qcount: usize = 0;
                while (self.peekAt(qcount) == '\'') : (qcount += 1) {}
                if (qcount > 5) return self.fail(error.UnexpectedToken, "Too many consecutive quotes in multiline literal string");
                for (0..qcount - 3) |_| {
                    try out.append(self.allocator, '\'');
                    _ = self.advance();
                }
                _ = self.advance();
                _ = self.advance();
                _ = self.advance();
                return out.toOwnedSlice(self.allocator);
            }
            if (!multiline and ch == '\'') {
                _ = self.advance();
                return out.toOwnedSlice(self.allocator);
            }
            if (!multiline and (ch == '\n' or ch == '\r')) {
                return self.fail(error.UnterminatedString, "Unterminated literal string");
            }
            _ = self.advance();
            try out.append(self.allocator, ch);
        }
        return self.fail(error.UnterminatedString, "Unterminated literal string");
    }

    fn parseArray(self: *Parser) TomlError!Value {
        if (self.depth >= max_depth) return self.fail(error.UnexpectedToken, "TOML nesting too deep");
        self.depth += 1;
        defer self.depth -= 1;

        _ = self.advance();
        var list = Value.emptyList();
        while (true) {
            self.skipWsAndComments();
            const ch = self.peek() orelse return self.fail(error.UnexpectedEof, "Unterminated array");
            if (ch == ']') {
                _ = self.advance();
                return list;
            }
            const item = try self.parseValue();
            try list.list.append(self.allocator, item);
            self.skipWsAndComments();
            if (self.peek() == ',') {
                _ = self.advance();
                continue;
            }
            if (self.peek() == ']') {
                _ = self.advance();
                return list;
            }
            return self.fail(error.UnexpectedToken, "Expected ',' or ']' in array");
        }
    }

    fn parseInlineTable(self: *Parser) TomlError!Value {
        if (self.depth >= max_depth) return self.fail(error.UnexpectedToken, "TOML nesting too deep");
        self.depth += 1;
        defer self.depth -= 1;

        _ = self.advance();
        var tbl = Value.emptyMap();
        self.skipInlineWs();
        if (self.peek() == '}') {
            _ = self.advance();
            return tbl;
        }
        while (true) {
            self.skipInlineWs();
            const keys = try self.parseKeyPath();
            defer self.allocator.free(keys);
            self.skipInlineWs();
            if (self.peek() != '=') return self.fail(error.UnexpectedToken, "Expected '=' in inline table");
            _ = self.advance();
            self.skipInlineWs();
            const val = try self.parseValue();
            try self.assignNested(&tbl, keys, val);
            self.skipInlineWs();
            if (self.peek() == ',') {
                _ = self.advance();
                continue;
            }
            if (self.peek() == '}') {
                _ = self.advance();
                return tbl;
            }
            return self.fail(error.UnexpectedToken, "Expected ',' or '}' in inline table");
        }
    }
};

test "toml tables, arrays of tables, inline tables, types, dates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc =
        \\# Site configuration
        \\title = "Cairn Docs #1"
        \\paginate = 10
        \\ratio = 3.14
        \\draft = false
        \\date = 2026-05-12T09:30:00Z
        \\hex = 0xDEAD_BEEF
        \\
        \\[params]
        \\hero = """
        \\Hello "Cairn"
        \\World"""
        \\raw_path = 'C:\Users\jeff'
        \\author = { name = "Ada", links.github = "ada" }
        \\
        \\[[menus.main]]
        \\name = "Blog"
        \\url = "/blog/"
        \\weight = 1
        \\
        \\[[menus.main]]
        \\name = "Docs"
        \\url = "/docs/"
        \\weight = 2
        \\
    ;

    var info: ErrorInfo = .{};
    const val = try parse(a, doc, &info);
    try std.testing.expectEqualStrings("Cairn Docs #1", val.get("title").?.asString().?);
    try std.testing.expectEqual(@as(i64, 10), val.get("paginate").?.asInt().?);
    try std.testing.expectApproxEqAbs(@as(f64, 3.14), val.get("ratio").?.asFloat().?, 1e-6);
    try std.testing.expectEqual(false, val.get("draft").?.asBool().?);
    try std.testing.expectEqual(@as(i64, 0xDEADBEEF), val.get("hex").?.asInt().?);
    try std.testing.expectEqual(@as(i32, 2026), val.get("date").?.asDate().?.year);
    try std.testing.expectEqualStrings("Hello \"Cairn\"\nWorld", val.getPath("params.hero").?.asString().?);
    try std.testing.expectEqualStrings("C:\\Users\\jeff", val.getPath("params.raw_path").?.asString().?);
    try std.testing.expectEqualStrings("ada", val.getPath("params.author.links.github").?.asString().?);

    const menus = val.getPath("menus.main").?.asList().?;
    try std.testing.expectEqual(@as(usize, 2), menus.len);
    try std.testing.expectEqualStrings("Blog", menus[0].get("name").?.asString().?);
    try std.testing.expectEqualStrings("Docs", menus[1].get("name").?.asString().?);
}

test "toml error line and column reporting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var info: ErrorInfo = .{};
    const res = parse(arena.allocator(), "a = 1\nb = \"unterminated\n", &info);
    try std.testing.expectError(error.UnterminatedString, res);
    try std.testing.expectEqual(@as(usize, 2), info.line);
}
