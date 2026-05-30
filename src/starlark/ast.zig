//! Starlark AST (Phase 1, §5). Nodes are allocated in the parser's arena;
//! `*Expr`/`[]Stmt` etc. point into it, freed in one shot by `Parsed.deinit`.
//! Literal *values* are not decoded here — int/string nodes carry the raw source
//! slice and are decoded by the evaluator.

pub const UnOp = enum { neg, pos, bit_not, not };

pub const BinOp = enum {
    add,
    sub,
    mul,
    div,
    floordiv,
    mod,
    bit_or,
    bit_and,
    bit_xor,
    shl,
    shr,
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    in,
    not_in,
    @"and",
    @"or",
};

pub const AssignOp = enum {
    assign, // =
    add,
    sub,
    mul,
    div,
    floordiv,
    mod,
    bit_or,
    bit_and,
    bit_xor,
    shl,
    shr,
};

/// A function parameter (in a `def` or `lambda`).
pub const Param = union(enum) {
    required: []const u8,
    optional: struct { name: []const u8, default: *Expr },
    args: []const u8, // *args
    kwargs: []const u8, // **kwargs
};

/// A call argument.
pub const Arg = union(enum) {
    positional: *Expr,
    keyword: struct { name: []const u8, value: *Expr },
    star: *Expr, // *seq
    double_star: *Expr, // **mapping
};

pub const Entry = struct { key: *Expr, value: *Expr };

/// A clause in a comprehension: `for x in seq` or `if cond`.
pub const CompClause = union(enum) {
    loop: struct { vars: *Expr, iter: *Expr },
    cond: *Expr,
};

pub const Expr = union(enum) {
    int: []const u8, // raw literal (e.g. "0x1f")
    string: []const u8, // raw literal incl. quotes/prefix
    ident: []const u8,
    bool: bool,
    none,

    list: []*Expr,
    tuple: []*Expr,
    dict: []Entry,

    unary: struct { op: UnOp, operand: *Expr },
    binary: struct { op: BinOp, lhs: *Expr, rhs: *Expr },

    call: struct { callee: *Expr, args: []Arg },
    index: struct { target: *Expr, key: *Expr },
    slice: struct { target: *Expr, lo: ?*Expr, hi: ?*Expr, step: ?*Expr },
    dot: struct { target: *Expr, name: []const u8 },

    if_expr: struct { body: *Expr, cond: *Expr, else_branch: *Expr },
    list_comp: struct { element: *Expr, clauses: []CompClause },
    dict_comp: struct { entry: Entry, clauses: []CompClause },
    lambda: struct { params: []Param, body: *Expr },
};

pub const LoadSym = struct {
    /// Local name bound in this module.
    local: []const u8,
    /// Name exported by the loaded module.
    from: []const u8,
};

pub const IfArm = struct { cond: *Expr, body: []Stmt };

pub const Stmt = union(enum) {
    expr: *Expr,
    assign: struct { target: *Expr, op: AssignOp, value: *Expr },
    @"return": ?*Expr,
    pass,
    @"break",
    @"continue",
    load: struct { module: []const u8, syms: []LoadSym },
    def: struct { name: []const u8, params: []Param, body: []Stmt },
    @"if": struct { arms: []IfArm, else_body: []Stmt },
    @"for": struct { vars: *Expr, iter: *Expr, body: []Stmt },
};
