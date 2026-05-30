//! Starlark evaluator (Phase 1, §5) — a tree-walking interpreter over the parser
//! AST, with the value model and a core builtin set.
//!
//! Scope of this first cut: the full expression/statement language (operators,
//! indexing/slicing, comprehensions, conditional expr, lambda; assignment with
//! tuple unpacking and augmentation; if/for/return/break/continue; def with
//! positional/keyword/`*args`/`**kwargs` binding) plus a core builtin/method
//! library. Recursion is rejected (per §5) via a call-stack guard. `load()` is
//! not yet resolved (errors). Values live in the evaluator's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");

pub const Error = error{ StarlarkError, Recursion } || Allocator.Error;

pub const Value = union(enum) {
    none,
    bool: bool,
    int: i64,
    string: []const u8, // decoded, arena-owned
    list: *List,
    dict: *Dict,
    tuple: []Value,
    function: *Function,
    builtin: *const Builtin,
    /// A record with named fields and dot access (Bazel `struct()`, providers,
    /// `ctx`, attribute schemas — all share this shape).
    strukt: *Struct,

    pub fn truthy(v: Value) bool {
        return switch (v) {
            .none => false,
            .bool => |b| b,
            .int => |i| i != 0,
            .string => |s| s.len != 0,
            .list => |l| l.items.items.len != 0,
            .dict => |d| d.entries.items.len != 0,
            .tuple => |t| t.len != 0,
            .function, .builtin, .strukt => true,
        };
    }

    pub fn typeName(v: Value) []const u8 {
        return switch (v) {
            .none => "NoneType",
            .bool => "bool",
            .int => "int",
            .string => "string",
            .list => "list",
            .dict => "dict",
            .tuple => "tuple",
            .function, .builtin => "function",
            .strukt => |s| s.type_name,
        };
    }
};

pub const NamedValue = struct { name: []const u8, value: Value };

