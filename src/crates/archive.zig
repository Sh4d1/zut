//! Unpack a downloaded `.crate` (a gzipped tar) into a content-addressed CAS
//! Tree, after verifying its sha256 against the lockfile checksum.
//!
//! A `.crate` is `<name>-<version>.crate` = gzip(tar) whose entries all live
//! under a single top directory `<name>-<version>/`. We strip that prefix so the
//! resulting Tree is rooted at the crate's source root (`src/lib.rs`,
//! `Cargo.toml`, `build.rs`, …) — exactly what `rust_library(srcs=<tree>)` wants
//! to graft in via `addTree`.
//!
//! The whole crate is processed in memory: crates are small (KBs–low MBs), and
//! the bytes already had to be fully downloaded to checksum them. Each file's
//! content goes straight into the CAS; the Tree blobs follow. The returned digest
//! keys the source by content, so re-fetching the same crate is idempotent.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Sha256 = std.crypto.hash.sha2.Sha256;

const merkle = @import("../core/merkle.zig");
const Cas = @import("../core/cas.zig").Cas;
const Digest = @import("../core/digest.zig").Digest;

pub const Error = error{
    ChecksumMismatch,
    MalformedCrate,
} || Allocator.Error;

/// Lowercase sha256 hex of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var out: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &out, .{});
    var hex: [64]u8 = undefined;
    const cs = "0123456789abcdef";
    for (out, 0..) |b, i| {
        hex[i * 2] = cs[b >> 4];
        hex[i * 2 + 1] = cs[b & 0xf];
    }
    return hex;
}

/// Verify `crate_bytes` against `expected_sha256_hex` (empty = skip), then unpack
/// into a CAS Tree and return its root digest. `gpa` backs scratch allocations;
/// `io`/`cas` store the content. The top `<name>-<version>/` dir is stripped.
pub fn unpackToTree(
    gpa: Allocator,
    io: Io,
    cas: Cas,
    crate_bytes: []const u8,
    expected_sha256_hex: []const u8,
) !Digest {
    if (expected_sha256_hex.len != 0) {
        const got = sha256Hex(crate_bytes);
        if (!std.ascii.eqlIgnoreCase(&got, expected_sha256_hex)) return error.ChecksumMismatch;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var b = try merkle.Builder.init(gpa);
    defer b.deinit();

    var in: Io.Reader = .fixed(crate_bytes);
    const window = try a.alloc(u8, flate.max_window_len);
    var dec = flate.Decompress.init(&in, .gzip, window);
    const r = &dec.reader;

    const name_buf = try a.alloc(u8, std.fs.max_path_bytes);
    const link_buf = try a.alloc(u8, std.fs.max_path_bytes);
    var it = std.tar.Iterator.init(r, .{ .file_name_buffer = name_buf, .link_name_buffer = link_buf });

    var saw_any = false;
    while (it.next() catch return error.MalformedCrate) |file| {
        const rel = stripTopDir(file.name);
        switch (file.kind) {
            .file => {
                // Read the whole entry, then tell the iterator the body is
                // consumed (it would otherwise re-discard file.size on the next
                // step and desync — this is what its own streamRemaining does).
                const content = try a.alloc(u8, @intCast(file.size));
                r.readSliceAll(content) catch return error.MalformedCrate;
                it.unread_file_bytes = 0;
                if (rel.len == 0) continue; // the top dir itself / unnamed
                saw_any = true;
                const exec = (file.mode & 0o111) != 0;
                b.addFile(rel, try cas.put(io, content), exec) catch |e| return mapBuilderErr(e);
            },
            .sym_link => {
                if (rel.len == 0) continue;
                // A crate-internal symlink must stay within the crate (addSymlink
                // rejects escapes); a malicious crate can't plant an escaping link.
                b.addSymlink(rel, file.link_name) catch |e| return mapBuilderErr(e);
            },
            .directory => {}, // directories are implied by their entries' paths
        }
    }
    if (!saw_any) return error.MalformedCrate;
    return b.build(io, cas);
}

/// Drop the leading `<name>-<version>/` path component a crate tarball wraps its
/// files in. An entry that IS just the top dir (no `/`) maps to "".
fn stripTopDir(name: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return "";
    return name[slash + 1 ..];
}

fn mapBuilderErr(e: merkle.Builder.Error) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        // A bad path, name conflict, or escaping symlink inside the archive is a
        // malformed/hostile crate as far as we're concerned.
        error.InvalidPath, error.NameConflict, error.SymlinkEscape => error.MalformedCrate,
    };
}

// --- tests ---

const testing = std.testing;

// A real `cfg-if`-shaped `.crate` (gzip(tar) with a `cfg-if-1.0.0/` top dir
// containing Cargo.toml + src/lib.rs), built with the system `tar`/`gzip` — so
// the test exercises the actual crates.io archive format, not a synthetic one.
const CFG_IF_CRATE = @embedFile("testdata/cfg-if-1.0.0.crate");
const CFG_IF_SHA256 = "be8b5903866f516ea38684c1f6196d7ccd136d71c47fe8327cf513603a304344";

test "unpackToTree round-trips a real .crate into a CAS Tree (top dir stripped)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    const tree = try unpackToTree(a, testing.io, cas, CFG_IF_CRATE, CFG_IF_SHA256);
    const root_bytes = try cas.get(testing.io, a, tree);
    const root = try merkle.Directory.decode(a, root_bytes);

    // Cargo.toml at the root, src/ as a subdir — the `cfg-if-1.0.0/` prefix is gone.
    try testing.expectEqual(@as(usize, 1), root.files.len);
    try testing.expectEqualStrings("Cargo.toml", root.files[0].name);
    try testing.expectEqual(@as(usize, 1), root.directories.len);
    try testing.expectEqualStrings("src", root.directories[0].name);

    // The src/lib.rs content round-trips through the CAS.
    const sub_bytes = try cas.get(testing.io, a, root.directories[0].digest);
    const sub = try merkle.Directory.decode(a, sub_bytes);
    try testing.expectEqualStrings("lib.rs", sub.files[0].name);
    const lib = try cas.get(testing.io, a, sub.files[0].digest);
    try testing.expectEqualStrings("pub fn noop() {}\n", lib);
}

test "a wrong checksum is a hard error; the right one passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
    defer cas.close(testing.io);

    try testing.expectError(error.ChecksumMismatch, unpackToTree(a, testing.io, cas, CFG_IF_CRATE, "0000000000000000000000000000000000000000000000000000000000000000"));
    _ = try unpackToTree(a, testing.io, cas, CFG_IF_CRATE, CFG_IF_SHA256);
    // Empty expected checksum skips verification (used when a lockfile has none).
    _ = try unpackToTree(a, testing.io, cas, CFG_IF_CRATE, "");
}

test "sha256Hex is the known vector for the empty string" {
    const got = sha256Hex("");
    try testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &got);
}
