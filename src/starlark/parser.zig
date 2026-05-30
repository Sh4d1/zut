//! Starlark parser (Phase 1, §5). Recursive-descent over the token stream with
//! precedence-climbing expressions, producing the `ast` tree in an arena.
//!
//! Covers the BUILD/.bzl grammar subset: load, def, if/elif/else, for,
//! return/pass/break/continue, assignment (+ augmented), expression statements;
//! and expressions: literals, identifiers, calls (positional/keyword/*/**),
//! indexing & slicing, attribute access, lists/dicts/tuples, list/dict
//! comprehensions, lambda, the `x if c else y` conditional, and all unary/binary
//! operators with Starlark precedence.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lex = @import("lexer.zig");
const Token = lex.Token;
const Kind = lex.Kind;
const ast = @import("ast.zig");
const Expr = ast.Expr;
const Stmt = ast.Stmt;

pub const Error = error{ParseError} || Allocator.Error;

pub const Result = struct {
    err_msg: []const u8 = "",
    err_line: u32 = 0,
    err_col: u32 = 0,
};

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    module: []Stmt,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Parse `tokens` (from `lexer.tokenize`) into a module AST. On `error.ParseError`
/// the location/message is written to `out` if provided.
pub fn parse(gpa: Allocator, tokens: []const Token, out: ?*Result) Error!Parsed {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var p = Parser{ .toks = tokens, .arena = arena.allocator() };
    const module = p.parseModule() catch |e| {
        if (out) |o| {
            o.err_msg = p.err_msg;
            o.err_line = p.err_line;
            o.err_col = p.err_col;
        }
        return e;
    };
    return .{ .arena = arena, .module = module };
}

