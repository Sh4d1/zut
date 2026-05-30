//! Tests for the Starlark evaluator. Split out of `eval.zig` to keep that file
//! focused on the evaluator itself; pulled into the test binary by a `test {}`
//! block there. Drives everything through real Starlark source and the public
//! Evaluator API.

const std = @import("std");

const eval = @import("eval.zig");
const Evaluator = eval.Evaluator;
const Value = eval.Value;

const lex = @import("lexer.zig");
const parser = @import("parser.zig");
const testing = std.testing;

/// Parse + evaluate `src`. The harness keeps both the parser arena (the AST,
/// which the evaluator references for function bodies and binding names) and the
/// evaluator arena (the Values) alive until `deinit`.
const Harness = struct {
    arena: std.heap.ArenaAllocator,
    parsed: parser.Parsed,
    ev: *Evaluator,
    fn deinit(self: *Harness) void {
        self.parsed.deinit();
        self.arena.deinit();
    }
};

fn evalSrc(src: []const u8) !Harness {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const toks = try lex.tokenize(testing.allocator, src, null);
    defer testing.allocator.free(toks);
    var parsed = try parser.parse(testing.allocator, toks, null);
    errdefer parsed.deinit();
    const ev = try Evaluator.init(a);
    try ev.run(parsed.module);
    return .{ .arena = arena, .parsed = parsed, .ev = ev };
}

fn getGlobal(h: *Harness, name: []const u8) Value {
    return h.ev.globals.get(name).?;
}

test "arithmetic and precedence" {
    var h = try evalSrc("x = 1 + 2 * 3 - 4\n");
    defer h.deinit();
    try testing.expectEqual(@as(i64, 3), getGlobal(&h, "x").int);
}

test "string ops: concat, repeat, methods" {
    var h = try evalSrc(
        \\a = "ab" + "cd"
        \\b = "xy" * 3
        \\c = ",".join(["1", "2", "3"])
        \\d = "Hello".upper()
        \\
    );
    defer h.deinit();
    try testing.expectEqualStrings("abcd", getGlobal(&h, "a").string);
    try testing.expectEqualStrings("xyxyxy", getGlobal(&h, "b").string);
    try testing.expectEqualStrings("1,2,3", getGlobal(&h, "c").string);
    try testing.expectEqualStrings("HELLO", getGlobal(&h, "d").string);
}

test "lists, indexing, slicing, and append" {
    var h = try evalSrc(
        \\xs = [10, 20, 30, 40]
        \\first = xs[0]
        \\last = xs[-1]
        \\mid = xs[1:3]
        \\xs.append(50)
        \\n = len(xs)
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 10), getGlobal(&h, "first").int);
    try testing.expectEqual(@as(i64, 40), getGlobal(&h, "last").int);
    try testing.expectEqual(@as(usize, 2), getGlobal(&h, "mid").list.items.items.len);
    try testing.expectEqual(@as(i64, 5), getGlobal(&h, "n").int);
}

test "strided and reversed slicing" {
    var h = try evalSrc(
        \\s = "hello"[::-1]
        \\evens = [0, 1, 2, 3, 4, 5][::2]
        \\rev = [1, 2, 3][::-1]
        \\mid = [0, 1, 2, 3, 4, 5][1:5:2]
        \\
    );
    defer h.deinit();
    try testing.expectEqualStrings("olleh", getGlobal(&h, "s").string);
    const evens = getGlobal(&h, "evens").list.items.items;
    try testing.expectEqual(@as(usize, 3), evens.len);
    try testing.expectEqual(@as(i64, 0), evens[0].int);
    try testing.expectEqual(@as(i64, 4), evens[2].int);
    const rev = getGlobal(&h, "rev").list.items.items;
    try testing.expectEqual(@as(i64, 3), rev[0].int);
    try testing.expectEqual(@as(i64, 1), rev[2].int);
    const mid = getGlobal(&h, "mid").list.items.items; // indices 1,3
    try testing.expectEqual(@as(usize, 2), mid.len);
    try testing.expectEqual(@as(i64, 1), mid[0].int);
    try testing.expectEqual(@as(i64, 3), mid[1].int);
}

test "non-int slice bound and zero step are errors, not crashes" {
    try testing.expectError(error.StarlarkError, evalSrc("x = [1, 2, 3][True:]\n"));
    try testing.expectError(error.StarlarkError, evalSrc("x = [1, 2, 3][::0]\n"));
}

