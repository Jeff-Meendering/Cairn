const std = @import("std");

pub const TokenKind = enum {
    text,
    expr_start,
    expr_end,
    tag_start,
    tag_end,

    ident,
    string,
    int_lit,
    float_lit,

    kw_if,
    kw_elif,
    kw_else,
    kw_endif,
    kw_for,
    kw_in,
    kw_endfor,
    kw_block,
    kw_endblock,
    kw_extends,
    kw_include,
    kw_with,
    kw_set,
    kw_macro,
    kw_endmacro,
    kw_and,
    kw_or,
    kw_not,
    kw_true,
    kw_false,
    kw_null,

    dot,
    comma,
    pipe,
    lparen,
    rparen,
    lbracket,
    rbracket,
    assign,
    eq,
    neq,
    lt,
    lte,
    gt,
    gte,
    plus,
    minus,
    star,
    slash,
    percent,
    tilde,

    eof,

    pub fn isKeyword(self: TokenKind) bool {
        return @intFromEnum(self) >= @intFromEnum(TokenKind.kw_if) and
            @intFromEnum(self) <= @intFromEnum(TokenKind.kw_null);
    }
};

const keyword_map = std.StaticStringMap(TokenKind).initComptime(.{
    .{ "if", .kw_if },
    .{ "elif", .kw_elif },
    .{ "else", .kw_else },
    .{ "endif", .kw_endif },
    .{ "for", .kw_for },
    .{ "in", .kw_in },
    .{ "endfor", .kw_endfor },
    .{ "block", .kw_block },
    .{ "endblock", .kw_endblock },
    .{ "extends", .kw_extends },
    .{ "include", .kw_include },
    .{ "with", .kw_with },
    .{ "set", .kw_set },
    .{ "macro", .kw_macro },
    .{ "endmacro", .kw_endmacro },
    .{ "and", .kw_and },
    .{ "or", .kw_or },
    .{ "not", .kw_not },
    .{ "true", .kw_true },
    .{ "false", .kw_false },
    .{ "null", .kw_null },
    .{ "none", .kw_null },
});

pub const Token = struct {
    kind: TokenKind,
    lexeme: []const u8,
    line: usize,
    col: usize,
};

pub const ErrorInfo = struct {
    template_name: []const u8 = "",
    line: usize = 1,
    column: usize = 1,
    message: []const u8 = "",
};

pub const LexError = error{
    UnterminatedTag,
    UnterminatedString,
    UnexpectedCharacter,
    OutOfMemory,
};

pub fn tokenize(allocator: std.mem.Allocator, template_name: []const u8, source: []const u8, err_info: ?*ErrorInfo) LexError![]Token {
    var lexer = Lexer{
        .allocator = allocator,
        .name = template_name,
        .src = source,
        .err_info = err_info,
    };
    return lexer.run();
}