const Parser = struct {
    toks: []const Token,
    pos: usize = 0,
    arena: Allocator,
    /// When true, `in`/`not in` are not treated as comparison operators (used to
    /// parse `for`-loop targets, where `in` is the loop keyword).
    no_in: bool = false,
    /// Current nesting depth (expression operators/parens + statement suites).
    /// Bounds native recursion so a deeply nested input can't overflow the stack.
    depth: u32 = 0,
    err_msg: []const u8 = "",
    err_line: u32 = 0,
    err_col: u32 = 0,

    fn cur(self: *Parser) Token {
        return self.toks[self.pos];
    }
    fn kind(self: *Parser) Kind {
        return self.toks[self.pos].kind;
    }
    fn at(self: *Parser, k: Kind) bool {
        return self.kind() == k;
    }
    fn advance(self: *Parser) Token {
        const t = self.toks[self.pos];
        if (t.kind != .eof) self.pos += 1;
        return t;
    }
    fn accept(self: *Parser, k: Kind) bool {
        if (self.at(k)) {
            _ = self.advance();
            return true;
        }
        return false;
    }
    fn fail(self: *Parser, msg: []const u8) Error {
        const t = self.cur();
        self.err_msg = msg;
        self.err_line = t.line;
        self.err_col = t.col;
        return error.ParseError;
    }
    fn expect(self: *Parser, k: Kind, msg: []const u8) Error!Token {
        if (!self.at(k)) return self.fail(msg);
        return self.advance();
    }
    /// Max nesting depth before we bail (instead of overflowing the native
    /// stack). Generous for real code, far below a stack-overflow.
    const max_depth = 200;

    fn enter(self: *Parser) Error!void {
        if (self.depth >= max_depth) return self.fail("nesting too deep");
        self.depth += 1;
    }
    fn leave(self: *Parser) void {
        self.depth -= 1;
    }

    fn mk(self: *Parser, e: Expr) Error!*Expr {
        const p = try self.arena.create(Expr);
        p.* = e;
        return p;
    }

    // --- statements ---

    fn parseModule(self: *Parser) Error![]Stmt {
        var list: std.ArrayListUnmanaged(Stmt) = .empty;
        while (self.accept(.newline)) {}
        while (!self.at(.eof)) {
            try self.parseStmtInto(&list);
            while (self.accept(.newline)) {}
        }
        return list.toOwnedSlice(self.arena);
    }

    fn parseStmtInto(self: *Parser, list: *std.ArrayListUnmanaged(Stmt)) Error!void {
        switch (self.kind()) {
            .kw_def => try list.append(self.arena, try self.parseDef()),
            .kw_if => try list.append(self.arena, try self.parseIf()),
            .kw_for => try list.append(self.arena, try self.parseFor()),
            else => try self.parseSimpleLine(list),
        }
    }

    /// One or more `;`-separated simple statements, terminated by NEWLINE/EOF.
    fn parseSimpleLine(self: *Parser, list: *std.ArrayListUnmanaged(Stmt)) Error!void {
        while (true) {
            try list.append(self.arena, try self.parseSimpleStmt());
            if (self.accept(.semicolon)) {
                if (self.at(.newline) or self.at(.eof)) break;
                continue;
            }
            break;
        }
        if (!self.at(.eof)) _ = try self.expect(.newline, "expected newline after statement");
    }

    fn parseSimpleStmt(self: *Parser) Error!Stmt {
        switch (self.kind()) {
            .kw_pass => {
                _ = self.advance();
                return .pass;
            },
            .kw_break => {
                _ = self.advance();
                return .@"break";
            },
            .kw_continue => {
                _ = self.advance();
                return .@"continue";
            },
            .kw_return => {
                _ = self.advance();
                if (self.at(.newline) or self.at(.eof) or self.at(.semicolon)) return .{ .@"return" = null };
                return .{ .@"return" = try self.parseTestList() };
            },
            .kw_load => return self.parseLoad(),
            else => {
                const lhs = try self.parseTestList();
                if (assignOp(self.kind())) |op| {
                    _ = self.advance();
                    const rhs = try self.parseTestList();
                    return .{ .assign = .{ .target = lhs, .op = op, .value = rhs } };
                }
                return .{ .expr = lhs };
            },
        }
    }

    fn parseLoad(self: *Parser) Error!Stmt {
        _ = self.advance(); // load
        _ = try self.expect(.lparen, "expected '(' after load");
        const module = (try self.expect(.string, "expected module string in load")).text;
        var syms: std.ArrayListUnmanaged(ast.LoadSym) = .empty;
        while (self.accept(.comma)) {
            if (self.at(.rparen)) break; // trailing comma
            if (self.at(.ident)) {
                const local = self.advance().text;
                _ = try self.expect(.eq, "expected '=' in load alias");
                const from = (try self.expect(.string, "expected string in load")).text;
                try syms.append(self.arena, .{ .local = local, .from = from });
            } else {
                const s = (try self.expect(.string, "expected symbol string in load")).text;
                try syms.append(self.arena, .{ .local = s, .from = s });
            }
        }
        _ = try self.expect(.rparen, "expected ')' to close load");
        return .{ .load = .{ .module = module, .syms = try syms.toOwnedSlice(self.arena) } };
    }

    fn parseDef(self: *Parser) Error!Stmt {
        _ = self.advance(); // def
        const name = (try self.expect(.ident, "expected function name")).text;
        _ = try self.expect(.lparen, "expected '(' after function name");
        const params = try self.parseParams();
        _ = try self.expect(.rparen, "expected ')' after parameters");
        _ = try self.expect(.colon, "expected ':' after def header");
        const body = try self.parseSuite();
        return .{ .def = .{ .name = name, .params = params, .body = body } };
    }

    fn parseParams(self: *Parser) Error![]ast.Param {
        var params: std.ArrayListUnmanaged(ast.Param) = .empty;
        while (!self.at(.rparen)) {
            if (self.accept(.star_star)) {
                const n = (try self.expect(.ident, "expected name after '**'")).text;
                try params.append(self.arena, .{ .kwargs = n });
            } else if (self.accept(.star)) {
                const n = if (self.at(.ident)) self.advance().text else "";
                try params.append(self.arena, .{ .args = n });
            } else {
                const n = (try self.expect(.ident, "expected parameter name")).text;
                if (self.accept(.eq)) {
                    try params.append(self.arena, .{ .optional = .{ .name = n, .default = try self.parseExpr() } });
                } else {
                    try params.append(self.arena, .{ .required = n });
                }
            }
            if (!self.accept(.comma)) break;
        }
        return params.toOwnedSlice(self.arena);
    }

    fn parseIf(self: *Parser) Error!Stmt {
        var arms: std.ArrayListUnmanaged(ast.IfArm) = .empty;
        _ = self.advance(); // if
        {
            const cond = try self.parseExpr();
            _ = try self.expect(.colon, "expected ':' after if condition");
            try arms.append(self.arena, .{ .cond = cond, .body = try self.parseSuite() });
        }
        while (self.at(.kw_elif)) {
            _ = self.advance();
            const cond = try self.parseExpr();
            _ = try self.expect(.colon, "expected ':' after elif condition");
            try arms.append(self.arena, .{ .cond = cond, .body = try self.parseSuite() });
        }
        var orelse_body: []Stmt = &.{};
        if (self.accept(.kw_else)) {
            _ = try self.expect(.colon, "expected ':' after else");
            orelse_body = try self.parseSuite();
        }
        return .{ .@"if" = .{ .arms = try arms.toOwnedSlice(self.arena), .else_body = orelse_body } };
    }

    fn parseFor(self: *Parser) Error!Stmt {
        _ = self.advance(); // for
        self.no_in = true;
        const vars = try self.parseTestList();
        self.no_in = false;
        _ = try self.expect(.kw_in, "expected 'in' in for statement");
        const iter = try self.parseTestList();
        _ = try self.expect(.colon, "expected ':' after for header");
        const body = try self.parseSuite();
        return .{ .@"for" = .{ .vars = vars, .iter = iter, .body = body } };
    }

    /// A block: either `NEWLINE INDENT stmt+ DEDENT`, or a single simple line.
    fn parseSuite(self: *Parser) Error![]Stmt {
        // Nested blocks (if/for suites) recurse here; bound them too.
        try self.enter();
        defer self.leave();
        var list: std.ArrayListUnmanaged(Stmt) = .empty;
        if (self.accept(.newline)) {
            _ = try self.expect(.indent, "expected an indented block");
            while (!self.at(.dedent) and !self.at(.eof)) {
                try self.parseStmtInto(&list);
                while (self.accept(.newline)) {}
            }
            _ = try self.expect(.dedent, "expected dedent to close block");
        } else {
            try self.parseSimpleLine(&list);
        }
        return list.toOwnedSlice(self.arena);
    }

    // --- expressions (lowest to highest precedence) ---

    /// A comma-separated test list → a single expr, or a tuple.
    fn parseTestList(self: *Parser) Error!*Expr {
        const first = try self.parseExpr();
        if (!self.at(.comma)) return first;
        var elems: std.ArrayListUnmanaged(*Expr) = .empty;
        try elems.append(self.arena, first);
        while (self.accept(.comma)) {
            if (self.isExprEnd()) break;
            try elems.append(self.arena, try self.parseExpr());
        }
        return self.mk(.{ .tuple = try elems.toOwnedSlice(self.arena) });
    }

    fn isExprEnd(self: *Parser) bool {
        return switch (self.kind()) {
            .newline, .eof, .rparen, .rbracket, .rbrace, .colon, .semicolon, .kw_in => true,
            else => assignOp(self.kind()) != null,
        };
    }

    /// `body if cond else orelse`, or a plain or-test.
    fn parseExpr(self: *Parser) Error!*Expr {
        const body = try self.parseOr();
        if (self.accept(.kw_if)) {
            const cond = try self.parseOr();
            _ = try self.expect(.kw_else, "expected 'else' in conditional expression");
            const orelse_e = try self.parseExpr();
            return self.mk(.{ .if_expr = .{ .body = body, .cond = cond, .else_branch = orelse_e } });
        }
        return body;
    }

    fn parseOr(self: *Parser) Error!*Expr {
        var lhs = try self.parseAnd();
        while (self.accept(.kw_or)) {
            lhs = try self.mk(.{ .binary = .{ .op = .@"or", .lhs = lhs, .rhs = try self.parseAnd() } });
        }
        return lhs;
    }
    fn parseAnd(self: *Parser) Error!*Expr {
        var lhs = try self.parseNot();
        while (self.accept(.kw_and)) {
            lhs = try self.mk(.{ .binary = .{ .op = .@"and", .lhs = lhs, .rhs = try self.parseNot() } });
        }
        return lhs;
    }
    fn parseNot(self: *Parser) Error!*Expr {
        if (self.accept(.kw_not)) {
            // `not` recurses into itself above the parseUnary guard, so guard here
            // too — else a `not not not …` chain overflows the native stack.
            try self.enter();
            defer self.leave();
            return self.mk(.{ .unary = .{ .op = .not, .operand = try self.parseNot() } });
        }
        return self.parseComparison();
    }
    /// Peek the comparison operator at the cursor (without consuming), honoring
    /// the `no_in` flag. `not in` is recognized via one token of lookahead.
    fn comparisonOp(self: *Parser) ?ast.BinOp {
        return switch (self.kind()) {
            .eq_eq => .eq,
            .neq => .ne,
            .lt => .lt,
            .gt => .gt,
            .le => .le,
            .ge => .ge,
            .kw_in => if (self.no_in) null else .in,
            .kw_not => if (self.no_in or self.toks[self.pos + 1].kind != .kw_in) null else .not_in,
            else => null,
        };
    }
    fn parseComparison(self: *Parser) Error!*Expr {
        const lhs = try self.parseBitOr();
        const op = self.comparisonOp() orelse return lhs;
        if (op == .not_in) {
            _ = self.advance(); // not
            _ = self.advance(); // in
        } else _ = self.advance();
        const result = try self.mk(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = try self.parseBitOr() } });
        // Comparisons are non-associative in Starlark: `0 <= i < n` is an error.
        if (self.comparisonOp() != null) return self.fail("comparison operators are non-associative; parenthesize");
        return result;
    }

    fn parseBinLevel(
        self: *Parser,
        comptime next: fn (*Parser) Error!*Expr,
        comptime pairs: anytype,
    ) Error!*Expr {
        var lhs = try next(self);
        outer: while (true) {
            inline for (pairs) |pair| {
                if (self.at(pair[0])) {
                    _ = self.advance();
                    lhs = try self.mk(.{ .binary = .{ .op = pair[1], .lhs = lhs, .rhs = try next(self) } });
                    continue :outer;
                }
            }
            break;
        }
        return lhs;
    }
    fn parseBitOr(self: *Parser) Error!*Expr {
        return self.parseBinLevel(parseBitXor, .{.{ .pipe, ast.BinOp.bit_or }});
    }
    fn parseBitXor(self: *Parser) Error!*Expr {
        return self.parseBinLevel(parseBitAnd, .{.{ .caret, ast.BinOp.bit_xor }});
    }
    fn parseBitAnd(self: *Parser) Error!*Expr {
        return self.parseBinLevel(parseShift, .{.{ .amp, ast.BinOp.bit_and }});
    }
    fn parseShift(self: *Parser) Error!*Expr {
        return self.parseBinLevel(parseAdd, .{ .{ .lshift, ast.BinOp.shl }, .{ .rshift, ast.BinOp.shr } });
    }
    fn parseAdd(self: *Parser) Error!*Expr {
        return self.parseBinLevel(parseMul, .{ .{ .plus, ast.BinOp.add }, .{ .minus, ast.BinOp.sub } });
    }
    fn parseMul(self: *Parser) Error!*Expr {
        return self.parseBinLevel(parseUnary, .{
            .{ .star, ast.BinOp.mul },        .{ .slash, ast.BinOp.div },
            .{ .dslash, ast.BinOp.floordiv }, .{ .percent, ast.BinOp.mod },
        });
    }
    fn parseUnary(self: *Parser) Error!*Expr {
        // Every expression level descends through parseUnary (and unary operator
        // chains recurse here directly), so guarding here bounds all expression
        // nesting — parenthesised, subscripted, called, or operator-stacked.
        try self.enter();
        defer self.leave();
        const op: ?ast.UnOp = switch (self.kind()) {
            .minus => .neg,
            .plus => .pos,
            .tilde => .bit_not,
            else => null,
        };
        if (op) |o| {
            _ = self.advance();
            return self.mk(.{ .unary = .{ .op = o, .operand = try self.parseUnary() } });
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) Error!*Expr {
        var e = try self.parsePrimary();
        while (true) {
            switch (self.kind()) {
                .lparen => e = try self.parseCall(e),
                .lbracket => e = try self.parseIndexOrSlice(e),
                .dot => {
                    _ = self.advance();
                    const name = (try self.expect(.ident, "expected attribute name after '.'")).text;
                    e = try self.mk(.{ .dot = .{ .target = e, .name = name } });
                },
                else => break,
            }
        }
        return e;
    }

    fn parseCall(self: *Parser, callee: *Expr) Error!*Expr {
        _ = self.advance(); // (
        var args: std.ArrayListUnmanaged(ast.Arg) = .empty;
        while (!self.at(.rparen)) {
            if (self.accept(.star_star)) {
                try args.append(self.arena, .{ .double_star = try self.parseExpr() });
            } else if (self.accept(.star)) {
                try args.append(self.arena, .{ .star = try self.parseExpr() });
            } else if (self.at(.ident) and self.toks[self.pos + 1].kind == .eq) {
                const name = self.advance().text;
                _ = self.advance(); // =
                try args.append(self.arena, .{ .keyword = .{ .name = name, .value = try self.parseExpr() } });
            } else {
                try args.append(self.arena, .{ .positional = try self.parseExpr() });
            }
            if (!self.accept(.comma)) break;
        }
        _ = try self.expect(.rparen, "expected ')' to close call");
        return self.mk(.{ .call = .{ .callee = callee, .args = try args.toOwnedSlice(self.arena) } });
    }

    fn parseIndexOrSlice(self: *Parser, target: *Expr) Error!*Expr {
        _ = self.advance(); // [
        var lo: ?*Expr = null;
        if (!self.at(.colon)) lo = try self.parseExpr();
        if (self.accept(.colon)) {
            var hi: ?*Expr = null;
            var step: ?*Expr = null;
            if (!self.at(.colon) and !self.at(.rbracket)) hi = try self.parseExpr();
            if (self.accept(.colon)) {
                if (!self.at(.rbracket)) step = try self.parseExpr();
            }
            _ = try self.expect(.rbracket, "expected ']' to close slice");
            return self.mk(.{ .slice = .{ .target = target, .lo = lo, .hi = hi, .step = step } });
        }
        _ = try self.expect(.rbracket, "expected ']' to close index");
        return self.mk(.{ .index = .{ .target = target, .key = lo.? } });
    }

    fn parsePrimary(self: *Parser) Error!*Expr {
        const t = self.cur();
        switch (t.kind) {
            .int => {
                _ = self.advance();
                return self.mk(.{ .int = t.text });
            },
            .string => {
                _ = self.advance();
                return self.mk(.{ .string = t.text });
            },
            .ident => {
                _ = self.advance();
                return self.mk(.{ .ident = t.text });
            },
            .kw_true => {
                _ = self.advance();
                return self.mk(.{ .bool = true });
            },
            .kw_false => {
                _ = self.advance();
                return self.mk(.{ .bool = false });
            },
            .kw_none => {
                _ = self.advance();
                return self.mk(.none);
            },
            .kw_lambda => return self.parseLambda(),
            .lparen => return self.parseParenOrTuple(),
            .lbracket => return self.parseListOrComp(),
            .lbrace => return self.parseDictOrComp(),
            else => return self.fail("expected an expression"),
        }
    }

    fn parseLambda(self: *Parser) Error!*Expr {
        _ = self.advance(); // lambda
        var params: std.ArrayListUnmanaged(ast.Param) = .empty;
        while (!self.at(.colon)) {
            const n = (try self.expect(.ident, "expected lambda parameter")).text;
            if (self.accept(.eq)) {
                try params.append(self.arena, .{ .optional = .{ .name = n, .default = try self.parseExpr() } });
            } else {
                try params.append(self.arena, .{ .required = n });
            }
            if (!self.accept(.comma)) break;
        }
        _ = try self.expect(.colon, "expected ':' in lambda");
        const body = try self.parseExpr();
        return self.mk(.{ .lambda = .{ .params = try params.toOwnedSlice(self.arena), .body = body } });
    }

    fn parseParenOrTuple(self: *Parser) Error!*Expr {
        _ = self.advance(); // (
        if (self.at(.rparen)) {
            _ = self.advance();
            return self.mk(.{ .tuple = &.{} });
        }
        const first = try self.parseExpr();
        if (!self.at(.comma)) {
            _ = try self.expect(.rparen, "expected ')'");
            return first; // grouping
        }
        var elems: std.ArrayListUnmanaged(*Expr) = .empty;
        try elems.append(self.arena, first);
        while (self.accept(.comma)) {
            if (self.at(.rparen)) break;
            try elems.append(self.arena, try self.parseExpr());
        }
        _ = try self.expect(.rparen, "expected ')' to close tuple");
        return self.mk(.{ .tuple = try elems.toOwnedSlice(self.arena) });
    }

    fn parseListOrComp(self: *Parser) Error!*Expr {
        _ = self.advance(); // [
        if (self.at(.rbracket)) {
            _ = self.advance();
            return self.mk(.{ .list = &.{} });
        }
        const first = try self.parseExpr();
        if (self.at(.kw_for)) {
            const clauses = try self.parseCompClauses();
            _ = try self.expect(.rbracket, "expected ']' to close comprehension");
            return self.mk(.{ .list_comp = .{ .element = first, .clauses = clauses } });
        }
        var elems: std.ArrayListUnmanaged(*Expr) = .empty;
        try elems.append(self.arena, first);
        while (self.accept(.comma)) {
            if (self.at(.rbracket)) break;
            try elems.append(self.arena, try self.parseExpr());
        }
        _ = try self.expect(.rbracket, "expected ']' to close list");
        return self.mk(.{ .list = try elems.toOwnedSlice(self.arena) });
    }

    fn parseDictOrComp(self: *Parser) Error!*Expr {
        _ = self.advance(); // {
        if (self.at(.rbrace)) {
            _ = self.advance();
            return self.mk(.{ .dict = &.{} });
        }
        const key = try self.parseExpr();
        _ = try self.expect(.colon, "expected ':' in dict entry");
        const val = try self.parseExpr();
        if (self.at(.kw_for)) {
            const clauses = try self.parseCompClauses();
            _ = try self.expect(.rbrace, "expected '}' to close comprehension");
            return self.mk(.{ .dict_comp = .{ .entry = .{ .key = key, .value = val }, .clauses = clauses } });
        }
        var entries: std.ArrayListUnmanaged(ast.Entry) = .empty;
        try entries.append(self.arena, .{ .key = key, .value = val });
        while (self.accept(.comma)) {
            if (self.at(.rbrace)) break;
            const k = try self.parseExpr();
            _ = try self.expect(.colon, "expected ':' in dict entry");
            const v = try self.parseExpr();
            try entries.append(self.arena, .{ .key = k, .value = v });
        }
        _ = try self.expect(.rbrace, "expected '}' to close dict");
        return self.mk(.{ .dict = try entries.toOwnedSlice(self.arena) });
    }

    fn parseCompClauses(self: *Parser) Error![]ast.CompClause {
        var clauses: std.ArrayListUnmanaged(ast.CompClause) = .empty;
        while (true) {
            if (self.accept(.kw_for)) {
                self.no_in = true;
                const vars = try self.parseTestList();
                self.no_in = false;
                _ = try self.expect(.kw_in, "expected 'in' in comprehension");
                const iter = try self.parseOr();
                try clauses.append(self.arena, .{ .loop = .{ .vars = vars, .iter = iter } });
            } else if (self.accept(.kw_if)) {
                try clauses.append(self.arena, .{ .cond = try self.parseOr() });
            } else break;
        }
        return clauses.toOwnedSlice(self.arena);
    }
};

