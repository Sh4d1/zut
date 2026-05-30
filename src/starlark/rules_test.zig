//! White-box tests for the rule/analysis machinery in `rules.zig`, plus their
//! embedded source fixtures. Split out of `rules.zig` to keep that file focused
//! on the engine; pulled into the test binary by a `test {}` block there. Drives
//! everything through real Starlark `BUILD` text and the public `BuildContext`
//! API — no reach into `rules.zig` internals.

const std = @import("std");
const Io = std.Io;

const rules = @import("rules.zig");
const BuildContext = rules.BuildContext;
const ActionOutcome = rules.ActionOutcome;

const Evaluator = @import("eval.zig").Evaluator;
const Cas = @import("../core/cas.zig").Cas;
const merkle = @import("../core/merkle.zig");
const ActionCache = @import("../core/action_cache.zig").ActionCache;
const Executor = @import("../exec/executor.zig").Executor;
const tcfg = @import("../toolchain.zig");

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    cas: Cas,
    work: Io.Dir,
    ws: Io.Dir,
    cache: ActionCache,
    exe: Executor,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
        const work = try tmp.dir.createDirPathOpen(testing.io, "work", .{});
        const ws = try tmp.dir.createDirPathOpen(testing.io, "ws", .{});
        const cache = try ActionCache.open(testing.io, tmp.dir, "ac", .blake3);
        return .{
            .tmp = tmp,
            .cas = cas,
            .work = work,
            .ws = ws,
            .cache = cache,
            .exe = Executor.init(testing.allocator, testing.io, cas, work),
            .arena = std.heap.ArenaAllocator.init(testing.allocator),
        };
    }
    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.cache.close(testing.io);
        self.ws.close(testing.io);
        self.work.close(testing.io);
        self.cas.close(testing.io);
        self.tmp.cleanup();
    }
    fn context(self: *Fixture) !struct { bctx: *BuildContext, ev: *Evaluator } {
        const a = self.arena.allocator();
        const ev = try Evaluator.init(a);
        const bctx = try a.create(BuildContext);
        // testing.allocator is thread-safe (DebugAllocator), so it's a fine gpa
        // for the parallel scheduler's scratch + cached executor.
        bctx.* = BuildContext.init(a, testing.allocator, ev, testing.io, self.cas, &self.exe, &self.cache, self.ws);
        try bctx.install();
        return .{ .bctx = bctx, .ev = ev };
    }
};

const PATH_ENV = "{\"PATH\": \"/usr/bin:/bin\"}";

