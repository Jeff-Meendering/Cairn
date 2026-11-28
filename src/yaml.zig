const std = @import("std");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Date = value_mod.Date;
pub const ErrorInfo = value_mod.ParseErrorInfo;

pub const YamlError = error{
    InvalidSyntax,
    UnterminatedString,
    InvalidEscape,
    OutOfMemory,
};

const Line = struct {
    indent: usize,
    text: []const u8, // trimmed of leading spaces and trailing CR
    raw: []const u8, // without trailing CR
    line_num: usize,
};

pub fn parse(allocator: std.mem.Allocator, source: []const u8, err_info: ?*ErrorInfo) YamlError!Value {
    const clean = value_mod.stripBom(source);
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(allocator);

    var it = std.mem.splitScalar(u8, clean, '\n');
    var line_num: usize = 0;
    while (it.next()) |raw_nl| {
        line_num += 1;
        const raw = std.mem.trimEnd(u8, raw_nl, "\r");
        var indent: usize = 0;
        while (indent < raw.len and raw[indent] == ' ') : (indent += 1) {}
        const text = raw[indent..];
        try lines.append(allocator, .{
            .indent = indent,
            .text = text,
            .raw = raw,
            .line_num = line_num,
        });
    }

    var p = Parser{
        .allocator = allocator,
        .lines = lines.items,
        .err_info = err_info,
    };
    return p.parseDocument();
}

const max_depth = 128;

