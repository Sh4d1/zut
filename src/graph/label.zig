//! Labels — the identity of a target (§3.1). A label names a target as
//! `@repo//package/path:name`, with shorthands:
//!   - `//pkg:name`     — absolute in the current repo
//!   - `//pkg`          — name defaults to the last path segment (`//a/b` → `//a/b:b`)
//!   - `:name`          — relative: the named target in the current package
//!   - `name`           — bare: shorthand for `:name` (same package)
//!
//! Phase-1 scope: single repo (`repo` usually empty) and a single root package
//! (`current_pkg` is typically ""), but the parse/canonicalization is the real
//! thing so multi-package/repo drops in later.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Label = struct {
    repo: []const u8 = "",
    pkg: []const u8,
    name: []const u8,

    pub const ParseError = error{InvalidLabel} || Allocator.Error;

    /// Parse `s` relative to `current_pkg`. Returned slices are allocated from
    /// `arena` (so the label owns its own storage, independent of `s`).
    pub fn parse(arena: Allocator, s: []const u8, current_pkg: []const u8) ParseError!Label {
        if (s.len == 0) return error.InvalidLabel;
        var rest = s;

        var repo: []const u8 = "";
        if (rest[0] == '@') {
            const slashes = std.mem.indexOf(u8, rest, "//") orelse return error.InvalidLabel;
            repo = rest[1..slashes];
            rest = rest[slashes..];
        }

        if (std.mem.startsWith(u8, rest, "//")) {
            const body = rest[2..];
            if (std.mem.indexOfScalar(u8, body, ':')) |colon| {
                const pkg = body[0..colon];
                const name = body[colon + 1 ..];
                if (name.len == 0) return error.InvalidLabel;
                return dup(arena, repo, pkg, name);
            }
            // `//pkg` → name is the last path segment.
            if (body.len == 0) return error.InvalidLabel; // "//" alone
            const name = lastSegment(body);
            return dup(arena, repo, body, name);
        }

        if (rest[0] == ':') {
            const name = rest[1..];
            if (name.len == 0) return error.InvalidLabel;
            return dup(arena, repo, current_pkg, name);
        }

        // Bare name: shorthand for `:name` in the current package.
        if (std.mem.indexOfScalar(u8, rest, '/') != null or std.mem.indexOfScalar(u8, rest, ':') != null)
            return error.InvalidLabel;
        return dup(arena, repo, current_pkg, rest);
    }

    fn dup(arena: Allocator, repo: []const u8, pkg: []const u8, name: []const u8) ParseError!Label {
        return .{
            .repo = try arena.dupe(u8, repo),
            .pkg = try arena.dupe(u8, pkg),
            .name = try arena.dupe(u8, name),
        };
    }

    fn lastSegment(path: []const u8) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| return path[i + 1 ..];
        return path;
    }

    /// Canonical `@repo//pkg:name` (the `@repo` is omitted when empty).
    pub fn toString(self: Label, arena: Allocator) Allocator.Error![]u8 {
        if (self.repo.len == 0)
            return std.fmt.allocPrint(arena, "//{s}:{s}", .{ self.pkg, self.name });
        return std.fmt.allocPrint(arena, "@{s}//{s}:{s}", .{ self.repo, self.pkg, self.name });
    }

    pub fn eql(a: Label, b: Label) bool {
        return std.mem.eql(u8, a.repo, b.repo) and
            std.mem.eql(u8, a.pkg, b.pkg) and
            std.mem.eql(u8, a.name, b.name);
    }
};

// --- tests ---

const testing = std.testing;

fn canon(arena: Allocator, s: []const u8, pkg: []const u8) ![]u8 {
    const l = try Label.parse(arena, s, pkg);
    return l.toString(arena);
}

test "absolute, relative, and bare labels" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("//pkg:name", try canon(a, "//pkg:name", ""));
    try testing.expectEqualStrings("//:greeting", try canon(a, ":greeting", ""));
    try testing.expectEqualStrings("//:greeting", try canon(a, "greeting", ""));
    try testing.expectEqualStrings("//foo/bar:bar", try canon(a, "//foo/bar", ""));
    try testing.expectEqualStrings("@re//p:n", try canon(a, "@re//p:n", ""));
    // relative resolves against the current package
    try testing.expectEqualStrings("//mypkg:dep", try canon(a, ":dep", "mypkg"));
    try testing.expectEqualStrings("//mypkg:dep", try canon(a, "dep", "mypkg"));
}

test "equality is by (repo, pkg, name)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try Label.parse(a, "greet", "");
    const y = try Label.parse(a, "//:greet", "");
    const z = try Label.parse(a, ":other", "");
    try testing.expect(x.eql(y));
    try testing.expect(!x.eql(z));
}

test "malformed labels are rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidLabel, Label.parse(a, "", ""));
    try testing.expectError(error.InvalidLabel, Label.parse(a, "//pkg:", ""));
    try testing.expectError(error.InvalidLabel, Label.parse(a, ":", ""));
    try testing.expectError(error.InvalidLabel, Label.parse(a, "//", ""));
}
