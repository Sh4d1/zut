//! Host toolchain discovery + configuration (§8).
//!
//! Resolves the `rustc`/`zig` driver executables to absolute paths, probes their
//! versions, and assembles the environment the tools need (HOME for rustup's
//! proxy, PATH for the `zig cc` link driver, a writable cache dir). This is what
//! lets a `BUILD`/`.bzl` reference `ctx.toolchain` instead of baking `$HOME` and
//! `/usr/bin/rustc` — those host specifics live here, discovered once.
//!
//! Each tool's **identity** — its `--version` line plus a cheap stat stamp
//! (size + mtime) of the driver binary — is exported into its env as
//! `ZUT_<LANG>_TOOLCHAIN`. Because the action's env is part of its cache key, a
//! compiler change invalidates exactly the actions that used that toolchain (the
//! version string catches rustup toolchain switches behind a constant proxy
//! binary; the stat stamp catches a rebuild/reinstall at the same version) —
//! closing the "stale cache hit after a compiler change" hole without reading
//! hundreds of MB of compiler per build, and without polluting anything the
//! compiler cares about (it ignores the unknown var).
//!
//! Honest scope: the identity is stat-based, not a content hash, so a binary swap
//! preserving size+mtime wouldn't invalidate; and the toolchain is still *read
//! from* the (read-only) host — not materialized into the CAS, sysroot untracked.
//! Full input hermeticity (compiler + sysroot as declared CAS inputs) is a later
//! step (needs a pinned/relocatable toolchain).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ac = @import("core/action_cache.zig");
const StringPair = ac.StringPair;

pub const Tool = struct {
    /// Absolute path to the driver, or "" if not found.
    exe: []const u8 = "",
    /// First line of `--version`, or "unknown".
    version: []const u8 = "unknown",
    /// Cheap stat stamp of the driver binary ("size:mtime_ns", or "" if
    /// unreadable), folded into the cache identity alongside the version so a
    /// rebuilt/reinstalled compiler invalidates even at the same version — without
    /// reading (and BLAKE3-ing) hundreds of MB on every build. A full content
    /// hash would only additionally catch a swap that preserves size+mtime; that
    /// needs a pinned/CAS toolchain (a later step), not a per-build read.
    stamp: []const u8 = "",
    /// Host target triple (rustc only; "" otherwise), e.g.
    /// "x86_64-unknown-linux-gnu" — for build-script TARGET/HOST + cross-compile.
    host: []const u8 = "",

    pub fn available(self: Tool) bool {
        return self.exe.len != 0;
    }
    /// The cache-key identity: version + driver stat stamp.
    pub fn identity(self: Tool, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s} {s}", .{ self.version, self.stamp });
    }
};

pub const Toolchain = struct {
    rust: Tool = .{},
    /// cargo ships with the rust toolchain but is a *separate* tool: it's used by
    /// the crates.io importer (dependency resolution / fetch), not by the hermetic
    /// rustc compile actions — so its identity is deliberately kept out of the
    /// rustc action env (a cargo change must not invalidate every compile). The
    /// importer folds `cargo.identity()` into its own action env instead.
    cargo: Tool = .{},
    zig: Tool = .{},
    home: []const u8 = "",
    path: []const u8 = "/usr/bin:/bin",
    /// Writable cache dir for the toolchains (the zig cache). Lives on the
    /// sandbox tmpfs at run time.
    cache_dir: []const u8 = "/tmp/zut-cache",

    /// The env a rule should hand an action for `lang` ("rust" or "zig"): PATH,
    /// HOME, the zig cache dirs, and the `ZUT_<LANG>_TOOLCHAIN` identity marker.
    /// Sorted; safe to pass straight into a Command (whose digest hashes env).
    pub fn env(self: Toolchain, arena: Allocator, lang: []const u8) ![]StringPair {
        const tool = if (std.mem.eql(u8, lang, "rust")) self.rust else self.zig;
        const marker = try std.fmt.allocPrint(arena, "ZUT_{s}_TOOLCHAIN", .{upper(lang)});
        var list: std.ArrayListUnmanaged(StringPair) = .empty;
        try list.append(arena, .{ .name = "PATH", .value = self.path });
        try list.append(arena, .{ .name = "HOME", .value = self.home });
        try list.append(arena, .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = self.cache_dir });
        try list.append(arena, .{ .name = "ZIG_LOCAL_CACHE_DIR", .value = self.cache_dir });
        try list.append(arena, .{ .name = marker, .value = try tool.identity(arena) });
        return list.toOwnedSlice(arena);
    }

    /// A minimal env for *running* a built artifact (e.g. a test binary): just
    /// PATH and HOME, so the run's cache key doesn't drag in toolchain markers.
    pub fn testEnv(self: Toolchain, arena: Allocator) ![]StringPair {
        var list: std.ArrayListUnmanaged(StringPair) = .empty;
        try list.append(arena, .{ .name = "PATH", .value = self.path });
        try list.append(arena, .{ .name = "HOME", .value = self.home });
        return list.toOwnedSlice(arena);
    }
};