test "a Starlark BUILD drives a real action to a built output" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.ws.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "hello " });
    try f.ws.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "world" });
    const c = try f.context();
    defer c.bctx.deinit();

    const src =
        \\def _concat(ctx):
        \\    ctx.actions.run(
        \\        executable = "/bin/sh",
        \\        arguments = ["-c", "cat a.txt b.txt > out.txt"],
        \\        inputs = ["a.txt", "b.txt"],
        \\        outputs = ["out.txt"],
        \\        env = {"PATH": "/usr/bin:/bin"},
        \\    )
        \\concat = rule(implementation = _concat, attrs = {})
        \\concat(name = "greeting")
        \\
    ;
    c.bctx.loadAndBuild(src) catch |err| {
        std.debug.print("build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    const out = c.bctx.produced.get("out.txt") orelse return error.NoOutput;
    try testing.expectEqualStrings("hello world", try f.cas.get(testing.io, f.arena.allocator(), out));
}

test "output→input chaining across two targets" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();

    // gen produces a.txt; use depends on gen, reads its DefaultInfo.files[0]
    // (the a.txt artifact) and consumes it to produce b.txt = "helloworld".
    const src =
        \\def _gen(ctx):
        \\    out = ctx.actions.declare_file("a.txt")
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "printf hello > a.txt"],
        \\                    inputs = [], outputs = [out], env = {"PATH": "/usr/bin:/bin"})
        \\    return DefaultInfo(files = [out])
        \\gen = rule(implementation = _gen, attrs = {})
        \\
        \\def _use(ctx):
        \\    a = ctx.attr.dep.files[0]
        \\    out = ctx.actions.declare_file("b.txt")
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "cat a.txt > b.txt; printf world >> b.txt"],
        \\                    inputs = [a], outputs = [out], env = {"PATH": "/usr/bin:/bin"})
        \\    return DefaultInfo(files = [out])
        \\use = rule(implementation = _use, attrs = {"dep": attrs.label()})
        \\
        \\use(name = "u", dep = "g")
        \\gen(name = "g")
        \\
    ;
    c.bctx.loadAndBuild(src) catch |err| {
        std.debug.print("build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    // `use` is declared before `gen`, but analysis runs gen first (topo order).
    const out = c.bctx.produced.get("b.txt") orelse return error.NoOutput;
    try testing.expectEqualStrings("helloworld", try f.cas.get(testing.io, f.arena.allocator(), out));
}

test "a diamond dependency dedups repeated transitive inputs (no NameConflict)" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    // leaf ← mid1, leaf ← mid2, {mid1,mid2} ← top. Each rule propagates its own
    // output plus all deps' files, so `top`'s action lists leaf.txt TWICE — which
    // would be a merkle NameConflict without input dedup in runAction.
    const src =
        \\def _leaf(ctx):
        \\    out = ctx.actions.declare_file("leaf.txt")
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "printf L > leaf.txt"],
        \\                    inputs = [], outputs = [out], env = {"PATH": "/usr/bin:/bin"})
        \\    return DefaultInfo(files = [out])
        \\leaf = rule(implementation = _leaf, attrs = {})
        \\
        \\def _mid(ctx):
        \\    out = ctx.actions.declare_file(ctx.label + ".txt")
        \\    ins = []
        \\    for d in ctx.attr.deps: ins = ins + d.files
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "printf M > " + ctx.label + ".txt"],
        \\                    inputs = ins, outputs = [out], env = {"PATH": "/usr/bin:/bin"})
        \\    return DefaultInfo(files = [out] + ins)
        \\mid = rule(implementation = _mid, attrs = {"deps": attrs.label_list()})
        \\
        \\def _top(ctx):
        \\    ins = []
        \\    for d in ctx.attr.deps: ins = ins + d.files
        \\    out = ctx.actions.declare_file("top.txt")
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "cat leaf.txt mid1.txt mid2.txt > top.txt"],
        \\                    inputs = ins, outputs = [out], env = {"PATH": "/usr/bin:/bin"})
        \\    return DefaultInfo(files = [out])
        \\top = rule(implementation = _top, attrs = {"deps": attrs.label_list()})
        \\
        \\leaf(name = "leaf")
        \\mid(name = "mid1", deps = [":leaf"])
        \\mid(name = "mid2", deps = [":leaf"])
        \\top(name = "top", deps = [":mid1", ":mid2"])
        \\
    ;
    c.bctx.loadAndBuild(src) catch |err| {
        std.debug.print("diamond build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    const out = c.bctx.produced.get("top.txt") orelse return error.NoOutput;
    try testing.expectEqualStrings("LMM", try f.cas.get(testing.io, f.arena.allocator(), out));
}

test "two actions declaring the same output path is a duplicate-output error" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    // Two targets both produce o.txt — caught when the second interns the output.
    const src =
        \\def _gen(ctx):
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "echo hi > o.txt"],
        \\                    inputs = [], outputs = ["o.txt"], env = {"PATH": "/usr/bin:/bin"})
        \\    return DefaultInfo(files = [])
        \\gen = rule(implementation = _gen, attrs = {})
        \\gen(name = "a")
        \\gen(name = "b")
        \\
    ;
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(src));
}

test "parallel scheduler runs independent actions concurrently and produces all outputs" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.jobs = 8; // force the multi-worker path regardless of CPU count
    // Six independent targets (no deps) → six independent actions.
    try c.bctx.loadAndBuild(
        \\def _impl(ctx):
        \\    out = ctx.actions.declare_file(ctx.attr.out)
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "printf %s " + ctx.attr.out + " > " + out.path],
        \\                    inputs = [], outputs = [out], env = {"PATH": "/usr/bin:/bin"})
        \\    return DefaultInfo(files = [out])
        \\gen = rule(implementation = _impl, attrs = {"out": attrs.string()})
        \\gen(name = "a", out = "a.txt")
        \\gen(name = "b", out = "b.txt")
        \\gen(name = "c", out = "c.txt")
        \\gen(name = "d", out = "d.txt")
        \\gen(name = "e", out = "e.txt")
        \\gen(name = "g", out = "g.txt")
        \\
    );
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "g.txt" }) |p| {
        const d = c.bctx.produced.get(p) orelse return error.MissingOutput;
        try testing.expectEqualStrings(p, try f.cas.get(testing.io, f.arena.allocator(), d));
    }
}

