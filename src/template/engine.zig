const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const value_mod = @import("../value.zig");
const json_value = @import("../json_value.zig");
const slug = @import("../slug.zig");
const html = @import("../html.zig");
const sorting = @import("../sorting.zig");
const markdown = @import("../markdown/markdown.zig");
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
    MacroRecursion,
    DivisionByZero,
    OutOfMemory,
};

pub const FunctionCallback = *const fn (
    ctx_ptr: ?*anyopaque,
    allocator: std.mem.Allocator,
    name: []const u8,
    args: []const Value,
) anyerror!?Value;

pub const Engine = struct {
    allocator: std.mem.Allocator,
    templates: std.StringHashMapUnmanaged(ast.Template) = .empty,
    /// True once a template named like `single.fr.html` has been added.
    has_localized: bool = false,
    /// Macros from every loaded template, callable by name from anywhere.
    macros: std.StringHashMapUnmanaged(MacroDef) = .empty,
    /// Full site URL without trailing slash, e.g. "https://example.com/docs".
    base_url: []const u8 = "",
    /// Path component of `base_url` without trailing slash ("/docs", or "" at the root).
    base_path: []const u8 = "",
    fn_hook: ?FunctionCallback = null,
    fn_hook_ctx: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator) Engine {
        return .{ .allocator = allocator };
    }

    pub fn addTemplate(self: *Engine, name: []const u8, source: []const u8, err_info: ?*ErrorInfo) parser.ParseError!void {
        const compiled = try parser.parse(self.allocator, name, source, err_info);
        for (compiled.macros) |macro| {
            if (self.macros.get(macro.name)) |existing| {
                if (!std.mem.eql(u8, existing.template_name, compiled.name)) {
                    if (err_info) |info| {
                        info.* = .{ .template_name = compiled.name, .line = macro.line, .column = macro.col, .message = "A macro with this name is already defined in another template" };
                    }
                    return error.DuplicateBlock;
                }
            }
        }
        for (compiled.macros) |macro| {
            try self.macros.put(self.allocator, macro.name, .{ .macro = macro, .template_name = compiled.name });
        }
        try self.templates.put(self.allocator, compiled.name, compiled);
        if (std.fs.path.extension(std.fs.path.stem(name)).len > 1) self.has_localized = true;
    }

    /// Looks up `name`, preferring `<stem>.<lang><ext>` when `lang` is set.
    fn find(self: *const Engine, name: []const u8, lang: []const u8) ?*const ast.Template {
        if (self.has_localized and lang.len > 0) {
            var buf: [512]u8 = undefined;
            const ext = std.fs.path.extension(name);
            if (std.fmt.bufPrint(&buf, "{s}.{s}{s}", .{ name[0 .. name.len - ext.len], lang, ext })) |localized| {
                if (self.templates.getPtr(localized)) |tmpl| return tmpl;
            } else |_| {}
        }
        return self.templates.getPtr(name);
    }

    pub fn hasTemplate(self: *const Engine, name: []const u8) bool {
        return self.templates.contains(name);
    }

    pub fn hasTemplateForLang(self: *const Engine, name: []const u8, lang: []const u8) bool {
        return self.find(name, lang) != null;
    }

    fn origin(self: *const Engine) []const u8 {
        const base = std.mem.trimEnd(u8, self.base_url, "/");
        if (self.base_path.len > 0 and std.mem.endsWith(u8, base, self.base_path)) {
            return base[0 .. base.len - self.base_path.len];
        }
        return base;
    }

    fn hasBasePath(self: *const Engine, url: []const u8) bool {
        const bp = self.base_path;
        if (bp.len == 0) return true;
        return std.mem.startsWith(u8, url, bp) and (url.len == bp.len or url[bp.len] == '/' or url[bp.len] == '?' or url[bp.len] == '#');
    }

    /// Site-relative URL including the deployment sub-path: "blog/" -> "/docs/blog/".
    pub fn relUrl(self: *const Engine, allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
        if (html.isExternalUrl(raw)) return raw;
        if (raw.len > 0 and raw[0] == '/' and self.base_path.len > 0 and self.hasBasePath(raw)) return raw;
        const trimmed = std.mem.trimStart(u8, raw, "/");
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.base_path, trimmed });
    }

    /// Fully qualified URL: "/blog/" -> "https://example.com/docs/blog/".
    pub fn absUrl(self: *const Engine, allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
        if (html.isExternalUrl(raw)) return raw;
        const rel = try self.relUrl(allocator, raw);
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ self.origin(), rel });
    }

    /// Thread-safe render using a caller-supplied arena allocator.
    pub fn render(
        self: *const Engine,
        allocator: std.mem.Allocator,
        template_name: []const u8,
        context: Value,
        err_info: ?*ErrorInfo,
    ) RenderError![]u8 {
        const site_value: Value = context.get("site") orelse .null_val;
        const lang_value: Value = site_value.get("language") orelse .null_val;
        const lang = lang_value.asString() orelse "";

        const tmpl = self.find(template_name, lang) orelse {
            if (err_info) |info| {
                info.* = .{ .template_name = template_name, .line = 1, .column = 1, .message = "Template not found" };
            }
            return error.TemplateNotFound;
        };

        // Resolve inheritance chain: [child, parent, ..., root]
        var chain: std.ArrayList(*const ast.Template) = .empty;
        defer chain.deinit(allocator);
        try chain.append(allocator, tmpl);

        var cur = tmpl;
        var depth: usize = 0;
        while (cur.extends) |parent_name| {
            depth += 1;
            if (depth > 16) {
                if (err_info) |info| {
                    info.* = .{ .template_name = cur.name, .line = 1, .column = 1, .message = "Template inheritance cycle detected" };
                }
                return error.InheritanceCycle;
            }
            const parent = self.find(parent_name, lang) orelse {
                if (err_info) |info| {
                    info.* = .{ .template_name = cur.name, .line = 1, .column = 1, .message = "Parent template not found" };
                }
                return error.TemplateNotFound;
            };
            try chain.append(allocator, parent);
            cur = parent;
        }

        // Build block override map: block_name -> ordered list of bodies from most-derived to base
        var block_stacks = std.StringHashMapUnmanaged(std.ArrayList(BlockBody)).empty;
        // Traverse from child (0) to root (chain.len - 1)
        for (chain.items) |t| {
            var it = t.blocks.iterator();
            while (it.next()) |entry| {
                const gop = try block_stacks.getOrPut(allocator, entry.key_ptr.*);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{ .nodes = entry.value_ptr.*, .template_name = t.name });
            }
        }

        const root_tmpl = chain.items[chain.items.len - 1];

        var scopes: std.ArrayList(value_mod.Map) = .empty;
        defer scopes.deinit(allocator);
        if (context == .map) {
            try scopes.append(allocator, context.map);
        }
        // `{% set %}` at the top level writes here, never into the caller's context map.
        try scopes.append(allocator, .empty);

        var evaluator = Evaluator{
            .engine = self,
            .allocator = allocator,
            .current_template = root_tmpl.name,
            .scopes = &scopes,
            .block_stacks = &block_stacks,
            .err_info = err_info,
            .lang = lang,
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

const MacroDef = struct {
    macro: ast.Macro,
    template_name: []const u8,
};

const BlockBody = struct {
    nodes: []const ast.Node,
    /// Template that defined this body (reported in render errors).
    template_name: []const u8,
};

const Evaluator = struct {
    engine: *const Engine,
    allocator: std.mem.Allocator,
    current_template: []const u8,
    scopes: *std.ArrayList(value_mod.Map),
    block_stacks: *const std.StringHashMapUnmanaged(std.ArrayList(BlockBody)),
    active_block: ?ActiveBlock = null,
    include_depth: usize = 0,
    macro_depth: usize = 0,
    /// Language of the page being rendered; selects `name.<lang>.html` variants.
    lang: []const u8 = "",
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
                            var loop_map = try newLoopMap(self.allocator);
                            for (l.items, 0..) |item, idx| {
                                self.scopes.items[self.scopes.items.len - 1].clearRetainingCapacity();
                                if (fs.key_var) |kv| {
                                    try self.setLocal(kv, .{ .int_val = @intCast(idx) });
                                }
                                try self.setLocal(fs.val_var, item);
                                try self.setLoopVar(&loop_map, idx, len);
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
                            var loop_map = try newLoopMap(self.allocator);
                            while (it.next()) |entry| : (idx += 1) {
                                self.scopes.items[self.scopes.items.len - 1].clearRetainingCapacity();
                                if (fs.key_var) |kv| {
                                    try self.setLocal(kv, .{ .string = entry.key_ptr.* });
                                    try self.setLocal(fs.val_var, entry.value_ptr.*);
                                } else {
                                    try self.setLocal(fs.val_var, .{ .string = entry.key_ptr.* });
                                }
                                try self.setLoopVar(&loop_map, idx, len);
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
                        const prev_tmpl = self.current_template;
                        self.active_block = .{ .name = bs.name, .depth = 0 };
                        self.current_template = stack.items[0].template_name;
                        defer {
                            self.active_block = prev_block;
                            self.current_template = prev_tmpl;
                        }
                        try self.renderNodes(stack.items[0].nodes, out);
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
                    const inc_tmpl = self.engine.find(inc_name, self.lang) orelse {
                        return self.fail(error.TemplateNotFound, node.line, node.col, "Included template not found");
                    };

                    var locals: value_mod.Map = .empty;
                    for (inc.bindings) |b| {
                        try locals.put(self.allocator, b.name, try self.evalExpr(b.expr));
                    }
                    try self.scopes.append(self.allocator, locals);
                    defer _ = self.scopes.pop();

                    const prev_tmpl = self.current_template;
                    const prev_block = self.active_block;
                    self.current_template = inc_tmpl.name;
                    self.active_block = null;
                    self.include_depth += 1;
                    defer {
                        self.include_depth -= 1;
                        self.active_block = prev_block;
                        self.current_template = prev_tmpl;
                    }
                    try self.renderNodes(inc_tmpl.nodes, out);
                },
            }
        }
    }

    fn newLoopMap(allocator: std.mem.Allocator) error{OutOfMemory}!value_mod.Map {
        var loop_map: value_mod.Map = .empty;
        try loop_map.ensureTotalCapacity(allocator, 5);
        return loop_map;
    }

    /// Updates the loop's metadata map in place (allocated once per loop, not per iteration).
    fn setLoopVar(self: *Evaluator, loop_map: *value_mod.Map, idx: usize, len: usize) error{OutOfMemory}!void {
        loop_map.putAssumeCapacity("index", .{ .int_val = @intCast(idx + 1) });
        loop_map.putAssumeCapacity("index0", .{ .int_val = @intCast(idx) });
        loop_map.putAssumeCapacity("first", .{ .bool_val = idx == 0 });
        loop_map.putAssumeCapacity("last", .{ .bool_val = idx + 1 == len });
        loop_map.putAssumeCapacity("length", .{ .int_val = @intCast(len) });
        try self.setLocal("loop", .{ .map = loop_map.* });
    }

    fn writeValue(self: *Evaluator, out: *std.ArrayList(u8), val: Value) !void {
        switch (val) {
            .null_val => {},
            .safe_string => |s| try out.appendSlice(self.allocator, s),
            .string => |s| try html.appendEscaped(out, self.allocator, s),
            else => {
                const s = try val.toDisplayString(self.allocator);
                try html.appendEscaped(out, self.allocator, s);
            },
        }
    }

    /// Text form of a value without copying when it is already a string.
    fn textOf(self: *Evaluator, val: Value) error{OutOfMemory}![]const u8 {
        return switch (val) {
            .string, .safe_string => |s| s,
            else => try val.toDisplayString(self.allocator),
        };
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
                        .int_val => |i| if (std.math.negate(i)) |neg| .{ .int_val = neg } else |_| .{ .float_val = -@as(f64, @floatFromInt(i)) },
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
            .ternary => |t| blk: {
                const cond = try self.evalExpr(t.cond);
                if (cond.isTruthy()) break :blk try self.evalExpr(t.then);
                break :blk if (t.otherwise) |o| try self.evalExpr(o) else .null_val;
            },
            .test_op => |t| blk: {
                const v = try self.evalExpr(t.operand);
                const result = evalTest(v, t.name) orelse {
                    return self.fail(error.InvalidArguments, expr.line, expr.col, "Unknown test after 'is' (expected defined, none, empty, string, number, list, map, odd, even)");
                };
                break :blk .{ .bool_val = result != t.negated };
            },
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
                const ls = try self.textOf(l);
                const rs = try self.textOf(r);
                break :blk .{ .string = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ ls, rs }) };
            },
            .add => blk: {
                if (l == .int_val and r == .int_val) {
                    if (std.math.add(i64, l.int_val, r.int_val)) |sum| break :blk .{ .int_val = sum } else |_| {}
                }
                if (l.asFloat()) |lf| if (r.asFloat()) |rf| break :blk .{ .float_val = lf + rf };
                const ls = try self.textOf(l);
                const rs = try self.textOf(r);
                break :blk .{ .string = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ ls, rs }) };
            },
            .sub => blk: {
                if (l == .int_val and r == .int_val) {
                    if (std.math.sub(i64, l.int_val, r.int_val)) |diff| break :blk .{ .int_val = diff } else |_| {}
                }
                if (l.asFloat()) |lf| if (r.asFloat()) |rf| break :blk .{ .float_val = lf - rf };
                break :blk .{ .int_val = 0 };
            },
            .mul => blk: {
                if (l == .int_val and r == .int_val) {
                    if (std.math.mul(i64, l.int_val, r.int_val)) |prod| break :blk .{ .int_val = prod } else |_| {}
                }
                if (l.asFloat()) |lf| if (r.asFloat()) |rf| break :blk .{ .float_val = lf * rf };
                break :blk .{ .int_val = 0 };
            },
            .div => blk: {
                if (l == .int_val and r == .int_val) {
                    if (r.int_val == 0) return self.fail(error.DivisionByZero, line, col, "Division by zero");
                    if (std.math.divTrunc(i64, l.int_val, r.int_val)) |q| break :blk .{ .int_val = q } else |_| {}
                    break :blk .{ .float_val = @as(f64, @floatFromInt(l.int_val)) / @as(f64, @floatFromInt(r.int_val)) };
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
                    if (l.int_val == std.math.minInt(i64) and r.int_val == -1) break :blk .{ .int_val = 0 };
                    break :blk .{ .int_val = @rem(l.int_val, r.int_val) };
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
            const prev_tmpl = self.current_template;
            self.active_block = .{ .name = active.name, .depth = next_depth };
            self.current_template = stack.items[next_depth].template_name;
            defer {
                self.active_block = prev;
                self.current_template = prev_tmpl;
            }
            try self.renderNodes(stack.items[next_depth].nodes, &buf);
            return .{ .safe_string = try buf.toOwnedSlice(self.allocator) };
        }

        if (self.engine.macros.get(name)) |def| return self.callMacro(def, args, line, col);

        // t("key") / t("key", "fallback"): UI string for the page's language.
        if (std.mem.eql(u8, name, "t")) {
            if (args.len < 1) return self.fail(error.InvalidArguments, line, col, "t() needs a key");
            const key = try self.evalExpr(args[0].expr);
            const key_str = key.asString() orelse return key;
            const strings: Value = self.lookup("site").get("i18n") orelse .null_val;
            if (strings.get(key_str)) |text| return text;
            return if (args.len >= 2) try self.evalExpr(args[1].expr) else key;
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

    fn callMacro(self: *Evaluator, def: MacroDef, args: []const ast.Arg, line: usize, col: usize) RenderError!Value {
        if (self.macro_depth >= 64) {
            return self.fail(error.MacroRecursion, line, col, "Macro recursion limit exceeded");
        }
        const macro = def.macro;

        // Bind arguments in the caller's scope, then expose them to the body.
        var locals: value_mod.Map = .empty;
        try locals.ensureTotalCapacity(self.allocator, macro.params.len);
        var positional: usize = 0;
        for (args) |arg| {
            const value = try self.evalExpr(arg.expr);
            if (arg.name) |arg_name| {
                const known = for (macro.params) |p| {
                    if (std.mem.eql(u8, p.name, arg_name)) break true;
                } else false;
                if (!known) return self.fail(error.InvalidArguments, line, col, "Macro has no parameter with this name");
                locals.putAssumeCapacity(arg_name, value);
            } else {
                if (positional >= macro.params.len) return self.fail(error.InvalidArguments, line, col, "Too many arguments in macro call");
                locals.putAssumeCapacity(macro.params[positional].name, value);
                positional += 1;
            }
        }
        const prev_tmpl = self.current_template;
        const prev_block = self.active_block;
        self.current_template = def.template_name;
        self.active_block = null;
        self.macro_depth += 1;
        defer {
            self.macro_depth -= 1;
            self.active_block = prev_block;
            self.current_template = prev_tmpl;
        }
        for (macro.params) |p| {
            if (locals.contains(p.name)) continue;
            locals.putAssumeCapacity(p.name, if (p.default) |d| try self.evalExpr(d) else .null_val);
        }

        try self.scopes.append(self.allocator, locals);
        defer _ = self.scopes.pop();

        var buf: std.ArrayList(u8) = .empty;
        try self.renderNodes(macro.body, &buf);
        return .{ .safe_string = try buf.toOwnedSlice(self.allocator) };
    }

    const Filter = enum {
        safe,
        escape,
        capitalize,
        urlencode,
        markdownify,
        string,
        int,
        float,
        abs,
        round,
        starts_with,
        ends_with,
        contains,
        keys,
        values,
        unique,
        group_by,
        word_count,
        lower,
        upper,
        title,
        trim,
        slugify,
        plainify,
        length,
        first,
        last,
        default,
        date,
        truncate,
        replace,
        split,
        join,
        reverse,
        slice,
        limit,
        sort,
        where,
        jsonify,
        rel_url,
        lang_url,
        abs_url,
        pluralize,
    };

    const filter_map = std.StaticStringMap(Filter).initComptime(.{
        .{ "safe", .safe },
        .{ "escape", .escape },
        .{ "e", .escape },
        .{ "capitalize", .capitalize },
        .{ "urlencode", .urlencode },
        .{ "markdownify", .markdownify },
        .{ "string", .string },
        .{ "int", .int },
        .{ "float", .float },
        .{ "abs", .abs },
        .{ "round", .round },
        .{ "starts_with", .starts_with },
        .{ "ends_with", .ends_with },
        .{ "contains", .contains },
        .{ "keys", .keys },
        .{ "values", .values },
        .{ "unique", .unique },
        .{ "group_by", .group_by },
        .{ "word_count", .word_count },
        .{ "lower", .lower },
        .{ "upper", .upper },
        .{ "title", .title },
        .{ "trim", .trim },
        .{ "slugify", .slugify },
        .{ "plainify", .plainify },
        .{ "striptags", .plainify },
        .{ "length", .length },
        .{ "first", .first },
        .{ "last", .last },
        .{ "default", .default },
        .{ "date", .date },
        .{ "truncate", .truncate },
        .{ "replace", .replace },
        .{ "split", .split },
        .{ "join", .join },
        .{ "reverse", .reverse },
        .{ "slice", .slice },
        .{ "limit", .limit },
        .{ "sort", .sort },
        .{ "sort_by", .sort },
        .{ "where", .where },
        .{ "jsonify", .jsonify },
        .{ "rel_url", .rel_url },
        .{ "lang_url", .lang_url },
        .{ "abs_url", .abs_url },
        .{ "pluralize", .pluralize },
    });

    fn applyFilter(self: *Evaluator, input: Value, name: []const u8, args: []const ast.Arg, line: usize, col: usize) RenderError!Value {
        const flt = filter_map.get(name) orelse return self.fail(error.UnknownFilter, line, col, "Unknown template filter");
        return switch (flt) {
            .safe => .{ .safe_string = try self.textOf(input) },
            .escape => if (input == .safe_string) input else .{ .safe_string = try html.escapeAlloc(self.allocator, try self.textOf(input)) },
            .capitalize => blk: {
                const s = try self.allocator.dupe(u8, try self.textOf(input));
                for (s, 0..) |c, i| s[i] = if (i == 0) std.ascii.toUpper(c) else std.ascii.toLower(c);
                break :blk .{ .string = s };
            },
            .urlencode => blk: {
                var out: std.ArrayList(u8) = .empty;
                try html.appendUrlEncoded(&out, self.allocator, try self.textOf(input));
                break :blk .{ .string = try out.toOwnedSlice(self.allocator) };
            },
            .markdownify => blk: {
                const rendered = markdown.render(self.allocator, try self.textOf(input), .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.fail(error.InvalidArguments, line, col, "'markdownify' could not render its input"),
                };
                break :blk .{ .safe_string = rendered.html };
            },
            .string => .{ .string = try self.textOf(input) },
            .int => switch (input) {
                .int_val => input,
                .float_val => |f| .{ .int_val = if (std.math.isNan(f)) 0 else std.math.lossyCast(i64, f) },
                .bool_val => |b| .{ .int_val = @intFromBool(b) },
                .string, .safe_string => |s| .{ .int_val = std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch 0 },
                else => .{ .int_val = 0 },
            },
            .float => switch (input) {
                .float_val => input,
                .int_val => |i| .{ .float_val = @floatFromInt(i) },
                .string, .safe_string => |s| .{ .float_val = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n")) catch 0 },
                else => .{ .float_val = 0 },
            },
            .abs => switch (input) {
                .int_val => |i| .{ .int_val = if (i == std.math.minInt(i64)) std.math.maxInt(i64) else @intCast(@abs(i)) },
                .float_val => |f| .{ .float_val = @abs(f) },
                else => input,
            },
            .round => switch (input) {
                .float_val => |f| .{ .int_val = if (std.math.isNan(f)) 0 else std.math.lossyCast(i64, @round(f)) },
                else => input,
            },
            .starts_with, .ends_with, .contains => blk: {
                if (args.len < 1) return self.fail(error.InvalidArguments, line, col, "Filter requires 1 argument");
                const needle = try self.evalExpr(args[0].expr);
                if (flt == .contains) break :blk .{ .bool_val = evalContains(input, needle) };
                const hay = input.asString() orelse break :blk .{ .bool_val = false };
                const nd = needle.asString() orelse break :blk .{ .bool_val = false };
                break :blk .{ .bool_val = if (flt == .starts_with) std.mem.startsWith(u8, hay, nd) else std.mem.endsWith(u8, hay, nd) };
            },
            .keys, .values => blk: {
                var out = Value.emptyList();
                if (input == .map) {
                    var it = input.map.iterator();
                    while (it.next()) |entry| {
                        try out.list.append(self.allocator, if (flt == .keys) .{ .string = entry.key_ptr.* } else entry.value_ptr.*);
                    }
                }
                break :blk out;
            },
            .unique => blk: {
                const items = input.asList() orelse break :blk input;
                var out = Value.emptyList();
                outer: for (items) |item| {
                    for (out.list.items) |seen| if (seen.eql(item)) continue :outer;
                    try out.list.append(self.allocator, item);
                }
                break :blk out;
            },
            .group_by => blk: {
                const items = input.asList() orelse break :blk Value.emptyList();
                if (args.len < 1) return self.fail(error.InvalidArguments, line, col, "'group_by' requires a field name");
                const field_name = (try self.evalExpr(args[0].expr)).asString() orelse "";
                var out = Value.emptyList();
                for (items) |item| {
                    const key = item.getPath(field_name) orelse .null_val;
                    const group: *Value = for (out.list.items) |*g| {
                        const existing: Value = g.get("key") orelse .null_val;
                        if (existing.eql(key)) break g;
                    } else inner: {
                        var g = Value.emptyMap();
                        try g.map.put(self.allocator, "key", key);
                        try g.map.put(self.allocator, "items", Value.emptyList());
                        try out.list.append(self.allocator, g);
                        break :inner &out.list.items[out.list.items.len - 1];
                    };
                    try group.map.getPtr("items").?.list.append(self.allocator, item);
                }
                break :blk out;
            },
            .word_count => blk: {
                var count: i64 = 0;
                var it = std.mem.tokenizeAny(u8, try self.textOf(input), " \t\r\n");
                while (it.next()) |_| count += 1;
                break :blk .{ .int_val = count };
            },
            .lower => blk: {
                const s = try self.textOf(input);
                const out = try self.allocator.alloc(u8, s.len);
                for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
                break :blk .{ .string = out };
            },
            .upper => blk: {
                const s = try self.textOf(input);
                const out = try self.allocator.alloc(u8, s.len);
                for (s, 0..) |c, i| out[i] = std.ascii.toUpper(c);
                break :blk .{ .string = out };
            },
            .title => blk: {
                const s = try self.textOf(input);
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
                break :blk .{ .string = out };
            },
            .trim => .{ .string = std.mem.trim(u8, try self.textOf(input), " \t\r\n") },
            .slugify => .{ .string = try slug.slugify(self.allocator, try self.textOf(input)) },
            .plainify => blk: {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(self.allocator);
                try html.appendStripped(&out, self.allocator, try self.textOf(input), false);
                break :blk .{ .string = try out.toOwnedSlice(self.allocator) };
            },
            .length => switch (input) {
                .list => |l| .{ .int_val = @intCast(l.items.len) },
                .map => |m| .{ .int_val = @intCast(m.count()) },
                .string, .safe_string => |s| .{ .int_val = @intCast(std.unicode.utf8CountCodepoints(s) catch s.len) },
                else => .{ .int_val = 0 },
            },
            .first => switch (input) {
                .list => |l| if (l.items.len > 0) l.items[0] else .null_val,
                else => .null_val,
            },
            .last => switch (input) {
                .list => |l| if (l.items.len > 0) l.items[l.items.len - 1] else .null_val,
                else => .null_val,
            },
            .default => blk: {
                if (args.len < 1) return self.fail(error.InvalidArguments, line, col, "'default' filter requires 1 argument");
                if (input.isTruthy()) break :blk input;
                break :blk try self.evalExpr(args[0].expr);
            },
            .date => blk: {
                const fmt: []const u8 = if (args.len >= 1)
                    (try self.evalExpr(args[0].expr)).asString() orelse "%Y-%m-%d"
                else
                    "%Y-%m-%d";
                const d = input.asDate() orelse break :blk .{ .string = try self.textOf(input) };
                break :blk .{ .string = try d.formatStrftime(self.allocator, fmt) };
            },
            .truncate => blk: {
                var max_len: usize = 160;
                if (args.len >= 1) {
                    if ((try self.evalExpr(args[0].expr)).asInt()) |n| {
                        max_len = if (n < 0) 0 else @intCast(n);
                    }
                }
                const s = try self.textOf(input);
                const cp_len = std.unicode.utf8CountCodepoints(s) catch s.len;
                if (cp_len <= max_len) break :blk .{ .string = s };
                const target_cps = if (max_len <= 3) max_len else max_len - 3;
                const cut = utf8ByteOffsetForCodepoints(s, target_cps);
                if (max_len <= 3) break :blk .{ .string = s[0..cut] };
                break :blk .{ .string = try std.fmt.allocPrint(self.allocator, "{s}...", .{std.mem.trimEnd(u8, s[0..cut], " \t\r\n")}) };
            },
            .replace => blk: {
                if (args.len < 2) return self.fail(error.InvalidArguments, line, col, "'replace' requires 2 arguments");
                const s = try self.textOf(input);
                const old_s = (try self.evalExpr(args[0].expr)).asString() orelse "";
                const new_s = (try self.evalExpr(args[1].expr)).asString() orelse "";
                if (old_s.len == 0) break :blk .{ .string = s };
                break :blk .{ .string = try std.mem.replaceOwned(u8, self.allocator, s, old_s, new_s) };
            },
            .split => blk: {
                const sep = if (args.len >= 1) (try self.evalExpr(args[0].expr)).asString() orelse " " else " ";
                const s = try self.textOf(input);
                var list = Value.emptyList();
                if (sep.len == 0) {
                    try list.list.append(self.allocator, .{ .string = s });
                    break :blk list;
                }
                var it = std.mem.splitSequence(u8, s, sep);
                while (it.next()) |part| try list.list.append(self.allocator, .{ .string = part });
                break :blk list;
            },
            .join => blk: {
                const sep = if (args.len >= 1) (try self.evalExpr(args[0].expr)).asString() orelse ", " else ", ";
                const items = input.asList() orelse break :blk .{ .string = try self.textOf(input) };
                var out: std.ArrayList(u8) = .empty;
                for (items, 0..) |item, i| {
                    if (i > 0) try out.appendSlice(self.allocator, sep);
                    try out.appendSlice(self.allocator, try self.textOf(item));
                }
                break :blk .{ .string = try out.toOwnedSlice(self.allocator) };
            },
            .reverse => switch (input) {
                .list => |l| blk: {
                    var out = Value.emptyList();
                    try out.list.ensureTotalCapacity(self.allocator, l.items.len);
                    var i = l.items.len;
                    while (i > 0) {
                        i -= 1;
                        out.list.appendAssumeCapacity(l.items[i]);
                    }
                    break :blk out;
                },
                .string, .safe_string => |s| blk: {
                    const out = try self.allocator.alloc(u8, s.len);
                    var view = std.unicode.Utf8View.init(s) catch {
                        for (s, 0..) |c, i| out[s.len - 1 - i] = c;
                        break :blk .{ .string = out };
                    };
                    var it = view.iterator();
                    var end = s.len;
                    while (it.nextCodepointSlice()) |cp| {
                        end -= cp.len;
                        @memcpy(out[end .. end + cp.len], cp);
                    }
                    break :blk .{ .string = out };
                },
                else => input,
            },
            .slice => blk: {
                const items = input.asList() orelse break :blk Value.emptyList();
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
                if (start < end) try out.list.appendSlice(self.allocator, items[start..end]);
                break :blk out;
            },
            .limit => blk: {
                const items = input.asList() orelse break :blk Value.emptyList();
                const n: usize = if (args.len >= 1) inner: {
                    const nv = (try self.evalExpr(args[0].expr)).asInt() orelse 0;
                    break :inner if (nv < 0) 0 else @intCast(nv);
                } else items.len;
                var out = Value.emptyList();
                try out.list.appendSlice(self.allocator, items[0..@min(n, items.len)]);
                break :blk out;
            },
            .sort => blk: {
                const items = input.asList() orelse break :blk Value.emptyList();
                const field_name = if (args.len >= 1) (try self.evalExpr(args[0].expr)).asString() orelse "" else "";
                var out = Value.emptyList();
                try out.list.appendSlice(self.allocator, items);
                const Ctx = struct { field: []const u8 };
                try sorting.stableSort(Value, self.allocator, out.list.items, Ctx{ .field = field_name }, struct {
                    fn lessThan(ctx: Ctx, a: Value, b: Value) bool {
                        const av = if (ctx.field.len > 0) a.getPath(ctx.field) orelse .null_val else a;
                        const bv = if (ctx.field.len > 0) b.getPath(ctx.field) orelse .null_val else b;
                        return av.compareOrder(bv) == .lt;
                    }
                }.lessThan);
                break :blk out;
            },
            .where => blk: {
                const items = input.asList() orelse break :blk Value.emptyList();
                if (args.len < 1) return self.fail(error.InvalidArguments, line, col, "'where' requires at least 1 argument");
                const field_name = (try self.evalExpr(args[0].expr)).asString() orelse "";
                var out = Value.emptyList();

                if (args.len == 1) {
                    for (items) |item| {
                        const fv = item.getPath(field_name) orelse .null_val;
                        if (fv.isTruthy()) try out.list.append(self.allocator, item);
                    }
                    break :blk out;
                }
                if (args.len == 2) {
                    const expected = try self.evalExpr(args[1].expr);
                    for (items) |item| {
                        const fv = item.getPath(field_name) orelse .null_val;
                        if (fv.eql(expected)) try out.list.append(self.allocator, item);
                    }
                    break :blk out;
                }
                const op = (try self.evalExpr(args[1].expr)).asString() orelse "==";
                const expected = try self.evalExpr(args[2].expr);
                for (items) |item| {
                    const fv = item.getPath(field_name) orelse .null_val;
                    const matches = if (std.mem.eql(u8, op, "=="))
                        fv.eql(expected)
                    else if (std.mem.eql(u8, op, "!="))
                        !fv.eql(expected)
                    else if (std.mem.eql(u8, op, "contains"))
                        evalContains(fv, expected)
                    else if (std.mem.eql(u8, op, "in"))
                        evalContains(expected, fv)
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
                break :blk out;
            },
            .jsonify => .{ .safe_string = try json_value.stringifyHtmlSafe(self.allocator, input) },
            .rel_url => .{ .string = try self.engine.relUrl(self.allocator, try self.textOf(input)) },
            .lang_url => blk: {
                const raw = try self.textOf(input);
                if (html.isExternalUrl(raw)) break :blk .{ .string = raw };
                const home: Value = self.lookup("site").get("home_url") orelse .null_val;
                const home_url = home.asString() orelse break :blk .{ .string = try self.engine.relUrl(self.allocator, raw) };
                if (home_url.len > 1 and std.mem.startsWith(u8, raw, home_url)) break :blk .{ .string = raw };
                const base = std.mem.trimEnd(u8, home_url, "/");
                break :blk .{ .string = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base, std.mem.trimStart(u8, raw, "/") }) };
            },
            .abs_url => .{ .string = try self.engine.absUrl(self.allocator, try self.textOf(input)) },
            .pluralize => blk: {
                const count = input.asInt() orelse 0;
                const singular: []const u8 = if (args.len >= 2) (try self.evalExpr(args[0].expr)).asString() orelse "" else "";
                const plural: []const u8 = if (args.len >= 2)
                    (try self.evalExpr(args[1].expr)).asString() orelse "s"
                else if (args.len == 1)
                    (try self.evalExpr(args[0].expr)).asString() orelse "s"
                else
                    "s";
                break :blk .{ .string = if (count == 1) singular else plural };
            },
        };
    }
};

fn utf8ByteOffsetForCodepoints(s: []const u8, max_cps: usize) usize {
    var i: usize = 0;
    var count: usize = 0;
    while (i < s.len and count < max_cps) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + n > s.len) break;
        i += n;
        count += 1;
    }
    return i;
}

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