fn upper(s: []const u8) []const u8 {
    if (std.mem.eql(u8, s, "rust")) return "RUST";
    if (std.mem.eql(u8, s, "zig")) return "ZIG";
    return "TOOL";
}

pub const DiscoverOptions = struct {
    home: []const u8 = "",
    path: []const u8 = "/usr/bin:/bin",
    cache_dir: []const u8 = "/tmp/zut-cache",
    /// Explicit driver overrides (e.g. from $ZUT_RUSTC / $ZUT_ZIG / $ZUT_CARGO);
    /// "" = search.
    rustc: []const u8 = "",
    cargo: []const u8 = "",
    zig: []const u8 = "",
};

/// Discover the host toolchains. Each tool is resolved to an absolute path
/// (override → PATH search → /usr/bin) and version-probed; a tool that can't be
/// found or probed is left unavailable rather than failing the whole discovery.
pub fn discover(arena: Allocator, io: Io, opts: DiscoverOptions) Toolchain {
    var rust = resolveTool(arena, io, opts, opts.rustc, "rustc", &.{"--version"});
    if (rust.available()) rust.host = probeHost(arena, io, rust.exe);
    return .{
        .rust = rust,
        .cargo = resolveTool(arena, io, opts, opts.cargo, "cargo", &.{"--version"}),
        .zig = resolveTool(arena, io, opts, opts.zig, "zig", &.{"version"}),
        .home = opts.home,
        .path = opts.path,
        .cache_dir = opts.cache_dir,
    };
}

/// The compiler's host target triple, from `rustc -vV` ("host: <triple>"), or ""
/// — exposed as ctx.toolchain.rust.host so rules can set TARGET/HOST for build
/// scripts (and, later, drive cross-compilation).
fn probeHost(arena: Allocator, io: Io, exe: []const u8) []const u8 {
    const r = std.process.run(arena, io, .{ .argv = &.{ exe, "-vV" }, .stdout_limit = .limited(64 * 1024) }) catch return "";
    if (r.term != .exited or r.term.exited != 0) return "";
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "host: "))
            return arena.dupe(u8, std.mem.trim(u8, line["host: ".len..], " \t\r")) catch "";
    }
    return "";
}

fn resolveTool(arena: Allocator, io: Io, opts: DiscoverOptions, override: []const u8, name: []const u8, version_args: []const []const u8) Tool {
    const exe = which(arena, io, override, name, opts.path) orelse return .{};
    const version = probeVersion(arena, io, exe, version_args) orelse "unknown";
    return .{ .exe = exe, .version = version, .stamp = probeStamp(arena, io, exe) };
}

