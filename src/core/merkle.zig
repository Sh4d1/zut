//! Merkle directory trees — the input root of every action (§3.2).
//!
//! A `Directory` lists, each sorted lexicographically by name:
//!   - files       `FileNode{ name, digest, is_executable }`
//!   - directories `DirectoryNode{ name, digest }` (digest of the child blob)
//!   - symlinks    `SymlinkNode{ name, target }`
//!
//! The whole tree collapses to a single root `Digest`, which is what makes an
//! arbitrary set of inputs hashable and shareable. `is_executable` is part of
//! the node (the +x bit participates in the digest), and entries are sorted so
//! the same logical tree always produces the same digest regardless of insert
//! order — the property exercised by the tests below.
//!
//! Encoding: this is a *zut-internal* canonical encoding chosen for
//! determinism. REAPI protobuf-compatible bytes (needed for byte-identical
//! digests against a remote backend) are deferred to the remote phase (Phase 4);
//! the shape here is REAPI-aligned so that swap is localized to `encode`.

const std = @import("std");
const Io = std.Io;
const digest = @import("digest.zig");
const Digest = digest.Digest;
const cas_mod = @import("cas.zig");
const Cas = cas_mod.Cas;
const codec = @import("codec.zig");

const Allocator = std.mem.Allocator;

pub const FileNode = struct {
    name: []const u8,
    digest: Digest,
    is_executable: bool,
};

pub const DirectoryNode = struct {
    name: []const u8,
    /// Digest of the encoded child `Directory` blob.
    digest: Digest,
};

pub const SymlinkNode = struct {
    name: []const u8,
    target: []const u8,
};

pub const DecodeError = codec.Error || Allocator.Error;

/// Format magic + version. Bump the version byte on any encoding change.
const magic = "zutdir\x01";

/// A path segment is valid iff it is non-empty and not `.` or `..`. Callers
/// always split on `/`, so an embedded slash cannot reach here. These are the
/// REAPI canonical-name rules; rejecting the rest keeps every tree we digest
/// materializable and traversal-safe.
fn nameIsValid(segment: []const u8) bool {
    return segment.len != 0 and
        !std.mem.eql(u8, segment, ".") and
        !std.mem.eql(u8, segment, "..");
}

/// True iff `path` is a non-empty, relative, slash-separated path whose every
/// segment is valid (no empty/`.`/`..` segments — so leading, trailing, and
/// doubled slashes and absolute paths are all rejected). Used to keep
/// caller-supplied paths (e.g. declared action outputs) traversal-safe.
pub fn isValidRelPath(path: []const u8) bool {
    if (path.len == 0) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (!nameIsValid(segment)) return false;
    }
    return true;
}

/// True iff the symlink at `link_path` (a valid relative path within the tree)
/// with `target` would resolve *outside* the tree root. Absolute targets always
/// escape; a relative target is walked segment-by-segment from the link's own
/// directory (so interior `..` is allowed only while it cannot climb above the
/// root). Mirrors the containment rule the OS would apply after `pivot_root`,
/// but enforced eagerly at capture time so every tier is safe.
pub fn symlinkTargetEscapes(link_path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target[0] == '/') return true; // empty or absolute
    // Depth of the directory containing the link = segments in link_path minus 1.
    var depth: isize = -1;
    var lit = std.mem.splitScalar(u8, link_path, '/');
    while (lit.next()) |_| depth += 1;
    if (depth < 0) depth = 0;
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) return true;
        } else depth += 1;
    }
    return false;
}

