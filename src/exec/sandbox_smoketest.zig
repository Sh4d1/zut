//! Standalone smoketests for the Linux sandbox tiers. Run as their own
//! single-process executable (`zig build test` depends on it) because the
//! sandbox `fork()`s, which can't run inside Zig's multithreaded test harness.
//!
//! Besides the tier mechanics (runSmoketests / runLandlockSmoketests), this also
//! drives a *real* Rust+Zig build through the full rule layer under the namespace
//! tier — the one place a real toolchain runs hermetically (the in-process rules
//! tests use the prep tier). If this passes, the overlay execroot, recursive-ro
//! host, and toolchain env all cooperate with rustc/zig for an actual build.

const std = @import("std");
const Io = std.Io;
const zut = @import("zut");

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.page_allocator;
    // Seed the Io with the process environ so toolchain actions can resolve HOME
    // (rustup) and PATH (the zig cc link driver).
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = init.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try zut.sandbox_linux.runSmoketests(gpa, io);
    try zut.sandbox_linux.runLandlockSmoketests(gpa, io);
    try realBuildSmoketest(gpa, io, &threaded);
}

const GREET_ZIG =
    \\export fn zut_add(a: i32, b: i32) callconv(.c) i32 {
    \\    return a + b;
    \\}
    \\
;
const MAIN_RS =
    \\unsafe extern "C" { fn zut_add(a: i32, b: i32) -> i32; }
    \\fn main() { println!("zut_add(2,40) = {}", unsafe { zut_add(2, 40) }); }
    \\
;
const ZIGCC =
    \\#!/bin/sh
    \\exec zig cc "$@"
    \\
;
// Drives the *shipped* built-in rules (the same @builtin prelude `zut build`
// uses), so this exercises them end to end under the namespace tier.
const BUILD =
    \\load("@builtin//:zig.bzl", "zig_library")
    \\load("@builtin//:rust.bzl", "rust_binary")
    \\zig_library(name = "greet", src = "greet.zig", libname = "greet")
    \\rust_binary(name = "hello", crate_root = "main.rs", srcs = ["main.rs"], edition = "2021", out = "hello", native_deps = [":greet"])
    \\
;

/// Build & run the Rust+Zig hello hermetically under the **namespace** tier, via
/// the real rule layer. SKIPs if userns or the toolchains are unavailable.
fn realBuildSmoketest(gpa: std.mem.Allocator, io: Io, threaded: *std.Io.Threaded) !void {
    if (!zut.sandbox_linux.nsAvailable()) {
        zut.log.out("build smoketest: userns unavailable — SKIP\n", .{});
        return;
    }
    Io.Dir.accessAbsolute(io, "/usr/bin/zig", .{}) catch {
        zut.log.out("build smoketest: no zig/rustc — SKIP\n", .{});
        return;
    };
    Io.Dir.accessAbsolute(io, "/usr/bin/rustc", .{}) catch return;

    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, ".zig-cache/ns-build") catch {};
    var ws = try cwd.createDirPathOpen(io, ".zig-cache/ns-build", .{});
    defer {
        ws.close(io);
        cwd.deleteTree(io, ".zig-cache/ns-build") catch {};
    }
    try ws.writeFile(io, .{ .sub_path = "greet.zig", .data = GREET_ZIG });
    try ws.writeFile(io, .{ .sub_path = "main.rs", .data = MAIN_RS });
    try ws.writeFile(io, .{ .sub_path = "zig-cc", .data = ZIGCC });
    try ws.setFilePermissions(io, "zig-cc", .executable_file, .{});

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var cas = try zut.cas.Cas.open(io, ws, ".zut/cas", .blake3);
    defer cas.close(io);
    var cache = try zut.action_cache.ActionCache.open(io, ws, ".zut/ac", .blake3);
    defer cache.close(io);
    var work = try ws.createDirPathOpen(io, ".zut/work", .{});
    defer work.close(io);
    var exe = zut.executor.Executor.init(gpa, io, cas, work);
    exe.sandbox = .namespace;

    var tc = zut.toolchain.discover(a, io, .{
        .home = threaded.environString("HOME") orelse "/root",
        .path = threaded.environString("PATH") orelse "/usr/bin:/bin",
    });
    const ev = try zut.starlark.eval.Evaluator.init(a);
    var bctx = zut.starlark.rules.BuildContext.init(a, gpa, ev, io, cas, &exe, &cache, ws);
    bctx.toolchain = &tc;
    try bctx.install();
    bctx.loadAndBuild(BUILD) catch |err| switch (err) {
        // An environment that allows a user namespace but not the mounts/pivot
        // (restricted CI, AppArmor) surfaces here as SandboxSetupFailed — SKIP.
        error.SandboxSetupFailed => {
            zut.log.out("build smoketest: namespace setup unavailable in this environment — SKIP\n", .{});
            return;
        },
        else => {
            zut.log.out("build smoketest FAILED: {s} ({s})\n", .{ @errorName(err), ev.err_msg });
            return err;
        },
    };

    // Run the produced binary under the namespace tier and check its output.
    const bin = bctx.produced.get("hello") orelse return error.NoBinary;
    var tree = try zut.merkle.Builder.init(gpa);
    defer tree.deinit();
    try tree.addFile("hello", bin, true);
    const root = try tree.build(io, cas);
    var argv = [_][]const u8{"./hello"};
    const r = try exe.execute(a, .{ .argv = &argv }, root, 0, null);
    const out = try cas.get(io, a, r.stdout_digest);
    if (std.mem.indexOf(u8, out, "= 42") == null) return error.BuildSmoketestWrongOutput;
    zut.log.out("build smoketest: Rust binary + Zig lib built & ran under the namespace+overlay tier → \"{s}\"\n", .{std.mem.trimEnd(u8, out, "\n")});
}