test "a dependency cycle between targets is rejected" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    const src =
        \\def _i(ctx):
        \\    return DefaultInfo()
        \\r = rule(implementation = _i, attrs = {"dep": attrs.label()})
        \\r(name = "a", dep = "b")
        \\r(name = "b", dep = "a")
        \\
    ;
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(src));
}

test "cross-invocation: a cold rebuild over the same cache skips the action" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.ws.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "hello " });
    try f.ws.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "world" });

    const src =
        \\def _i(ctx):
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "cat a.txt b.txt > out.txt"],
        \\                    inputs = ["a.txt", "b.txt"], outputs = ["out.txt"], env = {"PATH": "/usr/bin:/bin"})
        \\r = rule(implementation = _i, attrs = {})
        \\r(name = "g")
        \\
    ;
    // Build 1 (cold cache) — the action runs and is stored.
    {
        const c = try f.context();
        defer c.bctx.deinit();
        try c.bctx.loadAndBuild(src);
        try testing.expectEqual(@as(u64, 1), c.bctx.cached.stats.misses);
        try testing.expectEqual(@as(u64, 0), c.bctx.cached.stats.hits);
    }
    // Build 2 — fresh evaluator over the SAME on-disk cache: HIT, not re-run.
    {
        const c = try f.context();
        defer c.bctx.deinit();
        try c.bctx.loadAndBuild(src);
        try testing.expectEqual(@as(u64, 0), c.bctx.cached.stats.misses);
        try testing.expectEqual(@as(u64, 1), c.bctx.cached.stats.hits);
        const out = c.bctx.produced.get("out.txt") orelse return error.NoOutput;
        try testing.expectEqualStrings("hello world", try f.cas.get(testing.io, f.arena.allocator(), out));
    }
}

// --- shared helpers for the toolchain-backed rust/zig tests ---

/// Set up a real host toolchain for a Fixture (writes the zig-cc link wrapper,
/// discovers rustc/zig). Returns null if the toolchains aren't installed (skip).
fn rustToolchain(f: *Fixture) !?tcfg.Toolchain {
    Io.Dir.accessAbsolute(testing.io, "/usr/bin/zig", .{}) catch return null;
    Io.Dir.accessAbsolute(testing.io, "/usr/bin/rustc", .{}) catch return null;
    try f.ws.writeFile(testing.io, .{ .sub_path = "zig-cc", .data = ZIGCC });
    try f.ws.setFilePermissions(testing.io, "zig-cc", .executable_file, .{});
    return tcfg.discover(f.arena.allocator(), testing.io, .{
        .home = testing.io_instance.environString("HOME") orelse "/root",
        .path = testing.io_instance.environString("PATH") orelse "/usr/bin:/bin",
    });
}

/// Run a produced output binary `name` and return its stdout.
fn runOutput(bctx: *BuildContext, f: *Fixture, name: []const u8) ![]const u8 {
    const a = f.arena.allocator();
    const bin = bctx.produced.get(name) orelse return error.NoBinary;
    var tree = try merkle.Builder.init(a);
    defer tree.deinit();
    try tree.addFile(name, bin, true);
    const root = try tree.build(testing.io, f.cas);
    var argv = [_][]const u8{try std.fmt.allocPrint(a, "./{s}", .{name})};
    const r = try f.exe.execute(a, .{ .argv = &argv }, root, 0, null);
    return f.cas.get(testing.io, a, r.stdout_digest);
}

const GREET_ZIG =
    \\export fn zut_add(a: i32, b: i32) callconv(.c) i32 {
    \\    return a + b;
    \\}
    \\
;
const MAIN_RS =
    \\unsafe extern "C" { fn zut_add(a: i32, b: i32) -> i32; }
    \\fn main() {
    \\    println!("zut_add(2,40) = {}", unsafe { zut_add(2, 40) });
    \\}
    \\
;
const ZIGCC =
    \\#!/bin/sh
    \\exec zig cc "$@"
    \\