fn evalTest(v: Value, name: []const u8) ?bool {
    if (std.mem.eql(u8, name, "defined")) return v != .null_val;
    if (std.mem.eql(u8, name, "undefined") or std.mem.eql(u8, name, "none")) return v == .null_val;
    if (std.mem.eql(u8, name, "empty")) return switch (v) {
        .null_val => true,
        .string, .safe_string => |s| s.len == 0,
        .list => |l| l.items.len == 0,
        .map => |m| m.count() == 0,
        else => false,
    };
    if (std.mem.eql(u8, name, "string")) return v == .string or v == .safe_string;
    if (std.mem.eql(u8, name, "number")) return v == .int_val or v == .float_val;
    if (std.mem.eql(u8, name, "list") or std.mem.eql(u8, name, "iterable")) return v == .list;
    if (std.mem.eql(u8, name, "map") or std.mem.eql(u8, name, "mapping")) return v == .map;
    if (std.mem.eql(u8, name, "odd")) return if (v.asInt()) |i| @mod(i, 2) == 1 else false;
    if (std.mem.eql(u8, name, "even")) return if (v.asInt()) |i| @mod(i, 2) == 0 else false;
    return null;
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

test "top-level set does not leak into the caller's context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    try eng.addTemplate("t.html", "{% set extra = 'x' %}{{ name }}{{ extra }}", null);
    var ctx = Value.emptyMap();
    try ctx.put(a, "name", .{ .string = "n" });
    const before = ctx.map.count();
    try std.testing.expectEqualStrings("nx", try eng.render(a, "t.html", ctx, null));
    try std.testing.expectEqual(before, ctx.map.count());
    try std.testing.expect(ctx.get("extra") == null);
}

