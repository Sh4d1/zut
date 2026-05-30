//! Remote cache backing tier (§ remote-cache design).
//!
//! A `RemoteStore` is a dumb, content-addressed blob store that backs the local
//! CAS + action cache: a local miss reads through to it, and produced blobs +
//! results write through. It is deliberately a tiny interface — `get`/`put`/`head`
//! by key — so the user can plug in ANY backend without rebuilding zut:
//!
//!   - `cmd:<helper>`  — a user-provided command zut drives over stdio (the
//!     universal escape hatch: `aws s3 cp`, `gcloud storage`, `rclone`, redis, …).
//!   - `fs:///path`    — a directory standing in for a remote (shared NFS, tests).
//!   - `s3://bucket` / `gs://bucket` — native HTTPS via the standalone aws/gcs SDKs.
//!
//! Object keys are `cas/<fn>/<hex>` and `ac/<fn>/<hex>` — immutable + content
//! addressed, so caching forever and dedup-by-key are sound.
//!
//! **Graceful degradation is mandatory.** Every wrapper (`fetch`/`upload`/`exists`)
//! swallows backend errors into a miss / skipped-write and bumps a counter — a
//! build must never fail because the remote is slow, down, or misconfigured.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const objframe = @import("objframe.zig");

pub const Mode = enum {
    /// Read from the remote but never upload (e.g. untrusted CI reading a trusted cache).
    read,
    /// Read-through and write-through (the default).
    read_write,
};

pub const Stats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    uploads: u64 = 0,
    errors: u64 = 0,
};

/// The backing remote-cache tier. `ptr`/`vtable` are a backend; the wrappers add
/// stats + error-swallowing so callers (Cas/ActionCache) get a no-throw, no-fail
/// surface. One instance is shared (by pointer) across the scheduler's threads, so
/// stat bumps are atomic and backends must be read-only after construction.
pub const RemoteStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    mode: Mode = .read_write,
    stats: Stats = .{},
    /// Allocator for the transient framed-object buffer in `upload` (process-life).
    gpa: Allocator,

    pub const VTable = struct {
        /// Object bytes (caller owns, from `gpa`), or null if absent. Errors propagate.
        get: *const fn (ptr: *anyopaque, io: Io, key: []const u8, gpa: Allocator) anyerror!?[]u8,
        /// Idempotent upload (content-addressed). Errors propagate.
        put: *const fn (ptr: *anyopaque, io: Io, key: []const u8, bytes: []const u8) anyerror!void,
        /// Cheap existence check.
        head: *const fn (ptr: *anyopaque, io: Io, key: []const u8) anyerror!bool,
    };

    /// Read `key`, returning the decoded blob (caller frees) or null on miss/error.
    /// The stored object is an `objframe` envelope (possibly compressed); it's
    /// unwrapped here so callers always see raw bytes. Never throws.
    pub fn fetch(self: *RemoteStore, io: Io, key: []const u8, gpa: Allocator) ?[]u8 {
        const framed = (self.vtable.get(self.ptr, io, key, gpa) catch {
            bump(&self.stats.errors);
            return null;
        }) orelse {
            bump(&self.stats.misses);
            return null;
        };
        defer gpa.free(framed);
        const raw = objframe.decode(gpa, framed) catch {
            bump(&self.stats.errors); // malformed/corrupt frame → treat as a miss
            return null;
        };
        bump(&self.stats.hits);
        return raw;
    }

    /// Upload `bytes` under `key`, wrapped in an `objframe` envelope (compressed
    /// when it helps). Skipped in read-only mode. Never throws.
    pub fn upload(self: *RemoteStore, io: Io, key: []const u8, bytes: []const u8) void {
        if (self.mode == .read) return;
        const framed = objframe.encode(self.gpa, bytes) catch {
            bump(&self.stats.errors);
            return;
        };
        defer self.gpa.free(framed);
        self.vtable.put(self.ptr, io, key, framed) catch {
            bump(&self.stats.errors);
            return;
        };
        bump(&self.stats.uploads);
    }

    /// Existence check; false on miss/error. Never throws.
    pub fn exists(self: *RemoteStore, io: Io, key: []const u8) bool {
        return self.vtable.head(self.ptr, io, key) catch false;
    }

    fn bump(p: *u64) void {
        _ = @atomicRmw(u64, p, .Add, 1, .monotonic);
    }
};

// --- spec parsing ---

pub const ParseError = error{ UnknownRemoteScheme, BadRemoteSpec, MissingCredentials } || Allocator.Error;