;
// `{{`/`}}` are literal braces; `{s}` is the host $HOME (rustup reads ~/.rustup).
test "capstone: a Rust binary links a Zig static library (built-in rules, cross-language)" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    try f.ws.writeFile(testing.io, .{ .sub_path = "greet.zig", .data = GREET_ZIG });
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = MAIN_RS });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    c.bctx.loadAndBuild(
        \\load("@builtin//:zig.bzl", "zig_library")
        \\load("@builtin//:rust.bzl", "rust_binary")
        \\zig_library(name = "greet", src = "greet.zig", libname = "greet")
        \\rust_binary(name = "hello", crate_root = "main.rs", srcs = ["main.rs"], edition = "2021", out = "hello", native_deps = [":greet"])
        \\
    ) catch |err| {
        std.debug.print("capstone build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "hello"), "= 42") != null);
}

const RUST_MAIN =
    \\mod math;
    \\fn main() {
    \\    println!("fib(10) = {}", math::fib(10));
    \\}
    \\
;
const RUST_MATH =
    \\pub fn fib(n: u64) -> u64 {
    \\    if n < 2 { n } else { fib(n - 1) + fib(n - 2) }
    \\}
    \\
;
test "a pure multi-module Rust binary builds and runs (built-in rust_binary)" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = RUST_MAIN });
    try f.ws.writeFile(testing.io, .{ .sub_path = "math.rs", .data = RUST_MATH });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "rust_binary")
        \\rust_binary(name = "demo", crate_root = "main.rs", srcs = ["main.rs", "math.rs"], edition = "2021", out = "demo")
        \\
    ) catch |err| {
        std.debug.print("pure-rust build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "demo"), "fib(10) = 55") != null);
}

// A real `.crate` (gzip(tar): mymath-0.1.0/{Cargo.toml,src/lib.rs} where lib.rs is
// `pub fn add(a,b)->i32`) — the same archive format `zut fetch` downloads.
const MYMATH_CRATE = @embedFile("../crates/testdata/mymath-0.1.0.crate");
const MYMATH_SHA256 = "e95026db00882074206e651cb47a171237422a7868c2e068a78eabd7f4ab4436";
const VENDOR_MAIN =
    \\fn main() { println!("mymath::add = {}", mymath::add(40, 2)); }
    \\
;
test "a vendored crates.io library (grafted source Tree) builds and a binary uses it" {
    const archive = @import("../crates/archive.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = VENDOR_MAIN });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;

    // Simulate `zut fetch`: verify + unpack the crate into a CAS Tree, register it.
    const tree = try archive.unpackToTree(testing.allocator, testing.io, f.cas, MYMATH_CRATE, MYMATH_SHA256);
    try c.bctx.addVendoredTree("mymath 0.1.0", tree);

    // The generated-BUILD shape: crate_library grafts the pinned source Tree at a
    // mount; a first-party binary depends on it by label.
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "crate_library", "rust_binary")
        \\crate_library(
        \\    name = "mymath",
        \\    crate_name = "mymath",
        \\    crate_root = "vendor/mymath/src/lib.rs",
        \\    src_tree = crate_tree("mymath 0.1.0", "vendor/mymath"),
        \\    edition = "2021",
        \\)
        \\rust_binary(name = "app", crate_root = "main.rs", srcs = ["main.rs"], edition = "2021", out = "app", deps = [":mymath"])
        \\
    ) catch |err| {
        std.debug.print("vendored-crate build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "app"), "mymath::add = 42") != null);
}

test "the generated //crates/BUILD parses and builds (model -> gen -> hermetic build)" {
    const archive = @import("../crates/archive.zig");
    const gen = @import("../crates/gen.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;
    const a = f.arena.allocator();

    // Render the //crates/BUILD from a resolved model and write it to the workspace
    // package (exactly what `zut fetch` will commit).
    const build_text = try gen.render(a, &.{.{
        .name = "mymath",
        .version = "0.1.0",
        .crate_name = "mymath",
        .edition = "2021",
    }});
    try f.ws.createDirPath(testing.io, "crates");
    try f.ws.writeFile(testing.io, .{ .sub_path = "crates/BUILD", .data = build_text });
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = VENDOR_MAIN });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    const tree = try archive.unpackToTree(testing.allocator, testing.io, f.cas, MYMATH_CRATE, MYMATH_SHA256);
    try c.bctx.addVendoredTree("mymath 0.1.0", tree);

    // Root BUILD (inline) deps on the generated crate target by label; the //crates
    // package is loaded on demand.
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "rust_binary")
        \\rust_binary(name = "app", crate_root = "main.rs", srcs = ["main.rs"], edition = "2021", out = "app", deps = ["//crates:mymath-0.1.0"])
        \\
    ) catch |err| {
        std.debug.print("generated-BUILD build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "app"), "mymath::add = 42") != null);
}

const CRATE_MATH =
    \\pub fn fib(n: u64) -> u64 {
    \\    if n < 2 { n } else { fib(n - 1) + fib(n - 2) }
    \\}
    \\
;
// `util` depends on `math` (so app -> util -> math is a transitive chain).
const CRATE_UTIL =
    \\pub fn describe(n: u64) -> String {
    \\    format!("fib({}) = {}", n, math::fib(n))
    \\}
    \\
;
const CRATE_APP =
    \\fn main() {
    \\    println!("{}", util::describe(10));
    \\}
    \\
;

test "multi-crate Rust: a binary links transitive rust_library deps (app -> util -> math)" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    try f.ws.writeFile(testing.io, .{ .sub_path = "math.rs", .data = CRATE_MATH });
    try f.ws.writeFile(testing.io, .{ .sub_path = "util.rs", .data = CRATE_UTIL });
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = CRATE_APP });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "rust_library", "rust_binary")
        \\rust_library(name = "math", crate_name = "math", crate_root = "math.rs", srcs = ["math.rs"], edition = "2021")
        \\rust_library(name = "util", crate_name = "util", crate_root = "util.rs", srcs = ["util.rs"], edition = "2021", deps = [":math"])
        \\rust_binary(name = "app", crate_root = "main.rs", srcs = ["main.rs"], edition = "2021", out = "app", deps = [":util"])
        \\
    ) catch |err| {
        std.debug.print("multi-crate build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "app"), "fib(10) = 55") != null);
}

const MP_MAIN =
    \\fn main() { println!("fib(10) = {}", math::fib(10)); }
    \\
;
const MP_LIB_BUILD =
    \\load("@builtin//:rust.bzl", "rust_library")
    \\rust_library(name = "math", crate_name = "math", crate_root = "mathlib/math.rs", srcs = ["mathlib/math.rs"], edition = "2021")
    \\
;
const MP_ROOT_BUILD =
    \\load("@builtin//:rust.bzl", "rust_binary")
    \\rust_binary(name = "app", crate_root = "main.rs", srcs = ["main.rs"], edition = "2021", out = "app", deps = ["//mathlib:math"])
    \\
;

test "multi-package: a binary depends on a rust_library in another package (//mathlib:math)" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    // A workspace with two packages: root BUILD + mathlib/BUILD.
    try f.ws.createDirPath(testing.io, "mathlib");
    try f.ws.writeFile(testing.io, .{ .sub_path = "mathlib/math.rs", .data = CRATE_MATH });
    try f.ws.writeFile(testing.io, .{ .sub_path = "mathlib/BUILD", .data = MP_LIB_BUILD });
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = MP_MAIN });
    try f.ws.writeFile(testing.io, .{ .sub_path = "BUILD", .data = MP_ROOT_BUILD });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    // Demand-rooted: //:app loads the root package, then //mathlib:math's package
    // on demand, builds both, and nothing else.
    c.bctx.buildLabel("//:app") catch |err| {
        std.debug.print("multi-package build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "app"), "fib(10) = 55") != null);
}

test "multi-package: a cross-package dep loads the dep's package on demand (no toolchain)" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    try f.ws.createDirPath(testing.io, "lib");
    try f.ws.writeFile(testing.io, .{ .sub_path = "lib/BUILD", .data =
        \\def _i(ctx):
        \\    return DefaultInfo(files = [])
        \\thing = rule(implementation = _i, attrs = {})
        \\thing(name = "thing")
        \\
    });
    try f.ws.writeFile(testing.io, .{ .sub_path = "BUILD", .data =
        \\def _i(ctx):
        \\    if len(ctx.attr.deps) != 1:
        \\        fail("expected the cross-package dep")
        \\    return DefaultInfo(files = [])
        \\app = rule(implementation = _i, attrs = {"deps": attrs.label_list()})
        \\app(name = "app", deps = ["//lib:thing"])
        \\
    });
    try c.bctx.buildLabel("//:app");
    // Both targets analyzed (app + the on-demand-loaded //lib:thing), nothing else.
    try testing.expectEqual(@as(u64, 2), c.bctx.analysis_computes);
}