test "huge repetition is rejected, not an overflow/OOM" {
    // s.len * count would overflow usize → heap corruption in release without the guard.
    try testing.expectError(error.StarlarkError, evalSrc("x = \"AAAAAAAA\" * 2305843009213693952\n"));
    try testing.expectError(error.StarlarkError, evalSrc("x = [1] * 1000000000\n"));
}

test "dict literal, lookup, and methods" {
    var h = try evalSrc(
        \\d = {"a": 1, "b": 2}
        \\x = d["a"]
        \\y = d.get("z", 99)
        \\ks = d.keys()
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 1), getGlobal(&h, "x").int);
    try testing.expectEqual(@as(i64, 99), getGlobal(&h, "y").int);
    try testing.expectEqual(@as(usize, 2), getGlobal(&h, "ks").list.items.items.len);
}

test "string % formatting" {
    var h = try evalSrc(
        \\a = "%s built %d targets" % ("zut", 3)
        \\b = "%d%%" % 50
        \\c = "%r" % "x"
        \\d = "%x" % 255
        \\
    );
    defer h.deinit();
    try testing.expectEqualStrings("zut built 3 targets", getGlobal(&h, "a").string);
    try testing.expectEqualStrings("50%", getGlobal(&h, "b").string);
    try testing.expectEqualStrings("\"x\"", getGlobal(&h, "c").string);
    try testing.expectEqualStrings("ff", getGlobal(&h, "d").string);
    try testing.expectError(error.StarlarkError, evalSrc("x = \"%d\" % \"no\"\n")); // %d needs int
    try testing.expectError(error.StarlarkError, evalSrc("x = \"%s %s\" % (\"one\",)\n")); // too few args
}

test "str.format with auto, positional, and keyword fields" {
    var h = try evalSrc(
        \\a = "{} + {} = {}".format(1, 2, 3)
        \\b = "{1}-{0}".format("x", "y")
        \\c = "{name}!".format(name = "zut")
        \\d = "{{literal}} {}".format(7)
        \\
    );
    defer h.deinit();
    try testing.expectEqualStrings("1 + 2 = 3", getGlobal(&h, "a").string);
    try testing.expectEqualStrings("y-x", getGlobal(&h, "b").string);
    try testing.expectEqualStrings("zut!", getGlobal(&h, "c").string);
    try testing.expectEqualStrings("{literal} 7", getGlobal(&h, "d").string);
    // Mixing automatic and manual field numbering is an error.
    try testing.expectError(error.StarlarkError, evalSrc("x = \"{}{0}\".format(1, 2)\n"));
}

test "backslash-x, -u, and octal escapes decode" {
    var h = try evalSrc(
        \\a = "\x41\x42"
        \\b = "é"
        \\c = "\101"
        \\
    );
    defer h.deinit();
    try testing.expectEqualStrings("AB", getGlobal(&h, "a").string);
    try testing.expectEqualStrings("\u{00e9}", getGlobal(&h, "b").string); // U+00E9 → 2 UTF-8 bytes
    try testing.expectEqualStrings("A", getGlobal(&h, "c").string); // octal 101 = 'A'
    try testing.expectError(error.StarlarkError, evalSrc("x = \"\\xZZ\"\n"));
}

test "augmented += mutates a list in place (aliases observe it)" {
    var h = try evalSrc(
        \\x = [1]
        \\y = x
        \\x += [2, 3]
        \\n = len(y)
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 3), getGlobal(&h, "n").int); // y sees the mutation
}

test "undefined name error names the variable" {
    var h = std.heap.ArenaAllocator.init(testing.allocator);
    defer h.deinit();
    const toks = try lex.tokenize(testing.allocator, "x = missing_var\n", null);
    defer testing.allocator.free(toks);
    var parsed = try parser.parse(testing.allocator, toks, null);
    defer parsed.deinit();
    const ev = try Evaluator.init(h.allocator());
    try testing.expectError(error.StarlarkError, ev.run(parsed.module));
    try testing.expect(std.mem.indexOf(u8, ev.err_msg, "missing_var") != null);
}

test "if / for with accumulation" {
    var h = try evalSrc(
        \\total = 0
        \\for i in range(5):
        \\    if i % 2 == 0:
        \\        total += i
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 6), getGlobal(&h, "total").int); // 0 + 2 + 4
}

test "function definition and call with defaults and kwargs" {
    var h = try evalSrc(
        \\def add(a, b = 10):
        \\    return a + b
        \\x = add(1)
        \\y = add(1, b = 5)
        \\z = add(b = 2, a = 3)
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 11), getGlobal(&h, "x").int);
    try testing.expectEqual(@as(i64, 6), getGlobal(&h, "y").int);
    try testing.expectEqual(@as(i64, 5), getGlobal(&h, "z").int);
}

