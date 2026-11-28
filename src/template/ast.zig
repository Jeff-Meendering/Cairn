const std = @import("std");

pub const Template = struct {
    name: []const u8,
    extends: ?[]const u8 = null,
    nodes: []const Node,
    blocks: std.StringArrayHashMapUnmanaged([]const Node),
    macros: []const Macro = &.{},
};

/// `{% macro name(a, b="default") %}...{% endmacro %}`: a reusable fragment
/// callable from any template as `{{ name(x, b=y) }}`.
pub const Macro = struct {
    name: []const u8,
    params: []const Param,
    body: []const Node,
    line: usize,
    col: usize,

    pub const Param = struct {
        name: []const u8,
        default: ?*const Expr,
    };
};

pub const Node = struct {
    line: usize,
    col: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        text: []const u8,
        output: *const Expr,
        if_stmt: IfStmt,
        for_stmt: ForStmt,
        block_stmt: BlockStmt,
        include_stmt: IncludeStmt,
        set_stmt: SetStmt,
    };
};

pub const IfBranch = struct {
    cond: *const Expr,
    body: []const Node,
};

pub const IfStmt = struct {
    branches: []const IfBranch,
    else_body: []const Node,
};

pub const ForStmt = struct {
    key_var: ?[]const u8, // for k, v in map
    val_var: []const u8,
    iter: *const Expr,
    body: []const Node,
    else_body: []const Node,
};

pub const BlockStmt = struct {
    name: []const u8,
    body: []const Node,
};

pub const IncludeBinding = struct {
    name: []const u8,
    expr: *const Expr,
};

pub const IncludeStmt = struct {
    template_expr: *const Expr,
    bindings: []const IncludeBinding,
};

pub const SetStmt = struct {
    name: []const u8,
    expr: *const Expr,
};

pub const UnaryOp = enum {
    not_op,
    neg,
};

pub const BinaryOp = enum {
    or_op,
    and_op,
    eq,
    neq,
    lt,
    lte,
    gt,
    gte,
    in_op,
    not_in_op,
    add,
    sub,
    concat,
    mul,
    div,
    mod,
};

pub const Arg = struct {
    name: ?[]const u8 = null, // keyword arg if non-null
    expr: *const Expr,
};

pub const Expr = struct {
    line: usize,
    col: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        null_lit,
        bool_lit: bool,
        int_lit: i64,
        float_lit: f64,
        string_lit: []const u8,
        list_lit: []const *const Expr,
        ident: []const u8,
        field: struct {
            object: *const Expr,
            name: []const u8,
        },
        index: struct {
            object: *const Expr,
            index: *const Expr,
        },
        unary: struct {
            op: UnaryOp,
            operand: *const Expr,
        },
        binary: struct {
            op: BinaryOp,
            left: *const Expr,
            right: *const Expr,
        },
        filter: struct {
            input: *const Expr,
            name: []const u8,
            args: []const Arg,
        },
        call: struct {
            name: []const u8,
            args: []const Arg,
        },
        /// `value if cond else otherwise`
        ternary: struct {
            cond: *const Expr,
            then: *const Expr,
            otherwise: ?*const Expr,
        },
        /// `value is [not] name` (defined, none, empty, string, number, list, map, odd, even)
        test_op: struct {
            operand: *const Expr,
            name: []const u8,
            negated: bool,
        },
    };
};