pub const Struct = struct {
    fields: []NamedValue, // arena-owned
    /// "struct", or a provider name (so `type()` and repr distinguish providers).
    type_name: []const u8 = "struct",

    pub fn get(self: *const Struct, name: []const u8) ?Value {
        for (self.fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }
};

pub const List = struct { items: std.ArrayListUnmanaged(Value) = .empty };
pub const Entry = struct { key: Value, value: Value };
pub const Dict = struct {
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    fn find(d: *Dict, key: Value) ?usize {
        for (d.entries.items, 0..) |e, i| if (valueEq(e.key, key)) return i;
        return null;
    }
    pub fn put(d: *Dict, gpa: Allocator, key: Value, value: Value) !void {
        if (d.find(key)) |i| {
            d.entries.items[i].value = value;
        } else {
            try d.entries.append(gpa, .{ .key = key, .value = value });
        }
    }
};

pub const Function = struct {
    name: []const u8,
    params: []const ast.Param,
    body: []const ast.Stmt, // for def
    lambda_body: ?*const ast.Expr = null, // for lambda
    closure: *Env,
};

pub const KwArg = struct { name: []const u8, value: Value };
pub const Builtin = struct {
    name: []const u8,
    func: *const fn (ev: *Evaluator, self: *const Builtin, args: []const Value, kwargs: []const KwArg) Error!Value,
    /// Opaque context for closure-like builtins (e.g. a rule's definition).
    data: ?*anyopaque = null,
};

pub const Env = struct {
    vars: std.StringHashMapUnmanaged(Value) = .empty,
    parent: ?*Env = null,

    pub fn get(self: *Env, name: []const u8) ?Value {
        var e: ?*Env = self;
        while (e) |env| : (e = env.parent) {
            if (env.vars.get(name)) |v| return v;
        }
        return null;
    }
    pub fn set(self: *Env, gpa: Allocator, name: []const u8, v: Value) !void {
        try self.vars.put(gpa, name, v);
    }
};

/// Control-flow result of executing a statement.
const Flow = union(enum) { normal, brk, cont, ret: Value };

pub const Evaluator = struct {
    arena: Allocator,
    globals: *Env,
    depth: u32 = 0,
    /// Functions currently on the call stack (recursion is disallowed).
    active: std.ArrayListUnmanaged(*Function) = .empty,
    err_msg: []const u8 = "",
    /// Captured `print` output.
    output: std.ArrayListUnmanaged(u8) = .empty,
    /// `load()` resolution hook: given a module string, returns the loaded
    /// module's global environment. Set by the rule layer; null → load() errors.
    load_ctx: ?*anyopaque = null,
    load_fn: ?*const fn (ctx: ?*anyopaque, ev: *Evaluator, module: []const u8) Error!*Env = null,

    const max_depth = 256;

    pub fn init(arena: Allocator) !*Evaluator {
        const ev = try arena.create(Evaluator);
        const g = try arena.create(Env);
        g.* = .{};
        ev.* = .{ .arena = arena, .globals = g };
        try registerBuiltins(ev);
        return ev;
    }

    pub fn fail(self: *Evaluator, msg: []const u8) Error {
        self.err_msg = msg;
        return error.StarlarkError;
    }

    pub fn newList(self: *Evaluator) !*List {
        const l = try self.arena.create(List);
        l.* = .{};
        return l;
    }
    pub fn newDict(self: *Evaluator) !*Dict {
        const d = try self.arena.create(Dict);
        d.* = .{};
        return d;
    }

    /// Build a struct value (caller owns `fields`, which must outlive it — pass
    /// arena-allocated). Used by the rule layer for ctx, providers, attr specs.
    pub fn makeStruct(self: *Evaluator, fields: []NamedValue, type_name: []const u8) !Value {
        const s = try self.arena.create(Struct);
        s.* = .{ .fields = fields, .type_name = type_name };
        return .{ .strukt = s };
    }

    /// Build a builtin value carrying optional closure context in `data`.
    pub fn makeBuiltin(
        self: *Evaluator,
        name: []const u8,
        func: *const fn (*Evaluator, *const Builtin, []const Value, []const KwArg) Error!Value,
        data: ?*anyopaque,
    ) !Value {
        const b = try self.arena.create(Builtin);
        b.* = .{ .name = name, .func = func, .data = data };
        return .{ .builtin = b };
    }

    pub fn bindGlobal(self: *Evaluator, name: []const u8, v: Value) !void {
        try self.globals.set(self.arena, name, v);
    }

    fn requireHashable(self: *Evaluator, v: Value) Error!void {
        if (!isHashable(v)) return self.fail("unhashable type used as a dict key");
    }

    /// Raise a Starlark error with a caller-formatted message (arena-owned).
    pub fn failFmt(self: *Evaluator, comptime fmt: []const u8, args: anytype) Error {
        self.err_msg = std.fmt.allocPrint(self.arena, fmt, args) catch "out of memory";
        return error.StarlarkError;
    }

    // --- top level ---

    /// Execute a module's top-level statements into the global environment.
    pub fn run(self: *Evaluator, module: []const ast.Stmt) Error!void {
        const flow = try self.execBlock(module, self.globals);
        if (flow != .normal) return self.fail("'return'/'break'/'continue' outside a function/loop");
    }

    // --- statements ---

    fn execBlock(self: *Evaluator, stmts: []const ast.Stmt, env: *Env) Error!Flow {
        for (stmts) |s| {
            const f = try self.execStmt(s, env);
            if (f != .normal) return f;
        }
        return .normal;
    }

    fn execStmt(self: *Evaluator, s: ast.Stmt, env: *Env) Error!Flow {
        switch (s) {
            .expr => |e| _ = try self.eval(e, env),
            .pass => {},
            .@"break" => return .brk,
            .@"continue" => return .cont,
            .@"return" => |maybe| {
                const v = if (maybe) |e| try self.eval(e, env) else Value.none;
                return Flow{ .ret = v };
            },
            .assign => |a| try self.execAssign(a.target, a.op, a.value, env),
            .def => |d| {
                const fnc = try self.arena.create(Function);
                fnc.* = .{ .name = d.name, .params = d.params, .body = d.body, .closure = env };
                try env.set(self.arena, d.name, .{ .function = fnc });
            },
            .@"if" => |iff| {
                for (iff.arms) |arm| {
                    if ((try self.eval(arm.cond, env)).truthy()) {
                        return self.execBlock(arm.body, env);
                    }
                }
                return self.execBlock(iff.else_body, env);
            },
            .@"for" => |loop| {
                const seq = try self.eval(loop.iter, env);
                const items = try self.iterate(seq);
                for (items) |item| {
                    try self.bind(loop.vars, item, env);
                    const f = try self.execBlock(loop.body, env);
                    switch (f) {
                        .normal, .cont => {},
                        .brk => break,
                        .ret => return f,
                    }
                }
            },
            .load => |ld| {
                const lf = self.load_fn orelse return self.fail("load() is not available in this context");
                const module = try self.decodeString(ld.module);
                const mod_env = try lf(self.load_ctx, self, module);
                for (ld.syms) |sym| {
                    const from = try self.loadSymName(sym.from);
                    const v = mod_env.get(from) orelse return self.failFmt("loaded module has no symbol '{s}'", .{from});
                    try env.set(self.arena, try self.loadSymName(sym.local), v);
                }
            },
        }
        return .normal;
    }

    fn execAssign(self: *Evaluator, target: *const ast.Expr, op: ast.AssignOp, value_expr: *const ast.Expr, env: *Env) Error!void {
        if (op == .assign) {
            const v = try self.eval(value_expr, env);
            try self.bind(target, v, env);
            return;
        }
        // Augmented assignment: target must be a simple lvalue we can read.
        const cur = try self.eval(target, env);
        const rhs = try self.eval(value_expr, env);
        // `list += iterable` mutates the list object in place (Starlark semantics:
        // every alias observes the change), rather than rebinding a fresh list.
        if (op == .add and cur == .list) {
            try cur.list.items.appendSlice(self.arena, try self.iterate(rhs));
            return;
        }
        const binop: ast.BinOp = switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .floordiv => .floordiv,
            .mod => .mod,
            .bit_or => .bit_or,
            .bit_and => .bit_and,
            .bit_xor => .bit_xor,
            .shl => .shl,
            .shr => .shr,
            .assign => unreachable,
        };
        const result = try self.applyBinary(binop, cur, rhs);
        try self.bind(target, result, env);
    }

    /// Bind a value to an assignment target (identifier, tuple/list unpack,
    /// index, or attribute).
    fn bind(self: *Evaluator, target: *const ast.Expr, v: Value, env: *Env) Error!void {
        switch (target.*) {
            .ident => |name| try env.set(self.arena, name, v),
            .tuple, .list => {
                const targets = switch (target.*) {
                    .tuple => |t| t,
                    .list => |l| l,
                    else => unreachable,
                };
                const items = try self.iterate(v);
                if (items.len != targets.len) return self.fail("unpacking count mismatch");
                for (targets, items) |t, item| try self.bind(t, item, env);
            },
            .index => |ix| {
                const container = try self.eval(ix.target, env);
                const key = try self.eval(ix.key, env);
                switch (container) {
                    .list => |l| {
                        const i = try self.listIndex(l, key);
                        l.items.items[i] = v;
                    },
                    .dict => |d| {
                        try self.requireHashable(key);
                        try d.put(self.arena, key, v);
                    },
                    else => return self.fail("cannot assign to index of this type"),
                }
            },
            else => return self.fail("invalid assignment target"),
        }
    }

    // --- expressions ---

    fn eval(self: *Evaluator, e: *const ast.Expr, env: *Env) Error!Value {
        switch (e.*) {
            .int => |raw| return .{ .int = try self.decodeInt(raw) },
            .string => |raw| return .{ .string = try self.decodeString(raw) },
            .bool => |b| return .{ .bool = b },
            .none => return .none,
            .ident => |name| return env.get(name) orelse self.failFmt("undefined name '{s}'", .{name}),
            .list => |elems| {
                const l = try self.newList();
                for (elems) |el| try l.items.append(self.arena, try self.eval(el, env));
                return .{ .list = l };
            },
            .tuple => |elems| {
                const items = try self.arena.alloc(Value, elems.len);
                for (elems, 0..) |el, i| items[i] = try self.eval(el, env);
                return .{ .tuple = items };
            },
            .dict => |entries| {
                const d = try self.newDict();
                for (entries) |entry| {
                    const k = try self.eval(entry.key, env);
                    try self.requireHashable(k);
                    const val = try self.eval(entry.value, env);
                    try d.put(self.arena, k, val);
                }
                return .{ .dict = d };
            },
            .unary => |u| return self.evalUnary(u.op, try self.eval(u.operand, env)),
            .binary => |b| return self.evalBinary(b.op, b.lhs, b.rhs, env),
            .if_expr => |ie| {
                return if ((try self.eval(ie.cond, env)).truthy())
                    self.eval(ie.body, env)
                else
                    self.eval(ie.else_branch, env);
            },
            .index => |ix| return self.evalIndex(try self.eval(ix.target, env), try self.eval(ix.key, env)),
            .slice => |sl| return self.evalSlice(sl, env),
            .dot => |d| {
                const target = try self.eval(d.target, env);
                if (target == .strukt) return target.strukt.get(d.name) orelse self.fail("struct has no such field");
                return self.fail("value has no attributes");
            },
            .call => |c| return self.evalCall(c, env),
            .list_comp => |lc| return self.evalListComp(lc, env),
            .dict_comp => |dc| return self.evalDictComp(dc, env),
            .lambda => |lm| {
                const fnc = try self.arena.create(Function);
                fnc.* = .{ .name = "lambda", .params = lm.params, .body = &.{}, .lambda_body = lm.body, .closure = env };
                return .{ .function = fnc };
            },
        }
    }

    fn evalUnary(self: *Evaluator, op: ast.UnOp, v: Value) Error!Value {
        return switch (op) {
            .not => .{ .bool = !v.truthy() },
            .neg => switch (v) {
                .int => |i| .{ .int = std.math.negate(i) catch return self.fail("integer overflow") },
                else => self.fail("unary '-' requires int"),
            },
            .pos => switch (v) {
                .int => v,
                else => self.fail("unary '+' requires int"),
            },
            .bit_not => switch (v) {
                .int => |i| .{ .int = ~i },
                else => self.fail("unary '~' requires int"),
            },
        };
    }

    fn evalBinary(self: *Evaluator, op: ast.BinOp, lhs: *const ast.Expr, rhs: *const ast.Expr, env: *Env) Error!Value {
        // Short-circuiting logical operators.
        switch (op) {
            .@"and" => {
                const l = try self.eval(lhs, env);
                return if (!l.truthy()) l else self.eval(rhs, env);
            },
            .@"or" => {
                const l = try self.eval(lhs, env);
                return if (l.truthy()) l else self.eval(rhs, env);
            },
            else => {},
        }
        return self.applyBinary(op, try self.eval(lhs, env), try self.eval(rhs, env));
    }

    fn applyBinary(self: *Evaluator, op: ast.BinOp, l: Value, r: Value) Error!Value {
        switch (op) {
            .eq => return .{ .bool = valueEq(l, r) },
            .ne => return .{ .bool = !valueEq(l, r) },
            .lt, .gt, .le, .ge => return self.compare(op, l, r),
            .in => return .{ .bool = try self.contains(r, l) },
            .not_in => return .{ .bool = !try self.contains(r, l) },
            .add => return self.add(l, r),
            .mul => return self.mul(l, r),
            .mod => if (l == .string) return self.stringFormat(l.string, r),
            .bit_or => if (l == .dict and r == .dict) return self.dictUnion(l.dict, r.dict),
            else => {},
        }
        // Remaining: arithmetic/bitwise requiring two ints.
        if (l != .int or r != .int) return self.fail("operator requires int operands");
        const a = l.int;
        const b = r.int;
        return switch (op) {
            .sub => .{ .int = std.math.sub(i64, a, b) catch return self.fail("integer overflow") },
            .div, .floordiv => if (b == 0) self.fail("division by zero") else .{ .int = @divFloor(a, b) },
            .mod => if (b == 0) self.fail("modulo by zero") else .{ .int = @mod(a, b) },
            .bit_or => .{ .int = a | b },
            .bit_and => .{ .int = a & b },
            .bit_xor => .{ .int = a ^ b },
            .shl, .shr => blk: {
                if (b < 0) return self.fail("negative shift count");
                const amt: u64 = @intCast(b);
                break :blk .{ .int = if (op == .shl) std.math.shl(i64, a, amt) else std.math.shr(i64, a, amt) };
            },
            else => unreachable,
        };
    }

    /// `"fmt" % args` — Starlark `%`-formatting. `args` is a tuple (multiple) or a
    /// single value. Verbs: %s (str), %r (repr), %d (int), %x/%o (int hex/oct),
    /// %% (literal). Errors if the arg count doesn't match the verb count.
    fn stringFormat(self: *Evaluator, fmt: []const u8, args_val: Value) Error!Value {
        const args: []const Value = switch (args_val) {
            .tuple => |t| t,
            else => (&args_val)[0..1],
        };
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        var ai: usize = 0;
        var i: usize = 0;
        while (i < fmt.len) : (i += 1) {
            if (fmt[i] != '%') {
                try buf.append(self.arena, fmt[i]);
                continue;
            }
            i += 1;
            if (i >= fmt.len) return self.fail("incomplete format: trailing '%'");
            if (fmt[i] == '%') {
                try buf.append(self.arena, '%');
                continue;
            }
            if (ai >= args.len) return self.fail("not enough arguments for format string");
            const arg = args[ai];
            ai += 1;
            switch (fmt[i]) {
                's' => try buf.appendSlice(self.arena, try self.format(arg, false)),
                'r' => try buf.appendSlice(self.arena, try self.format(arg, true)),
                'd' => {
                    if (arg != .int) return self.fail("%d requires an int");
                    try buf.appendSlice(self.arena, try std.fmt.allocPrint(self.arena, "{d}", .{arg.int}));
                },
                'x' => {
                    if (arg != .int) return self.fail("%x requires an int");
                    try buf.appendSlice(self.arena, try std.fmt.allocPrint(self.arena, "{x}", .{arg.int}));
                },
                'o' => {
                    if (arg != .int) return self.fail("%o requires an int");
                    try buf.appendSlice(self.arena, try std.fmt.allocPrint(self.arena, "{o}", .{arg.int}));
                },
                else => return self.failFmt("unsupported format verb '%{c}'", .{fmt[i]}),
            }
        }
        if (ai != args.len) return self.fail("too many arguments for format string");
        return .{ .string = buf.items };
    }

    /// `"…{}…{0}…{name}…".format(args…, name=…)` — replacement fields are auto
    /// (`{}`), positional (`{0}`), or keyword (`{name}`); `{{`/`}}` are literals.
    fn strFormatMethod(self: *Evaluator, fmt: []const u8, args: []const Value, kw: []const KwArg) Error!Value {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        var auto: usize = 0;
        var used_auto = false;
        var used_manual = false;
        var i: usize = 0;
        while (i < fmt.len) {
            const c = fmt[i];
            if (c == '{') {
                if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                    try buf.append(self.arena, '{');
                    i += 2;
                    continue;
                }
                const rel = std.mem.indexOfScalar(u8, fmt[i + 1 ..], '}') orelse return self.fail("unmatched '{' in format string");
                const spec = fmt[i + 1 .. i + 1 + rel];
                const v = blk: {
                    if (spec.len == 0) {
                        // Starlark forbids mixing automatic ({}) and manual ({0}) numbering.
                        used_auto = true;
                        if (used_manual) return self.fail("format(): cannot switch between automatic and manual field numbering");
                        if (auto >= args.len) return self.fail("format(): not enough positional arguments");
                        defer auto += 1;
                        break :blk args[auto];
                    }
                    if (allDigits(spec)) {
                        used_manual = true;
                        if (used_auto) return self.fail("format(): cannot switch between automatic and manual field numbering");
                        const idx = std.fmt.parseInt(usize, spec, 10) catch return self.fail("format(): bad field index");
                        if (idx >= args.len) return self.fail("format(): field index out of range");
                        break :blk args[idx];
                    }
                    for (kw) |k| if (std.mem.eql(u8, k.name, spec)) break :blk k.value;
                    return self.failFmt("format(): no argument named '{s}'", .{spec});
                };
                try buf.appendSlice(self.arena, try self.format(v, false));
                i += 1 + rel + 1;
            } else if (c == '}') {
                if (i + 1 < fmt.len and fmt[i + 1] == '}') {
                    try buf.append(self.arena, '}');
                    i += 2;
                    continue;
                }
                return self.fail("single '}' in format string");
            } else {
                try buf.append(self.arena, c);
                i += 1;
            }
        }
        return .{ .string = buf.items };
    }

    /// `a | b` for dicts (Starlark/PEP-584): a new dict with a's entries then b's
    /// (b wins on conflicts).
    fn dictUnion(self: *Evaluator, l: *Dict, r: *Dict) Error!Value {
        const out = try self.newDict();
        for (l.entries.items) |e| try out.put(self.arena, e.key, e.value);
        for (r.entries.items) |e| try out.put(self.arena, e.key, e.value);
        return .{ .dict = out };
    }

    fn add(self: *Evaluator, l: Value, r: Value) Error!Value {
        if (l == .int and r == .int) return .{ .int = std.math.add(i64, l.int, r.int) catch return self.fail("integer overflow") };
        if (l == .string and r == .string) {
            return .{ .string = try std.mem.concat(self.arena, u8, &.{ l.string, r.string }) };
        }
        if (l == .list and r == .list) {
            const out = try self.newList();
            try out.items.appendSlice(self.arena, l.list.items.items);
            try out.items.appendSlice(self.arena, r.list.items.items);
            return .{ .list = out };
        }
        if (l == .tuple and r == .tuple) {
            return .{ .tuple = try std.mem.concat(self.arena, Value, &.{ l.tuple, r.tuple }) };
        }
        return self.fail("unsupported operands for '+'");
    }

    fn mul(self: *Evaluator, l: Value, r: Value) Error!Value {
        if (l == .int and r == .int) return .{ .int = std.math.mul(i64, l.int, r.int) catch return self.fail("integer overflow") };
        // string * int, list * int (repetition)
        const seq, const n = if (l == .int) .{ r, l.int } else .{ l, if (r == .int) r.int else return self.fail("unsupported operands for '*'") };
        if (n <= 0) return switch (seq) {
            .string => .{ .string = "" },
            .list => .{ .list = try self.newList() },
            else => self.fail("unsupported operands for '*'"),
        };
        const max_repeat = 256 * 1024 * 1024; // cap result size (overflow + OOM guard)
        const count: usize = @intCast(n);
        switch (seq) {
            .string => |s| {
                const total = std.math.mul(usize, s.len, count) catch return self.fail("string repetition too large");
                if (total > max_repeat) return self.fail("string repetition too large");
                var buf = try self.arena.alloc(u8, total);
                var i: usize = 0;
                while (i < count) : (i += 1) @memcpy(buf[i * s.len ..][0..s.len], s);
                return .{ .string = buf };
            },
            .list => |src| {
                const total = std.math.mul(usize, src.items.items.len, count) catch return self.fail("list repetition too large");
                if (total > max_repeat) return self.fail("list repetition too large");
                const out = try self.newList();
                var i: usize = 0;
                while (i < count) : (i += 1) try out.items.appendSlice(self.arena, src.items.items);
                return .{ .list = out };
            },
            else => return self.fail("unsupported operands for '*'"),
        }
    }

    fn compare(self: *Evaluator, op: ast.BinOp, l: Value, r: Value) Error!Value {
        const ord = try self.orderValues(l, r);
        return .{ .bool = switch (op) {
            .lt => ord < 0,
            .gt => ord > 0,
            .le => ord <= 0,
            .ge => ord >= 0,
            else => unreachable,
        } };
    }

    /// Total order for `<`/`>`/etc: ints, strings, and (lexicographically)
    /// lists and tuples. Cross-type comparison is an error (matching Starlark).
    fn orderValues(self: *Evaluator, l: Value, r: Value) Error!i8 {
        if (l == .int and r == .int) return if (l.int < r.int) -1 else if (l.int > r.int) @as(i8, 1) else 0;
        if (l == .string and r == .string) return switch (std.mem.order(u8, l.string, r.string)) {
            .lt => -1,
            .gt => 1,
            .eq => 0,
        };
        if (l == .list and r == .list) return self.orderSeq(l.list.items.items, r.list.items.items);
        if (l == .tuple and r == .tuple) return self.orderSeq(l.tuple, r.tuple);
        return self.fail("operands are not comparable");
    }
    fn orderSeq(self: *Evaluator, x: []const Value, y: []const Value) Error!i8 {
        const n = @min(x.len, y.len);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const c = try self.orderValues(x[i], y[i]);
            if (c != 0) return c;
        }
        return if (x.len < y.len) -1 else if (x.len > y.len) @as(i8, 1) else 0;
    }

    fn contains(self: *Evaluator, container: Value, needle: Value) Error!bool {
        switch (container) {
            .list => |l| {
                for (l.items.items) |it| if (valueEq(it, needle)) return true;
                return false;
            },
            .tuple => |t| {
                for (t) |it| if (valueEq(it, needle)) return true;
                return false;
            },
            .dict => |d| {
                try self.requireHashable(needle);
                return d.find(needle) != null;
            },
            .string => |s| {
                if (needle != .string) return self.fail("'in <string>' requires a string");
                return std.mem.indexOf(u8, s, needle.string) != null;
            },
            else => return self.fail("argument of 'in' is not iterable"),
        }
    }

    fn evalIndex(self: *Evaluator, container: Value, key: Value) Error!Value {
        switch (container) {
            .list => |l| return l.items.items[try self.listIndex(l, key)],
            .tuple => |t| {
                const i = try self.seqIndex(t.len, key);
                return t[i];
            },
            .string => |s| {
                const i = try self.seqIndex(s.len, key);
                return .{ .string = try self.arena.dupe(u8, s[i .. i + 1]) };
            },
            .dict => |d| {
                try self.requireHashable(key);
                const idx = d.find(key) orelse return self.fail("key not found");
                return d.entries.items[idx].value;
            },
            else => return self.fail("value is not indexable"),
        }
    }

    fn listIndex(self: *Evaluator, l: *List, key: Value) Error!usize {
        return self.seqIndex(l.items.items.len, key);
    }
    fn seqIndex(self: *Evaluator, len: usize, key: Value) Error!usize {
        if (key != .int) return self.fail("index must be an int");
        var i = key.int;
        if (i < 0) i += @intCast(len);
        if (i < 0 or i >= @as(i64, @intCast(len))) return self.fail("index out of range");
        return @intCast(i);
    }

    /// Evaluate a slice bound, requiring an int (a non-int like `a[True:]` would
    /// otherwise read a wrong union field — a crash in debug, garbage in release).
    fn sliceBound(self: *Evaluator, e: *const ast.Expr, env: *Env) Error!i64 {
        return switch (try self.eval(e, env)) {
            .int => |i| i,
            else => self.fail("slice index must be an int"),
        };
    }

    fn evalSlice(self: *Evaluator, sl: anytype, env: *Env) Error!Value {
        const target = try self.eval(sl.target, env);
        const len: i64 = switch (target) {
            .string => |s| @intCast(s.len),
            .list => |l| @intCast(l.items.items.len),
            .tuple => |t| @intCast(t.len),
            else => return self.fail("value is not sliceable"),
        };
        const step: i64 = if (sl.step) |e| try self.sliceBound(e, env) else 1;
        if (step == 0) return self.fail("slice step cannot be zero");

        // Python/Starlark slice clamping: the valid index window differs by step
        // sign (a negative step walks down to index 0, so its floor is -1).
        const lower: i64 = if (step > 0) 0 else -1;
        const upper: i64 = if (step > 0) len else len - 1;
        const start: i64 = if (sl.lo) |e| blk: {
            var s = try self.sliceBound(e, env);
            if (s < 0) s += len;
            break :blk std.math.clamp(s, lower, upper);
        } else if (step > 0) lower else upper;
        const stop: i64 = if (sl.hi) |e| blk: {
            var s = try self.sliceBound(e, env);
            if (s < 0) s += len;
            break :blk std.math.clamp(s, lower, upper);
        } else if (step > 0) upper else lower;

        // Selected indices, in order — each is in [0, len) by construction.
        var idx: std.ArrayListUnmanaged(usize) = .empty;
        var i = start;
        while (if (step > 0) i < stop else i > stop) : (i += step) {
            try idx.append(self.arena, @intCast(i));
        }

        switch (target) {
            .string => |s| {
                const out = try self.arena.alloc(u8, idx.items.len);
                for (idx.items, 0..) |j, k| out[k] = s[j];
                return .{ .string = out };
            },
            .list => |l| {
                const out = try self.newList();
                for (idx.items) |j| try out.items.append(self.arena, l.items.items[j]);
                return .{ .list = out };
            },
            .tuple => |t| {
                const out = try self.arena.alloc(Value, idx.items.len);
                for (idx.items, 0..) |j, k| out[k] = t[j];
                return .{ .tuple = out };
            },
            else => unreachable,
        }
    }

    fn iterate(self: *Evaluator, v: Value) Error![]Value {
        switch (v) {
            .list => |l| return l.items.items,
            .tuple => |t| return t,
            .dict => |d| {
                const keys = try self.arena.alloc(Value, d.entries.items.len);
                for (d.entries.items, 0..) |e, i| keys[i] = e.key;
                return keys;
            },
            .string => |s| {
                const chars = try self.arena.alloc(Value, s.len);
                for (s, 0..) |_, i| chars[i] = .{ .string = try self.arena.dupe(u8, s[i .. i + 1]) };
                return chars;
            },
            else => return self.fail("value is not iterable"),
        }
    }

    // --- calls ---

    fn evalCall(self: *Evaluator, c: anytype, env: *Env) Error!Value {
        // Method call: `target.name(args)`.
        if (c.callee.* == .dot) {
            const recv = try self.eval(c.callee.dot.target, env);
            const args = try self.evalArgs(c.args, env);
            return callMethod(self, recv, c.callee.dot.name, args.pos.items, args.kw.items);
        }
        const callee = try self.eval(c.callee, env);
        const args = try self.evalArgs(c.args, env);
        return self.callValue(callee, args.pos.items, args.kw.items);
    }

    const EvaledArgs = struct { pos: std.ArrayListUnmanaged(Value), kw: std.ArrayListUnmanaged(KwArg) };

    fn evalArgs(self: *Evaluator, arg_nodes: []const ast.Arg, env: *Env) Error!EvaledArgs {
        var pos: std.ArrayListUnmanaged(Value) = .empty;
        var kw: std.ArrayListUnmanaged(KwArg) = .empty;
        for (arg_nodes) |a| switch (a) {
            .positional => |e| try pos.append(self.arena, try self.eval(e, env)),
            .keyword => |k| try kw.append(self.arena, .{ .name = k.name, .value = try self.eval(k.value, env) }),
            .star => |e| {
                const items = try self.iterate(try self.eval(e, env));
                try pos.appendSlice(self.arena, items);
            },
            .double_star => |e| {
                const v = try self.eval(e, env);
                if (v != .dict) return self.fail("** argument must be a dict");
                for (v.dict.entries.items) |entry| {
                    if (entry.key != .string) return self.fail("** keys must be strings");
                    try kw.append(self.arena, .{ .name = entry.key.string, .value = entry.value });
                }
            },
        };
        return .{ .pos = pos, .kw = kw };
    }

    pub fn callValue(self: *Evaluator, callee: Value, pos: []const Value, kw: []const KwArg) Error!Value {
        switch (callee) {
            .builtin => |b| return b.func(self, b, pos, kw),
            .function => |f| return self.callFunction(f, pos, kw),
            else => return self.fail("value is not callable"),
        }
    }

    fn callFunction(self: *Evaluator, f: *Function, pos: []const Value, kw: []const KwArg) Error!Value {
        if (self.depth >= max_depth) return error.Recursion;
        for (self.active.items) |g| if (g == f) return self.fail("recursion is not allowed in Starlark");
        try self.active.append(self.arena, f);
        defer _ = self.active.pop();
        self.depth += 1;
        defer self.depth -= 1;

        const frame = try self.arena.create(Env);
        frame.* = .{ .parent = f.closure };
        try self.bindParams(f, pos, kw, frame);

        if (f.lambda_body) |body| return self.eval(body, frame);
        const flow = try self.execBlock(f.body, frame);
        return switch (flow) {
            .ret => |v| v,
            else => Value.none,
        };
    }

    fn bindParams(self: *Evaluator, f: *Function, pos: []const Value, kw: []const KwArg, frame: *Env) Error!void {
        var pi: usize = 0;
        var consumed_kw = try self.arena.alloc(bool, kw.len);
        @memset(consumed_kw, false);
        for (f.params) |p| switch (p) {
            .required, .optional => {
                const name = switch (p) {
                    .required => |n| n,
                    .optional => |o| o.name,
                    else => unreachable,
                };
                // keyword takes precedence, then positional, then default.
                var bound: ?Value = null;
                for (kw, 0..) |k, i| if (!consumed_kw[i] and std.mem.eql(u8, k.name, name)) {
                    bound = k.value;
                    consumed_kw[i] = true;
                    break;
                };
                if (bound == null and pi < pos.len) {
                    bound = pos[pi];
                    pi += 1;
                }
                if (bound == null) {
                    bound = switch (p) {
                        .optional => |o| try self.eval(o.default, frame),
                        else => return self.fail("missing required argument"),
                    };
                }
                try frame.set(self.arena, name, bound.?);
            },
            .args => |name| {
                const rest = try self.newList();
                while (pi < pos.len) : (pi += 1) try rest.items.append(self.arena, pos[pi]);
                if (name.len != 0) try frame.set(self.arena, name, .{ .list = rest });
            },
            .kwargs => |name| {
                const d = try self.newDict();
                for (kw, 0..) |k, i| if (!consumed_kw[i]) {
                    try d.put(self.arena, .{ .string = k.name }, k.value);
                    consumed_kw[i] = true;
                };
                try frame.set(self.arena, name, .{ .dict = d });
            },
        };
        if (pi < pos.len) return self.fail("too many positional arguments");
        for (consumed_kw) |c| if (!c) return self.fail("unexpected keyword argument");
    }

    // --- comprehensions ---

    fn evalListComp(self: *Evaluator, lc: anytype, env: *Env) Error!Value {
        const out = try self.newList();
        try self.runComp(lc.clauses, 0, env, struct {
            out: *List,
            elem: *const ast.Expr,
            fn emit(ctx: @This(), ev: *Evaluator, e: *Env) Error!void {
                try ctx.out.items.append(ev.arena, try ev.eval(ctx.elem, e));
            }
        }{ .out = out, .elem = lc.element });
        return .{ .list = out };
    }

    fn evalDictComp(self: *Evaluator, dc: anytype, env: *Env) Error!Value {
        const out = try self.newDict();
        try self.runComp(dc.clauses, 0, env, struct {
            out: *Dict,
            entry: ast.Entry,
            fn emit(ctx: @This(), ev: *Evaluator, e: *Env) Error!void {
                const k = try ev.eval(ctx.entry.key, e);
                const v = try ev.eval(ctx.entry.value, e);
                try ctx.out.put(ev.arena, k, v);
            }
        }{ .out = out, .entry = dc.entry });
        return .{ .dict = out };
    }

    /// Recursively process comprehension clauses, invoking `ctx.emit` at the leaf.
    fn runComp(self: *Evaluator, clauses: []const ast.CompClause, i: usize, env: *Env, ctx: anytype) Error!void {
        if (i == clauses.len) return ctx.emit(self, env);
        switch (clauses[i]) {
            .cond => |c| {
                if ((try self.eval(c, env)).truthy()) try self.runComp(clauses, i + 1, env, ctx);
            },
            .loop => |lp| {
                const items = try self.iterate(try self.eval(lp.iter, env));
                for (items) |item| {
                    const inner = try self.arena.create(Env);
                    inner.* = .{ .parent = env };
                    try self.bind(lp.vars, item, inner);
                    try self.runComp(clauses, i + 1, inner, ctx);
                }
            },
        }
    }

    // --- literal decoding ---

    fn decodeInt(self: *Evaluator, raw: []const u8) Error!i64 {
        const parsed = std.fmt.parseInt(i64, raw, 0) catch return self.fail("invalid integer literal");
        return parsed;
    }

    fn decodeString(self: *Evaluator, raw: []const u8) Error![]const u8 {
        var s = raw;
        var is_raw = false;
        if (s.len > 0 and (s[0] == 'r' or s[0] == 'R')) {
            is_raw = true;
            s = s[1..];
        }
        const quote = s[0];
        const triple = s.len >= 6 and s[1] == quote and s[2] == quote;
        const open: usize = if (triple) 3 else 1;
        const body = s[open .. s.len - open];
        if (is_raw) return self.arena.dupe(u8, body);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            if (body[i] != '\\') {
                try buf.append(self.arena, body[i]);
                continue;
            }
            i += 1;
            if (i >= body.len) break;
            switch (body[i]) {
                'n' => try buf.append(self.arena, '\n'),
                't' => try buf.append(self.arena, '\t'),
                'r' => try buf.append(self.arena, '\r'),
                '\\' => try buf.append(self.arena, '\\'),
                '\'' => try buf.append(self.arena, '\''),
                '"' => try buf.append(self.arena, '"'),
                '\n' => {}, // line continuation inside string
                'x' => {
                    const v = readHex(body, i + 1, 2) orelse return self.fail("invalid \\x escape (need 2 hex digits)");
                    try buf.append(self.arena, @intCast(v));
                    i += 2;
                },
                'u' => {
                    const v = readHex(body, i + 1, 4) orelse return self.fail("invalid \\u escape (need 4 hex digits)");
                    try self.appendCodepoint(&buf, v);
                    i += 4;
                },
                'U' => {
                    const v = readHex(body, i + 1, 8) orelse return self.fail("invalid \\U escape (need 8 hex digits)");
                    try self.appendCodepoint(&buf, v);
                    i += 8;
                },
                '0'...'7' => {
                    // Octal escape: up to 3 octal digits, starting at this char.
                    var val: u16 = 0;
                    var k: usize = 0;
                    while (k < 3 and i + k < body.len and body[i + k] >= '0' and body[i + k] <= '7') : (k += 1)
                        val = val * 8 + (body[i + k] - '0');
                    if (val > 255) return self.fail("octal escape out of range");
                    try buf.append(self.arena, @intCast(val));
                    i += k - 1; // the loop's `i += 1` consumes the last digit
                },
                else => |c| {
                    try buf.append(self.arena, '\\');
                    try buf.append(self.arena, c);
                },
            }
        }
        return buf.items;
    }

    fn appendCodepoint(self: *Evaluator, buf: *std.ArrayListUnmanaged(u8), cp: u32) Error!void {
        if (cp > 0x10FFFF) return self.fail("unicode escape out of range");
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(cp), &tmp) catch return self.fail("invalid unicode codepoint");
        try buf.appendSlice(self.arena, tmp[0..n]);
    }

    /// A load symbol is either a string literal (positional, e.g. `"foo"`) or a
    /// bare identifier (the alias in `bar = "foo"`). Decode the former; pass the
    /// latter through.
    fn loadSymName(self: *Evaluator, raw: []const u8) Error![]const u8 {
        if (raw.len == 0) return raw;
        const c = raw[0];
        const is_str = c == '"' or c == '\'' or
            ((c == 'r' or c == 'R') and raw.len > 1 and (raw[1] == '"' or raw[1] == '\''));
        return if (is_str) self.decodeString(raw) else raw;
    }

    // --- str/repr ---

    pub fn toStr(self: *Evaluator, v: Value) Error![]const u8 {
        return self.format(v, false);
    }
    fn format(self: *Evaluator, v: Value, quote_strings: bool) Error![]const u8 {
        return switch (v) {
            .none => "None",
            .bool => |b| if (b) "True" else "False",
            .int => |i| try std.fmt.allocPrint(self.arena, "{d}", .{i}),
            .string => |s| if (quote_strings) try std.fmt.allocPrint(self.arena, "\"{s}\"", .{s}) else s,
            .list => |l| try self.formatSeq("[", "]", l.items.items),
            .tuple => |t| try self.formatSeq("(", ")", t),
            .dict => |d| blk: {
                var buf: std.ArrayListUnmanaged(u8) = .empty;
                try buf.appendSlice(self.arena, "{");
                for (d.entries.items, 0..) |e, i| {
                    if (i != 0) try buf.appendSlice(self.arena, ", ");
                    try buf.appendSlice(self.arena, try self.format(e.key, true));
                    try buf.appendSlice(self.arena, ": ");
                    try buf.appendSlice(self.arena, try self.format(e.value, true));
                }
                try buf.appendSlice(self.arena, "}");
                break :blk buf.items;
            },
            .function => |f| try std.fmt.allocPrint(self.arena, "<function {s}>", .{f.name}),
            .builtin => |b| try std.fmt.allocPrint(self.arena, "<builtin {s}>", .{b.name}),
            .strukt => |s| blk: {
                var buf: std.ArrayListUnmanaged(u8) = .empty;
                try buf.appendSlice(self.arena, s.type_name);
                try buf.append(self.arena, '(');
                for (s.fields, 0..) |f, i| {
                    if (i != 0) try buf.appendSlice(self.arena, ", ");
                    try buf.appendSlice(self.arena, f.name);
                    try buf.appendSlice(self.arena, " = ");
                    try buf.appendSlice(self.arena, try self.format(f.value, true));
                }
                try buf.append(self.arena, ')');
                break :blk buf.items;
            },
        };
    }
    fn formatSeq(self: *Evaluator, open: []const u8, close: []const u8, items: []const Value) Error![]const u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        try buf.appendSlice(self.arena, open);
        for (items, 0..) |it, i| {
            if (i != 0) try buf.appendSlice(self.arena, ", ");
            try buf.appendSlice(self.arena, try self.format(it, true));
        }
        try buf.appendSlice(self.arena, close);
        return buf.items;
    }
};