fn assignOp(k: Kind) ?ast.AssignOp {
    return switch (k) {
        .eq => .assign,
        .plus_eq => .add,
        .minus_eq => .sub,
        .star_eq => .mul,
        .slash_eq => .div,
        .dslash_eq => .floordiv,
        .percent_eq => .mod,
        .pipe_eq => .bit_or,
        .amp_eq => .bit_and,
        .caret_eq => .bit_xor,
        .lshift_eq => .shl,
        .rshift_eq => .shr,
        else => null,
    };
}

// --- tests ---

const testing = std.testing;

fn parseSrc(src: []const u8) !Parsed {
    const toks = try lex.tokenize(testing.allocator, src, null);
    defer testing.allocator.free(toks);
    return parse(testing.allocator, toks, null);
}

test "assignment to a binary expression" {
    var p = try parseSrc("x = 1 + 2 * 3\n");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.module.len);
    const a = p.module[0].assign;
    try testing.expectEqual(ast.AssignOp.assign, a.op);
    try testing.expectEqualStrings("x", a.target.ident);
    // 1 + (2 * 3): top is add, rhs is mul (precedence)
    try testing.expectEqual(ast.BinOp.add, a.value.binary.op);
    try testing.expectEqual(ast.BinOp.mul, a.value.binary.rhs.binary.op);
}

