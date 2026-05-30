//! Actions and the action cache (§3.3).
//!
//! Split into `Command` and `Action` as REAPI does:
//!   - `Command` holds argv, env, declared outputs, working dir. It is a CAS
//!     blob; its digest is `command_digest`.
//!   - `Action` references `command_digest` + the `input_root_digest` plus
//!     timeout/salt/do_not_cache and the `platform` (REAPI v2.2 carries platform
//!     on the Action, not the Command). Its canonical digest is the **action
//!     digest** — the single cache key.
//!
//! The `ActionCache` is a mutable map `action_digest → ActionResult`. The result
//! records *which* output blobs (by digest) the action produced; the blobs
//! themselves live in the CAS. `salt` lets a poisoned cache be namespaced away
//! without touching real inputs; `do_not_cache` marks an action whose result
//! must never be stored.
//!
//! Canonical encodings (so digests are reproducible): argv keeps its order; env,
//! output paths, and platform properties are sorted by a *total* order (name
//! then value) so ties can't make the bytes depend on insertion order.

const std = @import("std");
const Io = std.Io;
const dg = @import("digest.zig");
const Digest = dg.Digest;
const codec = @import("codec.zig");
const cas_mod = @import("cas.zig");
const RemoteStore = @import("../cache/remote.zig").RemoteStore;
const Cas = cas_mod.Cas;
const merkle = @import("merkle.zig");

const Allocator = std.mem.Allocator;

pub const StringPair = struct {
    name: []const u8,
    value: []const u8,

    fn lessThan(_: void, a: StringPair, b: StringPair) bool {
        return switch (std.mem.order(u8, a.name, b.name)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, a.value, b.value),
        };
    }
};

fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const command_magic = "zutcmd\x01";
const action_magic = "zutact\x01";
const result_magic = "zutres\x01";

pub const Command = struct {
    /// The command line. Order is significant and preserved (never sorted).
    argv: []const []const u8,
    /// Environment, sorted canonically on encode. No ambient inheritance.
    env: []StringPair = &.{},
    /// Declared output files, sorted canonically on encode.
    output_paths: [][]const u8 = &.{},
    /// Declared output directories (captured as REAPI Trees), sorted on encode.
    output_dirs: [][]const u8 = &.{},
    /// Working directory relative to the input root.
    working_directory: []const u8 = "",

    /// Canonically encode into `out`. Sorts `env` and `output_paths` **in place**
    /// (caller must own them); `argv` is left as-is.
    ///
    /// NOTE: env is treated as an exact multiset — entries are sorted by
    /// (name, value) but NOT deduplicated, so `{PATH=a, PATH=b}` is a distinct,
    /// stable key from `{PATH=b}`. Callers wanting POSIX last-wins semantics must
    /// dedupe before building the Command.
    pub fn encode(self: Command, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        std.mem.sort(StringPair, self.env, {}, StringPair.lessThan);
        std.mem.sort([]const u8, self.output_paths, {}, strLessThan);
        std.mem.sort([]const u8, self.output_dirs, {}, strLessThan);

        const w = codec.writer(out, gpa);
        try w.putRaw(command_magic);
        try w.putU32(@intCast(self.argv.len));
        for (self.argv) |arg| try w.putBytes(arg);
        try w.putU32(@intCast(self.env.len));
        for (self.env) |e| {
            try w.putBytes(e.name);
            try w.putBytes(e.value);
        }
        try w.putU32(@intCast(self.output_paths.len));
        for (self.output_paths) |p| try w.putBytes(p);
        try w.putU32(@intCast(self.output_dirs.len));
        for (self.output_dirs) |p| try w.putBytes(p);
        try w.putBytes(self.working_directory);
    }

    /// Encode, store the blob in the CAS, and return its `command_digest`.
    pub fn store(self: Command, io: Io, gpa: Allocator, cas: Cas) !Digest {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try self.encode(gpa, &buf);
        return cas.put(io, buf.items);
    }
};

