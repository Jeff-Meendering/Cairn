const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const value_mod = @import("../value.zig");
const json_value = @import("../json_value.zig");
const slug = @import("../slug.zig");
const Value = value_mod.Value;
const Date = value_mod.Date;
pub const ErrorInfo = parser.ErrorInfo;

pub const RenderError = error{
    TemplateNotFound,
    UnknownFilter,
    UnknownFunction,
    InvalidArguments,
    InheritanceCycle,
    IncludeCycle,
    DivisionByZero,
    OutOfMemory,
};

pub const FunctionCallback = *const fn (
    ctx_ptr: ?*const anyopaque,
    allocator: std.mem.Allocator,
    name: []const u8,
    args: []const Value,
) anyerror!?Value;

pub const Engine = struct {
    allocator: std.mem.Allocator,
    templates: std.StringHashMapUnmanaged(ast.Template) = .empty,
    base_url: []const u8 = "",
    fn_hook: ?FunctionCallback = null,
    fn_hook_ctx: ?*const anyopaque = null,

    pub fn init(allocator: std.mem.Allocator) Engine {
        return .{ .allocator = allocator };
    }

    pub fn addTemplate(self: *Engine, name: []const u8, source: []const u8, err_info: ?*ErrorInfo) parser.ParseError!void {
        const compiled = try parser.parse(self.allocator, name, source, err_info);
        try self.templates.put(self.allocator, try self.allocator.dupe(u8, name), compiled);
    }

    pub fn hasTemplate(self: *const Engine, name: []const u8) bool {
        return self.templates.contains(name);
    }

    /// Thread-safe render using a caller-supplied arena allocator.
    pub fn render(
        self: *const Engine,
        allocator: std.mem.Allocator,
        template_name: []const u8,
        context: Value,
        err_info: ?*ErrorInfo,
    ) RenderError![]u8 {
        const tmpl = self.templates.get(template_name) orelse {
            if (err_info) |info| {
                info.* = .{ .template_name = template_name, .line = 1, .column = 1, .message = "Template not found" };
            }
            return error.TemplateNotFound;
        };

        // Resolve inheritance chain: [child, parent, ..., root]
        var chain: std.ArrayList(*const ast.Template) = .empty;
        defer chain.deinit(allocator);
        try chain.append(allocator, &tmpl);

        var cur = &tmpl;
        var depth: usize = 0;
        while (cur.extends) |parent_name| {
            depth += 1;
            if (depth > 16) {
                if (err_info) |info| {
                    info.* = .{ .template_name = cur.name, .line = 1, .column = 1, .message = "Template inheritance cycle detected" };
                }
                return error.InheritanceCycle;
            }
            const parent = self.templates.getPtr(parent_name) orelse {
                if (err_info) |info| {
                    info.* = .{ .template_name = cur.name, .line = 1, .column = 1, .message = "Parent template not found" };
                }
                return error.TemplateNotFound;
            };
            try chain.append(allocator, parent);
            cur = parent;
        }

        // Build block override map: block_name -> ordered list of bodies from most-derived to base
        var block_stacks = std.StringHashMapUnmanaged(std.ArrayList([]const ast.Node)).empty;
        // Traverse from child (0) to root (chain.len - 1)
        for (chain.items) |t| {
            var it = t.blocks.iterator();
            while (it.next()) |entry| {
                const gop = try block_stacks.getOrPut(allocator, entry.key_ptr.*);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, entry.value_ptr.*);
            }
        }

        const root_tmpl = chain.items[chain.items.len - 1];

        var scopes: std.ArrayList(value_mod.Map) = .empty;
        defer scopes.deinit(allocator);
        if (context == .map) {
            try scopes.append(allocator, context.map);
        } else {
            try scopes.append(allocator, .empty);
        }

        var evaluator = Evaluator{
            .engine = self,
            .allocator = allocator,
            .current_template = root_tmpl.name,
            .scopes = &scopes,
            .block_stacks = &block_stacks,
            .err_info = err_info,
        };

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try evaluator.renderNodes(root_tmpl.nodes, &out);
        return out.toOwnedSlice(allocator);
    }
};

const ActiveBlock = struct {
    name: []const u8,
    depth: usize, // index in block_stacks[name]
};