test "augmented assignment" {
    var p = try parseSrc("x += 1\n");
    defer p.deinit();
    try testing.expectEqual(ast.AssignOp.add, p.module[0].assign.op);
}

test "call with positional, keyword, and star args" {
    var p = try parseSrc("f(1, x = 2, *rest, **kw)\n");
    defer p.deinit();
    const call = p.module[0].expr.call;
    try testing.expectEqualStrings("f", call.callee.ident);
    try testing.expectEqual(@as(usize, 4), call.args.len);
    try testing.expect(call.args[0] == .positional);
    try testing.expect(call.args[1] == .keyword);
    try testing.expectEqualStrings("x", call.args[1].keyword.name);
    try testing.expect(call.args[2] == .star);
    try testing.expect(call.args[3] == .double_star);
}

test "def with parameters and a block body" {
    var p = try parseSrc(
        \\def f(a, b = 1, *args, **kw):
        \\    return a + b
        \\
    );
    defer p.deinit();
    const d = p.module[0].def;
    try testing.expectEqualStrings("f", d.name);
    try testing.expectEqual(@as(usize, 4), d.params.len);
    try testing.expect(d.params[0] == .required);
    try testing.expect(d.params[1] == .optional);
    try testing.expect(d.params[2] == .args);
    try testing.expect(d.params[3] == .kwargs);
    try testing.expectEqual(@as(usize, 1), d.body.len);
    try testing.expect(d.body[0] == .@"return");
}