pub const Directory = struct {
    files: []FileNode = &.{},
    directories: []DirectoryNode = &.{},
    symlinks: []SymlinkNode = &.{},

    fn lessByName(comptime T: type) fn (void, T, T) bool {
        return struct {
            fn lt(_: void, a: T, b: T) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt;
    }

    /// Canonically encode into `out`. Sorts each node list **in place** by name
    /// so the result is independent of the order entries were added — the caller
    /// must own the slices (the `Builder` does; a direct caller passing borrowed
    /// arrays will see them reordered). Names are assumed unique within each
    /// list (the `Builder` enforces this; `decode` verifies it), which makes
    /// name order a strict total order and the digest deterministic.
    ///
    /// Future: a REAPI protobuf encoder lives here too. It must omit a default
    /// `NodeProperties` sub-message entirely (not serialize an empty one) to
    /// keep digest parity with a remote peer.
    pub fn encode(self: Directory, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        std.mem.sort(FileNode, self.files, {}, lessByName(FileNode));
        std.mem.sort(DirectoryNode, self.directories, {}, lessByName(DirectoryNode));
        std.mem.sort(SymlinkNode, self.symlinks, {}, lessByName(SymlinkNode));

        const w = codec.writer(out, gpa);
        try w.putRaw(magic);
        try w.putU32(@intCast(self.files.len));
        for (self.files) |f| {
            try w.putBytes(f.name);
            try w.putBool(f.is_executable);
            try w.putDigest(f.digest);
        }
        try w.putU32(@intCast(self.directories.len));
        for (self.directories) |d| {
            try w.putBytes(d.name);
            try w.putDigest(d.digest);
        }
        try w.putU32(@intCast(self.symlinks.len));
        for (self.symlinks) |s| {
            try w.putBytes(s.name);
            try w.putBytes(s.target);
        }
    }

    /// Decode bytes produced by `encode`, enforcing the canonical invariant
    /// (each list sorted strictly ascending by valid, unique name) so a
    /// `Directory` value is always canonical regardless of how it was obtained.
    ///
    /// The node *arrays* are allocated from `gpa`, but each `name`/`target`
    /// slice **aliases `bytes`** — so `bytes` must outlive the returned
    /// `Directory`. The intended use is `bytes = cas.get(...)`, decode,
    /// materialize, then free `bytes`.
    pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!Directory {
        var r = codec.Reader{ .bytes = bytes };
        try r.expect(magic);

        // Minimum encoded bytes per element: name (≥4) + fields. Bounds the
        // allocation against the input so a corrupt count can't OOM us.
        const files = try gpa.alloc(FileNode, try r.readCount(4 + 1 + 9));
        errdefer gpa.free(files);
        for (files) |*f| {
            f.name = try r.readBytes();
            f.is_executable = try r.readBool();
            f.digest = try r.readDigest();
        }
        const dirs = try gpa.alloc(DirectoryNode, try r.readCount(4 + 9));
        errdefer gpa.free(dirs);
        for (dirs) |*d| {
            d.name = try r.readBytes();
            d.digest = try r.readDigest();
        }
        const syms = try gpa.alloc(SymlinkNode, try r.readCount(4 + 4));
        errdefer gpa.free(syms);
        for (syms) |*s| {
            s.name = try r.readBytes();
            s.target = try r.readBytes();
            if (s.target.len == 0) return error.Malformed;
        }
        if (!r.atEnd()) return error.Malformed;

        // Reject non-canonical blobs: each list must be strictly ascending by a
        // valid name. (Cross-kind name uniqueness is guaranteed by the Builder;
        // a hand-crafted blob colliding a file and dir name is not caught here.)
        try checkCanonical(FileNode, files);
        try checkCanonical(DirectoryNode, dirs);
        try checkCanonical(SymlinkNode, syms);
        return .{ .files = files, .directories = dirs, .symlinks = syms };
    }

    fn checkCanonical(comptime T: type, items: []const T) DecodeError!void {
        for (items, 0..) |it, i| {
            if (!nameIsValid(it.name)) return error.Malformed;
            if (i > 0 and !std.mem.lessThan(u8, items[i - 1].name, it.name)) return error.Malformed;
        }
    }
};

/// Accumulates a flat set of file/symlink entries by path, then builds the
/// nested `Directory` tree, stores every directory blob in the CAS, and returns
/// the root digest. All intermediate state lives in an arena freed by `deinit`.
pub const Builder = struct {
    arena: std.heap.ArenaAllocator,
    root: *DirNode,

    const DirNode = struct {
        dirs: std.StringArrayHashMapUnmanaged(*DirNode) = .empty,
        files: std.ArrayListUnmanaged(FileNode) = .empty,
        symlinks: std.ArrayListUnmanaged(SymlinkNode) = .empty,
        /// Pre-built subtrees grafted in by digest (an output directory captured
        /// from a prior action, replayed as an input subtree). Already in the CAS.
        grafts: std.ArrayListUnmanaged(DirectoryNode) = .empty,
    };

    pub const Error = error{ InvalidPath, NameConflict, SymlinkEscape } || Allocator.Error;

    pub fn init(gpa: Allocator) Allocator.Error!Builder {
        var arena = std.heap.ArenaAllocator.init(gpa);
        const root = try arena.allocator().create(DirNode);
        root.* = .{};
        return .{ .arena = arena, .root = root };
    }

    pub fn deinit(self: *Builder) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn a(self: *Builder) Allocator {
        return self.arena.allocator();
    }

    /// Is `name` already used by a file, symlink, or grafted subtree in `node`?
    fn hasLeaf(node: *const DirNode, name: []const u8) bool {
        for (node.files.items) |f| if (std.mem.eql(u8, f.name, name)) return true;
        for (node.symlinks.items) |s| if (std.mem.eql(u8, s.name, name)) return true;
        for (node.grafts.items) |g| if (std.mem.eql(u8, g.name, name)) return true;
        return false;
    }
    // NOTE: O(n) per check → O(n²) for n entries in one directory. Fine at
    // Phase-0 scale; revisit with a per-node name set if large flat dirs appear.

    fn child(self: *Builder, node: *DirNode, name: []const u8) Error!*DirNode {
        // A directory name must not collide with a file/symlink of the same name.
        if (hasLeaf(node, name)) return error.NameConflict;
        const gop = try node.dirs.getOrPut(self.a(), name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.a().dupe(u8, name);
            const n = try self.a().create(DirNode);
            n.* = .{};
            gop.value_ptr.* = n;
        }
        return gop.value_ptr.*;
    }

    /// Descend `path`, creating intermediate directories, and return the
    /// directory that should hold the leaf plus the (arena-owned) leaf name.
    /// Every segment is validated, so `.`/`..`/empty segments (including those
    /// from leading, trailing, or doubled slashes) are rejected.
    fn descend(self: *Builder, path: []const u8) Error!struct { node: *DirNode, leaf: []const u8 } {
        var node = self.root;
        var it = std.mem.splitScalar(u8, path, '/');
        var prev: ?[]const u8 = null;
        while (it.next()) |comp| {
            if (!nameIsValid(comp)) return error.InvalidPath;
            if (prev) |p| node = try self.child(node, p);
            prev = comp;
        }
        const leaf = prev.?; // splitScalar always yields ≥1 segment
        return .{ .node = node, .leaf = try self.a().dupe(u8, leaf) };
    }

    /// Reject a leaf whose name already names a directory, file, or symlink in
    /// the same directory (catches duplicate paths and cross-kind collisions).
    fn claimLeaf(node: *const DirNode, name: []const u8) Error!void {
        if (node.dirs.contains(name) or hasLeaf(node, name)) return error.NameConflict;
    }

    pub fn addFile(self: *Builder, path: []const u8, file_digest: Digest, is_executable: bool) Error!void {
        const d = try self.descend(path);
        try claimLeaf(d.node, d.leaf);
        try d.node.files.append(self.a(), .{ .name = d.leaf, .digest = file_digest, .is_executable = is_executable });
    }

    pub fn addSymlink(self: *Builder, path: []const u8, target: []const u8) Error!void {
        if (target.len == 0) return error.InvalidPath;
        // A symlink whose target resolves outside the tree root is a containment
        // hole: when this tree is later materialized in a consumer's execroot, an
        // action could follow it to read/write the real host FS. Reject it at the
        // write path so captured (snapshotDir) and grafted symlinks are always
        // safe to materialize, regardless of sandbox tier.
        if (symlinkTargetEscapes(path, target)) return error.SymlinkEscape;
        const d = try self.descend(path);
        try claimLeaf(d.node, d.leaf);
        try d.node.symlinks.append(self.a(), .{ .name = d.leaf, .target = try self.a().dupe(u8, target) });
    }

    /// Graft a pre-built `Directory` subtree (already in the CAS) at `path` — used
    /// to replay an action's captured output directory as a downstream input.
    pub fn addTree(self: *Builder, path: []const u8, tree_digest: Digest) Error!void {
        const d = try self.descend(path);
        try claimLeaf(d.node, d.leaf);
        try d.node.grafts.append(self.a(), .{ .name = d.leaf, .digest = tree_digest });
    }

    /// Build & store the tree; returns the root `Directory` digest.
    pub fn build(self: *Builder, io: Io, cas: Cas) !Digest {
        return self.encodeNode(io, cas, self.root);
    }

    fn encodeNode(self: *Builder, io: Io, cas: Cas, node: *DirNode) !Digest {
        var dir_nodes: std.ArrayListUnmanaged(DirectoryNode) = .empty;
        for (node.dirs.keys(), node.dirs.values()) |name, sub| {
            const sub_digest = try self.encodeNode(io, cas, sub);
            try dir_nodes.append(self.a(), .{ .name = name, .digest = sub_digest });
        }
        // Grafted subtrees are already-encoded blobs in the CAS — reference by digest.
        for (node.grafts.items) |g| try dir_nodes.append(self.a(), g);
        var dir = Directory{
            .files = node.files.items,
            .directories = dir_nodes.items,
            .symlinks = node.symlinks.items,
        };
        var buf: std.ArrayList(u8) = .empty;
        try dir.encode(self.a(), &buf);
        return cas.put(io, buf.items);
    }
};

/// Capture a real on-disk directory `dir` into a `Directory` tree: every file's
/// content is stored in the CAS and the encoded tree blobs too; returns the root
/// `Directory` digest. Used to capture an action's declared output directory.
pub fn snapshotDir(io: Io, cas: Cas, dir: Io.Dir, gpa: Allocator) !Digest {
    var b = try Builder.init(gpa);
    defer b.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try snapshotInto(io, cas, dir, "", &b, arena.allocator());
    return b.build(io, cas);
}

fn snapshotInto(io: Io, cas: Cas, dir: Io.Dir, prefix: []const u8, b: *Builder, a: Allocator) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const path = if (prefix.len == 0) entry.name else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .file => {
                const content = try dir.readFileAlloc(io, entry.name, a, .unlimited);
                const st = try dir.statFile(io, entry.name, .{});
                const exec = @TypeOf(st.permissions).has_executable_bit and (st.permissions.toMode() & 0o111) != 0;
                try b.addFile(try a.dupe(u8, path), try cas.put(io, content), exec);
            },
            .directory => {
                var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer sub.close(io);
                try snapshotInto(io, cas, sub, try a.dupe(u8, path), b, a);
            },
            .sym_link => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = try dir.readLink(io, entry.name, &buf);
                try b.addSymlink(try a.dupe(u8, path), buf[0..n]);
            },
            else => {}, // skip fifos/sockets/devices
        }
    }
}