const Evaluator = struct {
    engine: *const Engine,
    allocator: std.mem.Allocator,
    current_template: []const u8,
    scopes: *std.ArrayList(value_mod.Map),
    block_stacks: *const std.StringHashMapUnmanaged(std.ArrayList([]const ast.Node)),
    active_block: ?ActiveBlock = null,
    include_depth: usize = 0,
    err_info: ?*ErrorInfo = null,

    fn fail(self: *Evaluator, comptime err: RenderError, line: usize, col: usize, msg: []const u8) RenderError {
        if (self.err_info) |info| {
            info.* = .{
                .template_name = self.current_template,
                .line = line,
                .column = col,
                .message = msg,
            };
        }
        return err;
    }

    fn lookup(self: *const Evaluator, name: []const u8) Value {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |v| return v;
        }
        return .null_val;
    }

    fn setLocal(self: *Evaluator, name: []const u8, val: Value) !void {
        const top = &self.scopes.items[self.scopes.items.len - 1];
        try top.put(self.allocator, name, val);
    }

    fn renderNodes(self: *Evaluator, nodes: []const ast.Node, out: *std.ArrayList(u8)) RenderError!void {
        for (nodes) |node| {
            switch (node.kind) {
                .text => |t| try out.appendSlice(self.allocator, t),
                .output => |expr| {
                    const val = try self.evalExpr(expr);
                    try self.writeValue(out, val);
                },
                .set_stmt => |s| {
                    const val = try self.evalExpr(s.expr);
                    try self.setLocal(s.name, val);
                },
                .if_stmt => |is| {
                    var matched = false;
                    for (is.branches) |branch| {
                        const cond = try self.evalExpr(branch.cond);
                        if (cond.isTruthy()) {
                            try self.renderNodes(branch.body, out);
                            matched = true;
                            break;
                        }
                    }
                    if (!matched and is.else_body.len > 0) {
                        try self.renderNodes(is.else_body, out);
                    }
                },
                .for_stmt => |fs| {
                    const iter_val = try self.evalExpr(fs.iter);
                    switch (iter_val) {
                        .list => |l| {
                            if (l.items.len == 0) {
                                try self.renderNodes(fs.else_body, out);
                                continue;
                            }
                            try self.scopes.append(self.allocator, .empty);
                            defer _ = self.scopes.pop();
                            const len = l.items.len;
                            for (l.items, 0..) |item, idx| {
                                if (fs.key_var) |kv| {
                                    try self.setLocal(kv, .{ .int_val = @intCast(idx) });
                                }
                                try self.setLocal(fs.val_var, item);
                                try self.setLoopVar(idx, len);
                                try self.renderNodes(fs.body, out);
                            }
                        },
                        .map => |m| {
                            const len = m.count();
                            if (len == 0) {
                                try self.renderNodes(fs.else_body, out);
                                continue;
                            }
                            try self.scopes.append(self.allocator, .empty);
                            defer _ = self.scopes.pop();
                            var it = m.iterator();
                            var idx: usize = 0;
                            while (it.next()) |entry| : (idx += 1) {
                                if (fs.key_var) |kv| {
                                    try self.setLocal(kv, .{ .string = entry.key_ptr.* });
                                    try self.setLocal(fs.val_var, entry.value_ptr.*);
                                } else {
                                    try self.setLocal(fs.val_var, .{ .string = entry.key_ptr.* });
                                }
                                try self.setLoopVar(idx, len);
                                try self.renderNodes(fs.body, out);
                            }
                        },
                        else => {
                            try self.renderNodes(fs.else_body, out);
                        },
                    }
                },
                .block_stmt => |bs| {
                    if (self.block_stacks.get(bs.name)) |stack| {
                        const prev_block = self.active_block;
                        self.active_block = .{ .name = bs.name, .depth = 0 };
                        defer self.active_block = prev_block;
                        try self.renderNodes(stack.items[0], out);
                    } else {
                        try self.renderNodes(bs.body, out);
                    }
                },
                .include_stmt => |inc| {
                    if (self.include_depth >= 16) {
                        return self.fail(error.IncludeCycle, node.line, node.col, "Template include recursion limit exceeded");
                    }
                    const name_val = try self.evalExpr(inc.template_expr);
                    const inc_name = name_val.asString() orelse {
                        return self.fail(error.InvalidArguments, node.line, node.col, "Include path must evaluate to a string");
                    };
                    const inc_tmpl = self.engine.templates.get(inc_name) orelse {
                        return self.fail(error.TemplateNotFound, node.line, node.col, "Included template not found");
                    };

                    try self.scopes.append(self.allocator, .empty);
                    defer _ = self.scopes.pop();
                    for (inc.bindings) |b| {
                        const bv = try self.evalExpr(b.expr);
                        try self.setLocal(b.name, bv);
                    }

                    const prev_tmpl = self.current_template;
                    self.current_template = inc_tmpl.name;
                    self.include_depth += 1;
                    defer {
                        self.include_depth -= 1;
                        self.current_template = prev_tmpl;
                    }
                    try self.renderNodes(inc_tmpl.nodes, out);
                },
            }
        }
    }

    fn setLoopVar(self: *Evaluator, idx: usize, len: usize) error{OutOfMemory}!void {
        var loop_map: value_mod.Map = .empty;
        try loop_map.put(self.allocator, "index", .{ .int_val = @intCast(idx + 1) });
        try loop_map.put(self.allocator, "index0", .{ .int_val = @intCast(idx) });
        try loop_map.put(self.allocator, "first", .{ .bool_val = idx == 0 });
        try loop_map.put(self.allocator, "last", .{ .bool_val = idx + 1 == len });
        try loop_map.put(self.allocator, "length", .{ .int_val = @intCast(len) });
        try self.setLocal("loop", .{ .map = loop_map });
    }

    fn writeValue(self: *Evaluator, out: *std.ArrayList(u8), val: Value) !void {
        switch (val) {
            .null_val => {},
            .safe_string => |s| try out.appendSlice(self.allocator, s),
            .string => |s| try appendEscapedHtml(out, self.allocator, s),
            else => {
                const s = try val.toDisplayString(self.allocator);
                try appendEscapedHtml(out, self.allocator, s);
            },
        }
    }

    fn evalExpr(self: *Evaluator, expr: *const ast.Expr) RenderError!Value {
        return switch (expr.kind) {
            .null_lit => .null_val,
            .bool_lit => |b| .{ .bool_val = b },
            .int_lit => |i| .{ .int_val = i },
            .float_lit => |f| .{ .float_val = f },
            .string_lit => |s| .{ .string = s },
            .list_lit => |items| blk: {
                var list = Value.emptyList();
                for (items) |item| {
                    try list.list.append(self.allocator, try self.evalExpr(item));
                }
                break :blk list;
            },
            .ident => |name| self.lookup(name),
            .field => |f| blk: {
                const obj = try self.evalExpr(f.object);
                break :blk switch (obj) {
                    .map => |m| m.get(f.name) orelse .null_val,
                    .date => |d| dateField(d, f.name),
                    else => .null_val,
                };
            },
            .index => |ix| blk: {
                const obj = try self.evalExpr(ix.object);
                const key = try self.evalExpr(ix.index);
                break :blk switch (obj) {
                    .list => |l| inner: {
                        const raw_i = key.asInt() orelse break :inner .null_val;
                        const len: i64 = @intCast(l.items.len);
                        const resolved = if (raw_i < 0) len + raw_i else raw_i;
                        if (resolved < 0 or resolved >= len) break :inner .null_val;
                        break :inner l.items[@intCast(resolved)];
                    },
                    .map => |m| inner: {
                        const k = key.asString() orelse break :inner .null_val;
                        break :inner m.get(k) orelse .null_val;
                    },
                    else => .null_val,
                };
            },
            .unary => |u| blk: {
                const v = try self.evalExpr(u.operand);
                break :blk switch (u.op) {
                    .not_op => .{ .bool_val = !v.isTruthy() },
                    .neg => switch (v) {
                        .int_val => |i| .{ .int_val = -i },
                        .float_val => |f| .{ .float_val = -f },
                        else => .{ .int_val = 0 },
                    },
                };
            },
            .binary => |b| try self.evalBinary(b.op, b.left, b.right, expr.line, expr.col),
            .filter => |flt| blk: {
                const input = try self.evalExpr(flt.input);
                break :blk try self.applyFilter(input, flt.name, flt.args, expr.line, expr.col);
            },
            .call => |c| try self.evalCall(c.name, c.args, expr.line, expr.col),
        };
    }

    fn evalBinary(self: *Evaluator, op: ast.BinaryOp, left_expr: *const ast.Expr, right_expr: *const ast.Expr, line: usize, col: usize) RenderError!Value {
        // Short-circuit boolean operators
        if (op == .and_op) {
            const l = try self.evalExpr(left_expr);
            if (!l.isTruthy()) return .{ .bool_val = false };
            const r = try self.evalExpr(right_expr);
            return .{ .bool_val = r.isTruthy() };
        }
        if (op == .or_op) {
            const l = try self.evalExpr(left_expr);
            if (l.isTruthy()) return l;
            return self.evalExpr(right_expr);
        }

        const l = try self.evalExpr(left_expr);
        const r = try self.evalExpr(right_expr);

        return switch (op) {
            .eq => .{ .bool_val = l.eql(r) },
            .neq => .{ .bool_val = !l.eql(r) },
            .lt => .{ .bool_val = l.compareOrder(r) == .lt },
            .lte => .{ .bool_val = l.compareOrder(r) != .gt },
            .gt => .{ .bool_val = l.compareOrder(r) == .gt },
            .gte => .{ .bool_val = l.compareOrder(r) != .lt },
            .in_op => .{ .bool_val = evalContains(r, l) },
            .not_in_op => .{ .bool_val = !evalContains(r, l) },
            .concat => blk: {
                const ls = try l.toDisplayString(self.allocator);
                const rs = try r.toDisplayString(self.allocator);
                break :blk .{ .string = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ ls, rs }) };
            },
            .add => blk: {
                if (l == .int_val and r == .int_val) break :blk .{ .int_val = l.int_val + r.int_val };
                if (l.asFloat()) |lf| if (r.asFloat()) |rf| break :blk .{ .float_val = lf + rf };
                const ls = try l.toDisplayString(self.allocator);
                const rs = try r.toDisplayString(self.allocator);
                break :blk .{ .string = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ ls, rs }) };
            },
            .sub => blk: {
                if (l == .int_val and r == .int_val) break :blk .{ .int_val = l.int_val - r.int_val };
                if (l.asFloat()) |lf| if (r.asFloat()) |rf| break :blk .{ .float_val = lf - rf };
                break :blk .{ .int_val = 0 };
            },
            .mul => blk: {
                if (l == .int_val and r == .int_val) break :blk .{ .int_val = l.int_val * r.int_val };
                if (l.asFloat()) |lf| if (r.asFloat()) |rf| break :blk .{ .float_val = lf * rf };
                break :blk .{ .int_val = 0 };
            },
            .div => blk: {
                if (l == .int_val and r == .int_val) {
                    if (r.int_val == 0) return self.fail(error.DivisionByZero, line, col, "Division by zero");
                    break :blk .{ .int_val = @divTrunc(l.int_val, r.int_val) };
                }
                if (l.asFloat()) |lf| if (r.asFloat()) |rf| {
                    if (rf == 0.0) return self.fail(error.DivisionByZero, line, col, "Division by zero");
                    break :blk .{ .float_val = lf / rf };
                };
                break :blk .{ .int_val = 0 };
            },
            .mod => blk: {
                if (l == .int_val and r == .int_val) {
                    if (r.int_val == 0) return self.fail(error.DivisionByZero, line, col, "Modulo by zero");
                    break :blk .{ .int_val = @mod(l.int_val, r.int_val) };
                }
                break :blk .{ .int_val = 0 };
            },
            .and_op, .or_op => unreachable,
        };
    }

    fn evalCall(self: *Evaluator, name: []const u8, args: []const ast.Arg, line: usize, col: usize) RenderError!Value {
        if (std.mem.eql(u8, name, "super")) {
            const active = self.active_block orelse return .{ .safe_string = "" };
            const stack = self.block_stacks.get(active.name) orelse return .{ .safe_string = "" };
            const next_depth = active.depth + 1;
            if (next_depth >= stack.items.len) return .{ .safe_string = "" };
            var buf: std.ArrayList(u8) = .empty;
            const prev = self.active_block;
            self.active_block = .{ .name = active.name, .depth = next_depth };
            defer self.active_block = prev;
            try self.renderNodes(stack.items[next_depth], &buf);
            return .{ .safe_string = try buf.toOwnedSlice(self.allocator) };
        }

        // Evaluate positional arguments
        var eval_args: std.ArrayList(Value) = .empty;
        defer eval_args.deinit(self.allocator);
        for (args) |arg| {
            try eval_args.append(self.allocator, try self.evalExpr(arg.expr));
        }

        if (std.mem.eql(u8, name, "range")) {
            var start: i64 = 0;
            var end: i64 = 0;
            if (eval_args.items.len == 1) {
                end = eval_args.items[0].asInt() orelse 0;
            } else if (eval_args.items.len >= 2) {
                start = eval_args.items[0].asInt() orelse 0;
                end = eval_args.items[1].asInt() orelse 0;
            }
            var list = Value.emptyList();
            var i = start;
            var limit: usize = 0;
            while (i < end and limit < 10000) : ({
                i += 1;
                limit += 1;
            }) {
                try list.list.append(self.allocator, .{ .int_val = i });
            }
            return list;
        }

        if (self.engine.fn_hook) |hook| {
            const maybe_val = hook(self.engine.fn_hook_ctx, self.allocator, name, eval_args.items) catch {
                return self.fail(error.InvalidArguments, line, col, "Function call failed");
            };
            if (maybe_val) |v| return v;
        }

        return self.fail(error.UnknownFunction, line, col, "Unknown template function");
    }

    fn applyFilter(self: *Evaluator, input: Value, name: []const u8, args: []const ast.Arg, line: usize, col: usize) RenderError!Value {
        if (std.mem.eql(u8, name, "safe")) {
            const s = try input.toDisplayString(self.allocator);
            return .{ .safe_string = s };
        }
        if (std.mem.eql(u8, name, "escape")) {
            const s = try input.toDisplayString(self.allocator);
            var out: std.ArrayList(u8) = .empty;
            try appendEscapedHtml(&out, self.allocator, s);
            return .{ .safe_string = try out.toOwnedSlice(self.allocator) };
        }
        if (std.mem.eql(u8, name, "lower")) {
            const s = try input.toDisplayString(self.allocator);
            const out = try self.allocator.alloc(u8, s.len);
            for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
            return .{ .string = out };
        }
        if (std.mem.eql(u8, name, "upper")) {
            const s = try input.toDisplayString(self.allocator);
            const out = try self.allocator.alloc(u8, s.len);
            for (s, 0..) |c, i| out[i] = std.ascii.toUpper(c);
            return .{ .string = out };
        }
        if (std.mem.eql(u8, name, "title")) {
            const s = try input.toDisplayString(self.allocator);
            const out = try self.allocator.alloc(u8, s.len);
            var cap_next = true;
            for (s, 0..) |c, i| {
                if (std.ascii.isWhitespace(c) or c == '-' or c == '_') {
                    out[i] = c;
                    cap_next = true;
                } else if (cap_next) {
                    out[i] = std.ascii.toUpper(c);
                    cap_next = false;
                } else {
                    out[i] = std.ascii.toLower(c);
                }
            }
            return .{ .string = out };
        }
        if (std.mem.eql(u8, name, "trim")) {
            const s = try input.toDisplayString(self.allocator);
            return .{ .string = std.mem.trim(u8, s, " \t\r\n") };
        }
        if (std.mem.eql(u8, name, "slugify")) {
            const s = try input.toDisplayString(self.allocator);
            return .{ .string = try slug.slugify(self.allocator, s) };
        }
        if (std.mem.eql(u8, name, "plainify")) {
            const s = try input.toDisplayString(self.allocator);
            return .{ .string = try stripHtmlTags(self.allocator, s) };
        }
        if (std.mem.eql(u8, name, "length")) {
            return switch (input) {
                .list => |l| .{ .int_val = @intCast(l.items.len) },
                .map => |m| .{ .int_val = @intCast(m.count()) },
                .string => |s| .{ .int_val = @intCast(s.len) },
                .safe_string => |s| .{ .int_val = @intCast(s.len) },
                else => .{ .int_val = 0 },
            };
        }
        if (std.mem.eql(u8, name, "first")) {
            return switch (input) {
                .list => |l| if (l.items.len > 0) l.items[0] else .null_val,
                else => .null_val,
            };
        }
        if (std.mem.eql(u8, name, "last")) {
            return switch (input) {
                .list => |l| if (l.items.len > 0) l.items[l.items.len - 1] else .null_val,
                else => .null_val,
            };
        }
        if (std.mem.eql(u8, name, "default")) {
            if (args.len < 1) return self.fail(error.InvalidArguments, line, col, "'default' filter requires 1 argument");
            if (input.isTruthy()) return input;
            return self.evalExpr(args[0].expr);
        }
        if (std.mem.eql(u8, name, "date")) {
            const fmt: []const u8 = if (args.len >= 1) blk: {
                const fv = try self.evalExpr(args[0].expr);
                break :blk fv.asString() orelse "%Y-%m-%d";
            } else "%Y-%m-%d";
            const d = input.asDate() orelse return .{ .string = try input.toDisplayString(self.allocator) };
            return .{ .string = try d.formatStrftime(self.allocator, fmt) };
        }
        if (std.mem.eql(u8, name, "truncate")) {
            var max_len: usize = 160;
            if (args.len >= 1) {
                const av = try self.evalExpr(args[0].expr);
                if (av.asInt()) |n| if (n >= 0) {
                    max_len = @intCast(n);
                };
            }
            const s = try input.toDisplayString(self.allocator);
            if (s.len <= max_len) return .{ .string = s };
            if (max_len <= 3) return .{ .string = s[0..max_len] };
            var cut = max_len - 3;
            // Avoid splitting UTF-8 continuation bytes
            while (cut > 0 and (s[cut] & 0xC0) == 0x80) : (cut -= 1) {}
            return .{ .string = try std.fmt.allocPrint(self.allocator, "{s}...", .{std.mem.trimEnd(u8, s[0..cut], " \t\r\n")}) };
        }
        if (std.mem.eql(u8, name, "replace")) {
            if (args.len < 2) return self.fail(error.InvalidArguments, line, col, "'replace' requires 2 arguments");
            const s = try input.toDisplayString(self.allocator);
            const old_s = (try self.evalExpr(args[0].expr)).asString() orelse "";
            const new_s = (try self.evalExpr(args[1].expr)).asString() orelse "";
            if (old_s.len == 0) return .{ .string = s };
            const res = try std.mem.replaceOwned(u8, self.allocator, s, old_s, new_s);
            return .{ .string = res };
        }
        if (std.mem.eql(u8, name, "split")) {
            const sep = if (args.len >= 1) (try self.evalExpr(args[0].expr)).asString() orelse " " else " ";
            const s = try input.toDisplayString(self.allocator);
            var list = Value.emptyList();
            if (sep.len == 0) {
                try list.list.append(self.allocator, .{ .string = s });
                return list;
            }
            var it = std.mem.splitSequence(u8, s, sep);
            while (it.next()) |part| {
                try list.list.append(self.allocator, .{ .string = part });
            }
            return list;
        }
        if (std.mem.eql(u8, name, "join")) {
            const sep = if (args.len >= 1) (try self.evalExpr(args[0].expr)).asString() orelse ", " else ", ";
            const items = input.asList() orelse return .{ .string = try input.toDisplayString(self.allocator) };
            var out: std.ArrayList(u8) = .empty;
            for (items, 0..) |item, i| {
                if (i > 0) try out.appendSlice(self.allocator, sep);
                try out.appendSlice(self.allocator, try item.toDisplayString(self.allocator));
            }
            return .{ .string = try out.toOwnedSlice(self.allocator) };
        }
        if (std.mem.eql(u8, name, "reverse")) {
            switch (input) {
                .list => |l| {
                    var out = Value.emptyList();
                    try out.list.ensureTotalCapacity(self.allocator, l.items.len);
                    var i = l.items.len;
                    while (i > 0) {
                        i -= 1;
                        out.list.appendAssumeCapacity(l.items[i]);
                    }
                    return out;
                },
                .string => |s| {
                    const out = try self.allocator.alloc(u8, s.len);
                    for (s, 0..) |c, i| out[s.len - 1 - i] = c;
                    return .{ .string = out };
                },
                else => return input,
            }
        }
        if (std.mem.eql(u8, name, "slice")) {
            const items = input.asList() orelse return Value.emptyList();
            var start: usize = 0;
            var end: usize = items.len;
            if (args.len >= 1) {
                if ((try self.evalExpr(args[0].expr)).asInt()) |s| {
                    start = if (s < 0) 0 else @min(@as(usize, @intCast(s)), items.len);
                }
            }
            if (args.len >= 2) {
                if ((try self.evalExpr(args[1].expr)).asInt()) |e| {
                    end = if (e < 0) 0 else @min(@as(usize, @intCast(e)), items.len);
                }
            }
            var out = Value.emptyList();
            if (start < end) {
                try out.list.appendSlice(self.allocator, items[start..end]);
            }
            return out;
        }
        if (std.mem.eql(u8, name, "sort_by")) {
            const items = input.asList() orelse return Value.emptyList();
            const field_name = if (args.len >= 1) (try self.evalExpr(args[0].expr)).asString() orelse "" else "";
            var out = Value.emptyList();
            try out.list.appendSlice(self.allocator, items);
            const Ctx = struct { field: []const u8 };
            std.mem.sort(Value, out.list.items, Ctx{ .field = field_name }, struct {
                fn lessThan(ctx: Ctx, a: Value, b: Value) bool {
                    const av = if (ctx.field.len > 0) a.getPath(ctx.field) orelse .null_val else a;
                    const bv = if (ctx.field.len > 0) b.getPath(ctx.field) orelse .null_val else b;
                    return av.compareOrder(bv) == .lt;
                }
            }.lessThan);
            return out;
        }
        if (std.mem.eql(u8, name, "where")) {
            const items = input.asList() orelse return Value.emptyList();
            if (args.len < 1) return self.fail(error.InvalidArguments, line, col, "'where' requires at least 1 argument");
            const field_name = (try self.evalExpr(args[0].expr)).asString() orelse "";
            var out = Value.emptyList();

            if (args.len == 1) {
                for (items) |item| {
                    const fv = item.getPath(field_name) orelse .null_val;
                    if (fv.isTruthy()) try out.list.append(self.allocator, item);
                }
                return out;
            }
            if (args.len == 2) {
                const expected = try self.evalExpr(args[1].expr);
                for (items) |item| {
                    const fv = item.getPath(field_name) orelse .null_val;
                    if (fv.eql(expected)) try out.list.append(self.allocator, item);
                }
                return out;
            }
            const op = (try self.evalExpr(args[1].expr)).asString() orelse "==";
            const expected = try self.evalExpr(args[2].expr);
            for (items) |item| {
                const fv = item.getPath(field_name) orelse .null_val;
                const matches = if (std.mem.eql(u8, op, "=="))
                    fv.eql(expected)
                else if (std.mem.eql(u8, op, "!="))
                    !fv.eql(expected)
                else if (std.mem.eql(u8, op, "contains") or std.mem.eql(u8, op, "in"))
                    evalContains(fv, expected)
                else if (std.mem.eql(u8, op, ">"))
                    fv.compareOrder(expected) == .gt
                else if (std.mem.eql(u8, op, ">="))
                    fv.compareOrder(expected) != .lt
                else if (std.mem.eql(u8, op, "<"))
                    fv.compareOrder(expected) == .lt
                else if (std.mem.eql(u8, op, "<="))
                    fv.compareOrder(expected) != .gt
                else
                    false;
                if (matches) try out.list.append(self.allocator, item);
            }
            return out;
        }
        if (std.mem.eql(u8, name, "jsonify")) {
            const j = try json_value.stringify(self.allocator, input);
            return .{ .safe_string = j };
        }
        if (std.mem.eql(u8, name, "rel_url")) {
            const raw = try input.toDisplayString(self.allocator);
            if (std.mem.startsWith(u8, raw, "http://") or std.mem.startsWith(u8, raw, "https://") or std.mem.startsWith(u8, raw, "//")) {
                return .{ .string = raw };
            }
            const trimmed = std.mem.trimStart(u8, raw, "/");
            if (trimmed.len == 0) return .{ .string = "/" };
            return .{ .string = try std.fmt.allocPrint(self.allocator, "/{s}", .{trimmed}) };
        }
        if (std.mem.eql(u8, name, "abs_url")) {
            const raw = try input.toDisplayString(self.allocator);
            if (std.mem.startsWith(u8, raw, "http://") or std.mem.startsWith(u8, raw, "https://")) {
                return .{ .string = raw };
            }
            const base = std.mem.trimEnd(u8, self.engine.base_url, "/");
            const trimmed = std.mem.trimStart(u8, raw, "/");
            if (base.len == 0) {
                if (trimmed.len == 0) return .{ .string = "/" };
                return .{ .string = try std.fmt.allocPrint(self.allocator, "/{s}", .{trimmed}) };
            }
            if (trimmed.len == 0) return .{ .string = try std.fmt.allocPrint(self.allocator, "{s}/", .{base}) };
            return .{ .string = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base, trimmed }) };
        }
        if (std.mem.eql(u8, name, "pluralize")) {
            const count = input.asInt() orelse 0;
            const singular = if (args.len >= 1) (try self.evalExpr(args[0].expr)).asString() orelse "" else "";
            const plural = if (args.len >= 2) (try self.evalExpr(args[1].expr)).asString() orelse "s" else "s";
            return .{ .string = if (count == 1) singular else plural };
        }

        return self.fail(error.UnknownFilter, line, col, "Unknown template filter");
    }
};