const RUST_TEST_SRC =
    \\#[test]
    \\fn arithmetic() { assert_eq!(2 + 2, 4); }
    \\#[test]
    \\fn strings() { assert_eq!(format!("{}-{}", 1, 2), "1-2"); }
    \\
;

test "rust_test: a --test crate compiles and its harness runs green (built-in rust_test)" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    try f.ws.writeFile(testing.io, .{ .sub_path = "tests.rs", .data = RUST_TEST_SRC });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "rust_test")
        \\rust_test(name = "checks", crate_root = "tests.rs", srcs = ["tests.rs"], edition = "2021", out = "checks")
        \\
    ) catch |err| {
        std.debug.print("rust_test build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "checks"), "test result: ok. 2 passed") != null);
}

const BUILD_RS_SCRIPT =
    \\fn main() {
    \\    println!("cargo::rustc-cfg=have_zut");
    \\}
    \\
;
const BUILD_RS_MAIN =
    \\#[cfg(have_zut)]
    \\fn tag() -> &'static str { "ZUT" }
    \\#[cfg(not(have_zut))]
    \\fn tag() -> &'static str { "plain" }
    \\fn main() { println!("tag={}", tag()); }
    \\
;

test "build.rs: a build script's rustc-cfg directive reaches the crate compile" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    try f.ws.writeFile(testing.io, .{ .sub_path = "build.rs", .data = BUILD_RS_SCRIPT });
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = BUILD_RS_MAIN });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "rust_build_script", "rust_binary")
        \\rust_build_script(name = "bs", script = "build.rs", edition = "2021")
        \\rust_binary(name = "app", crate_root = "main.rs", srcs = ["main.rs"], build_script = ":bs", edition = "2021", out = "app")
        \\
    ) catch |err| {
        std.debug.print("build.rs build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    // "tag=ZUT" only if --cfg have_zut (from the build script) reached the compile.
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "app"), "tag=ZUT") != null);
}