pub const Action = struct {
    command_digest: Digest,
    input_root_digest: Digest,
    /// Nanoseconds; 0 means no timeout.
    timeout_ns: u64 = 0,
    /// Cache-namespace key. Empty means none.
    salt: []const u8 = "",
    /// If true, the result must not be cached.
    do_not_cache: bool = false,
    /// Platform properties (OSFamily, container-image, …), sorted on encode.
    /// REAPI v2.2 carries platform on the Action (not the Command).
    platform: []StringPair = &.{},

    /// Encode canonically. Sorts `platform` **in place** (caller must own it).
    pub fn encode(self: Action, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        std.mem.sort(StringPair, self.platform, {}, StringPair.lessThan);

        const w = codec.writer(out, gpa);
        try w.putRaw(action_magic);
        try w.putDigest(self.command_digest);
        try w.putDigest(self.input_root_digest);
        try w.putU64(self.timeout_ns);
        try w.putBytes(self.salt);
        try w.putBool(self.do_not_cache);
        try w.putU32(@intCast(self.platform.len));
        for (self.platform) |p| {
            try w.putBytes(p.name);
            try w.putBytes(p.value);
        }
    }

    /// The action digest — the cache key.
    pub fn digest(self: Action, gpa: Allocator, function: dg.Function) !Digest {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try self.encode(gpa, &buf);
        return dg.compute(function, buf.items);
    }
};

pub const OutputFile = struct {
    path: []const u8,
    digest: Digest,
    is_executable: bool,
};

pub const OutputDirectory = struct {
    path: []const u8,
    /// Digest of a `Tree` (root Directory + children); see merkle.zig.
    tree_digest: Digest,
};

pub const OutputSymlink = struct {
    path: []const u8,
    target: []const u8,
};

/// Execution timings (ns; 0 = unset). Not part of any digest — feeds traces.
pub const ExecutedActionMetadata = struct {
    queued_ns: u64 = 0,
    worker_start_ns: u64 = 0,
    worker_completed_ns: u64 = 0,
    execution_start_ns: u64 = 0,
    execution_completed_ns: u64 = 0,
};