/// Credentials for the native s3/gcs backends (read from the environment by the
/// caller). Empty fields mean "not provided".
pub const Creds = struct {
    aws_access_key: []const u8 = "",
    aws_secret_key: []const u8 = "",
    aws_region: []const u8 = "",
    aws_session_token: []const u8 = "",
    gcs_token: []const u8 = "",
};

/// Parse a `--remote-cache=<spec>` into a heap-allocated `RemoteStore` (owned by
/// `gpa`, lives for the process). Schemes:
///   - `fs:///path`              — a directory (shared NFS / testing)
///   - `cmd:<helper ...>`        — a user command (the plug-and-play adapter)
///   - `s3://<bucket>[?region=R]` — native S3 (SigV4); creds from `Creds`
///   - `gcs://<bucket>`          — native GCS (bearer token); token from `Creds`
pub fn open(gpa: Allocator, io: Io, spec: []const u8, mode: Mode, creds: Creds) ParseError!*RemoteStore {
    if (stripPrefix(spec, "fs://")) |path| return FsStore.create(gpa, path, mode); // fs:///abs → "/abs"
    if (stripPrefix(spec, "cmd:")) |cmd| return CmdStore.create(gpa, cmd, mode);
    if (stripPrefix(spec, "s3://")) |rest| return openS3(gpa, io, rest, mode, creds);
    if (stripPrefix(spec, "gcs://")) |rest| return openGcs(gpa, io, rest, mode, creds);
    if (stripPrefix(spec, "gs://")) |rest| return openGcs(gpa, io, rest, mode, creds); // gsutil scheme
    return error.UnknownRemoteScheme;
}

/// Initialize a long-lived HTTP client IN PLACE (never copy it by value — it holds
/// internal self-pointers: the connection pool + CA-bundle lock). Loads the CA
/// bundle once; the connection pool then reuses keep-alive connections across ops.
fn httpInit(c: *std.http.Client, io: Io) void {
    c.* = .{ .allocator = std.heap.page_allocator, .io = io };
    c.now = Io.Clock.now(.real, io);
    c.ca_bundle.rescan(std.heap.page_allocator, io, c.now.?) catch {};
}

const aws = @import("aws");
const gcs = @import("gcs");

/// Adapter: a zut RemoteStore backed by the standalone AWS S3 SDK. Maps the cache
/// key straight to the object key under a fixed bucket.
const S3Adapter = struct {
    store: RemoteStore,
    gpa: Allocator,
    http: std.http.Client, // owned, shared across ops (keep-alive pool); init in place
    client: aws.s3.Client,
    bucket: []const u8,

    const vtable = RemoteStore.VTable{ .get = get, .put = put, .head = head };
    fn get(ptr: *anyopaque, io: Io, key: []const u8, gpa: Allocator) anyerror!?[]u8 {
        const self: *S3Adapter = @ptrCast(@alignCast(ptr));
        return self.client.getObject(io, gpa, self.bucket, key);
    }
    fn put(ptr: *anyopaque, io: Io, key: []const u8, bytes: []const u8) anyerror!void {
        const self: *S3Adapter = @ptrCast(@alignCast(ptr));
        return self.client.putObject(io, self.gpa, self.bucket, key, bytes);
    }
    fn head(ptr: *anyopaque, io: Io, key: []const u8) anyerror!bool {
        const self: *S3Adapter = @ptrCast(@alignCast(ptr));
        return self.client.headObject(io, self.gpa, self.bucket, key);
    }
};

/// Adapter over the standalone GCS SDK.
const GcsAdapter = struct {
    store: RemoteStore,
    gpa: Allocator,
    http: std.http.Client,
    client: gcs.storage.Client,
    bucket: []const u8,

    const vtable = RemoteStore.VTable{ .get = get, .put = put, .head = head };
    fn get(ptr: *anyopaque, io: Io, key: []const u8, gpa: Allocator) anyerror!?[]u8 {
        _ = io;
        const self: *GcsAdapter = @ptrCast(@alignCast(ptr));
        return self.client.getObject(gpa, self.bucket, key);
    }
    fn put(ptr: *anyopaque, io: Io, key: []const u8, bytes: []const u8) anyerror!void {
        _ = io;
        const self: *GcsAdapter = @ptrCast(@alignCast(ptr));
        return self.client.putObject(self.gpa, self.bucket, key, bytes);
    }
    fn head(ptr: *anyopaque, io: Io, key: []const u8) anyerror!bool {
        _ = io;
        const self: *GcsAdapter = @ptrCast(@alignCast(ptr));
        return self.client.headObject(self.gpa, self.bucket, key);
    }
};