const CODEGEN_SCRIPT =
    \\use std::io::Write;
    \\fn main() {
    \\    let dir = std::env::var("OUT_DIR").unwrap();
    \\    assert!(!std::env::var("CARGO_MANIFEST_DIR").unwrap().is_empty());
    \\    let mut f = std::fs::File::create(format!("{}/generated.rs", dir)).unwrap();
    \\    write!(f, "pub fn answer() -> u32 {{ 42 }}").unwrap();
    \\}
    \\
;
const CODEGEN_MAIN =
    \\include!(concat!(env!("OUT_DIR"), "/generated.rs"));
    \\fn main() { println!("answer = {}", answer()); }
    \\
;

test "build.rs OUT_DIR codegen: generated .rs (captured as a Tree) is include!d" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    try f.ws.writeFile(testing.io, .{ .sub_path = "build.rs", .data = CODEGEN_SCRIPT });
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = CODEGEN_MAIN });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "rust_build_script", "rust_binary")
        \\rust_build_script(name = "bs", script = "build.rs", edition = "2021")
        \\rust_binary(name = "app", crate_root = "main.rs", srcs = ["main.rs"], build_script = ":bs", edition = "2021", out = "app")
        \\
    ) catch |err| {
        std.debug.print("codegen build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "app"), "answer = 42") != null);
}

const PM_SRC =
    \\extern crate proc_macro;
    \\use proc_macro::TokenStream;
    \\#[proc_macro]
    \\pub fn make_answer(_item: TokenStream) -> TokenStream {
    \\    "pub fn answer() -> u32 { 42 }".parse().unwrap()
    \\}
    \\
;
const PM_MAIN =
    \\use pm::make_answer;
    \\make_answer!();
    \\fn main() { println!("answer = {}", answer()); }
    \\
;

test "proc-macro: a rust_proc_macro dylib expands at the consumer's compile time" {
    var f = try Fixture.init();
    defer f.deinit();
    var tc = (try rustToolchain(&f)) orelse return error.SkipZigTest;

    try f.ws.writeFile(testing.io, .{ .sub_path = "pm.rs", .data = PM_SRC });
    try f.ws.writeFile(testing.io, .{ .sub_path = "main.rs", .data = PM_MAIN });

    const c = try f.context();
    defer c.bctx.deinit();
    c.bctx.toolchain = &tc;
    c.bctx.loadAndBuild(
        \\load("@builtin//:rust.bzl", "rust_proc_macro", "rust_binary")
        \\rust_proc_macro(name = "pm", crate_name = "pm", crate_root = "pm.rs", srcs = ["pm.rs"], edition = "2021")
        \\rust_binary(name = "app", crate_root = "main.rs", srcs = ["main.rs"], edition = "2021", out = "app", macros = [":pm"])
        \\
    ) catch |err| {
        std.debug.print("proc-macro build failed: {any} ({s})\n", .{ err, c.ev.err_msg });
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, try runOutput(c.bctx, &f, "app"), "answer = 42") != null);
}

