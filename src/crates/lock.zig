//! `Cargo.lock` parser (crates.io importer, Phase 2).
//!
//! The lockfile is the pinned, integrity-bearing input to `zut fetch`: it lists
//! every resolved crate (`name`, `version`, registry `source`, sha256
//! `checksum`) and the dependency edges between them. We parse exactly the subset
//! we need — `[[package]]` tables with their `name`/`version`/`source`/`checksum`
//! and the `dependencies` array — and ignore everything else (the leading
//! `version = N`, comments, future keys), so a newer lockfile format still parses.
//!
//! This is NOT a general TOML parser: it relies on `Cargo.lock`'s regular,
//! tool-generated shape (one `key = "value"` per line; `dependencies = [` opening
//! a list of quoted strings, one per line, closed by `]`). That's deliberate —
//! the lockfile is machine-written, never hand-edited, so the shape is stable.
//!
//! A `dependencies` entry is `"name"`, `"name version"`, or
//! `"name version (source)"` — Cargo only includes the version/source when needed
//! to disambiguate duplicate names. We keep the raw string; resolution to a
//! concrete package is done by the caller against the parsed package set.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Package = struct {
    name: []const u8,
    version: []const u8,
    /// e.g. "registry+https://github.com/rust-lang/crates.io-index", or "" for a
    /// workspace-local (path) package that has no source.
    source: []const u8 = "",
    /// sha256 hex from the lockfile, or "" (path/workspace members have none).
    checksum: []const u8 = "",
    /// Raw dependency strings ("name", "name version", or "name version (src)").
    dependencies: []const []const u8 = &.{},

    /// True for a crates.io registry package (the ones `zut fetch` downloads).
    pub fn isRegistry(self: Package) bool {
        return std.mem.startsWith(u8, self.source, "registry+");
    }
};

pub const Lockfile = struct {
    packages: []Package,
};

pub const ParseError = error{MalformedLockfile} || Allocator.Error;

/// Parse `src` (the contents of a `Cargo.lock`). All returned slices are
/// allocated from `arena`, independent of `src`.
pub fn parse(arena: Allocator, src: []const u8) ParseError!Lockfile {
    var packages: std.ArrayListUnmanaged(Package) = .empty;
    var cur: ?Package = null;
    var deps: std.ArrayListUnmanaged([]const u8) = .empty;

    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        if (std.mem.eql(u8, line, "[[package]]")) {
            try flush(arena, &packages, &cur, &deps);
            cur = Package{ .name = "", .version = "" };
            continue;
        }
        // A different table (e.g. `[[patch.unused]]` or a bare `[metadata]`) ends
        // the current package and is otherwise ignored.
        if (line[0] == '[') {
            try flush(arena, &packages, &cur, &deps);
            continue;
        }
        if (cur == null) continue; // pre-table lines like `version = 4`

        if (std.mem.eql(u8, line, "dependencies = [")) {
            // Collect quoted strings until the closing `]`.
            while (lines.next()) |draw| {
                const d = std.mem.trim(u8, draw, " \t\r,"); // drop the trailing comma
                if (d.len == 0) continue;
                if (d[0] == ']') break;
                if (unquote(d)) |val| try deps.append(arena, try arena.dupe(u8, val));
            }
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = unquote(std.mem.trim(u8, line[eq + 1 ..], " \t")) orelse continue;
        if (std.mem.eql(u8, key, "name")) {
            cur.?.name = try arena.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "version")) {
            cur.?.version = try arena.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "source")) {
            cur.?.source = try arena.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "checksum")) {
            cur.?.checksum = try arena.dupe(u8, val);
        }
    }
    try flush(arena, &packages, &cur, &deps);
    return .{ .packages = packages.items };
}

/// Finish the in-progress package (if any), moving the accumulated deps onto it.
fn flush(arena: Allocator, packages: *std.ArrayListUnmanaged(Package), cur: *?Package, deps: *std.ArrayListUnmanaged([]const u8)) ParseError!void {
    if (cur.*) |*p| {
        if (p.name.len == 0 or p.version.len == 0) return error.MalformedLockfile;
        p.dependencies = try arena.dupe([]const u8, deps.items);
        try packages.append(arena, p.*);
    }
    cur.* = null;
    deps.clearRetainingCapacity();
}