const Parser = struct {
    allocator: std.mem.Allocator,
    lines: []const Line,
    idx: usize = 0,
    depth: usize = 0,
    err_info: ?*ErrorInfo = null,

    fn fail(self: *Parser, comptime err: YamlError, line_num: usize, col: usize, msg: []const u8) YamlError {
        if (self.err_info) |info| {
            info.* = .{ .line = line_num, .column = col, .message = msg };
        }
        return err;
    }

    fn skipBlankAndComments(self: *Parser) void {
        while (self.idx < self.lines.len) {
            const line = self.lines[self.idx];
            const trimmed = std.mem.trim(u8, line.text, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') {
                self.idx += 1;
                continue;
            }
            if (line.indent == 0 and (std.mem.eql(u8, trimmed, "---") or std.mem.eql(u8, trimmed, "..."))) {
                self.idx += 1;
                continue;
            }
            break;
        }
    }

    fn parseDocument(self: *Parser) YamlError!Value {
        self.skipBlankAndComments();
        if (self.idx >= self.lines.len) return Value.emptyMap();
        const first = self.lines[self.idx];
        const doc = try self.parseBlock(first.indent);

        self.skipBlankAndComments();
        if (self.idx < self.lines.len) {
            const stray = self.lines[self.idx];
            return self.fail(error.InvalidSyntax, stray.line_num, stray.indent + 1, "Unexpected indentation or content in YAML");
        }
        return doc;
    }

    fn parseBlock(self: *Parser, min_indent: usize) YamlError!Value {
        if (self.depth >= max_depth) return self.fail(error.InvalidSyntax, 1, 1, "YAML nesting too deep");
        self.depth += 1;
        defer self.depth -= 1;

        self.skipBlankAndComments();
        if (self.idx >= self.lines.len) return .null_val;
        const line = self.lines[self.idx];
        if (line.indent < min_indent) return .null_val;

        if (isSeqLine(line.text)) return self.parseSequence(line.indent);
        if (findMappingColon(line.text) != null) return self.parseMapping(line.indent);
        self.idx += 1;
        return self.parseInlineValue(stripInlineComment(line.text), line.line_num);
    }

    fn parseSequence(self: *Parser, seq_indent: usize) YamlError!Value {
        var list = Value.emptyList();
        while (true) {
            self.skipBlankAndComments();
            if (self.idx >= self.lines.len) break;
            const line = self.lines[self.idx];
            if (line.indent != seq_indent or !isSeqLine(line.text)) break;

            const raw_after_dash = if (line.text.len > 1) line.text[1..] else "";
            const after_dash = std.mem.trimStart(u8, raw_after_dash, " \t");
            const dash_ws = raw_after_dash.len - after_dash.len;
            const stripped = stripInlineComment(after_dash);
            const item_line = line.line_num;
            self.idx += 1;

            if (stripped.len == 0) {
                self.skipBlankAndComments();
                if (self.idx < self.lines.len and self.lines[self.idx].indent > seq_indent) {
                    const nested = try self.parseBlock(self.lines[self.idx].indent);
                    try list.list.append(self.allocator, nested);
                } else {
                    try list.list.append(self.allocator, .null_val);
                }
                continue;
            }

            if (isBlockScalarIndicator(stripped)) |spec| {
                const text = try self.parseBlockScalar(seq_indent, spec);
                try list.list.append(self.allocator, .{ .string = text });
                continue;
            }

            if (findMappingColon(after_dash)) |colon| {
                var item_map = Value.emptyMap();
                const raw_k = std.mem.trim(u8, after_dash[0..colon], " \t");
                const key = try self.unquoteKey(raw_k, item_line);
                const raw_v = std.mem.trim(u8, after_dash[colon + 1 ..], " \t");
                const entry_indent = seq_indent + 1 + dash_ws;
                const val = try self.parseMappingEntryValue(raw_v, entry_indent, item_line);
                try item_map.map.put(self.allocator, key, val);

                self.skipBlankAndComments();
                if (self.idx < self.lines.len and self.lines[self.idx].indent > seq_indent and findMappingColon(self.lines[self.idx].text) != null) {
                    const map_indent = self.lines[self.idx].indent;
                    try self.parseMappingInto(&item_map, map_indent);
                }
                try list.list.append(self.allocator, item_map);
                continue;
            }

            const val = try self.parseInlineValue(stripped, item_line);
            try list.list.append(self.allocator, val);
        }
        return list;
    }

    fn parseMapping(self: *Parser, map_indent: usize) YamlError!Value {
        var map = Value.emptyMap();
        try self.parseMappingInto(&map, map_indent);
        return map;
    }

    fn parseMappingInto(self: *Parser, map: *Value, map_indent: usize) YamlError!void {
        while (true) {
            self.skipBlankAndComments();
            if (self.idx >= self.lines.len) break;
            const line = self.lines[self.idx];
            if (line.indent != map_indent) break;
            if (isSeqLine(line.text)) break;
            const colon = findMappingColon(line.text) orelse {
                return self.fail(error.InvalidSyntax, line.line_num, line.indent + 1, "Expected ':' in YAML mapping");
            };
            const raw_key = std.mem.trim(u8, line.text[0..colon], " \t");
            const key = try self.unquoteKey(raw_key, line.line_num);
            const raw_val = std.mem.trim(u8, line.text[colon + 1 ..], " \t");
            self.idx += 1;

            const val = try self.parseMappingEntryValue(raw_val, map_indent, line.line_num);
            try map.map.put(self.allocator, key, val);
        }
    }

    fn parseMappingEntryValue(self: *Parser, raw_val: []const u8, parent_indent: usize, line_num: usize) YamlError!Value {
        const val_str = stripInlineComment(raw_val);
        if (val_str.len == 0) {
            self.skipBlankAndComments();
            if (self.idx < self.lines.len) {
                const next = self.lines[self.idx];
                // Allow sequences at same indent as parent key (`tags:\n- a`).
                if (next.indent > parent_indent or (next.indent == parent_indent and isSeqLine(next.text))) {
                    return self.parseBlock(next.indent);
                }
            }
            return .null_val;
        }
        if (isBlockScalarIndicator(val_str)) |spec| {
            const text = try self.parseBlockScalar(parent_indent, spec);
            return .{ .string = text };
        }
        if ((val_str[0] == '[' or val_str[0] == '{') and flowBracketDelta(val_str) > 0) {
            const combined = try self.collectMultilineFlow(val_str);
            return self.parseInlineValue(combined, line_num);
        }
        if (val_str[0] != '"' and val_str[0] != '\'' and val_str[0] != '[' and val_str[0] != '{') {
            if (self.idx < self.lines.len and isPlainContinuation(self.lines[self.idx], parent_indent)) {
                var buf: std.ArrayList(u8) = .empty;
                errdefer buf.deinit(self.allocator);
                try buf.appendSlice(self.allocator, val_str);
                while (self.idx < self.lines.len and isPlainContinuation(self.lines[self.idx], parent_indent)) {
                    const cont = stripInlineComment(self.lines[self.idx].text);
                    if (cont.len > 0) {
                        try buf.append(self.allocator, ' ');
                        try buf.appendSlice(self.allocator, cont);
                    }
                    self.idx += 1;
                }
                return .{ .string = try buf.toOwnedSlice(self.allocator) };
            }
        }
        return self.parseInlineValue(val_str, line_num);
    }

    fn isPlainContinuation(line: Line, parent_indent: usize) bool {
        const trimmed = std.mem.trim(u8, line.text, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') return false;
        if (line.indent <= parent_indent) return false;
        if (isSeqLine(line.text)) return false;
        if (findMappingColon(line.text) != null) return false;
        return true;
    }

    fn collectMultilineFlow(self: *Parser, first_line: []const u8) YamlError![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, first_line);
        var depth = flowBracketDelta(first_line);
        while (depth > 0 and self.idx < self.lines.len) {
            const next = stripInlineComment(self.lines[self.idx].text);
            self.idx += 1;
            if (next.len == 0) continue;
            try buf.append(self.allocator, ' ');
            try buf.appendSlice(self.allocator, next);
            depth += flowBracketDelta(next);
        }
        return buf.toOwnedSlice(self.allocator);
    }

    const BlockScalarSpec = struct {
        folded: bool,
        chomp: enum { clip, strip, keep },
    };

    fn isBlockScalarIndicator(s: []const u8) ?BlockScalarSpec {
        if (s.len == 0 or (s[0] != '|' and s[0] != '>')) return null;
        var spec = BlockScalarSpec{ .folded = s[0] == '>', .chomp = .clip };
        var saw_chomp = false;
        var saw_indent = false;
        for (s[1..]) |ch| {
            if (ch == '-' or ch == '+') {
                if (saw_chomp) return null;
                saw_chomp = true;
                spec.chomp = if (ch == '-') .strip else .keep;
            } else if (ch >= '1' and ch <= '9') {
                if (saw_indent) return null;
                saw_indent = true;
            } else return null;
        }
        return spec;
    }

    fn parseBlockScalar(self: *Parser, parent_indent: usize, spec: BlockScalarSpec) YamlError![]const u8 {
        var block_indent: ?usize = null;
        var raw_lines: std.ArrayList([]const u8) = .empty;
        defer raw_lines.deinit(self.allocator);

        while (self.idx < self.lines.len) {
            const line = self.lines[self.idx];
            if (std.mem.trim(u8, line.raw, " \t").len == 0) {
                try raw_lines.append(self.allocator, "");
                self.idx += 1;
                continue;
            }
            if (line.indent <= parent_indent) break;
            if (block_indent) |bi| {
                if (line.indent < bi) break;
            } else {
                block_indent = line.indent;
            }
            const bi = block_indent.?;
            try raw_lines.append(self.allocator, line.raw[bi..]);
            self.idx += 1;
        }

        var non_empty_end = raw_lines.items.len;
        while (non_empty_end > 0 and raw_lines.items[non_empty_end - 1].len == 0) {
            non_empty_end -= 1;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        const core = raw_lines.items[0..non_empty_end];
        if (!spec.folded) {
            for (core, 0..) |l, i| {
                if (i > 0) try out.append(self.allocator, '\n');
                try out.appendSlice(self.allocator, l);
            }
        } else {
            var i: usize = 0;
            while (i < core.len) : (i += 1) {
                if (core[i].len == 0) {
                    try out.append(self.allocator, '\n');
                    continue;
                }
                if (i > 0 and core[i - 1].len > 0) {
                    try out.append(self.allocator, ' ');
                }
                try out.appendSlice(self.allocator, core[i]);
            }
        }

        switch (spec.chomp) {
            .strip => {},
            .clip => if (core.len > 0) try out.append(self.allocator, '\n'),
            .keep => {
                if (core.len > 0) try out.append(self.allocator, '\n');
                for (non_empty_end..raw_lines.items.len) |_| try out.append(self.allocator, '\n');
            },
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn unquoteKey(self: *Parser, raw: []const u8, line_num: usize) YamlError![]const u8 {
        if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') {
            return self.parseDoubleQuoted(raw, line_num);
        }
        if (raw.len >= 2 and raw[0] == '\'' and raw[raw.len - 1] == '\'') {
            return self.parseSingleQuoted(raw, line_num);
        }
        return self.allocator.dupe(u8, raw);
    }

    fn parseInlineValue(self: *Parser, raw: []const u8, line_num: usize) YamlError!Value {
        if (self.depth >= max_depth) return self.fail(error.InvalidSyntax, line_num, 1, "YAML nesting too deep");
        self.depth += 1;
        defer self.depth -= 1;

        const s = std.mem.trim(u8, raw, " \t");
        if (s.len == 0) return .null_val;
        if (s[0] == '[') return self.parseFlowSeq(s, line_num);
        if (s[0] == '{') return self.parseFlowMap(s, line_num);
        if (s[0] == '"') return .{ .string = try self.parseDoubleQuoted(s, line_num) };
        if (s[0] == '\'') return .{ .string = try self.parseSingleQuoted(s, line_num) };

        if (std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "Null") or std.mem.eql(u8, s, "NULL") or std.mem.eql(u8, s, "~")) {
            return .null_val;
        }
        if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "True") or std.mem.eql(u8, s, "TRUE")) {
            return .{ .bool_val = true };
        }
        if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "False") or std.mem.eql(u8, s, "FALSE")) {
            return .{ .bool_val = false };
        }
        if (Date.parseIso8601(s)) |d| return .{ .date = d };

        if (tryParseInt(s)) |iv| return .{ .int_val = iv };
        if (tryParseFloat(s)) |fv| return .{ .float_val = fv };

        return .{ .string = try self.allocator.dupe(u8, s) };
    }

    fn parseFlowSeq(self: *Parser, s: []const u8, line_num: usize) YamlError!Value {
        if (s.len < 2 or s[s.len - 1] != ']') {
            return self.fail(error.InvalidSyntax, line_num, 1, "Unterminated flow sequence");
        }
        const inner = std.mem.trim(u8, s[1 .. s.len - 1], " \t");
        var list = Value.emptyList();
        if (inner.len == 0) return list;
        const parts = try splitTopLevel(self.allocator, inner, ',');
        defer self.allocator.free(parts);
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            try list.list.append(self.allocator, try self.parseInlineValue(p, line_num));
        }
        return list;
    }

    fn parseFlowMap(self: *Parser, s: []const u8, line_num: usize) YamlError!Value {
        if (s.len < 2 or s[s.len - 1] != '}') {
            return self.fail(error.InvalidSyntax, line_num, 1, "Unterminated flow mapping");
        }
        const inner = std.mem.trim(u8, s[1 .. s.len - 1], " \t");
        var map = Value.emptyMap();
        if (inner.len == 0) return map;
        const parts = try splitTopLevel(self.allocator, inner, ',');
        defer self.allocator.free(parts);
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            const colon = findMappingColon(p) orelse return self.fail(error.InvalidSyntax, line_num, 1, "Expected ':' in flow mapping");
            const k = try self.unquoteKey(std.mem.trim(u8, p[0..colon], " \t"), line_num);
            const v = try self.parseInlineValue(std.mem.trim(u8, p[colon + 1 ..], " \t"), line_num);
            try map.map.put(self.allocator, k, v);
        }
        return map;
    }

    fn parseDoubleQuoted(self: *Parser, s: []const u8, line_num: usize) YamlError![]const u8 {
        if (s.len < 2 or s[s.len - 1] != '"') return self.fail(error.UnterminatedString, line_num, 1, "Unterminated double-quoted string");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var i: usize = 1;
        const end = s.len - 1;
        while (i < end) : (i += 1) {
            if (s[i] == '"') {
                return self.fail(error.InvalidSyntax, line_num, i + 1, "Unexpected quote in double-quoted string");
            }
            if (s[i] == '\\') {
                if (i + 1 >= end) return self.fail(error.UnterminatedString, line_num, i + 1, "Unterminated double-quoted string");
                i += 1;
                switch (s[i]) {
                    'n' => try out.append(self.allocator, '\n'),
                    'r' => try out.append(self.allocator, '\r'),
                    't' => try out.append(self.allocator, '\t'),
                    '"' => try out.append(self.allocator, '"'),
                    '\\' => try out.append(self.allocator, '\\'),
                    '/' => try out.append(self.allocator, '/'),
                    '0' => try out.append(self.allocator, 0),
                    'u' => {
                        if (i + 4 >= end) return self.fail(error.InvalidEscape, line_num, i + 1, "Truncated \\u escape");
                        const hex = s[i + 1 .. i + 5];
                        for (hex) |c| if (!std.ascii.isHex(c)) return self.fail(error.InvalidEscape, line_num, i + 1, "Invalid \\u escape");
                        const cp = std.fmt.parseInt(u21, hex, 16) catch return self.fail(error.InvalidEscape, line_num, i + 1, "Invalid \\u escape");
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(cp, &buf) catch return self.fail(error.InvalidEscape, line_num, i + 1, "Invalid unicode");
                        try out.appendSlice(self.allocator, buf[0..len]);
                        i += 4;
                    },
                    else => try out.append(self.allocator, s[i]),
                }
            } else {
                try out.append(self.allocator, s[i]);
            }
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn parseSingleQuoted(self: *Parser, s: []const u8, line_num: usize) YamlError![]const u8 {
        if (s.len < 2 or s[s.len - 1] != '\'') return self.fail(error.UnterminatedString, line_num, 1, "Unterminated single-quoted string");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var i: usize = 1;
        const end = s.len - 1;
        while (i < end) : (i += 1) {
            if (s[i] == '\'') {
                if (i + 1 < end and s[i + 1] == '\'') {
                    try out.append(self.allocator, '\'');
                    i += 1;
                } else {
                    return self.fail(error.InvalidSyntax, line_num, i + 1, "Unexpected quote in single-quoted string");
                }
            } else {
                try out.append(self.allocator, s[i]);
            }
        }
        return out.toOwnedSlice(self.allocator);
    }
};

fn isSeqLine(text: []const u8) bool {
    return std.mem.eql(u8, text, "-") or (text.len >= 2 and text[0] == '-' and (text[1] == ' ' or text[1] == '\t'));
}

fn canStartQuote(s: []const u8, i: usize) bool {
    if (i == 0) return true;
    return switch (s[i - 1]) {
        ' ', '\t', '[', '{', ',', ':' => true,
        else => false,
    };
}

const QuoteTracker = struct {
    quote: ?u8 = null,
    escaped: bool = false,

    /// Advances quote state; returns true if `ch` is inside or opening a quoted string.
    fn step(self: *QuoteTracker, s: []const u8, i: usize) bool {
        const ch = s[i];
        if (self.escaped) {
            self.escaped = false;
            return true;
        }
        if (self.quote) |q| {
            if (q == '"' and ch == '\\') {
                self.escaped = true;
            } else if (ch == q) {
                self.quote = null;
            }
            return true;
        }
        if ((ch == '"' or ch == '\'') and canStartQuote(s, i)) {
            self.quote = ch;
            return true;
        }
        return false;
    }
};

fn findMappingColon(text: []const u8) ?usize {
    var qt = QuoteTracker{};
    var depth: usize = 0;
    for (text, 0..) |ch, i| {
        if (qt.step(text, i)) continue;
        if (ch == '#' and (i == 0 or text[i - 1] == ' ' or text[i - 1] == '\t')) return null;
        if (ch == '[' or ch == '{') {
            depth += 1;
        } else if (ch == ']' or ch == '}') {
            if (depth > 0) depth -= 1;
        } else if (depth == 0 and ch == ':') {
            if (i + 1 == text.len or text[i + 1] == ' ' or text[i + 1] == '\t') return i;
        }
    }
    return null;
}

fn stripInlineComment(s: []const u8) []const u8 {
    var qt = QuoteTracker{};
    for (s, 0..) |ch, i| {
        if (qt.step(s, i)) continue;
        if (ch == '#' and (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t')) {
            return std.mem.trimEnd(u8, s[0..i], " \t");
        }
    }
    return std.mem.trimEnd(u8, s, " \t");
}

fn splitTopLevel(allocator: std.mem.Allocator, input: []const u8, delim: u8) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    errdefer parts.deinit(allocator);
    var qt = QuoteTracker{};
    var depth: usize = 0;
    var start: usize = 0;

    for (input, 0..) |ch, i| {
        if (qt.step(input, i)) continue;
        if (ch == '[' or ch == '{') {
            depth += 1;
        } else if (ch == ']' or ch == '}') {
            if (depth > 0) depth -= 1;
        } else if (depth == 0 and ch == delim) {
            try parts.append(allocator, input[start..i]);
            start = i + 1;
        }
    }
    try parts.append(allocator, input[start..]);
    return parts.toOwnedSlice(allocator);
}

fn flowBracketDelta(s: []const u8) i32 {
    var qt = QuoteTracker{};
    var delta: i32 = 0;
    for (s, 0..) |ch, i| {
        if (qt.step(s, i)) continue;
        if (ch == '[' or ch == '{') {
            delta += 1;
        } else if (ch == ']' or ch == '}') {
            delta -= 1;
        }
    }
    return delta;
}

fn tryParseInt(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    if (std.mem.startsWith(u8, s, "0x")) {
        if (s.len == 2 or !std.ascii.isHex(s[2])) return null;
        return std.fmt.parseInt(i64, s[2..], 16) catch null;
    }
    if (std.mem.startsWith(u8, s, "0o")) {
        if (s.len == 2 or s[2] < '0' or s[2] > '7') return null;
        return std.fmt.parseInt(i64, s[2..], 8) catch null;
    }
    var idx: usize = 0;
    if (s[0] == '+' or s[0] == '-') idx = 1;
    if (idx >= s.len) return null;
    for (s[idx..]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn tryParseFloat(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    if (std.mem.indexOfAny(u8, s, ".eE") == null) return null;
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) return null;
    if (!std.ascii.isDigit(s[0]) and s[0] != '+' and s[0] != '-' and s[0] != '.') return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

test "yaml frontmatter mappings, lists, nested objects, block scalars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc =
        \\title: "Hello: World" # comment
        \\date: 2026-03-14
        \\draft: false
        \\weight: 10
        \\rating: 4.5
        \\tags:
        \\  - zig
        \\  - static-site
        \\aliases: ["/old-post/", "/legacy/"]
        \\params:
        \\  hero: "/images/hero.png"
        \\  meta: { featured: true, score: 99 }
        \\summary: |
        \\  Line one
        \\  Line two
        \\items:
        \\  - name: First
        \\    count: 1
        \\  - name: Second
        \\    count: 2
        \\
    ;

    var info: ErrorInfo = .{};
    const val = try parse(a, doc, &info);
    try std.testing.expectEqualStrings("Hello: World", val.get("title").?.asString().?);
    try std.testing.expectEqual(@as(i32, 2026), val.get("date").?.asDate().?.year);
    try std.testing.expectEqual(false, val.get("draft").?.asBool().?);
    try std.testing.expectEqual(@as(i64, 10), val.get("weight").?.asInt().?);
    try std.testing.expectApproxEqAbs(@as(f64, 4.5), val.get("rating").?.asFloat().?, 1e-6);

    const tags = val.get("tags").?.asList().?;
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    try std.testing.expectEqualStrings("zig", tags[0].asString().?);
    try std.testing.expectEqualStrings("static-site", tags[1].asString().?);

    const aliases = val.get("aliases").?.asList().?;
    try std.testing.expectEqualStrings("/old-post/", aliases[0].asString().?);

    try std.testing.expectEqualStrings("/images/hero.png", val.getPath("params.hero").?.asString().?);
    try std.testing.expectEqual(true, val.getPath("params.meta.featured").?.asBool().?);
    try std.testing.expectEqual(@as(i64, 99), val.getPath("params.meta.score").?.asInt().?);
    try std.testing.expectEqualStrings("Line one\nLine two\n", val.get("summary").?.asString().?);

    const items = val.get("items").?.asList().?;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("Second", items[1].get("name").?.asString().?);
    try std.testing.expectEqual(@as(i64, 2), items[1].get("count").?.asInt().?);
}

test "yaml multiline flow collections and plain scalar continuations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc =
        \\tags: [
        \\  "zig",
        \\  "static-site", # inline comment
        \\  "ssg"
        \\]
        \\meta: {
        \\  featured: true,
        \\  order: 3
        \\}
        \\description: This description spans
        \\  multiple indented lines cleanly.
        \\next_key: ok
        \\
    ;

    const val = try parse(a, doc, null);
    const tags = val.get("tags").?.asList().?;
    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqualStrings("ssg", tags[2].asString().?);
    try std.testing.expectEqual(true, val.getPath("meta.featured").?.asBool().?);
    try std.testing.expectEqual(@as(i64, 3), val.getPath("meta.order").?.asInt().?);
    try std.testing.expectEqualStrings("This description spans multiple indented lines cleanly.", val.get("description").?.asString().?);
    try std.testing.expectEqualStrings("ok", val.get("next_key").?.asString().?);
}