test "analysis on DICE: a shared dependency in a diamond is analyzed once" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    // Diamond: a → {b, c} → d. d is shared; DICE must analyze it once.
    try c.bctx.loadAndBuild(
        \\def _impl(ctx):
        \\    return DefaultInfo(files = [])
        \\leaf = rule(implementation = _impl, attrs = {})
        \\node = rule(implementation = _impl, attrs = {"deps": attrs.label_list()})
        \\leaf(name = "d")
        \\node(name = "b", deps = [":d"])
        \\node(name = "c", deps = [":d"])
        \\node(name = "a", deps = [":b", ":c"])
        \\
    );
    // Four distinct targets, each analyzed exactly once (d not re-analyzed for c).
    try testing.expectEqual(@as(u64, 4), c.bctx.analysis_computes);
}

test "analysis on DICE: a dependency cycle is reported" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(
        \\def _impl(ctx):
        \\    return DefaultInfo(files = [])
        \\node = rule(implementation = _impl, attrs = {"deps": attrs.label_list()})
        \\node(name = "x", deps = [":y"])
        \\node(name = "y", deps = [":x"])
        \\
    ));
}

test "load() binds symbols from a .bzl module (positional + alias)" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.ws.writeFile(testing.io, .{ .sub_path = "defs.bzl", .data =
        \\K = 7
        \\def helper(n):
        \\    return n * 2
        \\
    });
    const c = try f.context();
    defer c.bctx.deinit();
    try c.bctx.loadAndBuild(
        \\load("//:defs.bzl", "K", double = "helper")
        \\x = K + double(10)
        \\
    );
    try testing.expectEqual(@as(i64, 27), c.ev.globals.get("x").?.int); // 7 + 10*2
}

test "instantiating a target at .bzl top level is rejected (only BUILD may define targets)" {
    var f = try Fixture.init();
    defer f.deinit();
    // A .bzl defines a rule AND tries to instantiate it — illegal: a .bzl is
    // cached by path and evaluated once, so a target defined here would register
    // under whichever package loaded it first and silently vanish elsewhere.
    try f.ws.writeFile(testing.io, .{ .sub_path = "defs.bzl", .data =
        \\def _i(ctx): return DefaultInfo(files = [])
        \\thing = rule(implementation = _i, attrs = {})
        \\thing(name = "leaked")
        \\
    });
    const c = try f.context();
    defer c.bctx.deinit();
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(
        \\load("//:defs.bzl", "thing")
        \\
    ));
}

test "a builtin module does not collide with a workspace file of the same basename" {
    var f = try Fixture.init();
    defer f.deinit();
    // A workspace `rust.bzl` exporting its OWN symbol. If the builtin and the
    // workspace file shared a cache key, one would shadow the other; instead both
    // resolve independently in the same BUILD.
    try f.ws.writeFile(testing.io, .{ .sub_path = "rust.bzl", .data = "WS = 99\n" });
    const c = try f.context();
    defer c.bctx.deinit();
    // Both loads succeed (neither shadows the other), the workspace symbol
    // resolves, and the builtin symbol is bound — proving they are distinct.
    try c.bctx.loadAndBuild(
        \\load("//:rust.bzl", "WS")
        \\load("@builtin//:rust.bzl", "rust_binary")
        \\ws = WS
        \\
    );
    try testing.expectEqual(@as(i64, 99), c.ev.globals.get("ws").?.int);
    try testing.expect(c.ev.globals.get("rust_binary") != null);
    // Two distinct cache entries: "rust.bzl" (workspace) and "@builtin//rust.bzl".
    try testing.expectEqual(@as(usize, 2), c.bctx.module_cache.count());
}

test "load() rejects a module path that escapes the workspace" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    // `//../...` would resolve outside the workspace — must be rejected, not read.
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(
        \\load("//../../etc/passwd", "x")
        \\
    ));
}