const Lexer = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    col: usize = 1,
    err_info: ?*ErrorInfo = null,
    tokens: std.ArrayList(Token) = .empty,

    fn fail(self: *Lexer, comptime err: LexError, line: usize, col: usize, msg: []const u8) LexError {
        if (self.err_info) |info| {
            info.* = .{ .template_name = self.name, .line = line, .column = col, .message = msg };
        }
        return err;
    }

    fn peek(self: *const Lexer) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn peekAt(self: *const Lexer, offset: usize) ?u8 {
        if (self.pos + offset >= self.src.len) return null;
        return self.src[self.pos + offset];
    }

    fn advance(self: *Lexer) ?u8 {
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

    fn startsWith(self: *const Lexer, s: []const u8) bool {
        return std.mem.startsWith(u8, self.src[self.pos..], s);
    }

    fn trimTrailingWhitespaceOnLastText(self: *Lexer, prev_was_text: bool) void {
        if (!prev_was_text or self.tokens.items.len == 0) return;
        const last = &self.tokens.items[self.tokens.items.len - 1];
        if (last.kind == .text) {
            last.lexeme = std.mem.trimEnd(u8, last.lexeme, " \t\r\n");
            if (last.lexeme.len == 0) _ = self.tokens.pop();
        }
    }

    fn run(self: *Lexer) LexError![]Token {
        errdefer self.tokens.deinit(self.allocator);
        var trim_next_text = false;
        var prev_was_text = false;

        while (self.pos < self.src.len) {
            const text_start = self.pos;
            const text_line = self.line;
            const text_col = self.col;

            while (self.pos < self.src.len) {
                if (self.src[self.pos] == '{' and self.pos + 1 < self.src.len) {
                    const next = self.src[self.pos + 1];
                    if (next == '{' or next == '%' or next == '#') break;
                }
                _ = self.advance();
            }

            if (self.pos > text_start) {
                var slice = self.src[text_start..self.pos];
                if (trim_next_text) {
                    slice = std.mem.trimStart(u8, slice, " \t\r\n");
                    trim_next_text = false;
                }
                if (slice.len > 0) {
                    try self.tokens.append(self.allocator, .{
                        .kind = .text,
                        .lexeme = slice,
                        .line = text_line,
                        .col = text_col,
                    });
                    prev_was_text = true;
                } else {
                    prev_was_text = false;
                }
            } else if (trim_next_text) {
                trim_next_text = false;
            }

            if (self.pos >= self.src.len) break;

            const open_line = self.line;
            const open_col = self.col;

            if (self.startsWith("{#")) {
                _ = self.advance();
                _ = self.advance();
                if (self.peek() == '-') {
                    _ = self.advance();
                    self.trimTrailingWhitespaceOnLastText(prev_was_text);
                }
                prev_was_text = false;
                var closed = false;
                while (self.pos < self.src.len) {
                    if (self.startsWith("-#}")) {
                        _ = self.advance();
                        _ = self.advance();
                        _ = self.advance();
                        trim_next_text = true;
                        closed = true;
                        break;
                    }
                    if (self.startsWith("#}")) {
                        _ = self.advance();
                        _ = self.advance();
                        closed = true;
                        break;
                    }
                    _ = self.advance();
                }
                if (!closed) return self.fail(error.UnterminatedTag, open_line, open_col, "Unterminated comment '{#'");
                continue;
            }

            if (self.startsWith("{{")) {
                _ = self.advance();
                _ = self.advance();
                if (self.peek() == '-') {
                    _ = self.advance();
                    self.trimTrailingWhitespaceOnLastText(prev_was_text);
                }
                prev_was_text = false;
                try self.tokens.append(self.allocator, .{
                    .kind = .expr_start,
                    .lexeme = "{{",
                    .line = open_line,
                    .col = open_col,
                });
                trim_next_text = try self.lexCode("}}", .expr_end, open_line, open_col);
                continue;
            }

            if (self.startsWith("{%")) {
                _ = self.advance();
                _ = self.advance();
                if (self.peek() == '-') {
                    _ = self.advance();
                    self.trimTrailingWhitespaceOnLastText(prev_was_text);
                }
                prev_was_text = false;
                if (self.isRawTag()) {
                    trim_next_text = try self.consumeRawBlock(open_line, open_col);
                    continue;
                }
                try self.tokens.append(self.allocator, .{
                    .kind = .tag_start,
                    .lexeme = "{%",
                    .line = open_line,
                    .col = open_col,
                });
                trim_next_text = try self.lexCode("%}", .tag_end, open_line, open_col);
                continue;
            }
        }

        try self.tokens.append(self.allocator, .{
            .kind = .eof,
            .lexeme = "",
            .line = self.line,
            .col = self.col,
        });
        return self.tokens.toOwnedSlice(self.allocator);
    }

    fn isRawTag(self: *const Lexer) bool {
        var i = self.pos;
        while (i < self.src.len and std.ascii.isWhitespace(self.src[i])) : (i += 1) {}
        if (!std.mem.startsWith(u8, self.src[i..], "raw")) return false;
        i += 3;
        while (i < self.src.len and std.ascii.isWhitespace(self.src[i])) : (i += 1) {}
        return std.mem.startsWith(u8, self.src[i..], "%}") or std.mem.startsWith(u8, self.src[i..], "-%}");
    }

    fn consumeRawBlock(self: *Lexer, open_line: usize, open_col: usize) LexError!bool {
        var trim_start = false;
        while (self.pos < self.src.len) {
            if (self.startsWith("-%}")) {
                _ = self.advance();
                _ = self.advance();
                _ = self.advance();
                trim_start = true;
                break;
            }
            if (self.startsWith("%}")) {
                _ = self.advance();
                _ = self.advance();
                break;
            }
            _ = self.advance();
        }
        const raw_start = self.pos;
        const raw_line = self.line;
        const raw_col = self.col;
        while (self.pos < self.src.len) {
            if (self.startsWith("{%")) {
                var j = self.pos + 2;
                const trim_end = j < self.src.len and self.src[j] == '-';
                if (trim_end) j += 1;
                while (j < self.src.len and std.ascii.isWhitespace(self.src[j])) : (j += 1) {}
                if (std.mem.startsWith(u8, self.src[j..], "endraw")) {
                    j += 6;
                    while (j < self.src.len and std.ascii.isWhitespace(self.src[j])) : (j += 1) {}
                    const trim_after = std.mem.startsWith(u8, self.src[j..], "-%}");
                    if (trim_after or std.mem.startsWith(u8, self.src[j..], "%}")) {
                        var raw_slice = self.src[raw_start..self.pos];
                        if (trim_start) raw_slice = std.mem.trimStart(u8, raw_slice, " \t\r\n");
                        if (trim_end) raw_slice = std.mem.trimEnd(u8, raw_slice, " \t\r\n");
                        if (raw_slice.len > 0) {
                            try self.tokens.append(self.allocator, .{
                                .kind = .text,
                                .lexeme = raw_slice,
                                .line = raw_line,
                                .col = raw_col,
                            });
                        }
                        const end_pos = j + (if (trim_after) @as(usize, 3) else @as(usize, 2));
                        while (self.pos < end_pos) _ = self.advance();
                        return trim_after;
                    }
                }
            }
            _ = self.advance();
        }
        return self.fail(error.UnterminatedTag, open_line, open_col, "Unterminated '{% raw %}' block");
    }

    fn lexCode(self: *Lexer, close_delim: []const u8, close_kind: TokenKind, open_line: usize, open_col: usize) LexError!bool {
        while (self.pos < self.src.len) {
            while (self.peek()) |ch| {
                if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
                    _ = self.advance();
                } else break;
            }
            if (self.pos >= self.src.len) break;

            const tok_line = self.line;
            const tok_col = self.col;

            if (self.peek() == '-' and self.pos + 1 + close_delim.len <= self.src.len and
                std.mem.eql(u8, self.src[self.pos + 1 .. self.pos + 1 + close_delim.len], close_delim))
            {
                _ = self.advance();
                for (0..close_delim.len) |_| _ = self.advance();
                try self.tokens.append(self.allocator, .{
                    .kind = close_kind,
                    .lexeme = close_delim,
                    .line = tok_line,
                    .col = tok_col,
                });
                return true;
            }

            if (self.startsWith(close_delim)) {
                for (0..close_delim.len) |_| _ = self.advance();
                try self.tokens.append(self.allocator, .{
                    .kind = close_kind,
                    .lexeme = close_delim,
                    .line = tok_line,
                    .col = tok_col,
                });
                return false;
            }

            const ch = self.peek().?;
            if (ch == '"' or ch == '\'') {
                const s = try self.lexString(ch, tok_line, tok_col);
                try self.tokens.append(self.allocator, .{ .kind = .string, .lexeme = s, .line = tok_line, .col = tok_col });
                continue;
            }
            if (std.ascii.isDigit(ch)) {
                try self.lexNumber(tok_line, tok_col);
                continue;
            }
            if (std.ascii.isAlphabetic(ch) or ch == '_') {
                try self.lexIdent(tok_line, tok_col);
                continue;
            }

            const two_char: ?TokenKind = if (self.peekAt(1) == '=') switch (ch) {
                '=' => .eq,
                '!' => .neq,
                '<' => .lte,
                '>' => .gte,
                else => null,
            } else null;
            if (two_char) |kind| {
                const op_start = self.pos;
                _ = self.advance();
                _ = self.advance();
                try self.tokens.append(self.allocator, .{ .kind = kind, .lexeme = self.src[op_start..self.pos], .line = tok_line, .col = tok_col });
                continue;
            }

            _ = self.advance();
            const kind: TokenKind = switch (ch) {
                '.' => .dot,
                ',' => .comma,
                '|' => .pipe,
                '(' => .lparen,
                ')' => .rparen,
                '[' => .lbracket,
                ']' => .rbracket,
                '=' => .assign,
                '<' => .lt,
                '>' => .gt,
                '+' => .plus,
                '-' => .minus,
                '*' => .star,
                '/' => .slash,
                '%' => .percent,
                '~' => .tilde,
                else => return self.fail(error.UnexpectedCharacter, tok_line, tok_col, "Unexpected character in template expression"),
            };
            try self.tokens.append(self.allocator, .{
                .kind = kind,
                .lexeme = self.src[self.pos - 1 .. self.pos],
                .line = tok_line,
                .col = tok_col,
            });
        }
        return self.fail(error.UnterminatedTag, open_line, open_col, "Unterminated template tag or expression");
    }

    fn lexString(self: *Lexer, quote: u8, start_line: usize, start_col: usize) LexError![]const u8 {
        _ = self.advance();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        while (self.peek()) |ch| {
            if (ch == quote) {
                _ = self.advance();
                return out.toOwnedSlice(self.allocator);
            }
            if (ch == '\\') {
                _ = self.advance();
                const esc = self.advance() orelse return self.fail(error.UnterminatedString, start_line, start_col, "Unterminated string escape");
                switch (esc) {
                    'n' => try out.append(self.allocator, '\n'),
                    'r' => try out.append(self.allocator, '\r'),
                    't' => try out.append(self.allocator, '\t'),
                    '"' => try out.append(self.allocator, '"'),
                    '\'' => try out.append(self.allocator, '\''),
                    '\\' => try out.append(self.allocator, '\\'),
                    else => try out.append(self.allocator, esc),
                }
            } else {
                _ = self.advance();
                try out.append(self.allocator, ch);
            }
        }
        return self.fail(error.UnterminatedString, start_line, start_col, "Unterminated string literal");
    }

    fn lexNumber(self: *Lexer, tok_line: usize, tok_col: usize) LexError!void {
        const start = self.pos;
        var is_float = false;
        while (self.peek()) |ch| {
            if (std.ascii.isDigit(ch)) {
                _ = self.advance();
            } else if (ch == '.' and !is_float and self.peekAt(1) != null and std.ascii.isDigit(self.peekAt(1).?)) {
                is_float = true;
                _ = self.advance();
            } else break;
        }
        try self.tokens.append(self.allocator, .{
            .kind = if (is_float) .float_lit else .int_lit,
            .lexeme = self.src[start..self.pos],
            .line = tok_line,
            .col = tok_col,
        });
    }

    fn lexIdent(self: *Lexer, tok_line: usize, tok_col: usize) LexError!void {
        const start = self.pos;
        while (self.peek()) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '_') {
                _ = self.advance();
            } else break;
        }
        const word = self.src[start..self.pos];
        try self.tokens.append(self.allocator, .{
            .kind = keyword_map.get(word) orelse .ident,
            .lexeme = word,
            .line = tok_line,
            .col = tok_col,
        });
    }
};
