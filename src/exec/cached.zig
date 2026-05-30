//! Action-cache orchestration (§3.3, §7): the check-cache → execute → store
//! loop that sits above the executor. This is the layer that turns an
//! action digest into a result, reusing a prior result when one exists.
//!
//! For an unchanged action this returns the *stored* `ActionResult` without
//! re-executing — which is also why local incrementality is sound even though
//! the toolchains aren't byte-reproducible yet: a cache hit reuses the same
//! output digests every time, so it never re-derives a "changed" output. The
//! reproducibility work matters for *cross-machine* cache sharing (Phase 4), not
//! for this local skip.
//!
//! Honors `do_not_cache` (never read or write the cache) and only stores results
//! of actions that exited 0 — a failed action is re-run next time.
//!
//! Policy notes (deliberate, matching/diverging from REAPI):
//!   - `do_not_cache`, `salt`, `platform`, and `timeout` are all part of the
//!     action digest (REAPI parity). A consequence: a `do_not_cache` run and a
//!     cacheable run of the same command never share a key, and changing a
//!     timeout invalidates the cache even though it doesn't change the output.
//!   - We do NOT cache failures (REAPI does by default). For a local build tool,
//!     re-running a transiently-failed action next build is usually preferable.
//!   - Open risk for later: an action-cache hit references output blobs by digest
//!     but doesn't verify they still exist in the CAS — a CAS GC must prune the
//!     action cache too, or validate presence on hit.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const dg = @import("../core/digest.zig");
const Digest = dg.Digest;
const Cas = @import("../core/cas.zig").Cas;
const acmod = @import("../core/action_cache.zig");
const Command = acmod.Command;
const Action = acmod.Action;
const ActionResult = acmod.ActionResult;
const StringPair = acmod.StringPair;
const ActionCache = acmod.ActionCache;
const Executor = @import("executor.zig").Executor;
const Usage = @import("executor.zig").Usage;

pub const RunOptions = struct {
    salt: []const u8 = "",
    platform: []StringPair = &.{},
    timeout_ns: u64 = 0,
    do_not_cache: bool = false,
};