test "arithmetic never overflows, errors name the template that owns the block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    try eng.addTemplate("math.html", "{{ big + 1 }}|{{ big * 2 }}|{{ -small }}|{{ small / -1 }}|{{ 7 % -2 }}", null);
    var ctx = Value.emptyMap();
    try ctx.put(a, "big", .{ .int_val = std.math.maxInt(i64) });
    try ctx.put(a, "small", .{ .int_val = std.math.minInt(i64) });
    _ = try eng.render(a, "math.html", ctx, null); // must not trap

    try eng.addTemplate("base.html", "<main>{% block main %}{% endblock %}</main>", null);
    try eng.addTemplate("child.html", "{% extends \"base.html\" %}\n{% block main %}\n{{ x | nope }}{% endblock %}", null);
    var info: ErrorInfo = .{};
    try std.testing.expectError(error.UnknownFilter, eng.render(a, "child.html", Value.emptyMap(), &info));
    try std.testing.expectEqualStrings("child.html", info.template_name);
    try std.testing.expectEqual(@as(usize, 3), info.line);

    var dup: ErrorInfo = .{};
    try std.testing.expectError(error.DuplicateBlock, eng.addTemplate("dup.html", "{% block a %}{% endblock %}{% block a %}{% endblock %}", &dup));
}