// --- value equality (free function: used by Dict) ---

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (ch < '0' or ch > '9') return false;
    return true;
}

/// Parse exactly `n` hex digits of `body` starting at `start`; null if there
/// aren't `n` digits or one isn't hex.
fn readHex(body: []const u8, start: usize, n: usize) ?u32 {
    if (start + n > body.len) return null;
    var v: u32 = 0;
    for (body[start .. start + n]) |ch| {
        const d = std.fmt.charToDigit(ch, 16) catch return null;
        v = v * 16 + d;
    }
    return v;
}

fn valueEq(a: Value, b: Value) bool {
    if (@as(std.meta.Tag(Value), a) != @as(std.meta.Tag(Value), b)) {
        // int/bool are distinct types in Starlark; no cross-type equality here.
        return false;
    }
    return switch (a) {
        .none => true,
        .bool => a.bool == b.bool,
        .int => a.int == b.int,
        .string => std.mem.eql(u8, a.string, b.string),
        .list => a.list == b.list,
        .dict => a.dict == b.dict,
        .function => a.function == b.function,
        .builtin => a.builtin == b.builtin,
        .strukt => a.strukt == b.strukt,
        .tuple => {
            if (a.tuple.len != b.tuple.len) return false;
            for (a.tuple, b.tuple) |x, y| if (!valueEq(x, y)) return false;
            return true;
        },
    };
}