pub const CachedExecutor = struct {
    executor: *Executor,
    cache: *ActionCache,
    cas: Cas,
    function: dg.Function,
    io: Io,
    gpa: Allocator,
    stats: Stats = .{},

    /// `hits`/`misses` are bumped atomically so one CachedExecutor is safe across
    /// the parallel scheduler's worker threads.
    pub const Stats = struct { hits: u64 = 0, misses: u64 = 0 };

    /// A run's result plus whether it came from the cache (so callers don't have
    /// to diff the shared `stats`, which races under parallelism). `usage` is the
    /// executed action's CPU/RSS — measured on a miss, `.measured=false` on a hit.
    pub const Outcome = struct { result: ActionResult, cached: bool, usage: Usage = .{} };

    pub fn init(gpa: Allocator, io: Io, cas: Cas, executor: *Executor, cache: *ActionCache, function: dg.Function) CachedExecutor {
        return .{ .executor = executor, .cache = cache, .cas = cas, .function = function, .io = io, .gpa = gpa };
    }

    /// Run `command` with `input_root_digest`, served from the action cache when
    /// possible. Output slices in the result borrow `result_arena`. Thread-safe
    /// for concurrent calls given a thread-safe `gpa` + `result_arena`.
    pub fn run(
        self: *CachedExecutor,
        result_arena: Allocator,
        command: Command,
        input_root_digest: Digest,
        opts: RunOptions,
    ) !Outcome {
        const command_digest = try command.store(self.io, self.gpa, self.cas);
        const action = Action{
            .command_digest = command_digest,
            .input_root_digest = input_root_digest,
            .timeout_ns = opts.timeout_ns,
            .salt = opts.salt,
            .do_not_cache = opts.do_not_cache,
            .platform = opts.platform,
        };
        const action_digest = try action.digest(self.gpa, self.function);

        if (!opts.do_not_cache) {
            if (try self.cache.get(self.io, result_arena, action_digest)) |hit| {
                // A cache entry can outlive the blobs it references (a CAS GC
                // pruned them). Serving such a hit hands back digests that can't
                // be materialized — so validate presence and fall through to a
                // real run if any blob is missing.
                if (self.resultBlobsPresent(hit)) {
                    _ = @atomicRmw(u64, &self.stats.hits, .Add, 1, .monotonic);
                    return .{ .result = hit, .cached = true };
                }
            }
        }
        _ = @atomicRmw(u64, &self.stats.misses, .Add, 1, .monotonic);

        var usage: Usage = .{};
        const result = try self.executor.execute(result_arena, command, input_root_digest, opts.timeout_ns, &usage);

        // Cache only deterministic-enough, successful, cacheable results.
        if (!opts.do_not_cache and result.exit_code == 0) {
            try self.cache.put(self.io, self.gpa, action_digest, result);
        }
        return .{ .result = result, .cached = false, .usage = usage };
    }

    /// True iff every blob a cached result references (its captured outputs plus
    /// stdout/stderr) is still present in the CAS.
    fn resultBlobsPresent(self: *CachedExecutor, r: ActionResult) bool {
        if (!self.cas.has(self.io, r.stdout_digest)) return false;
        if (!self.cas.has(self.io, r.stderr_digest)) return false;
        for (r.output_files) |f| {
            if (!self.cas.has(self.io, f.digest)) return false;
        }
        // Captured directory trees: the tree-root blob being present is not
        // enough — a GC could have pruned a file blob *inside* the tree, leaving
        // a root that can't be materialized. Walk each tree transitively.
        for (r.output_directories) |d| {
            if (!self.treeBlobsPresent(d.tree_digest)) return false;
        }
        return true;
    }

    /// True iff a captured `Directory` tree and every blob it transitively
    /// references (file contents + child directory blobs) is present in the CAS.
    /// Uses a scratch arena off `self.gpa` (thread-safe); a missing/corrupt blob
    /// reads as "not present" so the caller falls through to a real re-run.
    fn treeBlobsPresent(self: *CachedExecutor, tree_digest: Digest) bool {
        if (!self.cas.has(self.io, tree_digest)) return false;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const bytes = self.cas.get(self.io, a, tree_digest) catch return false;
        const dir = merkle.Directory.decode(a, bytes) catch return false;
        for (dir.files) |f| {
            if (!self.cas.has(self.io, f.digest)) return false;
        }
        for (dir.directories) |child| {
            if (!self.treeBlobsPresent(child.digest)) return false;
        }
        return true;
    }
};

// --- tests ---

const testing = std.testing;
const merkle = @import("../core/merkle.zig");

const Harness = struct {
    tmp: testing.TmpDir,
    cas: Cas,
    work: Io.Dir,
    exe: Executor,
    cache: ActionCache,
    cached: CachedExecutor,

    fn init() !*Harness {
        const h = try testing.allocator.create(Harness);
        h.tmp = testing.tmpDir(.{});
        h.cas = try Cas.open(testing.io, h.tmp.dir, "cas", .blake3);
        h.work = try h.tmp.dir.createDirPathOpen(testing.io, "work", .{});
        h.exe = Executor.init(testing.allocator, testing.io, h.cas, h.work);
        h.cache = try ActionCache.open(testing.io, h.tmp.dir, "ac", .blake3);
        h.cached = CachedExecutor.init(testing.allocator, testing.io, h.cas, &h.exe, &h.cache, .blake3);
        return h;
    }
    fn deinit(h: *Harness) void {
        h.cache.close(testing.io);
        h.work.close(testing.io);
        h.cas.close(testing.io);
        h.tmp.cleanup();
        testing.allocator.destroy(h);
    }
    fn emptyRoot(h: *Harness) !Digest {
        var b = try merkle.Builder.init(testing.allocator);
        defer b.deinit();
        return b.build(testing.io, h.cas);
    }
};