pub const ActionResult = struct {
    output_files: []OutputFile = &.{},
    output_directories: []OutputDirectory = &.{},
    output_symlinks: []OutputSymlink = &.{},
    exit_code: i32 = 0,
    stdout_digest: Digest,
    stderr_digest: Digest,
    metadata: ExecutedActionMetadata = .{},

    pub const DecodeError = codec.Error || Allocator.Error;

    fn lessByPath(comptime T: type) fn (void, T, T) bool {
        return struct {
            fn lt(_: void, a: T, b: T) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lt;
    }

    /// Canonically encode into `out`, sorting each output list by path in place.
    pub fn encode(self: ActionResult, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        std.mem.sort(OutputFile, self.output_files, {}, lessByPath(OutputFile));
        std.mem.sort(OutputDirectory, self.output_directories, {}, lessByPath(OutputDirectory));
        std.mem.sort(OutputSymlink, self.output_symlinks, {}, lessByPath(OutputSymlink));

        const w = codec.writer(out, gpa);
        try w.putRaw(result_magic);
        try w.putU32(@intCast(self.output_files.len));
        for (self.output_files) |f| {
            try w.putBytes(f.path);
            try w.putDigest(f.digest);
            try w.putBool(f.is_executable);
        }
        try w.putU32(@intCast(self.output_directories.len));
        for (self.output_directories) |d| {
            try w.putBytes(d.path);
            try w.putDigest(d.tree_digest);
        }
        try w.putU32(@intCast(self.output_symlinks.len));
        for (self.output_symlinks) |s| {
            try w.putBytes(s.path);
            try w.putBytes(s.target);
        }
        try w.putU32(@bitCast(self.exit_code));
        try w.putDigest(self.stdout_digest);
        try w.putDigest(self.stderr_digest);
        const m = self.metadata;
        try w.putU64(m.queued_ns);
        try w.putU64(m.worker_start_ns);
        try w.putU64(m.worker_completed_ns);
        try w.putU64(m.execution_start_ns);
        try w.putU64(m.execution_completed_ns);
    }

    /// Validate that an output list is traversal-safe and in strict canonical
    /// (ascending, unique) path order — what `encode` always produces.
    fn checkOutputPaths(comptime T: type, items: []const T) DecodeError!void {
        for (items, 0..) |it, i| {
            if (!merkle.isValidRelPath(it.path)) return error.Malformed;
            if (i > 0 and std.mem.order(u8, items[i - 1].path, it.path) != .lt) return error.Malformed;
        }
    }

    /// Decode bytes produced by `encode`. Arrays are allocated from `gpa`;
    /// `path`/`target` slices alias `bytes`, so `bytes` must outlive the result
    /// (pass an arena).
    pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!ActionResult {
        var r = codec.Reader{ .bytes = bytes };
        try r.expect(result_magic);

        // Minimum encoded bytes per element bounds the allocation vs. the input.
        const files = try gpa.alloc(OutputFile, try r.readCount(4 + 9 + 1));
        errdefer gpa.free(files);
        for (files) |*f| {
            f.path = try r.readBytes();
            f.digest = try r.readDigest();
            f.is_executable = try r.readBool();
        }
        const dirs = try gpa.alloc(OutputDirectory, try r.readCount(4 + 9));
        errdefer gpa.free(dirs);
        for (dirs) |*d| {
            d.path = try r.readBytes();
            d.tree_digest = try r.readDigest();
        }
        const syms = try gpa.alloc(OutputSymlink, try r.readCount(4 + 4));
        errdefer gpa.free(syms);
        for (syms) |*s| {
            s.path = try r.readBytes();
            s.target = try r.readBytes();
            if (s.target.len == 0) return error.Malformed; // REAPI: non-empty targets
        }
        // Reject a non-canonical or traversal-unsafe entry, so a corrupted or
        // hand-crafted cache file can't drive a bad materialization (parity with
        // Directory.decode; these paths are written to disk on a cache hit).
        try checkOutputPaths(OutputFile, files);
        try checkOutputPaths(OutputDirectory, dirs);
        try checkOutputPaths(OutputSymlink, syms);
        const exit_code: i32 = @bitCast(try r.readU32());
        const stdout_digest = try r.readDigest();
        const stderr_digest = try r.readDigest();
        const metadata = ExecutedActionMetadata{
            .queued_ns = try r.readU64(),
            .worker_start_ns = try r.readU64(),
            .worker_completed_ns = try r.readU64(),
            .execution_start_ns = try r.readU64(),
            .execution_completed_ns = try r.readU64(),
        };
        if (!r.atEnd()) return error.Malformed;
        return .{
            .output_files = files,
            .output_directories = dirs,
            .output_symlinks = syms,
            .exit_code = exit_code,
            .stdout_digest = stdout_digest,
            .stderr_digest = stderr_digest,
            .metadata = metadata,
        };
    }
};

/// A persistent, mutable map `action_digest → ActionResult` on disk. Layout
/// mirrors the CAS: `<root>/ac/<function>/<aa>/<remaining-hex>`.
pub const ActionCache = struct {
    root: Io.Dir,
    function: dg.Function,
    /// Optional remote backing tier (shared pointer). A local miss reads through;
    /// a stored result writes through. The value is the encoded `ActionResult`.
    remote: ?*RemoteStore = null,

    pub const entries_dirname = "ac";

    const path_buf_len = entries_dirname.len + 1 + 16 + 1 + 2 + 1 + dg.max_hash_len * 2;
    const remote_key_len = entries_dirname.len + 1 + 16 + 1 + dg.max_hash_len * 2;

    fn remoteKey(self: ActionCache, action_digest: Digest, buf: *[remote_key_len]u8) []u8 {
        var hex_buf: [dg.max_hash_len * 2]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s}/{s}/{s}", .{ entries_dirname, self.function.name(), action_digest.toHex(&hex_buf) }) catch unreachable;
    }

    pub fn open(io: Io, parent: Io.Dir, sub_path: []const u8, function: dg.Function) !ActionCache {
        const root = try parent.createDirPathOpen(io, sub_path, .{});
        return .{ .root = root, .function = function };
    }

    pub fn close(self: *ActionCache, io: Io) void {
        self.root.close(io);
        self.* = undefined;
    }

    fn entrySubPath(self: ActionCache, action_digest: Digest, buf: *[path_buf_len]u8) []u8 {
        var hex_buf: [dg.max_hash_len * 2]u8 = undefined;
        const hex = action_digest.toHex(&hex_buf);
        return std.fmt.bufPrint(buf, "{s}/{s}/{s}/{s}", .{
            entries_dirname, self.function.name(), hex[0..2], hex[2..],
        }) catch unreachable;
    }

    /// Store `result` under `action_digest`, replacing any existing entry (the
    /// mapping is mutable). Callers must honor `do_not_cache` themselves before
    /// calling this.
    pub fn put(self: ActionCache, io: Io, gpa: Allocator, action_digest: Digest, result: ActionResult) !void {
        var enc: std.ArrayList(u8) = .empty;
        defer enc.deinit(gpa);
        try result.encode(gpa, &enc);

        var buf: [path_buf_len]u8 = undefined;
        const sub_path = self.entrySubPath(action_digest, &buf);
        var atomic = try self.root.createFileAtomic(io, sub_path, .{ .make_path = true, .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, enc.items);
        try atomic.file.sync(io); // persist before the entry becomes visible (see Cas.put)
        try atomic.replace(io);
        if (self.remote) |r| {
            var kbuf: [remote_key_len]u8 = undefined;
            r.upload(io, self.remoteKey(action_digest, &kbuf), enc.items);
        }
    }

    /// Look up the result for `action_digest`, or null if absent. The returned
    /// result borrows `arena` (pass an arena and reset it when done).
    pub fn get(self: ActionCache, io: Io, arena: Allocator, action_digest: Digest) !?ActionResult {
        var buf: [path_buf_len]u8 = undefined;
        const sub_path = self.entrySubPath(action_digest, &buf);
        const bytes = self.root.readFileAlloc(io, sub_path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return self.getRemote(io, arena, action_digest),
            else => return err,
        };
        return try ActionResult.decode(arena, bytes);
    }

    /// Read-through to the remote tier on a local miss: fetch the encoded result,
    /// decode it, and populate the local cache (best-effort). A decode failure on
    /// remote bytes → null (treat as a miss; never trust malformed data).
    fn getRemote(self: ActionCache, io: Io, arena: Allocator, action_digest: Digest) !?ActionResult {
        const r = self.remote orelse return null;
        var kbuf: [remote_key_len]u8 = undefined;
        const bytes = r.fetch(io, self.remoteKey(action_digest, &kbuf), arena) orelse return null;
        const result = ActionResult.decode(arena, bytes) catch return null;
        // Populate local so the next lookup is local (best-effort; ignore errors).
        populate: {
            var buf: [path_buf_len]u8 = undefined;
            const sub_path = self.entrySubPath(action_digest, &buf);
            var atomic = self.root.createFileAtomic(io, sub_path, .{ .make_path = true, .replace = true }) catch break :populate;
            defer atomic.deinit(io);
            atomic.file.writeStreamingAll(io, bytes) catch break :populate;
            atomic.file.sync(io) catch break :populate;
            atomic.replace(io) catch break :populate;
        }
        return result;
    }
};

// --- tests ---

const testing = std.testing;

test "command encoding is order-independent over env and outputs" {
    const a = testing.allocator;
    var argv = [_][]const u8{ "rustc", "lib.rs" };
    var env1 = [_]StringPair{ .{ .name = "B", .value = "2" }, .{ .name = "A", .value = "1" } };
    var out1 = [_][]const u8{ "b.o", "a.o" };
    var c1 = Command{ .argv = &argv, .env = &env1, .output_paths = &out1 };

    var env2 = [_]StringPair{ .{ .name = "A", .value = "1" }, .{ .name = "B", .value = "2" } };
    var out2 = [_][]const u8{ "a.o", "b.o" };
    var c2 = Command{ .argv = &argv, .env = &env2, .output_paths = &out2 };

    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(a);
    var b2: std.ArrayList(u8) = .empty;
    defer b2.deinit(a);
    try c1.encode(a, &b1);
    try c2.encode(a, &b2);
    try testing.expectEqualSlices(u8, b1.items, b2.items);
}

test "action digest is order-independent over platform properties" {
    const a = testing.allocator;
    const cd = dg.compute(.blake3, "cmd");
    const rd = dg.compute(.blake3, "root");

    var plat1 = [_]StringPair{ .{ .name = "OSFamily", .value = "linux" }, .{ .name = "ISA", .value = "x86" } };
    var plat2 = [_]StringPair{ .{ .name = "ISA", .value = "x86" }, .{ .name = "OSFamily", .value = "linux" } };
    const a1 = Action{ .command_digest = cd, .input_root_digest = rd, .platform = &plat1 };
    const a2 = Action{ .command_digest = cd, .input_root_digest = rd, .platform = &plat2 };
    try testing.expect((try a1.digest(a, .blake3)).eql(try a2.digest(a, .blake3)));

    // …and platform actually participates in the key.
    const no_plat = Action{ .command_digest = cd, .input_root_digest = rd };
    try testing.expect(!(try a1.digest(a, .blake3)).eql(try no_plat.digest(a, .blake3)));
}

test "action digest changes with command, input root, salt, do_not_cache" {
    const a = testing.allocator;
    const cd = dg.compute(.blake3, "cmd");
    const rd = dg.compute(.blake3, "root");
    const base = Action{ .command_digest = cd, .input_root_digest = rd };
    const base_d = try base.digest(a, .blake3);

    const diff_cmd = try (Action{ .command_digest = dg.compute(.blake3, "other"), .input_root_digest = rd }).digest(a, .blake3);
    const diff_root = try (Action{ .command_digest = cd, .input_root_digest = dg.compute(.blake3, "other") }).digest(a, .blake3);
    const diff_salt = try (Action{ .command_digest = cd, .input_root_digest = rd, .salt = "v2" }).digest(a, .blake3);
    const diff_dnc = try (Action{ .command_digest = cd, .input_root_digest = rd, .do_not_cache = true }).digest(a, .blake3);
    const diff_timeout = try (Action{ .command_digest = cd, .input_root_digest = rd, .timeout_ns = 1 }).digest(a, .blake3);

    try testing.expect(!base_d.eql(diff_cmd));
    try testing.expect(!base_d.eql(diff_root));
    try testing.expect(!base_d.eql(diff_salt));
    try testing.expect(!base_d.eql(diff_dnc));
    try testing.expect(!base_d.eql(diff_timeout));
}

test "empty-argv command encodes to a stable distinct key" {
    const a = testing.allocator;
    var empty_argv = [_][]const u8{};
    var c = Command{ .argv = &empty_argv };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try c.encode(a, &buf);
    const d1 = dg.compute(.blake3, buf.items);

    var argv = [_][]const u8{"x"};
    var c2 = Command{ .argv = &argv };
    var buf2: std.ArrayList(u8) = .empty;
    defer buf2.deinit(a);
    try c2.encode(a, &buf2);
    try testing.expect(!d1.eql(dg.compute(.blake3, buf2.items)));
}

test "decode rejects an absurd element count without allocating it" {
    const a = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var w = codec.writer(&buf, a);
    try w.putRaw(result_magic);
    try w.putU32(0xffff_ffff); // claims ~4 billion output files, body is empty
    try testing.expectError(error.Malformed, ActionResult.decode(a, buf.items));
}

test "do_not_cache result is still storable (enforcement is the caller's job)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ac = try ActionCache.open(testing.io, tmp.dir, "ac", .blake3);
    defer ac.close(testing.io);

    const key = dg.compute(.blake3, "dnc");
    const r = ActionResult{ .stdout_digest = dg.compute(.blake3, ""), .stderr_digest = dg.compute(.blake3, "") };
    try ac.put(testing.io, a, key, r); // does not refuse it
    try testing.expect((try ac.get(testing.io, a, key)) != null);
}