test "varargs and kwargs binding" {
    var h = try evalSrc(
        \\def f(*args, **kw):
        \\    return len(args)
        \\n = f(1, 2, 3, x = 1)
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 3), getGlobal(&h, "n").int);
}

test "list and dict comprehensions" {
    var h = try evalSrc(
        \\squares = [x * x for x in range(4)]
        \\evens = [x for x in range(6) if x % 2 == 0]
        \\m = {k: k * 2 for k in range(3)}
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(usize, 4), getGlobal(&h, "squares").list.items.items.len);
    try testing.expectEqual(@as(i64, 9), getGlobal(&h, "squares").list.items.items[3].int);
    try testing.expectEqual(@as(usize, 3), getGlobal(&h, "evens").list.items.items.len);
    try testing.expectEqual(@as(usize, 3), getGlobal(&h, "m").dict.entries.items.len);
}

test "tuple unpacking assignment" {
    var h = try evalSrc(
        \\a, b = 1, 2
        \\c = a + b
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 3), getGlobal(&h, "c").int);
}

test "conditional expression and membership" {
    var h = try evalSrc(
        \\x = 100 if 3 in [1, 2, 3] else 0
        \\y = "z" not in {"a": 1}
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 100), getGlobal(&h, "x").int);
    try testing.expectEqual(true, getGlobal(&h, "y").bool);
}

test "lambda" {
    var h = try evalSrc(
        \\sq = lambda x: x * x
        \\r = sq(7)
        \\
    );
    defer h.deinit();
    try testing.expectEqual(@as(i64, 49), getGlobal(&h, "r").int);
}

test "string escapes and print capture" {
    var h = try evalSrc(
        \\print("a\tb")
        \\
    );
    defer h.deinit();
    try testing.expectEqualStrings("a\tb\n", h.ev.output.items);
}

test "recursion is rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const toks = try lex.tokenize(testing.allocator,
        \\def f(n):
        \\    return f(n)
        \\f(1)
        \\
    , null);
    defer testing.allocator.free(toks);
    var parsed = try parser.parse(testing.allocator, toks, null);
    defer parsed.deinit();
    const ev = try Evaluator.init(a);
    try testing.expectError(error.StarlarkError, ev.run(parsed.module));
}

/// Parse + run `src`, returning the run result (so a test can assert an error).
fn runErr(src: []const u8) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const toks = try lex.tokenize(testing.allocator, src, null);
    defer testing.allocator.free(toks);
    var parsed = try parser.parse(testing.allocator, toks, null);
    defer parsed.deinit();
    const ev = try Evaluator.init(a);
    return ev.run(parsed.module);
}

test "integer overflow is a Starlark error, not a process crash" {
    try testing.expectError(error.StarlarkError, runErr("x = 9223372036854775807 + 1\n"));
    try testing.expectError(error.StarlarkError, runErr("x = -9223372036854775808 - 1\n"));
}

test "negative and oversized shift counts" {
    try testing.expectError(error.StarlarkError, runErr("x = 1 << -1\n"));
    var h = try evalSrc("y = 1 << 100\n"); // large shift saturates to 0, no crash
    defer h.deinit();
    try testing.expectEqual(@as(i64, 0), getGlobal(&h, "y").int);
}

test "a list is rejected as a dict key (unhashable)" {
    try testing.expectError(error.StarlarkError, runErr("d = {}\nd[[1]] = 2\n"));
    try testing.expectError(error.StarlarkError, runErr("d = {[1]: 2}\n"));
}

test "lists and tuples are ordered-comparable" {
    var h = try evalSrc(
        \\a = [1, 2] < [1, 3]
        \\b = (1, 2) < (1, 2, 3)
        \\c = sorted([[2], [1], [1, 0]])
        \\
    );
    defer h.deinit();
    try testing.expect(getGlobal(&h, "a").bool);
    try testing.expect(getGlobal(&h, "b").bool);
    try testing.expectEqual(@as(i64, 1), getGlobal(&h, "c").list.items.items[0].list.items.items[0].int);
}

test "fail() raises a Starlark error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const toks = try lex.tokenize(testing.allocator, "fail(\"boom\")\n", null);
    defer testing.allocator.free(toks);
    var parsed = try parser.parse(testing.allocator, toks, null);
    defer parsed.deinit();
    const ev = try Evaluator.init(a);
    try testing.expectError(error.StarlarkError, ev.run(parsed.module));
    try testing.expectEqualStrings("boom", ev.err_msg);
}