test "inline conditionals, tests, sub-path URLs, and extra filters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    eng.base_url = "https://example.com/docs";
    eng.base_path = "/docs";
    try eng.addTemplate("t.html",
        \\{{ "yes" if flag else "no" }}|{{ "a" if missing is defined else "b" }}|{{ 3 is odd }}|{{ name is not empty }}
        \\{{ "/blog/" | rel_url }}|{{ "/docs/blog/" | rel_url }}|{{ "/blog/" | abs_url }}|{{ "https://x.dev/" | abs_url }}|{{ "#top" | rel_url }}
        \\{{ "héllo" | length }}|{{ "héllo" | reverse }}|{{ "a b&c" | urlencode }}|{{ "hello WORLD" | capitalize }}|{{ "**b**" | markdownify }}
        \\{% for g in posts | group_by("section") %}{{ g.key }}={{ g.items | length }};{% endfor %}|{{ [1, 2, 2, 3] | unique | join("") }}|{{ [1, 2, 3] | limit(2) | join("") }}
    , null);

    var posts = Value.emptyList();
    for ([_][]const u8{ "blog", "docs", "blog" }) |sec| {
        var m = Value.emptyMap();
        try m.put(a, "section", .{ .string = sec });
        try posts.list.append(a, m);
    }
    var ctx = Value.emptyMap();
    try ctx.put(a, "flag", .{ .bool_val = true });
    try ctx.put(a, "name", .{ .string = "x" });
    try ctx.put(a, "posts", posts);

    const out = try eng.render(a, "t.html", ctx, null);
    var lines = std.mem.splitScalar(u8, out, '\n');
    try std.testing.expectEqualStrings("yes|b|true|true", lines.next().?);
    try std.testing.expectEqualStrings("/docs/blog/|/docs/blog/|https://example.com/docs/blog/|https://x.dev/|#top", lines.next().?);
    try std.testing.expectEqualStrings("5|olléh|a%20b%26c|Hello world|<p><strong>b</strong></p>", lines.next().?);
    _ = lines.next(); // markdownify ends its paragraph with a newline
    try std.testing.expectEqualStrings("blog=2;docs=1;|123|12", lines.next().?);
}