test "ActionResult encode/decode round-trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var files = [_]OutputFile{
        .{ .path = "out/bin", .digest = dg.compute(.blake3, "ELF"), .is_executable = true },
        .{ .path = "out/a.rlib", .digest = dg.compute(.blake3, "rlib"), .is_executable = false },
    };
    var dirs = [_]OutputDirectory{.{ .path = "out/incremental", .tree_digest = dg.compute(.blake3, "tree") }};
    var syms = [_]OutputSymlink{.{ .path = "out/latest", .target = "bin" }};
    const result = ActionResult{
        .output_files = &files,
        .output_directories = &dirs,
        .output_symlinks = &syms,
        .exit_code = -7,
        .stdout_digest = dg.compute(.blake3, "stdout"),
        .stderr_digest = dg.compute(.blake3, ""),
        .metadata = .{ .execution_start_ns = 100, .execution_completed_ns = 250 },
    };

    var buf: std.ArrayList(u8) = .empty;
    try result.encode(a, &buf);
    const got = try ActionResult.decode(a, buf.items);

    try testing.expectEqual(@as(i32, -7), got.exit_code);
    try testing.expectEqual(@as(usize, 2), got.output_files.len);
    // sorted by path: "out/a.rlib" < "out/bin"
    try testing.expectEqualStrings("out/a.rlib", got.output_files[0].path);
    try testing.expect(got.output_files[1].is_executable);
    try testing.expectEqualStrings("bin", got.output_symlinks[0].target);
    try testing.expectEqual(@as(u64, 250), got.metadata.execution_completed_ns);
    try testing.expect(got.stdout_digest.eql(dg.compute(.blake3, "stdout")));
}