// --- tests ---

const testing = std.testing;

test "encode is order-independent" {
    const a = testing.allocator;
    const fd = digest.compute(.blake3, "x");

    var b1 = try Builder.init(a);
    defer b1.deinit();
    try b1.addFile("zeta.txt", fd, false);
    try b1.addFile("alpha.txt", fd, false);

    var b2 = try Builder.init(a);
    defer b2.deinit();
    try b2.addFile("alpha.txt", fd, false);
    try b2.addFile("zeta.txt", fd, false);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    const r1 = try b1.build(testing.io, cas);
    const r2 = try b2.build(testing.io, cas);
    try testing.expect(r1.eql(r2));
}

test "is_executable participates in the digest" {
    const a = testing.allocator;
    const fd = digest.compute(.blake3, "same content");

    var bx = try Builder.init(a);
    defer bx.deinit();
    try bx.addFile("run", fd, true);

    var bn = try Builder.init(a);
    defer bn.deinit();
    try bn.addFile("run", fd, false);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    const rx = try bx.build(testing.io, cas);
    const rn = try bn.build(testing.io, cas);
    try testing.expect(!rx.eql(rn));
}

test "nested tree: changing a deep file changes the root (Merkle property)" {
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    var b1 = try Builder.init(a);
    defer b1.deinit();
    try b1.addFile("src/a/lib.rs", digest.compute(.blake3, "v1"), false);
    try b1.addFile("src/b/main.rs", digest.compute(.blake3, "main"), false);
    const r1 = try b1.build(testing.io, cas);

    var b2 = try Builder.init(a);
    defer b2.deinit();
    try b2.addFile("src/a/lib.rs", digest.compute(.blake3, "v2"), false); // changed
    try b2.addFile("src/b/main.rs", digest.compute(.blake3, "main"), false);
    const r2 = try b2.build(testing.io, cas);

    try testing.expect(!r1.eql(r2));
}

