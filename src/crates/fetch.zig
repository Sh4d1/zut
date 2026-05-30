//! `zut fetch` machinery: download crates.io `.crate` archives over HTTPS, unpack
//! them into CAS Trees, and record a manifest mapping each crate to its Tree so
//! the hermetic build phase can graft the sources without re-fetching.
//!
//! This is the ONLY networked part of the importer (the build phase is
//! network-denied). Built-in TLS via `std.http.Client` — no external transport.
//! The download is the one piece that can't be unit-tested offline; everything
//! around it (URL construction, manifest render/parse) is pure and tested, and
//! the unpack/verify path is tested in `archive.zig` against a real fixture.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const dg = @import("../core/digest.zig");
const Digest = dg.Digest;
const Cas = @import("../core/cas.zig").Cas;
const archive = @import("archive.zig");
const log = @import("log");

/// crates.io static CDN download URL for `<name>-<version>.crate`.
pub fn crateUrl(arena: Allocator, name: []const u8, version: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "https://static.crates.io/crates/{s}/{s}-{s}.crate", .{ name, name, version });
}

pub const DownloadError = error{ HttpRequestFailed, HttpNotOk, TlsCaBundle } || Allocator.Error;

/// GET `url` over HTTPS and return the body (owned by `gpa`). Uses the system CA
/// bundle (loaded lazily by the TLS client). A non-200 status is an error.
pub fn download(gpa: Allocator, io: Io, url: []const u8) DownloadError![]u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    // The TLS client needs a wall-clock reading for certificate validity checks,
    // and a populated CA bundle to verify the server cert (the fetch path doesn't
    // lazily scan it — load the system trust store up front).
    client.now = Io.Clock.now(.real, io);
    client.ca_bundle.rescan(gpa, io, client.now.?) catch return error.TlsCaBundle;

    var body: Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const res = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    }) catch |err| {
        log.err("http fetch '{s}' failed: {s}", .{ url, @errorName(err) });
        return error.HttpRequestFailed;
    };
    if (res.status != .ok) return error.HttpNotOk;
    return gpa.dupe(u8, body.written());
}

/// Download + checksum-verify + unpack one crate into a CAS Tree; returns its root
/// Tree digest. `gpa` backs the download + unpack scratch; the Tree lands in `cas`.
pub fn fetchCrate(gpa: Allocator, io: Io, cas: Cas, name: []const u8, version: []const u8, checksum: []const u8) !Digest {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const url = try crateUrl(arena.allocator(), name, version);
    const bytes = try download(gpa, io, url);
    defer gpa.free(bytes);
    return archive.unpackToTree(gpa, io, cas, bytes, checksum);
}

/// One crate to download (the unit of parallel work).
pub const Req = struct { name: []const u8, version: []const u8, checksum: []const u8 };

/// Per-request result: the unpacked Tree digest, or the error that stopped it.
pub const Outcome = union(enum) { tree: Digest, err: anyerror };

/// Download + unpack `reqs` concurrently across up to `jobs` worker threads (the
/// downloads are independent and the CAS is thread-safe). Returns one Outcome per
/// request, in order. Each worker prints its crate as it completes (stderr writes
/// are line-locked). A failed crate is recorded as `.err` — the caller decides
/// whether to abort.
pub fn fetchMany(gpa: Allocator, io: Io, cas: Cas, reqs: []const Req, jobs: usize) ![]Outcome {
    const out = try gpa.alloc(Outcome, reqs.len);
    if (reqs.len == 0) return out;

    const Shared = struct {
        reqs: []const Req,
        out: []Outcome,
        next: usize = 0,
        gpa: Allocator,
        io: Io,
        cas: Cas,
        fn worker(s: *@This()) void {
            while (true) {
                const i = @atomicRmw(usize, &s.next, .Add, 1, .monotonic);
                if (i >= s.reqs.len) return;
                const r = s.reqs[i];
                if (fetchCrate(s.gpa, s.io, s.cas, r.name, r.version, r.checksum)) |t| {
                    s.out[i] = .{ .tree = t };
                    log.out("  fetch  {s} {s}\n", .{ r.name, r.version });
                } else |err| {
                    s.out[i] = .{ .err = err };
                    log.err("{s} {s}: {s}", .{ r.name, r.version, @errorName(err) });
                }
            }
        }
    };
    var shared = Shared{ .reqs = reqs, .out = out, .gpa = gpa, .io = io, .cas = cas };

    const n = @max(1, @min(jobs, reqs.len));
    if (n == 1) {
        Shared.worker(&shared);
        return out;
    }
    const threads = try gpa.alloc(std.Thread, n);
    defer gpa.free(threads);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.worker, .{&shared});
    for (threads) |t| t.join();
    return out;
}