/// Starlark dict keys must be hashable: lists and dicts (and tuples containing
/// them) are not.
fn isHashable(v: Value) bool {
    return switch (v) {
        .list, .dict => false,
        .tuple => |t| {
            for (t) |it| if (!isHashable(it)) return false;
            return true;
        },
        else => true,
    };
}

// === builtins & methods ===

fn registerBuiltins(ev: *Evaluator) Error!void {
    const list = [_]Builtin{
        .{ .name = "len", .func = bi_len },
        .{ .name = "range", .func = bi_range },
        .{ .name = "str", .func = bi_str },
        .{ .name = "repr", .func = bi_repr },
        .{ .name = "type", .func = bi_type },
        .{ .name = "bool", .func = bi_bool },
        .{ .name = "int", .func = bi_int },
        .{ .name = "fail", .func = bi_fail },
        .{ .name = "print", .func = bi_print },
        .{ .name = "sorted", .func = bi_sorted },
    };
    for (list) |b| {
        const slot = try ev.arena.create(Builtin);
        slot.* = b;
        try ev.globals.set(ev.arena, b.name, .{ .builtin = slot });
    }
}

fn arg1(ev: *Evaluator, args: []const Value) Error!Value {
    if (args.len != 1) return ev.fail("expected exactly one argument");
    return args[0];
}