test "a cache hit whose output blob was pruned falls through to a real re-run" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "printf hi > out.txt" };
    var outs = [_][]const u8{"out.txt"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    const root = try h.emptyRoot();

    const r1 = try h.cached.run(arena.allocator(), cmd, root, .{}); // miss + store
    // Simulate a CAS GC pruning the captured output blob.
    h.cas.delete(testing.io, r1.result.output_files[0].digest);

    const r2 = try h.cached.run(arena.allocator(), cmd, root, .{}); // dangling → must re-run
    try testing.expectEqual(@as(u64, 2), h.cached.stats.misses);
    try testing.expectEqual(@as(u64, 0), h.cached.stats.hits);
    const content = try h.cas.get(testing.io, arena.allocator(), r2.result.output_files[0].digest);
    try testing.expectEqualStrings("hi", content);
}

test "a cache hit whose captured-tree inner blob was pruned falls through to a re-run" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Action that produces an output *directory* containing a file.
    var argv = [_][]const u8{ "/bin/sh", "-c", "mkdir -p outd && printf inner > outd/f.txt" };
    var dirs = [_][]const u8{"outd"};
    const cmd = Command{ .argv = &argv, .output_dirs = &dirs };
    const root = try h.emptyRoot();

    const r1 = try h.cached.run(a, cmd, root, .{}); // miss + store
    try testing.expectEqual(@as(usize, 1), r1.result.output_directories.len);

    // Decode the captured tree and prune the *inner* file blob (the tree-root
    // blob stays present). The old shallow check would still treat this as a hit.
    const tree_bytes = try h.cas.get(testing.io, a, r1.result.output_directories[0].tree_digest);
    const tree = try merkle.Directory.decode(a, tree_bytes);
    h.cas.delete(testing.io, tree.files[0].digest);

    _ = try h.cached.run(a, cmd, root, .{}); // dangling inner blob → must re-run
    try testing.expectEqual(@as(u64, 2), h.cached.stats.misses);
    try testing.expectEqual(@as(u64, 0), h.cached.stats.hits);
}

test "second run of the same action hits the cache (no re-execution)" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "printf cached > out.txt" };
    var outs = [_][]const u8{"out.txt"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    const root = try h.emptyRoot();

    const r1 = try h.cached.run(arena.allocator(), cmd, root, .{});
    const r2 = try h.cached.run(arena.allocator(), cmd, root, .{});

    try testing.expectEqual(@as(u64, 1), h.cached.stats.misses);
    try testing.expectEqual(@as(u64, 1), h.cached.stats.hits);
    // Same output digest both times.
    try testing.expect(r1.result.output_files[0].digest.eql(r2.result.output_files[0].digest));
    const content = try h.cas.get(testing.io, arena.allocator(), r2.result.output_files[0].digest);
    try testing.expectEqualStrings("cached", content);
}

test "a different input root is a different action (miss)" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "cat in.txt > out.txt" };
    var outs = [_][]const u8{"out.txt"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };

    const root_a = blk: {
        var b = try merkle.Builder.init(testing.allocator);
        defer b.deinit();
        try b.addFile("in.txt", try h.cas.put(testing.io, "A"), false);
        break :blk try b.build(testing.io, h.cas);
    };
    const root_b = blk: {
        var b = try merkle.Builder.init(testing.allocator);
        defer b.deinit();
        try b.addFile("in.txt", try h.cas.put(testing.io, "B"), false);
        break :blk try b.build(testing.io, h.cas);
    };

    _ = try h.cached.run(arena.allocator(), cmd, root_a, .{});
    _ = try h.cached.run(arena.allocator(), cmd, root_b, .{}); // different inputs → miss
    _ = try h.cached.run(arena.allocator(), cmd, root_a, .{}); // back to A → hit

    try testing.expectEqual(@as(u64, 2), h.cached.stats.misses);
    try testing.expectEqual(@as(u64, 1), h.cached.stats.hits);
}