// --- manifest ---
//
// `.zut/crates.lock`: the fetch → build bridge. One line per fetched crate,
// `name<TAB>version<TAB>checksum<TAB>tree_hex<TAB>tree_size`, sorted by
// (name, version) for a stable, reviewable, diff-friendly file. The build phase
// reads it and registers each crate's Tree via BuildContext.addVendoredTree.

pub const manifest_path = ".zut/crates.lock";

pub const Entry = struct {
    name: []const u8,
    version: []const u8,
    checksum: []const u8,
    tree: Digest,
};

/// Render `entries` (sorted by name,version) into the manifest text.
pub fn renderManifest(arena: Allocator, entries: []const Entry) ![]const u8 {
    const sorted = try arena.dupe(Entry, entries);
    std.mem.sort(Entry, sorted, {}, lessEntry);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "# @generated by `zut fetch` — name\\tversion\\tchecksum\\ttree_hex\\ttree_size\n");
    var hb: [dg.max_hash_len * 2]u8 = undefined;
    for (sorted) |e| {
        try out.print(arena, "{s}\t{s}\t{s}\t{s}\t{d}\n", .{ e.name, e.version, e.checksum, e.tree.toHex(&hb), e.tree.size });
    }
    return out.items;
}

pub const ParseError = error{MalformedManifest} || Allocator.Error;

/// Parse manifest `text` back into entries (slices alias `text`, except the
/// reconstructed Digest which is by value).
pub fn parseManifest(arena: Allocator, text: []const u8) ParseError![]Entry {
    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = f.next() orelse return error.MalformedManifest;
        const version = f.next() orelse return error.MalformedManifest;
        const checksum = f.next() orelse return error.MalformedManifest;
        const tree_hex = f.next() orelse return error.MalformedManifest;
        const size_s = f.next() orelse return error.MalformedManifest;
        const size = std.fmt.parseInt(u64, size_s, 10) catch return error.MalformedManifest;
        const tree = Digest.fromHex(tree_hex, size) catch return error.MalformedManifest;
        try entries.append(arena, .{ .name = name, .version = version, .checksum = checksum, .tree = tree });
    }
    return entries.items;
}

fn lessEntry(_: void, a: Entry, b: Entry) bool {
    return switch (std.mem.order(u8, a.name, b.name)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a.version, b.version),
    };
}

// --- tests ---

const testing = std.testing;

test "crateUrl points at the static CDN" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "https://static.crates.io/crates/cfg-if/cfg-if-1.0.0.crate",
        try crateUrl(arena.allocator(), "cfg-if", "1.0.0"),
    );
}

test "manifest round-trips (render -> parse), sorted and digest-preserving" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t1 = dg.compute(.blake3, "tree-of-serde");
    const t2 = dg.compute(.blake3, "tree-of-cfg-if");
    const entries = [_]Entry{
        .{ .name = "serde", .version = "1.0.197", .checksum = "abc123", .tree = t1 },
        .{ .name = "cfg-if", .version = "1.0.0", .checksum = "def456", .tree = t2 },
    };

    const text = try renderManifest(a, &entries);
    // cfg-if sorts before serde; @generated header present.
    try testing.expect(std.mem.startsWith(u8, text, "# @generated"));
    try testing.expect(std.mem.indexOf(u8, text, "cfg-if").? < std.mem.indexOf(u8, text, "serde").?);

    const back = try parseManifest(a, text);
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqualStrings("cfg-if", back[0].name);
    try testing.expect(back[0].tree.eql(t2));
    try testing.expectEqualStrings("serde", back[1].name);
    try testing.expect(back[1].tree.eql(t1));
    try testing.expectEqualStrings("abc123", back[1].checksum);
}

test "a malformed manifest line is rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.MalformedManifest, parseManifest(arena.allocator(), "serde\t1.0.0\tonlythree\n"));
}