fn bi_len(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    const v = try arg1(ev, args);
    return .{ .int = switch (v) {
        .string => |s| @intCast(s.len),
        .list => |l| @intCast(l.items.items.len),
        .tuple => |t| @intCast(t.len),
        .dict => |d| @intCast(d.entries.items.len),
        else => return ev.fail("len() on a value with no length"),
    } };
}

fn bi_range(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    var start: i64 = 0;
    var stop: i64 = 0;
    var step: i64 = 1;
    switch (args.len) {
        1 => stop = (try expectInt(ev, args[0])),
        2 => {
            start = try expectInt(ev, args[0]);
            stop = try expectInt(ev, args[1]);
        },
        3 => {
            start = try expectInt(ev, args[0]);
            stop = try expectInt(ev, args[1]);
            step = try expectInt(ev, args[2]);
        },
        else => return ev.fail("range() takes 1-3 arguments"),
    }
    if (step == 0) return ev.fail("range() step must not be zero");
    const out = try ev.newList();
    var i = start;
    while ((step > 0 and i < stop) or (step < 0 and i > stop)) : (i += step) {
        try out.items.append(ev.arena, .{ .int = i });
    }
    return .{ .list = out };
}

fn bi_str(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    return .{ .string = try ev.toStr(try arg1(ev, args)) };
}
fn bi_repr(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    return .{ .string = try ev.format(try arg1(ev, args), true) };
}
fn bi_type(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    return .{ .string = (try arg1(ev, args)).typeName() };
}
fn bi_bool(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    return .{ .bool = (try arg1(ev, args)).truthy() };
}
fn bi_int(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    const v = try arg1(ev, args);
    return switch (v) {
        .int => v,
        .bool => |b| .{ .int = if (b) 1 else 0 },
        .string => |s| .{ .int = std.fmt.parseInt(i64, s, 0) catch return ev.fail("int(): invalid literal") },
        else => ev.fail("int() argument must be int, bool, or string"),
    };
}
fn bi_fail(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (args, 0..) |a, i| {
        if (i != 0) try buf.append(ev.arena, ' ');
        try buf.appendSlice(ev.arena, try ev.toStr(a));
    }
    ev.err_msg = buf.items;
    return error.StarlarkError;
}
fn bi_print(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    for (args, 0..) |a, i| {
        if (i != 0) try ev.output.append(ev.arena, ' ');
        try ev.output.appendSlice(ev.arena, try ev.toStr(a));
    }
    try ev.output.append(ev.arena, '\n');
    return .none;
}
fn bi_sorted(ev: *Evaluator, _: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    const items = try ev.iterate(try arg1(ev, args));
    const out = try ev.newList();
    try out.items.appendSlice(ev.arena, items);
    std.mem.sort(Value, out.items.items, ev, lessThan);
    return .{ .list = out };
}
fn lessThan(ev: *Evaluator, a: Value, b: Value) bool {
    const r = ev.compare(.lt, a, b) catch return false;
    return r.bool;
}

