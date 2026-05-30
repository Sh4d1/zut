//! The built-in rule prelude, embedded into the binary. A `load("@builtin//:…")`
//! resolves to these instead of a workspace file, so a workspace gets zut's rules
//! without vendoring them. The .bzl sources live in src/rules/ (reviewable/editable
//! as plain Starlark) and are embedded here.

/// Look up an embedded prelude module by its basename (e.g. "rust.bzl"), or null.
pub fn get(name: []const u8) ?[]const u8 {
    const std = @import("std");
    if (std.mem.eql(u8, name, "rust.bzl")) return @embedFile("rules/rust.bzl");
    if (std.mem.eql(u8, name, "zig.bzl")) return @embedFile("rules/zig.bzl");
    return null;
}