test "if / elif / else" {
    var p = try parseSrc(
        \\if a:
        \\    x = 1
        \\elif b:
        \\    x = 2
        \\else:
        \\    x = 3
        \\
    );
    defer p.deinit();
    const s = p.module[0].@"if";
    try testing.expectEqual(@as(usize, 2), s.arms.len); // if + elif
    try testing.expectEqual(@as(usize, 1), s.else_body.len);
}

test "for over a tuple target" {
    var p = try parseSrc(
        \\for k, v in items:
        \\    pass
        \\
    );
    defer p.deinit();
    const f = p.module[0].@"for";
    try testing.expectEqual(@as(usize, 2), f.vars.tuple.len); // k, v — `in` not swallowed
    try testing.expectEqualStrings("items", f.iter.ident);
}

test "list comprehension with a condition" {
    var p = try parseSrc("xs = [x * 2 for x in src if x]\n");
    defer p.deinit();
    const comp = p.module[0].assign.value.list_comp;
    try testing.expectEqual(@as(usize, 2), comp.clauses.len); // for + if
    try testing.expect(comp.clauses[0] == .loop);
    try testing.expect(comp.clauses[1] == .cond);
}

test "dict literal and comprehension" {
    {
        var p = try parseSrc("d = {\"a\": 1, \"b\": 2}\n");
        defer p.deinit();
        try testing.expectEqual(@as(usize, 2), p.module[0].assign.value.dict.len);
    }
    {
        var p = try parseSrc("d = {k: v for k, v in pairs}\n");
        defer p.deinit();
        try testing.expect(p.module[0].assign.value.* == .dict_comp);
    }
}