fn expectInt(ev: *Evaluator, v: Value) Error!i64 {
    if (v != .int) return ev.fail("expected an int");
    return v.int;
}

fn callMethod(ev: *Evaluator, recv: Value, name: []const u8, args: []const Value, kw: []const KwArg) Error!Value {
    switch (recv) {
        .list => |l| {
            if (std.mem.eql(u8, name, "append")) {
                try l.items.append(ev.arena, try arg1(ev, args));
                return .none;
            }
            if (std.mem.eql(u8, name, "extend")) {
                try l.items.appendSlice(ev.arena, try ev.iterate(try arg1(ev, args)));
                return .none;
            }
        },
        .dict => |d| {
            if (std.mem.eql(u8, name, "get")) {
                if (args.len < 1) return ev.fail("get() needs a key");
                if (d.find(args[0])) |i| return d.entries.items[i].value;
                return if (args.len >= 2) args[1] else .none;
            }
            if (std.mem.eql(u8, name, "keys")) {
                const out = try ev.newList();
                for (d.entries.items) |e| try out.items.append(ev.arena, e.key);
                return .{ .list = out };
            }
            if (std.mem.eql(u8, name, "values")) {
                const out = try ev.newList();
                for (d.entries.items) |e| try out.items.append(ev.arena, e.value);
                return .{ .list = out };
            }
            if (std.mem.eql(u8, name, "items")) {
                const out = try ev.newList();
                for (d.entries.items) |e| {
                    const pair = try ev.arena.alloc(Value, 2);
                    pair[0] = e.key;
                    pair[1] = e.value;
                    try out.items.append(ev.arena, .{ .tuple = pair });
                }
                return .{ .list = out };
            }
        },
        .strukt => |s| {
            // A struct field that is callable acts as a method (e.g. ctx.actions.run).
            if (s.get(name)) |field| return ev.callValue(field, args, kw);
        },
        .string => |s| {
            if (std.mem.eql(u8, name, "upper") or std.mem.eql(u8, name, "lower")) {
                const buf = try ev.arena.dupe(u8, s);
                for (buf) |*ch| ch.* = if (name[0] == 'u') std.ascii.toUpper(ch.*) else std.ascii.toLower(ch.*);
                return .{ .string = buf };
            }
            if (std.mem.eql(u8, name, "startswith")) return .{ .bool = std.mem.startsWith(u8, s, (try arg1(ev, args)).string) };
            if (std.mem.eql(u8, name, "endswith")) return .{ .bool = std.mem.endsWith(u8, s, (try arg1(ev, args)).string) };
            if (std.mem.eql(u8, name, "join")) {
                const parts = try ev.iterate(try arg1(ev, args));
                var buf: std.ArrayListUnmanaged(u8) = .empty;
                for (parts, 0..) |p, i| {
                    if (i != 0) try buf.appendSlice(ev.arena, s);
                    if (p != .string) return ev.fail("join() requires string elements");
                    try buf.appendSlice(ev.arena, p.string);
                }
                return .{ .string = buf.items };
            }
            if (std.mem.eql(u8, name, "split")) {
                const sep = (try arg1(ev, args)).string;
                const out = try ev.newList();
                var it = std.mem.splitSequence(u8, s, sep);
                while (it.next()) |piece| try out.items.append(ev.arena, .{ .string = try ev.arena.dupe(u8, piece) });
                return .{ .list = out };
            }
            if (std.mem.eql(u8, name, "format")) return ev.strFormatMethod(s, args, kw);
        },
        else => {},
    }
    return ev.fail("no such method on this type");
}

// Tests live in eval_test.zig (driven through real Starlark source + the public
// Evaluator API). Pulled in here so they run as part of this module's tests.
test {
    _ = @import("eval_test.zig");
}