test "encode/decode round-trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var files = [_]FileNode{
        .{ .name = "main.rs", .digest = digest.compute(.blake3, "fn main(){}"), .is_executable = false },
        .{ .name = "run.sh", .digest = digest.compute(.blake3, "#!/bin/sh"), .is_executable = true },
    };
    var syms = [_]SymlinkNode{.{ .name = "link", .target = "../target" }};
    const dir = Directory{ .files = &files, .symlinks = &syms };

    var buf: std.ArrayList(u8) = .empty;
    try dir.encode(a, &buf);
    const decoded = try Directory.decode(a, buf.items);

    try testing.expectEqual(@as(usize, 2), decoded.files.len);
    // sorted by name: main.rs < run.sh
    try testing.expectEqualStrings("main.rs", decoded.files[0].name);
    try testing.expect(decoded.files[1].is_executable);
    try testing.expect(decoded.files[0].digest.eql(digest.compute(.blake3, "fn main(){}")));
    try testing.expectEqual(@as(usize, 1), decoded.symlinks.len);
    try testing.expectEqualStrings("../target", decoded.symlinks[0].target);
}

test "malformed input is rejected" {
    try testing.expectError(error.Malformed, Directory.decode(testing.allocator, "nope"));
}

test "duplicate file path is a NameConflict" {
    const a = testing.allocator;
    var b = try Builder.init(a);
    defer b.deinit();
    try b.addFile("x", digest.compute(.blake3, "1"), false);
    try testing.expectError(error.NameConflict, b.addFile("x", digest.compute(.blake3, "2"), false));
}