test "load statement" {
    var p = try parseSrc(
        \\load("//rules:rust.bzl", "rust_binary", lib = "rust_library")
        \\
    );
    defer p.deinit();
    const l = p.module[0].load;
    try testing.expectEqual(@as(usize, 2), l.syms.len);
    try testing.expectEqualStrings("lib", l.syms[1].local);
}

test "comparison chain and in operator" {
    var p = try parseSrc("y = a in b\n");
    defer p.deinit();
    try testing.expectEqual(ast.BinOp.in, p.module[0].assign.value.binary.op);
}

test "conditional expression and not-in" {
    var p = try parseSrc("y = 1 if x not in s else 2\n");
    defer p.deinit();
    const ie = p.module[0].assign.value.if_expr;
    try testing.expectEqual(ast.BinOp.not_in, ie.cond.binary.op);
}

test "index, slice, and attribute access" {
    {
        var p = try parseSrc("y = a[0]\n");
        defer p.deinit();
        try testing.expect(p.module[0].assign.value.* == .index);
    }
    {
        var p = try parseSrc("y = a[1:2]\n");
        defer p.deinit();
        try testing.expect(p.module[0].assign.value.* == .slice);
    }
    {
        var p = try parseSrc("y = a.b.c\n");
        defer p.deinit();
        try testing.expectEqualStrings("c", p.module[0].assign.value.dot.name);
    }
}