test "macros: positional, named and default arguments, shared across templates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    try eng.addTemplate("macros.html",
        \\{% macro card(title, href="#", class="card") -%}
        \\<a class="{{ class }}" href="{{ href }}">{{ title }}</a>
        \\{%- endmacro %}
        \\{% macro countdown(n) %}{{ n }}{% if n > 0 %},{{ countdown(n - 1) }}{% endif %}{% endmacro %}
        \\{% macro forever() %}{{ forever() }}{% endmacro %}
    , null);
    try eng.addTemplate("page.html",
        \\{{ card("A <b>") }}|{{ card("B", class="wide", href="/b/") }}|{{ countdown(3) }}
    , null);

    const out = try eng.render(a, "page.html", Value.emptyMap(), null);
    try std.testing.expectEqualStrings(
        "<a class=\"card\" href=\"#\">A &lt;b&gt;</a>|<a class=\"wide\" href=\"/b/\">B</a>|3,2,1,0",
        out,
    );

    var info: ErrorInfo = .{};
    try eng.addTemplate("bad.html", "\n{{ card(1, nope=2) }}", null);
    try std.testing.expectError(error.InvalidArguments, eng.render(a, "bad.html", Value.emptyMap(), &info));
    try std.testing.expectEqual(@as(usize, 2), info.line);

    try eng.addTemplate("loop.html", "{{ forever() }}", null);
    try std.testing.expectError(error.MacroRecursion, eng.render(a, "loop.html", Value.emptyMap(), &info));

    try std.testing.expectError(error.DuplicateBlock, eng.addTemplate("other.html", "{% macro card() %}{% endmacro %}", &info));
}