test "a file and a subdirectory cannot share a name" {
    const a = testing.allocator;
    {
        var b = try Builder.init(a);
        defer b.deinit();
        try b.addFile("a", digest.compute(.blake3, "f"), false);
        try testing.expectError(error.NameConflict, b.addFile("a/b", digest.compute(.blake3, "g"), false));
    }
    { // and the reverse order
        var b = try Builder.init(a);
        defer b.deinit();
        try b.addFile("a/b", digest.compute(.blake3, "g"), false);
        try testing.expectError(error.NameConflict, b.addFile("a", digest.compute(.blake3, "f"), false));
    }
}

test "invalid path segments are rejected" {
    const a = testing.allocator;
    const fd = digest.compute(.blake3, "x");
    const bad = [_][]const u8{ "", "/", "..", ".", "a/../b", "a//b", "a/", "/a", "./a" };
    for (bad) |p| {
        var b = try Builder.init(a);
        defer b.deinit();
        try testing.expectError(error.InvalidPath, b.addFile(p, fd, false));
    }
    var b = try Builder.init(a);
    defer b.deinit();
    try testing.expectError(error.InvalidPath, b.addSymlink("link", "")); // empty target
}

test "escaping symlink targets are rejected, contained ones allowed" {
    const a = testing.allocator;
    // Escapes: absolute, or net-climbing above the link's directory.
    const escapes = [_]struct { link: []const u8, target: []const u8 }{
        .{ .link = "link", .target = "/etc/passwd" }, // absolute
        .{ .link = "link", .target = ".." }, // climbs above root
        .{ .link = "link", .target = "../outside" }, // ditto
        .{ .link = "a/link", .target = "../../outside" }, // a/ is depth 1, two ..
        .{ .link = "a/b/link", .target = "../../../x" }, // depth 2, three ..
    };
    for (escapes) |c| {
        var b = try Builder.init(a);
        defer b.deinit();
        try testing.expectError(error.SymlinkEscape, b.addSymlink(c.link, c.target));
    }
    // Contained: stays within (or at) the tree root.
    const ok = [_]struct { link: []const u8, target: []const u8 }{
        .{ .link = "a/link", .target = "../sibling" }, // a/ depth 1 → root
        .{ .link = "a/b/link", .target = "../c" }, // stays under a/
        .{ .link = "link", .target = "target" }, // same dir
        .{ .link = "a/link", .target = "../b/../c" }, // interior .. nets to root
    };
    for (ok) |c| {
        var b = try Builder.init(a);
        defer b.deinit();
        try b.addSymlink(c.link, c.target);
    }
}