test "chained comparisons are rejected (non-associative)" {
    const toks = try lex.tokenize(testing.allocator, "y = 0 <= i < n\n", null);
    defer testing.allocator.free(toks);
    try testing.expectError(error.ParseError, parse(testing.allocator, toks, null));
    const toks2 = try lex.tokenize(testing.allocator, "y = a == b == c\n", null);
    defer testing.allocator.free(toks2);
    try testing.expectError(error.ParseError, parse(testing.allocator, toks2, null));
}

test "parse error reports a location" {
    const toks = try lex.tokenize(testing.allocator, "x = = 1\n", null);
    defer testing.allocator.free(toks);
    var out: Result = .{};
    try testing.expectError(error.ParseError, parse(testing.allocator, toks, &out));
    try testing.expect(out.err_line == 1);
}

test "deeply nested expression is rejected, not a stack overflow" {
    // `((((…1…))))` — without a depth guard this segfaults the process.
    const n = 5000;
    const src = try testing.allocator.alloc(u8, n * 2 + 2);
    defer testing.allocator.free(src);
    @memset(src[0..n], '(');
    src[n] = '1';
    @memset(src[n + 1 .. n * 2 + 1], ')');
    src[n * 2 + 1] = '\n';
    const toks = try lex.tokenize(testing.allocator, src, null);
    defer testing.allocator.free(toks);
    try testing.expectError(error.ParseError, parse(testing.allocator, toks, null));
}

test "a long `not` chain is rejected, not a stack overflow" {
    // parseNot recurses into itself, above the parseUnary guard — must be bounded.
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "x = ");
    var i: usize = 0;
    while (i < 5000) : (i += 1) try buf.appendSlice(testing.allocator, "not ");
    try buf.appendSlice(testing.allocator, "1\n");
    const toks = try lex.tokenize(testing.allocator, buf.items, null);
    defer testing.allocator.free(toks);
    try testing.expectError(error.ParseError, parse(testing.allocator, toks, null));
}