fn openS3(gpa: Allocator, io: Io, rest: []const u8, mode: Mode, creds: Creds) ParseError!*RemoteStore {
    const q = std.mem.indexOfScalar(u8, rest, '?');
    const bucket = if (q) |i| rest[0..i] else rest;
    if (bucket.len == 0) return error.BadRemoteSpec;
    var region = creds.aws_region;
    if (q) |i| if (queryValue(rest[i + 1 ..], "region")) |r| {
        region = r;
    };
    if (region.len == 0) region = "us-east-1";
    if (creds.aws_access_key.len == 0 or creds.aws_secret_key.len == 0) return error.MissingCredentials;
    const self = try gpa.create(S3Adapter);
    httpInit(&self.http, io); // one shared client (the s3.Client points at it)
    self.store = .{ .ptr = self, .vtable = &S3Adapter.vtable, .mode = mode, .gpa = gpa };
    self.gpa = gpa;
    self.client = .{ .http = &self.http, .creds = .{
        .access_key = creds.aws_access_key,
        .secret_key = creds.aws_secret_key,
        .region = try gpa.dupe(u8, region),
        .session_token = creds.aws_session_token,
    } };
    self.bucket = try gpa.dupe(u8, bucket);
    return &self.store;
}

fn openGcs(gpa: Allocator, io: Io, rest: []const u8, mode: Mode, creds: Creds) ParseError!*RemoteStore {
    const q = std.mem.indexOfScalar(u8, rest, '?');
    const bucket = if (q) |i| rest[0..i] else rest;
    if (bucket.len == 0) return error.BadRemoteSpec;
    if (creds.gcs_token.len == 0) return error.MissingCredentials;
    const self = try gpa.create(GcsAdapter);
    httpInit(&self.http, io);
    self.store = .{ .ptr = self, .vtable = &GcsAdapter.vtable, .mode = mode, .gpa = gpa };
    self.gpa = gpa;
    self.client = .{ .http = &self.http, .token = creds.gcs_token };
    self.bucket = try gpa.dupe(u8, bucket);
    return &self.store;
}