test "empty tree and subdirectory-only tree build deterministically" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    var empty1 = try Builder.init(a);
    defer empty1.deinit();
    var empty2 = try Builder.init(a);
    defer empty2.deinit();
    try testing.expect((try empty1.build(testing.io, cas)).eql(try empty2.build(testing.io, cas)));

    // A directory whose only child is another directory (no files/symlinks).
    var nested = try Builder.init(a);
    defer nested.deinit();
    try nested.addFile("outer/inner/leaf", digest.compute(.blake3, "x"), false);
    _ = try nested.build(testing.io, cas);
}

test "snapshotDir captures a real directory tree, and addTree grafts it back" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    // Build a real on-disk tree: top.txt + sub/inner.txt.
    try tmp.dir.createDirPath(testing.io, "src/sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/top.txt", .data = "hello" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/sub/inner.txt", .data = "world" });
    var src = try tmp.dir.openDir(testing.io, "src", .{ .iterate = true });
    defer src.close(testing.io);

    const tree = try snapshotDir(testing.io, cas, src, a);
    const root_bytes = try cas.get(testing.io, a, tree);
    defer a.free(root_bytes);
    const root = try Directory.decode(a, root_bytes);
    defer freeDir(a, root);
    try testing.expectEqual(@as(usize, 1), root.files.len); // top.txt
    try testing.expectEqualStrings("top.txt", root.files[0].name);
    try testing.expectEqual(@as(usize, 1), root.directories.len); // sub/
    try testing.expectEqualStrings("sub", root.directories[0].name);

    // Graft the captured tree under "vendor/" of a new input root; the grafted
    // DirectoryNode references the same blob by digest.
    var b = try Builder.init(a);
    defer b.deinit();
    try b.addFile("main.rs", digest.compute(.blake3, "fn main(){}"), false);
    try b.addTree("vendor", tree);
    const grafted_bytes = try cas.get(testing.io, a, try b.build(testing.io, cas));
    defer a.free(grafted_bytes);
    const grafted = try Directory.decode(a, grafted_bytes);
    defer freeDir(a, grafted);
    try testing.expectEqual(@as(usize, 1), grafted.directories.len);
    try testing.expectEqualStrings("vendor", grafted.directories[0].name);
    try testing.expect(grafted.directories[0].digest.eql(tree)); // same subtree, by digest
}

fn freeDir(a: Allocator, d: Directory) void {
    a.free(d.files);
    a.free(d.directories);
    a.free(d.symlinks);
}

test "decode rejects non-canonical and truncated blobs" {
    const a = testing.allocator;
    // Hand-build a blob with two file entries out of order ("b" before "a").
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var w = codec.writer(&buf, a);
    try w.putRaw(magic);
    try w.putU32(2); // 2 files
    for ([_][]const u8{ "b", "a" }) |name| {
        try w.putBytes(name);
        try w.putBool(false);
        try w.putDigest(digest.compute(.blake3, name));
    }
    try w.putU32(0); // dirs
    try w.putU32(0); // symlinks
    try testing.expectError(error.Malformed, Directory.decode(a, buf.items));

    // Truncated (declares 1 file, no body).
    var trunc: std.ArrayList(u8) = .empty;
    defer trunc.deinit(a);
    var tw = codec.writer(&trunc, a);
    try tw.putRaw(magic);
    try tw.putU32(1);
    try testing.expectError(error.Malformed, Directory.decode(a, trunc.items));

    // Absurd count must be rejected before allocating it.
    var huge: std.ArrayList(u8) = .empty;
    defer huge.deinit(a);
    var hw = codec.writer(&huge, a);
    try hw.putRaw(magic);
    try hw.putU32(0xffff_ffff);
    try testing.expectError(error.Malformed, Directory.decode(a, huge.items));
}

test "known-answer: the encoding byte format is stable" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    var b = try Builder.init(a);
    defer b.deinit();
    try b.addFile("hello.txt", digest.compute(.blake3, "hello"), false);
    const root = try b.build(testing.io, cas);

    var hex: [digest.max_hash_len * 2]u8 = undefined;
    try testing.expectEqualStrings(KNOWN_ROOT, root.toHex(&hex));
}
// Pinned vector for `{ "hello.txt" -> blake3("hello"), not executable }`.
// A change here means the on-disk encoding (or hash) changed — bump `magic`.
const KNOWN_ROOT = "11b4c99ebee813d4858cb0eb5d39f313167f77f68dfa8e4c585dc3b273c6364e";