test "do_not_cache never reads or writes the cache" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "true" };
    const cmd = Command{ .argv = &argv };
    const root = try h.emptyRoot();

    _ = try h.cached.run(arena.allocator(), cmd, root, .{ .do_not_cache = true });
    _ = try h.cached.run(arena.allocator(), cmd, root, .{ .do_not_cache = true });
    try testing.expectEqual(@as(u64, 2), h.cached.stats.misses);
    try testing.expectEqual(@as(u64, 0), h.cached.stats.hits);
}

test "a failed action is not cached and re-runs" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "exit 7" };
    const cmd = Command{ .argv = &argv };
    const root = try h.emptyRoot();

    const r1 = try h.cached.run(arena.allocator(), cmd, root, .{});
    const r2 = try h.cached.run(arena.allocator(), cmd, root, .{});
    try testing.expectEqual(@as(i32, 7), r1.result.exit_code);
    try testing.expectEqual(@as(i32, 7), r2.result.exit_code);
    try testing.expectEqual(@as(u64, 2), h.cached.stats.misses); // both ran; never cached
    try testing.expectEqual(@as(u64, 0), h.cached.stats.hits);
}

test "a cache hit round-trips the full result (exit_code, stdout, stderr, outputs)" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "printf OUT; printf ERR >&2; printf body > out.txt" };
    var outs = [_][]const u8{"out.txt"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    const root = try h.emptyRoot();

    _ = try h.cached.run(arena.allocator(), cmd, root, .{}); // miss + store
    const hit = try h.cached.run(arena.allocator(), cmd, root, .{}); // hit
    try testing.expectEqual(@as(u64, 1), h.cached.stats.hits);

    try testing.expectEqual(@as(i32, 0), hit.result.exit_code);
    try testing.expectEqualStrings("OUT", try h.cas.get(testing.io, arena.allocator(), hit.result.stdout_digest));
    try testing.expectEqualStrings("ERR", try h.cas.get(testing.io, arena.allocator(), hit.result.stderr_digest));
    try testing.expectEqualStrings("body", try h.cas.get(testing.io, arena.allocator(), hit.result.output_files[0].digest));
}

test "salt differentiates the cache key" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "true" };
    const cmd = Command{ .argv = &argv };
    const root = try h.emptyRoot();

    _ = try h.cached.run(arena.allocator(), cmd, root, .{ .salt = "v1" });
    _ = try h.cached.run(arena.allocator(), cmd, root, .{ .salt = "v2" }); // different salt → miss
    _ = try h.cached.run(arena.allocator(), cmd, root, .{ .salt = "v1" }); // → hit
    try testing.expectEqual(@as(u64, 2), h.cached.stats.misses);
    try testing.expectEqual(@as(u64, 1), h.cached.stats.hits);
}

test "cache persists across a fresh CachedExecutor (cross-invocation)" {
    const h = try Harness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "printf persisted > out.txt" };
    var outs = [_][]const u8{"out.txt"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    const root = try h.emptyRoot();

    _ = try h.cached.run(arena.allocator(), cmd, root, .{}); // miss + store

    // A brand-new CachedExecutor over the SAME on-disk cache (simulates a fresh
    // process with a cold in-memory graph).
    var exe2 = Executor.init(testing.allocator, testing.io, h.cas, h.work);
    var cached2 = CachedExecutor.init(testing.allocator, testing.io, h.cas, &exe2, &h.cache, .blake3);
    const r = try cached2.run(arena.allocator(), cmd, root, .{});
    try testing.expectEqual(@as(u64, 0), cached2.stats.misses);
    try testing.expectEqual(@as(u64, 1), cached2.stats.hits);
    const content = try h.cas.get(testing.io, arena.allocator(), r.result.output_files[0].digest);
    try testing.expectEqualStrings("persisted", content);
}
