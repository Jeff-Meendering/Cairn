const std = @import("std");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");
const Token = lexer.Token;
const TokenKind = lexer.TokenKind;
pub const ErrorInfo = lexer.ErrorInfo;

pub const ParseError = error{
    UnexpectedToken,
    InvalidNumber,
    UnclosedBlock,
    DuplicateBlock,
    OutOfMemory,
} || lexer.LexError;

const max_depth = 128;

pub fn parse(allocator: std.mem.Allocator, name: []const u8, source: []const u8, err_info: ?*ErrorInfo) ParseError!ast.Template {
    const tokens = try lexer.tokenize(allocator, name, source, err_info);
    var p = Parser{
        .allocator = allocator,
        .name = name,
        .tokens = tokens,
        .err_info = err_info,
    };
    return p.parseTemplate();
}

const Parser = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    tokens: []const Token,
    pos: usize = 0,
    depth: usize = 0,
    err_info: ?*ErrorInfo = null,
    extends_path: ?[]const u8 = null,
    blocks: std.StringArrayHashMapUnmanaged([]const ast.Node) = .empty,
    macros: std.ArrayList(ast.Macro) = .empty,

    fn fail(self: *Parser, comptime err: ParseError, tok: Token, msg: []const u8) ParseError {
        if (self.err_info) |info| {
            info.* = .{
                .template_name = self.name,
                .line = tok.line,
                .column = tok.col,
                .message = msg,
            };
        }
        return err;
    }

    fn current(self: *const Parser) Token {
        if (self.pos >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[self.pos];
    }

    fn peek(self: *const Parser, offset: usize) Token {
        if (self.pos + offset >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[self.pos + offset];
    }

    fn advance(self: *Parser) Token {
        const tok = self.current();
        if (self.pos + 1 < self.tokens.len) self.pos += 1;
        return tok;
    }

    fn expect(self: *Parser, kind: TokenKind, msg: []const u8) ParseError!Token {
        const tok = self.current();
        if (tok.kind != kind) return self.fail(error.UnexpectedToken, tok, msg);
        return self.advance();
    }

    fn parseTemplate(self: *Parser) ParseError!ast.Template {
        const nodes = try self.parseNodes(&.{});
        return .{
            .name = try self.allocator.dupe(u8, self.name),
            .extends = self.extends_path,
            .nodes = nodes,
            .blocks = self.blocks,
            .macros = try self.macros.toOwnedSlice(self.allocator),
        };
    }

    fn isStopTag(self: *const Parser, stop_tags: []const TokenKind) bool {
        if (self.current().kind != .tag_start) return false;
        const next = self.peek(1).kind;
        for (stop_tags) |st| {
            if (next == st) return true;
        }
        return false;
    }

    fn parseNodes(self: *Parser, stop_tags: []const TokenKind) ParseError![]const ast.Node {
        if (self.depth >= max_depth) return self.fail(error.UnexpectedToken, self.current(), "Template nesting too deep");
        self.depth += 1;
        defer self.depth -= 1;

        var list: std.ArrayList(ast.Node) = .empty;
        errdefer list.deinit(self.allocator);

        while (self.current().kind != .eof) {
            if (self.isStopTag(stop_tags)) break;

            const tok = self.current();
            switch (tok.kind) {
                .text => {
                    _ = self.advance();
                    try list.append(self.allocator, .{
                        .line = tok.line,
                        .col = tok.col,
                        .kind = .{ .text = tok.lexeme },
                    });
                },
                .expr_start => {
                    _ = self.advance();
                    const expr = try self.parseExpr();
                    _ = try self.expect(.expr_end, "Expected '}}' after expression");
                    try list.append(self.allocator, .{
                        .line = tok.line,
                        .col = tok.col,
                        .kind = .{ .output = expr },
                    });
                },
                .tag_start => {
                    const maybe_node = try self.parseTag();
                    if (maybe_node) |n| try list.append(self.allocator, n);
                },
                else => return self.fail(error.UnexpectedToken, tok, "Unexpected token in template"),
            }
        }
        return list.toOwnedSlice(self.allocator);
    }

    fn parseTag(self: *Parser) ParseError!?ast.Node {
        const start_tok = try self.expect(.tag_start, "Expected '{%'");
        const kw = self.current();

        switch (kw.kind) {
            .kw_extends => {
                _ = self.advance();
                const path_tok = try self.expect(.string, "Expected template path string after 'extends'");
                _ = try self.expect(.tag_end, "Expected '%}' after extends");
                self.extends_path = path_tok.lexeme;
                return null;
            },
            .kw_include => {
                _ = self.advance();
                const tmpl_expr = try self.parseExpr();
                var bindings: std.ArrayList(ast.IncludeBinding) = .empty;
                if (self.current().kind == .kw_with) {
                    _ = self.advance();
                    while (self.current().kind != .tag_end and self.current().kind != .eof) {
                        const name_tok = try self.expect(.ident, "Expected variable name in include 'with'");
                        _ = try self.expect(.assign, "Expected '=' in include 'with'");
                        const val_expr = try self.parseExpr();
                        try bindings.append(self.allocator, .{ .name = name_tok.lexeme, .expr = val_expr });
                        if (self.current().kind == .comma) _ = self.advance();
                    }
                }
                _ = try self.expect(.tag_end, "Expected '%}' after include");
                return .{
                    .line = start_tok.line,
                    .col = start_tok.col,
                    .kind = .{ .include_stmt = .{
                        .template_expr = tmpl_expr,
                        .bindings = try bindings.toOwnedSlice(self.allocator),
                    } },
                };
            },
            .kw_macro => {
                _ = self.advance();
                const name_tok = try self.expect(.ident, "Expected macro name after 'macro'");
                for (self.macros.items) |existing| {
                    if (std.mem.eql(u8, existing.name, name_tok.lexeme)) {
                        return self.fail(error.DuplicateBlock, name_tok, "Macro name is defined more than once in this template");
                    }
                }
                _ = try self.expect(.lparen, "Expected '(' after macro name");
                var params: std.ArrayList(ast.Macro.Param) = .empty;
                while (self.current().kind != .rparen and self.current().kind != .eof) {
                    const param_tok = try self.expect(.ident, "Expected parameter name in macro definition");
                    for (params.items) |existing| {
                        if (std.mem.eql(u8, existing.name, param_tok.lexeme)) {
                            return self.fail(error.UnexpectedToken, param_tok, "Duplicate parameter name in macro definition");
                        }
                    }
                    var default: ?*const ast.Expr = null;
                    if (self.current().kind == .assign) {
                        _ = self.advance();
                        default = try self.parseExpr();
                    }
                    try params.append(self.allocator, .{ .name = param_tok.lexeme, .default = default });
                    if (self.current().kind == .comma) {
                        _ = self.advance();
                    } else break;
                }
                _ = try self.expect(.rparen, "Expected ')' after macro parameters");
                _ = try self.expect(.tag_end, "Expected '%}' after macro definition");
                const body = try self.parseNodes(&.{.kw_endmacro});
                if (self.current().kind != .tag_start) {
                    return self.fail(error.UnclosedBlock, start_tok, "Unclosed '{% macro %}' (missing '{% endmacro %}')");
                }
                _ = self.advance();
                _ = try self.expect(.kw_endmacro, "Expected 'endmacro'");
                _ = try self.expect(.tag_end, "Expected '%}' after endmacro");
                try self.macros.append(self.allocator, .{
                    .name = name_tok.lexeme,
                    .params = try params.toOwnedSlice(self.allocator),
                    .body = body,
                    .line = start_tok.line,
                    .col = start_tok.col,
                });
                return null;
            },
            .kw_set => {
                _ = self.advance();
                const name_tok = try self.expect(.ident, "Expected identifier after 'set'");
                _ = try self.expect(.assign, "Expected '=' in 'set' statement");
                const val_expr = try self.parseExpr();
                _ = try self.expect(.tag_end, "Expected '%}' after set");
                return .{
                    .line = start_tok.line,
                    .col = start_tok.col,
                    .kind = .{ .set_stmt = .{ .name = name_tok.lexeme, .expr = val_expr } },
                };
            },
            .kw_block => {
                _ = self.advance();
                const name_tok = try self.expect(.ident, "Expected block name after 'block'");
                _ = try self.expect(.tag_end, "Expected '%}' after block name");
                const body = try self.parseNodes(&.{.kw_endblock});
                if (self.current().kind != .tag_start) {
                    return self.fail(error.UnclosedBlock, start_tok, "Unclosed '{% block %}' (missing '{% endblock %}')");
                }
                _ = self.advance();
                _ = try self.expect(.kw_endblock, "Expected 'endblock'");
                if (self.current().kind == .ident) {
                    const end_name = self.advance();
                    if (!std.mem.eql(u8, end_name.lexeme, name_tok.lexeme)) {
                        return self.fail(error.UnexpectedToken, end_name, "Mismatched block name in 'endblock'");
                    }
                }
                _ = try self.expect(.tag_end, "Expected '%}' after endblock");

                const gop = try self.blocks.getOrPut(self.allocator, name_tok.lexeme);
                if (gop.found_existing) {
                    return self.fail(error.DuplicateBlock, name_tok, "Block name is defined more than once in this template");
                }
                gop.value_ptr.* = body;
                return .{
                    .line = start_tok.line,
                    .col = start_tok.col,
                    .kind = .{ .block_stmt = .{ .name = name_tok.lexeme, .body = body } },
                };
            },
            .kw_if => {
                _ = self.advance();
                const cond = try self.parseExpr();
                _ = try self.expect(.tag_end, "Expected '%}' after if condition");

                var branches: std.ArrayList(ast.IfBranch) = .empty;
                const first_body = try self.parseNodes(&.{ .kw_elif, .kw_else, .kw_endif });
                try branches.append(self.allocator, .{ .cond = cond, .body = first_body });

                var else_body: []const ast.Node = &.{};

                while (true) {
                    if (self.current().kind != .tag_start) {
                        return self.fail(error.UnclosedBlock, start_tok, "Unclosed '{% if %}' (missing '{% endif %}')");
                    }
                    _ = self.advance(); // {%
                    const next_kw = self.current().kind;
                    if (next_kw == .kw_elif) {
                        _ = self.advance();
                        const elif_cond = try self.parseExpr();
                        _ = try self.expect(.tag_end, "Expected '%}' after elif condition");
                        const elif_body = try self.parseNodes(&.{ .kw_elif, .kw_else, .kw_endif });
                        try branches.append(self.allocator, .{ .cond = elif_cond, .body = elif_body });
                    } else if (next_kw == .kw_else) {
                        _ = self.advance();
                        _ = try self.expect(.tag_end, "Expected '%}' after else");
                        else_body = try self.parseNodes(&.{.kw_endif});
                    } else if (next_kw == .kw_endif) {
                        _ = self.advance();
                        _ = try self.expect(.tag_end, "Expected '%}' after endif");
                        break;
                    } else {
                        return self.fail(error.UnexpectedToken, self.current(), "Expected 'elif', 'else', or 'endif'");
                    }
                }

                return .{
                    .line = start_tok.line,
                    .col = start_tok.col,
                    .kind = .{ .if_stmt = .{
                        .branches = try branches.toOwnedSlice(self.allocator),
                        .else_body = else_body,
                    } },
                };
            },
            .kw_for => {
                _ = self.advance();
                const first_var = try self.expect(.ident, "Expected loop variable after 'for'");
                var key_var: ?[]const u8 = null;
                var val_var: []const u8 = first_var.lexeme;
                if (self.current().kind == .comma) {
                    _ = self.advance();
                    const second_var = try self.expect(.ident, "Expected value variable after ',' in 'for'");
                    key_var = first_var.lexeme;
                    val_var = second_var.lexeme;
                }
                _ = try self.expect(.kw_in, "Expected 'in' in 'for' loop");
                const iter_expr = try self.parseExpr();
                _ = try self.expect(.tag_end, "Expected '%}' after for loop header");

                const body = try self.parseNodes(&.{ .kw_else, .kw_endfor });
                var else_body: []const ast.Node = &.{};

                if (self.current().kind != .tag_start) {
                    return self.fail(error.UnclosedBlock, start_tok, "Unclosed '{% for %}' (missing '{% endfor %}')");
                }
                _ = self.advance(); // {%
                if (self.current().kind == .kw_else) {
                    _ = self.advance();
                    _ = try self.expect(.tag_end, "Expected '%}' after else");
                    else_body = try self.parseNodes(&.{.kw_endfor});
                    if (self.current().kind != .tag_start) {
                        return self.fail(error.UnclosedBlock, start_tok, "Unclosed '{% for %}' (missing '{% endfor %}')");
                    }
                    _ = self.advance(); // {%
                }
                _ = try self.expect(.kw_endfor, "Expected 'endfor'");
                _ = try self.expect(.tag_end, "Expected '%}' after endfor");

                return .{
                    .line = start_tok.line,
                    .col = start_tok.col,
                    .kind = .{ .for_stmt = .{
                        .key_var = key_var,
                        .val_var = val_var,
                        .iter = iter_expr,
                        .body = body,
                        .else_body = else_body,
                    } },
                };
            },
            else => return self.fail(error.UnexpectedToken, kw, "Unknown or misplaced template tag"),
        }
    }

    fn allocExpr(self: *Parser, expr: ast.Expr) ParseError!*const ast.Expr {
        const ptr = try self.allocator.create(ast.Expr);
        ptr.* = expr;
        return ptr;
    }

    fn parseExpr(self: *Parser) ParseError!*const ast.Expr {
        if (self.depth >= max_depth) return self.fail(error.UnexpectedToken, self.current(), "Expression nesting too deep");
        self.depth += 1;
        defer self.depth -= 1;

        const value = try self.parseOr();
        if (self.current().kind == .kw_if) {
            const if_tok = self.advance();
            const cond = try self.parseOr();
            var otherwise: ?*const ast.Expr = null;
            if (self.current().kind == .kw_else) {
                _ = self.advance();
                otherwise = try self.parseExpr();
            }
            return self.allocExpr(.{
                .line = if_tok.line,
                .col = if_tok.col,
                .kind = .{ .ternary = .{ .cond = cond, .then = value, .otherwise = otherwise } },
            });
        }
        return value;
    }

    fn parseOr(self: *Parser) ParseError!*const ast.Expr {
        var left = try self.parseAnd();
        while (self.current().kind == .kw_or) {
            const op_tok = self.advance();
            const right = try self.parseAnd();
            left = try self.allocExpr(.{
                .line = op_tok.line,
                .col = op_tok.col,
                .kind = .{ .binary = .{ .op = .or_op, .left = left, .right = right } },
            });
        }
        return left;
    }

    fn parseAnd(self: *Parser) ParseError!*const ast.Expr {
        var left = try self.parseNot();
        while (self.current().kind == .kw_and) {
            const op_tok = self.advance();
            const right = try self.parseNot();
            left = try self.allocExpr(.{
                .line = op_tok.line,
                .col = op_tok.col,
                .kind = .{ .binary = .{ .op = .and_op, .left = left, .right = right } },
            });
        }
        return left;
    }

    fn parseNot(self: *Parser) ParseError!*const ast.Expr {
        if (self.current().kind == .kw_not) {
            const op_tok = self.advance();
            const operand = try self.parseNot();
            return self.allocExpr(.{
                .line = op_tok.line,
                .col = op_tok.col,
                .kind = .{ .unary = .{ .op = .not_op, .operand = operand } },
            });
        }
        return self.parseCompare();
    }

    fn parseCompare(self: *Parser) ParseError!*const ast.Expr {
        var left = try self.parseAdd();
        while (true) {
            const tok = self.current();
            // Tests: `x is defined`, `x is not empty`, ...
            if (tok.kind == .ident and std.mem.eql(u8, tok.lexeme, "is")) {
                _ = self.advance();
                var negated = false;
                if (self.current().kind == .kw_not) {
                    _ = self.advance();
                    negated = true;
                }
                const name_tok = self.current();
                if (name_tok.kind != .ident and name_tok.kind != .kw_null) {
                    return self.fail(error.UnexpectedToken, name_tok, "Expected test name after 'is' (defined, none, empty, string, number, list, map, odd, even)");
                }
                _ = self.advance();
                left = try self.allocExpr(.{
                    .line = tok.line,
                    .col = tok.col,
                    .kind = .{ .test_op = .{
                        .operand = left,
                        .name = if (name_tok.kind == .kw_null) "none" else name_tok.lexeme,
                        .negated = negated,
                    } },
                });
                continue;
            }
            const op: ast.BinaryOp = switch (tok.kind) {
                .eq => .eq,
                .neq => .neq,
                .lt => .lt,
                .lte => .lte,
                .gt => .gt,
                .gte => .gte,
                .kw_in => .in_op,
                .kw_not => blk: {
                    if (self.peek(1).kind == .kw_in) {
                        _ = self.advance();
                        break :blk .not_in_op;
                    }
                    return left;
                },
                else => return left,
            };
            _ = self.advance();
            const right = try self.parseAdd();
            left = try self.allocExpr(.{
                .line = tok.line,
                .col = tok.col,
                .kind = .{ .binary = .{ .op = op, .left = left, .right = right } },
            });
        }
    }

    fn parseAdd(self: *Parser) ParseError!*const ast.Expr {
        var left = try self.parseMul();
        while (true) {
            const tok = self.current();
            const op: ast.BinaryOp = switch (tok.kind) {
                .plus => .add,
                .minus => .sub,
                .tilde => .concat,
                else => return left,
            };
            _ = self.advance();
            const right = try self.parseMul();
            left = try self.allocExpr(.{
                .line = tok.line,
                .col = tok.col,
                .kind = .{ .binary = .{ .op = op, .left = left, .right = right } },
            });
        }
    }

    fn parseMul(self: *Parser) ParseError!*const ast.Expr {
        var left = try self.parseFilter();
        while (true) {
            const tok = self.current();
            const op: ast.BinaryOp = switch (tok.kind) {
                .star => .mul,
                .slash => .div,
                .percent => .mod,
                else => return left,
            };
            _ = self.advance();
            const right = try self.parseFilter();
            left = try self.allocExpr(.{
                .line = tok.line,
                .col = tok.col,
                .kind = .{ .binary = .{ .op = op, .left = left, .right = right } },
            });
        }
    }

    fn parseFilter(self: *Parser) ParseError!*const ast.Expr {
        var expr = try self.parseUnary();
        while (self.current().kind == .pipe) {
            const pipe_tok = self.advance();
            const name_tok = try self.expect(.ident, "Expected filter name after '|'");
            var args: []const ast.Arg = &.{};
            if (self.current().kind == .lparen) {
                args = try self.parseArgs();
            }
            expr = try self.allocExpr(.{
                .line = pipe_tok.line,
                .col = pipe_tok.col,
                .kind = .{ .filter = .{ .input = expr, .name = name_tok.lexeme, .args = args } },
            });
        }
        return expr;
    }

    fn parseUnary(self: *Parser) ParseError!*const ast.Expr {
        if (self.current().kind == .minus) {
            const tok = self.advance();
            if (self.current().kind == .int_lit and std.mem.eql(u8, self.current().lexeme, "9223372036854775808")) {
                _ = self.advance();
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .{ .int_lit = std.math.minInt(i64) } });
            }
            const operand = try self.parseUnary();
            return self.allocExpr(.{
                .line = tok.line,
                .col = tok.col,
                .kind = .{ .unary = .{ .op = .neg, .operand = operand } },
            });
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) ParseError!*const ast.Expr {
        var expr = try self.parsePrimary();
        while (true) {
            const tok = self.current();
            if (tok.kind == .dot) {
                _ = self.advance();
                const field_tok = self.current();
                if (field_tok.kind != .ident and !field_tok.kind.isKeyword()) {
                    return self.fail(error.UnexpectedToken, field_tok, "Expected field name after '.'");
                }
                _ = self.advance();
                expr = try self.allocExpr(.{
                    .line = tok.line,
                    .col = tok.col,
                    .kind = .{ .field = .{ .object = expr, .name = field_tok.lexeme } },
                });
            } else if (tok.kind == .lbracket) {
                _ = self.advance();
                const idx_expr = try self.parseExpr();
                _ = try self.expect(.rbracket, "Expected ']' after index expression");
                expr = try self.allocExpr(.{
                    .line = tok.line,
                    .col = tok.col,
                    .kind = .{ .index = .{ .object = expr, .index = idx_expr } },
                });
            } else break;
        }
        return expr;
    }

    fn parsePrimary(self: *Parser) ParseError!*const ast.Expr {
        const tok = self.current();
        switch (tok.kind) {
            .kw_null => {
                _ = self.advance();
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .null_lit });
            },
            .kw_true => {
                _ = self.advance();
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .{ .bool_lit = true } });
            },
            .kw_false => {
                _ = self.advance();
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .{ .bool_lit = false } });
            },
            .int_lit => {
                _ = self.advance();
                const v = std.fmt.parseInt(i64, tok.lexeme, 10) catch return self.fail(error.InvalidNumber, tok, "Invalid integer literal");
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .{ .int_lit = v } });
            },
            .float_lit => {
                _ = self.advance();
                const v = std.fmt.parseFloat(f64, tok.lexeme) catch return self.fail(error.InvalidNumber, tok, "Invalid float literal");
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .{ .float_lit = v } });
            },
            .string => {
                _ = self.advance();
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .{ .string_lit = tok.lexeme } });
            },
            .ident => {
                _ = self.advance();
                if (self.current().kind == .lparen) {
                    const args = try self.parseArgs();
                    return self.allocExpr(.{
                        .line = tok.line,
                        .col = tok.col,
                        .kind = .{ .call = .{ .name = tok.lexeme, .args = args } },
                    });
                }
                return self.allocExpr(.{ .line = tok.line, .col = tok.col, .kind = .{ .ident = tok.lexeme } });
            },
            .lparen => {
                _ = self.advance();
                const inner = try self.parseExpr();
                _ = try self.expect(.rparen, "Expected ')' after parenthesized expression");
                return inner;
            },
            .lbracket => {
                _ = self.advance();
                var items: std.ArrayList(*const ast.Expr) = .empty;
                while (self.current().kind != .rbracket and self.current().kind != .eof) {
                    try items.append(self.allocator, try self.parseExpr());
                    if (self.current().kind == .comma) {
                        _ = self.advance();
                    } else break;
                }
                _ = try self.expect(.rbracket, "Expected ']' after list literal");
                return self.allocExpr(.{
                    .line = tok.line,
                    .col = tok.col,
                    .kind = .{ .list_lit = try items.toOwnedSlice(self.allocator) },
                });
            },
            else => return self.fail(error.UnexpectedToken, tok, "Expected expression"),
        }
    }

    fn parseArgs(self: *Parser) ParseError![]const ast.Arg {
        _ = try self.expect(.lparen, "Expected '('");
        var args: std.ArrayList(ast.Arg) = .empty;
        var seen_keyword = false;
        while (self.current().kind != .rparen and self.current().kind != .eof) {
            if (self.current().kind == .ident and self.peek(1).kind == .assign) {
                const name_tok = self.advance();
                _ = self.advance();
                const val = try self.parseExpr();
                try args.append(self.allocator, .{ .name = name_tok.lexeme, .expr = val });
                seen_keyword = true;
            } else {
                if (seen_keyword) {
                    return self.fail(error.UnexpectedToken, self.current(), "Positional argument cannot follow keyword argument");
                }
                const val = try self.parseExpr();
                try args.append(self.allocator, .{ .name = null, .expr = val });
            }
            if (self.current().kind == .comma) {
                _ = self.advance();
            } else break;
        }
        _ = try self.expect(.rparen, "Expected ')' after arguments");
        return args.toOwnedSlice(self.allocator);
    }
};