fn queryValue(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

fn stripPrefix(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else null;
}

// --- fs backend: a directory standing in for a remote ---

pub const FsStore = struct {
    store: RemoteStore,
    root: Io.Dir = undefined,
    /// Path kept until first op opens the dir (open() has no Io to open it eagerly).
    dir_path: []const u8 = "",
    opened: bool = false,

    fn create(gpa: Allocator, path: []const u8, mode: Mode) ParseError!*RemoteStore {
        if (path.len == 0) return error.BadRemoteSpec;
        const self = try gpa.create(FsStore);
        self.* = .{
            .store = .{ .ptr = self, .vtable = &vtable, .mode = mode, .gpa = gpa },
            .dir_path = try gpa.dupe(u8, path),
        };
        return &self.store;
    }

    const vtable = RemoteStore.VTable{ .get = get, .put = put, .head = head };

    fn dir(self: *FsStore, io: Io) !Io.Dir {
        if (!self.opened) {
            self.root = try Io.Dir.cwd().createDirPathOpen(io, self.dir_path, .{});
            self.opened = true;
        }
        return self.root;
    }

    fn get(ptr: *anyopaque, io: Io, key: []const u8, gpa: Allocator) anyerror!?[]u8 {
        const self: *FsStore = @ptrCast(@alignCast(ptr));
        const d = try self.dir(io);
        return d.readFileAlloc(io, key, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }
    fn put(ptr: *anyopaque, io: Io, key: []const u8, bytes: []const u8) anyerror!void {
        const self: *FsStore = @ptrCast(@alignCast(ptr));
        const d = try self.dir(io);
        var atomic = try d.createFileAtomic(io, key, .{ .make_path = true, .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, bytes);
        try atomic.file.sync(io);
        try atomic.replace(io);
    }
    fn head(ptr: *anyopaque, io: Io, key: []const u8) anyerror!bool {
        const self: *FsStore = @ptrCast(@alignCast(ptr));
        const d = try self.dir(io);
        d.access(io, key, .{}) catch return false;
        return true;
    }
};

// --- cmd backend: a user-provided helper driven over stdio ---

pub const CmdStore = struct {
    store: RemoteStore,
    gpa: Allocator,
    /// The helper command split into argv parts; the op + key are appended.
    base: []const []const u8,

    /// Helper exit code meaning "absent" (vs 0 = present/ok, other = error).
    pub const miss_code = 100;
    /// Cap on a fetched blob (defensive — a helper shouldn't stream unbounded).
    const max_blob = 1024 * 1024 * 1024;

    fn create(gpa: Allocator, cmd: []const u8, mode: Mode) ParseError!*RemoteStore {
        // Split the helper on spaces into base argv (so `cmd:./h.sh s3://b` works).
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, cmd, ' ');
        while (it.next()) |p| try parts.append(gpa, try gpa.dupe(u8, p));
        if (parts.items.len == 0) return error.BadRemoteSpec;
        const self = try gpa.create(CmdStore);
        self.* = .{ .store = .{ .ptr = self, .vtable = &vtable, .mode = mode, .gpa = gpa }, .gpa = gpa, .base = parts.items };
        return &self.store;
    }

    const vtable = RemoteStore.VTable{ .get = get, .put = put, .head = head };

    fn argv(self: *CmdStore, gpa: Allocator, op: []const u8, key: []const u8) ![]const []const u8 {
        const a = try gpa.alloc([]const u8, self.base.len + 2);
        @memcpy(a[0..self.base.len], self.base);
        a[self.base.len] = op;
        a[self.base.len + 1] = key;
        return a;
    }

    fn get(ptr: *anyopaque, io: Io, key: []const u8, gpa: Allocator) anyerror!?[]u8 {
        const self: *CmdStore = @ptrCast(@alignCast(ptr));
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const r = try std.process.run(gpa, io, .{
            .argv = try self.argv(a, "get", key),
            .stdout_limit = .limited(max_blob),
        });
        defer gpa.free(r.stderr);
        errdefer gpa.free(r.stdout);
        const code = exitCode(r.term);
        if (code == 0) return r.stdout; // hit: stdout is the blob (caller owns)
        gpa.free(r.stdout);
        if (code == miss_code) return null; // clean miss
        return error.RemoteHelperFailed; // other nonzero → error (swallowed by fetch)
    }

    fn head(ptr: *anyopaque, io: Io, key: []const u8) anyerror!bool {
        const self: *CmdStore = @ptrCast(@alignCast(ptr));
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const r = try std.process.run(self.gpa, io, .{ .argv = try self.argv(a, "has", key), .stdout_limit = .limited(4096) });
        self.gpa.free(r.stdout);
        self.gpa.free(r.stderr);
        return exitCode(r.term) == 0;
    }

    fn put(ptr: *anyopaque, io: Io, key: []const u8, bytes: []const u8) anyerror!void {
        const self: *CmdStore = @ptrCast(@alignCast(ptr));
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        // The blob arrives on the helper's stdin; its stdout/stderr are discarded.
        var child = try std.process.spawn(io, .{
            .argv = try self.argv(a, "put", key),
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        if (child.stdin) |f| {
            try f.writeStreamingAll(io, bytes);
            f.close(io);
            child.stdin = null;
        }
        const term = try child.wait(io);
        if (exitCode(term) != 0) return error.RemoteHelperFailed;
    }

    fn exitCode(term: std.process.Child.Term) u32 {
        return switch (term) {
            .exited => |c| c,
            else => 255,
        };
    }
};

// --- tests ---

const testing = std.testing;

test "fs backend round-trips and reports misses" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit(); // frees the process-lifetime backend allocations
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var abs: [std.fs.max_path_bytes]u8 = undefined;
    const path = abs[0..try tmp.dir.realPath(testing.io, &abs)];
    const spec = try std.fmt.allocPrint(arena, "fs://{s}", .{path});

    const r = try open(arena, testing.io, spec, .read_write, .{});

    try testing.expect(!r.exists(testing.io, "cas/blake3/abc"));
    try testing.expect(r.fetch(testing.io, "cas/blake3/abc", testing.allocator) == null);
    try testing.expectEqual(@as(u64, 1), r.stats.misses);

    r.upload(testing.io, "cas/blake3/abc", "hello");
    try testing.expectEqual(@as(u64, 1), r.stats.uploads);
    try testing.expect(r.exists(testing.io, "cas/blake3/abc"));

    const got = r.fetch(testing.io, "cas/blake3/abc", testing.allocator).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hello", got);
    try testing.expectEqual(@as(u64, 1), r.stats.hits);
}

test "read-only mode never uploads" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var abs: [std.fs.max_path_bytes]u8 = undefined;
    const path = abs[0..try tmp.dir.realPath(testing.io, &abs)];
    const spec = try std.fmt.allocPrint(arena, "fs://{s}", .{path});

    const r = try open(arena, testing.io, spec, .read, .{});
    r.upload(testing.io, "cas/blake3/x", "data");
    try testing.expectEqual(@as(u64, 0), r.stats.uploads);
    try testing.expect(!r.exists(testing.io, "cas/blake3/x"));
}

test "unknown scheme is rejected" {
    try testing.expectError(error.UnknownRemoteScheme, open(testing.allocator, testing.io, "redis://localhost", .read_write, .{}));
}