test "ActionCache miss, store, hit, and overwrite" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ac = try ActionCache.open(testing.io, tmp.dir, "ac", .blake3);
    defer ac.close(testing.io);

    const key = dg.compute(.blake3, "action");

    try testing.expect((try ac.get(testing.io, a, key)) == null);

    const r1 = ActionResult{
        .exit_code = 0,
        .stdout_digest = dg.compute(.blake3, "v1"),
        .stderr_digest = dg.compute(.blake3, ""),
    };
    try ac.put(testing.io, a, key, r1);

    const hit = (try ac.get(testing.io, a, key)).?;
    try testing.expectEqual(@as(i32, 0), hit.exit_code);
    try testing.expect(hit.stdout_digest.eql(dg.compute(.blake3, "v1")));

    // Overwrite with a new result.
    const r2 = ActionResult{
        .exit_code = 42,
        .stdout_digest = dg.compute(.blake3, "v2"),
        .stderr_digest = dg.compute(.blake3, ""),
    };
    try ac.put(testing.io, a, key, r2);
    const hit2 = (try ac.get(testing.io, a, key)).?;
    try testing.expectEqual(@as(i32, 42), hit2.exit_code);
    try testing.expect(hit2.stdout_digest.eql(dg.compute(.blake3, "v2")));
}

test "known-answer: action digest byte format is stable" {
    const a = testing.allocator;
    const act = Action{
        .command_digest = dg.compute(.blake3, "the-command"),
        .input_root_digest = dg.compute(.blake3, "the-inputs"),
    };
    const d = try act.digest(a, .blake3);
    var hex: [dg.max_hash_len * 2]u8 = undefined;
    try testing.expectEqualStrings(KNOWN_ACTION_DIGEST, d.toHex(&hex));
}
// Pinned vector for the Action above. A change means the Action encoding (or
// hash) changed — every cache key shifts, so treat this as a deliberate break.
const KNOWN_ACTION_DIGEST = "45bb8096a918372a3486b95b03194e0dd862f83bcda276be3b17e172d7093900";