/// Strip surrounding double quotes; returns null if `s` isn't a `"..."` literal.
/// (Cargo.lock never escapes inside these strings — names/versions/hashes are
/// plain ASCII — so no unescaping is needed.)
fn unquote(s: []const u8) ?[]const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return null;
}

/// Split a dependency entry ("name", "name version", "name version (src)") into
/// its name and optional version (empty if absent). The version is used to
/// disambiguate when two packages share a name.
pub fn depNameVersion(entry: []const u8) struct { name: []const u8, version: []const u8 } {
    const sp = std.mem.indexOfScalar(u8, entry, ' ') orelse return .{ .name = entry, .version = "" };
    const rest = entry[sp + 1 ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len; // drop " (source)"
    return .{ .name = entry[0..sp], .version = rest[0..end] };
}

// --- tests ---

const testing = std.testing;

const SAMPLE =
    \\# This file is automatically @generated by Cargo.
    \\# It is not intended for manual editing.
    \\version = 4
    \\
    \\[[package]]
    \\name = "cfg-if"
    \\version = "1.0.0"
    \\source = "registry+https://github.com/rust-lang/crates.io-index"
    \\checksum = "baf1de4339761588bc0619e3cbc0120ee582ebb74b53b4efbf79117bd2da40fd"
    \\
    \\[[package]]
    \\name = "demo"
    \\version = "0.1.0"
    \\dependencies = [
    \\ "cfg-if",
    \\ "itoa 1.0.11",
    \\]
    \\
    \\[[package]]
    \\name = "itoa"
    \\version = "1.0.11"
    \\source = "registry+https://github.com/rust-lang/crates.io-index"
    \\checksum = "49f1f14873335454500d59611f1cf4a4b0f2d9d238f8e3e4b50bca3b7a3e2cee"
    \\
;

test "parses packages, sources, checksums, and dependency edges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lf = try parse(arena.allocator(), SAMPLE);

    try testing.expectEqual(@as(usize, 3), lf.packages.len);

    const cfg_if = lf.packages[0];
    try testing.expectEqualStrings("cfg-if", cfg_if.name);
    try testing.expectEqualStrings("1.0.0", cfg_if.version);
    try testing.expect(cfg_if.isRegistry());
    try testing.expectEqualStrings("baf1de4339761588bc0619e3cbc0120ee582ebb74b53b4efbf79117bd2da40fd", cfg_if.checksum);
    try testing.expectEqual(@as(usize, 0), cfg_if.dependencies.len);

    const demo = lf.packages[1];
    try testing.expectEqualStrings("demo", demo.name);
    try testing.expect(!demo.isRegistry()); // workspace member: no source
    try testing.expectEqualStrings("", demo.checksum);
    try testing.expectEqual(@as(usize, 2), demo.dependencies.len);
    try testing.expectEqualStrings("cfg-if", demo.dependencies[0]);
    try testing.expectEqualStrings("itoa 1.0.11", demo.dependencies[1]);
}

test "depNameVersion splits the three entry shapes" {
    const a = depNameVersion("cfg-if");
    try testing.expectEqualStrings("cfg-if", a.name);
    try testing.expectEqualStrings("", a.version);

    const b = depNameVersion("itoa 1.0.11");
    try testing.expectEqualStrings("itoa", b.name);
    try testing.expectEqualStrings("1.0.11", b.version);

    const c = depNameVersion("foo 1.2.3 (registry+https://example.com)");
    try testing.expectEqualStrings("foo", c.name);
    try testing.expectEqualStrings("1.2.3", c.version);
}

test "a package missing name or version is malformed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.MalformedLockfile, parse(arena.allocator(),
        \\[[package]]
        \\name = "x"
        \\
    ));
}

test "an empty lockfile yields no packages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lf = try parse(arena.allocator(), "version = 4\n");
    try testing.expectEqual(@as(usize, 0), lf.packages.len);
}
