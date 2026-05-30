//! The content-addressable store (§3.2).
//!
//! Blobs are stored on disk keyed by their `Digest`. Writes are atomic
//! (unnamed temp file materialized with `link`, which fails if the object
//! already exists — and for content addressing an existing object is identical
//! content, so that is success). Reads are verified against the digest on load,
//! so corruption surfaces as an error rather than a silently wrong build.
//!
//! On-disk layout, sharded by the first hash byte to keep directories small:
//!
//!     <root>/objects/<function>/<aa>/<remaining-hex>

const std = @import("std");
const Io = std.Io;
const digest = @import("digest.zig");
const Digest = digest.Digest;
const Function = digest.Function;
const RemoteStore = @import("../cache/remote.zig").RemoteStore;

pub const Cas = struct {
    root: Io.Dir,
    function: Function,
    /// Optional remote backing tier: local misses read through it (verified), and
    /// stored blobs write through. A shared pointer (the struct is value-copied).
    remote: ?*RemoteStore = null,

    pub const objects_dirname = "objects";

    /// Buffer large enough for any object sub-path: "objects/" + function name
    /// + "/" + 2 hex + "/" + remaining hex.
    const path_buf_len = objects_dirname.len + 1 + 16 + 1 + 2 + 1 + max_hash_len * 2;
    const max_hash_len = digest.max_hash_len;

    pub const Error = error{
        /// A stored object's bytes did not hash to its digest.
        CorruptObject,
    };

    /// Open (creating if needed) a CAS rooted at `sub_path` under `parent`.
    pub fn open(io: Io, parent: Io.Dir, sub_path: []const u8, function: Function) !Cas {
        const root = try parent.createDirPathOpen(io, sub_path, .{});
        return .{ .root = root, .function = function };
    }

    pub fn close(self: *Cas, io: Io) void {
        self.root.close(io);
        self.* = undefined;
    }

    fn objectSubPath(self: Cas, d: Digest, buf: *[path_buf_len]u8) []u8 {
        var hex_buf: [max_hash_len * 2]u8 = undefined;
        const hex = d.toHex(&hex_buf);
        return std.fmt.bufPrint(buf, "{s}/{s}/{s}/{s}", .{
            objects_dirname,
            self.function.name(),
            hex[0..2],
            hex[2..],
        }) catch unreachable; // path_buf_len is sized for the maximum.
    }

    /// Remote object key for digest `d`: `cas/<function>/<hex>`.
    fn remoteKey(self: Cas, d: Digest, buf: *[remote_key_len]u8) []u8 {
        var hex_buf: [max_hash_len * 2]u8 = undefined;
        return std.fmt.bufPrint(buf, "cas/{s}/{s}", .{ self.function.name(), d.toHex(&hex_buf) }) catch unreachable;
    }
    const remote_key_len = 4 + 16 + 1 + max_hash_len * 2;

    /// Is an object with this digest already present (locally, or — failing that —
    /// in the remote tier)?
    pub fn has(self: Cas, io: Io, d: Digest) bool {
        var buf: [path_buf_len]u8 = undefined;
        if (self.root.access(io, self.objectSubPath(d, &buf), .{})) |_| return true else |_| {}
        if (self.remote) |r| {
            var kbuf: [remote_key_len]u8 = undefined;
            return r.exists(io, self.remoteKey(d, &kbuf));
        }
        return false;
    }

    /// Local-only presence check (no remote round-trip) — the `put` fast path.
    fn hasLocal(self: Cas, io: Io, d: Digest) bool {
        var buf: [path_buf_len]u8 = undefined;
        self.root.access(io, self.objectSubPath(d, &buf), .{}) catch return false;
        return true;
    }

    /// Store `data` and return its digest. Idempotent: storing identical content
    /// again is a no-op. A *freshly* stored blob writes through to the remote tier
    /// (an already-local blob is assumed already pushed, so unchanged inputs aren't
    /// re-uploaded every build).
    pub fn put(self: Cas, io: Io, data: []const u8) !Digest {
        const d = digest.compute(self.function, data);
        if (self.hasLocal(io, d)) return d;

        var buf: [path_buf_len]u8 = undefined;
        const sub_path = self.objectSubPath(d, &buf);

        var atomic = try self.root.createFileAtomic(io, sub_path, .{ .make_path = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, data);
        // Flush the bytes to disk *before* the link makes the object visible under
        // its digest name — otherwise a crash between link and writeback leaves a
        // correctly-named blob with unpersisted (garbage) content that `has()`
        // would forever trust. (Directory durability of the link itself has no Io
        // API yet; losing the link only costs a benign re-create, not corruption.)
        try atomic.file.sync(io);
        atomic.link(io) catch |err| switch (err) {
            // A concurrent writer materialized identical content first.
            error.PathAlreadyExists => return d,
            else => return err,
        };
        if (self.remote) |r| {
            var kbuf: [remote_key_len]u8 = undefined;
            r.upload(io, self.remoteKey(d, &kbuf), data);
        }
        return d;
    }

    /// Remove the object named by `d` if present (a no-op otherwise). The unit of
    /// reclamation for a future garbage collector.
    pub fn delete(self: Cas, io: Io, d: Digest) void {
        var buf: [path_buf_len]u8 = undefined;
        self.root.deleteFile(io, self.objectSubPath(d, &buf)) catch {};
    }

    /// Read the object named by `d`, verifying its content against the digest.
    /// Caller owns the returned buffer. A local miss reads through the remote tier
    /// (the bytes are verified against `d` before being trusted or cached locally).
    pub fn get(self: Cas, io: Io, gpa: std.mem.Allocator, d: Digest) ![]u8 {
        var buf: [path_buf_len]u8 = undefined;
        const sub_path = self.objectSubPath(d, &buf);
        const local = self.root.readFileAlloc(io, sub_path, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return self.getRemote(io, gpa, d), // miss → FileNotFound if no remote
            else => return err,
        };
        if (digest.compute(self.function, local).eql(d)) return local;
        // Self-heal: a blob whose content no longer matches its name (crash damage,
        // external truncation) is unlinked so a later `put` re-materializes it.
        self.root.deleteFile(io, sub_path) catch {};
        gpa.free(local);
        // A corrupt local copy may still be re-fetchable from the remote; if not,
        // it's still a corrupt object as far as the caller is concerned.
        if (self.getRemote(io, gpa, d)) |data| return data else |_| {}
        return Error.CorruptObject;
    }

    /// Read-through to the remote tier on a local miss: fetch, verify against `d`
    /// (untrusted bytes), populate the local CAS, and return. `CorruptObject` if
    /// no tier has a copy that hashes to `d`.
    fn getRemote(self: Cas, io: Io, gpa: std.mem.Allocator, d: Digest) ![]u8 {
        const r = self.remote orelse return error.FileNotFound;
        var kbuf: [remote_key_len]u8 = undefined;
        const data = r.fetch(io, self.remoteKey(d, &kbuf), gpa) orelse return error.FileNotFound;
        errdefer gpa.free(data);
        if (!digest.compute(self.function, data).eql(d)) return Error.CorruptObject; // remote lied
        // Populate the local CAS so subsequent reads are local (best-effort).
        _ = self.putLocal(io, d, data) catch {};
        return data;
    }

    /// Write `data` (already known to hash to `d`) into the local store only.
    fn putLocal(self: Cas, io: Io, d: Digest, data: []const u8) !void {
        var buf: [path_buf_len]u8 = undefined;
        const sub_path = self.objectSubPath(d, &buf);
        var atomic = try self.root.createFileAtomic(io, sub_path, .{ .make_path = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, data);
        try atomic.file.sync(io);
        atomic.link(io) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
};

test "cross-machine tiering: a blob put on one CAS is served to a fresh CAS via the remote" {
    const io = std.testing.io;
    const remote_mod = @import("../cache/remote.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A directory standing in for a remote blob store (S3/GCS/cmd in production).
    var remote_abs: [std.fs.max_path_bytes]u8 = undefined;
    try tmp.dir.createDirPath(io, "remote");
    var rdir = try tmp.dir.openDir(io, "remote", .{});
    rdir.close(io);
    const remote_path = remote_abs[0..(try tmp.dir.realPath(io, remote_abs[0..]))];
    const spec = try std.fmt.allocPrint(arena, "fs://{s}/remote", .{remote_path});
    const store = try remote_mod.open(arena, io, spec, .read_write, .{});

    // "Machine A": local CAS backed by the remote. Store a blob — write-through.
    var casA = try Cas.open(io, tmp.dir, "a", .blake3);
    defer casA.close(io);
    casA.remote = store;
    const payload = "the quick brown fox jumps over the lazy dog" ** 64; // compressible
    const d = try casA.put(io, payload);
    try std.testing.expect(store.stats.uploads >= 1);

    // "Machine B": a SEPARATE local CAS (empty), same remote. get() must read through,
    // verify the digest, populate B's local store, and return the original bytes.
    var casB = try Cas.open(io, tmp.dir, "b", .blake3);
    defer casB.close(io);
    casB.remote = store;
    try std.testing.expect(!casB.hasLocal(io, d)); // genuinely cold locally
    const got = try casB.get(io, arena, d);
    try std.testing.expectEqualStrings(payload, got);
    try std.testing.expect(casB.hasLocal(io, d)); // now populated locally
    try std.testing.expect(store.stats.hits >= 1);

    // has() also consults the remote for a digest never seen locally.
    var casC = try Cas.open(io, tmp.dir, "c", .blake3);
    defer casC.close(io);
    casC.remote = store;
    try std.testing.expect(casC.has(io, d));
    const absent = digest.compute(.blake3, "never stored");
    try std.testing.expect(!casC.has(io, absent));
}

test "put/get round-trip, dedup, and verified read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Cas.open(io, tmp.dir, "cas", .blake3);
    defer store.close(io);

    const payload = "the quick brown fox";

    // Absent before storing.
    try std.testing.expect(!store.has(io, digest.compute(.blake3, payload)));

    const d = try store.put(io, payload);
    try std.testing.expect(store.has(io, d));

    // Storing again is idempotent and yields the same digest.
    const d2 = try store.put(io, payload);
    try std.testing.expect(d.eql(d2));

    const got = try store.get(io, gpa, d);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(payload, got);
}

test "a corrupt object is rejected on read and self-healed" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Cas.open(io, tmp.dir, "cas", .blake3);
    defer store.close(io);

    const d = try store.put(io, "real content");
    // Corrupt the stored blob in place (overwrite its bytes).
    var buf: [Cas.path_buf_len]u8 = undefined;
    const sub = store.objectSubPath(d, &buf);
    try store.root.writeFile(io, .{ .sub_path = sub, .data = "tampered!!" });

    // get() detects the mismatch and removes the bad blob…
    try std.testing.expectError(Cas.Error.CorruptObject, store.get(io, gpa, d));
    try std.testing.expect(!store.has(io, d)); // self-healed (unlinked)
    // …so a subsequent put of the real content re-materializes it cleanly.
    const d2 = try store.put(io, "real content");
    try std.testing.expect(d.eql(d2));
    const got = try store.get(io, gpa, d2);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("real content", got);
}

test "distinct content yields distinct objects" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Cas.open(io, tmp.dir, "cas", .blake3);
    defer store.close(io);

    const a = try store.put(io, "alpha");
    const b = try store.put(io, "beta");
    try std.testing.expect(!a.eql(b));

    const ga = try store.get(io, gpa, a);
    defer gpa.free(ga);
    const gb = try store.get(io, gpa, b);
    defer gpa.free(gb);
    try std.testing.expectEqualStrings("alpha", ga);
    try std.testing.expectEqualStrings("beta", gb);
}