/// "size:mtime_ns" of the driver binary, or "" if it can't be stat'd. A stat is
/// cheap (no read), so discovery doesn't add I/O proportional to toolchain size.
fn probeStamp(arena: Allocator, io: Io, exe: []const u8) []const u8 {
    // Absolute path → openat ignores the dir handle, so cwd() is just a handle.
    const st = Io.Dir.cwd().statFile(io, exe, .{}) catch return "";
    return std.fmt.allocPrint(arena, "{d}:{d}", .{ st.size, st.mtime.nanoseconds }) catch "";
}

/// Resolve `name` to an absolute path: an accessible override wins; else search
/// `path`; else try /usr/bin/<name>. Returns null if nothing is accessible.
fn which(arena: Allocator, io: Io, override: []const u8, name: []const u8, path: []const u8) ?[]const u8 {
    if (override.len != 0) {
        if (accessible(io, override)) return override;
        return null;
    }
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        const cand = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }) catch return null;
        if (accessible(io, cand)) return cand;
    }
    const fallback = std.fmt.allocPrint(arena, "/usr/bin/{s}", .{name}) catch return null;
    if (accessible(io, fallback)) return fallback;
    return null;
}

fn accessible(io: Io, abs_path: []const u8) bool {
    Io.Dir.accessAbsolute(io, abs_path, .{}) catch return false;
    return true;
}

/// Run `<exe> <args...>` and return the trimmed first line of stdout, or null on
/// any failure (so an un-probeable tool degrades to "unknown" rather than aborting).
fn probeVersion(arena: Allocator, io: Io, exe: []const u8, args: []const []const u8) ?[]const u8 {
    const argv = arena.alloc([]const u8, args.len + 1) catch return null;
    argv[0] = exe;
    for (args, 0..) |a, i| argv[i + 1] = a;
    const r = std.process.run(arena, io, .{ .argv = argv, .stdout_limit = .limited(64 * 1024) }) catch return null;
    if (r.term != .exited or r.term.exited != 0) return null;
    const line = std.mem.sliceTo(r.stdout, '\n');
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return null;
    return arena.dupe(u8, trimmed) catch null;
}

test "cargo is a separate tool, deliberately kept out of the rustc action env" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tc = Toolchain{
        .rust = .{ .exe = "/usr/bin/rustc", .version = "rustc 1.2.3", .stamp = "1:2" },
        .cargo = .{ .exe = "/usr/bin/cargo", .version = "cargo 1.2.3", .stamp = "3:4" },
        .home = "/home/u",
    };
    // cargo has its own identity, distinct from rustc's.
    try testing.expectEqualStrings("/usr/bin/cargo", tc.cargo.exe);
    try testing.expect(!std.mem.eql(u8, try tc.cargo.identity(a), try tc.rust.identity(a)));
    // The rustc action env must NOT mention cargo (a cargo change must not
    // invalidate every compile — the importer folds cargo's identity in itself).
    for (try tc.env(a, "rust")) |kv| {
        try testing.expect(std.mem.indexOf(u8, kv.value, "cargo") == null);
        try testing.expect(std.mem.indexOf(u8, kv.name, "CARGO") == null);
    }
}

test "env carries the version marker for cache-key tracking" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tc = Toolchain{ .rust = .{ .exe = "/usr/bin/rustc", .version = "rustc 1.2.3", .stamp = "4096:1700000000" }, .home = "/home/u" };
    const e = try tc.env(a, "rust");
    var found_marker = false;
    var found_home = false;
    for (e) |kv| {
        if (std.mem.eql(u8, kv.name, "ZUT_RUST_TOOLCHAIN")) {
            found_marker = true;
            // identity = version + driver stat stamp, so both invalidate the key.
            try testing.expect(std.mem.indexOf(u8, kv.value, "rustc 1.2.3") != null);
            try testing.expect(std.mem.indexOf(u8, kv.value, "4096:1700000000") != null);
        }
        if (std.mem.eql(u8, kv.name, "HOME")) {
            found_home = true;
            try testing.expectEqualStrings("/home/u", kv.value);
        }
    }
    try testing.expect(found_marker and found_home);
}