fn dateField(d: Date, field: []const u8) Value {
    if (std.mem.eql(u8, field, "year")) return .{ .int_val = d.year };
    if (std.mem.eql(u8, field, "month")) return .{ .int_val = d.month };
    if (std.mem.eql(u8, field, "day")) return .{ .int_val = d.day };
    if (std.mem.eql(u8, field, "hour")) return .{ .int_val = d.hour };
    if (std.mem.eql(u8, field, "minute")) return .{ .int_val = d.minute };
    if (std.mem.eql(u8, field, "second")) return .{ .int_val = d.second };
    return .null_val;
}

fn evalContains(container: Value, needle: Value) bool {
    return switch (container) {
        .list => |l| blk: {
            for (l.items) |item| {
                if (item.eql(needle)) break :blk true;
            }
            break :blk false;
        },
        .map => |m| blk: {
            const k = needle.asString() orelse break :blk false;
            break :blk m.contains(k);
        },
        .string, .safe_string => blk: {
            const hay = container.asString().?;
            const nd = needle.asString() orelse break :blk false;
            break :blk std.mem.indexOf(u8, hay, nd) != null;
        },
        else => false,
    };
}

pub fn appendEscapedHtml(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            else => try out.append(allocator, ch),
        }
    }
}

fn stripHtmlTags(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_tag = false;
    for (input) |ch| {
        if (ch == '<') {
            in_tag = true;
        } else if (ch == '>') {
            in_tag = false;
        } else if (!in_tag) {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

test "template auto-escaping, safe filter, control flow, loops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    eng.base_url = "https://cairn.dev";
    try eng.addTemplate("test.html",
        \\<h1>{{ title }}</h1>
        \\<div>{{ html_body | safe }}</div>
        \\{% if items | length > 0 -%}
        \\<ul>{% for item in items -%}
        \\<li class="{% if loop.first %}first{% elif loop.last %}last{% else %}mid{% endif %}">{{ loop.index }}. {{ item.name | upper }}</li>
        \\{%- endfor %}</ul>
        \\{%- endif %}
        \\<a href="{{ "blog/post/" | abs_url }}">Link</a>
    , null);

    var ctx = Value.emptyMap();
    try ctx.put(a, "title", .{ .string = "A <B> & \"C\"" });
    try ctx.put(a, "html_body", .{ .string = "<p>Raw <strong>HTML</strong></p>" });

    var items = Value.emptyList();
    var m1 = Value.emptyMap();
    try m1.put(a, "name", .{ .string = "alpha" });
    var m2 = Value.emptyMap();
    try m2.put(a, "name", .{ .string = "beta" });
    var m3 = Value.emptyMap();
    try m3.put(a, "name", .{ .string = "gamma" });
    try items.list.appendSlice(a, &.{ m1, m2, m3 });
    try ctx.put(a, "items", items);

    const rendered = try eng.render(a, "test.html", ctx, null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<h1>A &lt;B&gt; &amp; &quot;C&quot;</h1>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<div><p>Raw <strong>HTML</strong></p></div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<li class=\"first\">1. ALPHA</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<li class=\"mid\">2. BETA</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<li class=\"last\">3. GAMMA</li>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "https://cairn.dev/blog/post/") != null);
}

test "template inheritance, super(), and partials" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    try eng.addTemplate("partials/header.html", "<header>{{ site.title }}</header>", null);
    try eng.addTemplate("baseof.html",
        \\<!doctype html>
        \\{% include "partials/header.html" %}
        \\<main>{% block main %}Default{% endblock %}</main>
    , null);
    try eng.addTemplate("single.html",
        \\{% extends "baseof.html" %}
        \\{% block main %}{{ super() }} + {{ page.title }}{% endblock %}
    , null);

    var ctx = Value.emptyMap();
    var site_map = Value.emptyMap();
    try site_map.put(a, "title", .{ .string = "Cairn" });
    var page_map = Value.emptyMap();
    try page_map.put(a, "title", .{ .string = "Hello" });
    try ctx.put(a, "site", site_map);
    try ctx.put(a, "page", page_map);

    const rendered = try eng.render(a, "single.html", ctx, null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<header>Cairn</header>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<main>Default + Hello</main>") != null);
}

test "template filters: sort_by, reverse, where, date, truncate, jsonify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    try eng.addTemplate("filters.html",
        \\{% for p in pages | where("section", "blog") | sort_by("date") | reverse -%}
        \\{{ p.title }}:{{ p.date | date("%Y/%m/%d") }};
        \\{%- endfor %}|{{ summary | truncate(12) }}|{{ tags | jsonify }}
    , null);

    var p1 = Value.emptyMap();
    try p1.put(a, "title", .{ .string = "Old" });
    try p1.put(a, "section", .{ .string = "blog" });
    try p1.put(a, "date", .{ .date = Date.parseIso8601("2024-01-10").? });

    var p2 = Value.emptyMap();
    try p2.put(a, "title", .{ .string = "New" });
    try p2.put(a, "section", .{ .string = "blog" });
    try p2.put(a, "date", .{ .date = Date.parseIso8601("2026-05-20").? });

    var p3 = Value.emptyMap();
    try p3.put(a, "title", .{ .string = "Doc" });
    try p3.put(a, "section", .{ .string = "docs" });
    try p3.put(a, "date", .{ .date = Date.parseIso8601("2026-06-01").? });

    var pages = Value.emptyList();
    try pages.list.appendSlice(a, &.{ p1, p2, p3 });

    var tags = Value.emptyList();
    try tags.list.appendSlice(a, &.{ .{ .string = "zig" }, .{ .string = "ssg" } });

    var ctx = Value.emptyMap();
    try ctx.put(a, "pages", pages);
    try ctx.put(a, "summary", .{ .string = "This is a very long summary sentence" });
    try ctx.put(a, "tags", tags);

    const rendered = try eng.render(a, "filters.html", ctx, null);
    try std.testing.expectEqualStrings("New:2026/05/20;Old:2024/01/10;|This is a...|[\"zig\",\"ssg\"]", rendered);
}

test "template error reports filename, line, and column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    var err_info: ErrorInfo = .{};
    const res = eng.addTemplate("layouts/broken.html", "line 1\nline 2\n  {% if ok %}\n    hello\n", &err_info);
    try std.testing.expectError(error.UnclosedBlock, res);
    try std.testing.expectEqualStrings("layouts/broken.html", err_info.template_name);
    try std.testing.expectEqual(@as(usize, 3), err_info.line);
    try std.testing.expectEqual(@as(usize, 3), err_info.column);

    var rt_err: ErrorInfo = .{};
    try eng.addTemplate("layouts/bad_filter.html", "ok\n{{ name | nonexistent }}", null);
    var ctx = Value.emptyMap();
    try ctx.put(a, "name", .{ .string = "x" });
    const rres = eng.render(a, "layouts/bad_filter.html", ctx, &rt_err);
    try std.testing.expectError(error.UnknownFilter, rres);
    try std.testing.expectEqualStrings("layouts/bad_filter.html", rt_err.template_name);
    try std.testing.expectEqual(@as(usize, 2), rt_err.line);
}