test "load() detects an import cycle instead of overflowing the stack" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.ws.writeFile(testing.io, .{ .sub_path = "a.bzl", .data =
        \\load("//:b.bzl", "B")
        \\A = 1
        \\
    });
    try f.ws.writeFile(testing.io, .{ .sub_path = "b.bzl", .data =
        \\load("//:a.bzl", "A")
        \\B = 2
        \\
    });
    const c = try f.context();
    defer c.bctx.deinit();
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(
        \\load("//:a.bzl", "A")
        \\
    ));
}

test "load() treats differently-spelled module strings as one module" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.ws.writeFile(testing.io, .{ .sub_path = "defs.bzl", .data = "K = 5\n" });
    const c = try f.context();
    defer c.bctx.deinit();
    // `//:defs.bzl` and `:defs.bzl` resolve to the same file: one cache entry,
    // evaluated once (no "duplicate" surprises, no second Env).
    try c.bctx.loadAndBuild(
        \\load("//:defs.bzl", "K")
        \\load(":defs.bzl", k2 = "K")
        \\total = K + k2
        \\
    );
    try testing.expectEqual(@as(i64, 10), c.ev.globals.get("total").?.int);
    try testing.expectEqual(@as(usize, 1), c.bctx.module_cache.count());
}

test "load() resolves a rule defined in a .bzl, used in BUILD" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.ws.writeFile(testing.io, .{ .sub_path = "rules.bzl", .data =
        \\def _impl(ctx):
        \\    ctx.actions.run(executable = "/bin/sh", arguments = ["-c", "printf hi > o.txt"],
        \\                    inputs = [], outputs = ["o.txt"], env = {"PATH": "/usr/bin:/bin"})
        \\writer = rule(implementation = _impl, attrs = {})
        \\
    });
    const c = try f.context();
    defer c.bctx.deinit();
    try c.bctx.loadAndBuild(
        \\load("//:rules.bzl", "writer")
        \\writer(name = "w")
        \\
    );
    const out = c.bctx.produced.get("o.txt") orelse return error.NoOutput;
    try testing.expectEqualStrings("hi", try f.cas.get(testing.io, f.arena.allocator(), out));
}

test "rule without implementation is an error" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild("r = rule(attrs = {})\n"));
}

test "an attr that isn't an attrs.* value is rejected at rule definition" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    // `"deps": []` is not an attrs.* marker — caught at rule(), not silently typed as string.
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(
        \\def _i(ctx):
        \\    return DefaultInfo()
        \\r = rule(implementation = _i, attrs = {"deps": []})
        \\
    ));
}

test "an omitted label_list attr defaults to an empty list on ctx.attr" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    // Reading ctx.attr.deps (omitted) must yield [] (len 0), not a missing-field error.
    try c.bctx.loadAndBuild(
        \\def _i(ctx):
        \\    if len(ctx.attr.deps) != 0:
        \\        fail("expected empty deps")
        \\    return DefaultInfo(files = [])
        \\r = rule(implementation = _i, attrs = {"deps": attrs.label_list()})
        \\r(name = "x")
        \\
    );
}

test "action input path traversal is rejected" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    const src =
        \\def _i(ctx):
        \\    ctx.actions.run(executable = "/bin/true", inputs = ["../../etc/passwd"], outputs = [])
        \\r = rule(implementation = _i, attrs = {})
        \\r(name = "t")
        \\
    ;
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(src));
}

test "duplicate target name is rejected" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    const src =
        \\def _i(ctx):
        \\    return DefaultInfo()
        \\r = rule(implementation = _i, attrs = {})
        \\r(name = "dup")
        \\r(name = "dup")
        \\
    ;
    try testing.expectError(error.StarlarkError, c.bctx.loadAndBuild(src));
}

test "provider and struct values" {
    var f = try Fixture.init();
    defer f.deinit();
    const c = try f.context();
    defer c.bctx.deinit();
    try c.bctx.loadAndBuild(
        \\Info = provider(name = "Info")
        \\p = Info(version = 3)
        \\v = p.version
        \\s = struct(x = 1, y = "hi")
        \\sx = s.x
        \\
    );
    try testing.expectEqual(@as(i64, 3), c.ev.globals.get("v").?.int);
    try testing.expectEqual(@as(i64, 1), c.ev.globals.get("sx").?.int);
    try testing.expectEqualStrings("Info", c.ev.globals.get("p").?.strukt.type_name);
}