test "language-specific template variants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var eng = Engine.init(a);
    try eng.addTemplate("baseof.html", "[{% block main %}{% endblock %}|{% include \"partials/footer.html\" %}]", null);
    try eng.addTemplate("baseof.fr.html", "<{% block main %}{% endblock %}|{% include \"partials/footer.html\" %}>", null);
    try eng.addTemplate("single.html", "{% extends \"baseof.html\" %}{% block main %}page{% endblock %}", null);
    try eng.addTemplate("partials/footer.html", "footer", null);
    try eng.addTemplate("partials/footer.de.html", "Fußzeile", null);

    const render = struct {
        fn run(engine: *const Engine, allocator: std.mem.Allocator, lang: []const u8) ![]u8 {
            var site = Value.emptyMap();
            try site.put(allocator, "language", .{ .string = lang });
            var ctx = Value.emptyMap();
            try ctx.put(allocator, "site", site);
            return engine.render(allocator, "single.html", ctx, null);
        }
    }.run;
    try std.testing.expectEqualStrings("[page|footer]", try render(&eng, a, "en"));
    try std.testing.expectEqualStrings("<page|footer>", try render(&eng, a, "fr"));
    try std.testing.expectEqualStrings("[page|Fußzeile]", try render(&eng, a, "de"));
}
