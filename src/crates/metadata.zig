//! `cargo metadata` → resolved build blueprint.
//!
//! The lockfile pins *what* to fetch; `cargo metadata` resolves *how to build* it:
//! per crate the edition, the lib/proc-macro target + its entry source, the
//! workspace-unified **feature set** for the target platform, and the resolved
//! dependency edges (rename-aware, normal vs build vs dev). We don't reimplement
//! any of that — we run cargo (as the toolchain tool) in the network-on fetch
//! phase and parse its JSON into `gen.Crate` models the generator emits.
//!
//! Scope today: library + proc-macro crates. A crate with a build script is noted
//! (`has_build_script`) but the generator doesn't yet wire one (Phase-2 follow-up).
//! Renames beyond the lib target's own crate name aren't applied yet.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const tcfg = @import("../toolchain.zig");
const gen = @import("gen.zig");
const StringPair = @import("../core/action_cache.zig").StringPair;

pub const Error = error{ CargoMetadataFailed, MalformedMetadata } || Allocator.Error;

/// Run `cargo metadata` for the workspace at `manifest_path` (a Cargo.toml),
/// filtered to `host_triple`, with `--locked` (resolve strictly from the committed
/// lockfile — error rather than change it). NOT `--frozen`/`--offline`: this runs
/// in the network-on fetch phase, and cargo needs to read each crate's manifest,
/// which may require fetching the source into *cargo's* cache (separate from zut's
/// CAS). Returns the raw JSON (owned by `gpa`).
pub fn run(gpa: Allocator, io: Io, cargo_exe: []const u8, manifest_path: []const u8, host_triple: []const u8) Error![]u8 {
    const argv = [_][]const u8{
        cargo_exe,           "metadata",
        "--format-version",  "1",
        "--filter-platform", host_triple,
        "--locked",          "--manifest-path",
        manifest_path,
    };
    // Inherits the process environment (cargo needs $HOME for ~/.cargo); runs on
    // the host in the fetch phase, not in the sandbox.
    const r = std.process.run(gpa, io, .{ .argv = &argv, .stdout_limit = .limited(64 * 1024 * 1024) }) catch
        return error.CargoMetadataFailed;
    if (r.term != .exited or r.term.exited != 0) return error.CargoMetadataFailed;
    return r.stdout;
}

/// Parse `cargo metadata` JSON into the generator model — one `gen.Crate` per
/// registry (crates.io) package, with edition, lib root, unified features, and
/// normal dependency edges resolved to `//crates:<name>-<version>` labels.
pub fn parse(arena: Allocator, json: []const u8) Error![]gen.Crate {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.MalformedMetadata;
    if (root != .object) return error.MalformedMetadata;
    const packages = (root.object.get("packages") orelse return error.MalformedMetadata).array;
    const resolve = (root.object.get("resolve") orelse return error.MalformedMetadata).object;
    const nodes = (resolve.get("nodes") orelse return error.MalformedMetadata).array;

    // id → package object, for resolving dependency edges to (name, version).
    var by_id = std.StringHashMapUnmanaged(std.json.ObjectMap){};
    for (packages.items) |pv| {
        const p = pv.object;
        const id = strField(p, "id") orelse return error.MalformedMetadata;
        try by_id.put(arena, id, p);
    }
    // id → resolve node (for the unified feature set + resolved deps).
    var node_by_id = std.StringHashMapUnmanaged(std.json.ObjectMap){};
    for (nodes.items) |nv| {
        const n = nv.object;
        const id = strField(n, "id") orelse return error.MalformedMetadata;
        try node_by_id.put(arena, id, n);
    }

    var out: std.ArrayListUnmanaged(gen.Crate) = .empty;
    for (packages.items) |pv| {
        const p = pv.object;
        if (!isRegistry(p)) continue;
        const name = strField(p, "name") orelse return error.MalformedMetadata;
        const version = strField(p, "version") orelse return error.MalformedMetadata;
        const id = strField(p, "id").?;

        const lib = findLibTarget(p) orelse continue; // skip bin-only deps
        const crate_name = strField(lib.target, "name") orelse return error.MalformedMetadata;
        const edition = strField(lib.target, "edition") orelse strField(p, "edition") orelse "2021";
        const src_path = strField(lib.target, "src_path") orelse return error.MalformedMetadata;
        const lib_root = relativize(arena, src_path, name, version) catch "src/lib.rs";

        const node = node_by_id.get(id) orelse return error.MalformedMetadata;
        const features = try featureList(arena, node);
        const edges = try resolveDeps(arena, node, by_id);
        // build.rs entry (relativized to the mount), or null if no build script.
        const build_root: ?[]const u8 = if (buildScriptSrc(p)) |sp| (relativize(arena, sp, name, version) catch null) else null;

        try out.append(arena, .{
            .name = name,
            .version = version,
            .crate_name = crate_name,
            .edition = edition,
            .lib_root = lib_root,
            .features = features,
            .deps = edges.deps,
            .macros = edges.macros,
            .build_deps = edges.build_deps,
            .is_proc_macro = lib.is_proc_macro,
            .has_build_script = build_root != null,
            .build_root = build_root orelse "build.rs",
        });
    }
    return out.items;
}

const LibTarget = struct { target: std.json.ObjectMap, is_proc_macro: bool };

/// The crate's lib or proc-macro target (the thing `crate_library`/`crate_proc_macro`
/// compiles), or null for a bin-only package.
fn findLibTarget(p: std.json.ObjectMap) ?LibTarget {
    const targets = (p.get("targets") orelse return null).array;
    for (targets.items) |tv| {
        const t = tv.object;
        const kinds = (t.get("kind") orelse continue).array;
        for (kinds.items) |kv| {
            const k = if (kv == .string) kv.string else continue;
            if (std.mem.eql(u8, k, "proc-macro")) return .{ .target = t, .is_proc_macro = true };
            if (std.mem.eql(u8, k, "lib") or std.mem.eql(u8, k, "rlib")) return .{ .target = t, .is_proc_macro = false };
        }
    }
    return null;
}

/// The build.rs src_path if the package has a `custom-build` target, else null.
fn buildScriptSrc(p: std.json.ObjectMap) ?[]const u8 {
    const targets = (p.get("targets") orelse return null).array;
    for (targets.items) |tv| {
        const t = tv.object;
        const kinds = (t.get("kind") orelse continue).array;
        for (kinds.items) |kv| if (kv == .string and std.mem.eql(u8, kv.string, "custom-build")) return strField(t, "src_path");
    }
    return null;
}

fn featureList(arena: Allocator, node: std.json.ObjectMap) Error![][]const u8 {
    const feats = (node.get("features") orelse return &.{}).array;
    var out = try arena.alloc([]const u8, feats.items.len);
    for (feats.items, 0..) |fv, i| out[i] = if (fv == .string) fv.string else return error.MalformedMetadata;
    return out;
}

const Edges = struct { deps: []gen.Dep, macros: []gen.Dep, build_deps: []gen.Dep };

/// Resolve a crate's dependency edges (to registry packages) into three buckets:
/// `deps` (normal library deps, linked as rlibs), `macros` (normal proc-macro deps,
/// loaded as `.so` plugins), and `build_deps` (build-dependencies — wired into the
/// build.rs compile). dev-deps are dropped. With `--filter-platform`, off-platform
/// edges are pre-excluded. Each edge is `gen.Dep{ rename-aware extern name, label }`.
fn resolveDeps(arena: Allocator, node: std.json.ObjectMap, by_id: std.StringHashMapUnmanaged(std.json.ObjectMap)) Error!Edges {
    const edges = (node.get("deps") orelse return .{ .deps = &.{}, .macros = &.{}, .build_deps = &.{} }).array;
    var deps: std.ArrayListUnmanaged(gen.Dep) = .empty;
    var macros: std.ArrayListUnmanaged(gen.Dep) = .empty;
    var build_deps: std.ArrayListUnmanaged(gen.Dep) = .empty;
    for (edges.items) |dv| {
        const d = dv.object;
        const dep_id = strField(d, "pkg") orelse return error.MalformedMetadata;
        const dep_pkg = by_id.get(dep_id) orelse continue;
        if (!isRegistry(dep_pkg)) continue; // path/workspace deps build from their own BUILD
        const dep_name = strField(dep_pkg, "name").?;
        const dep_ver = strField(dep_pkg, "version").?;
        const extern_name = strField(d, "name") orelse dep_name; // rename-aware extern name
        const edge = gen.Dep{ .crate_name = extern_name, .label = try gen.targetLabel(arena, dep_name, dep_ver) };
        const is_pm = if (findLibTarget(dep_pkg)) |lt| lt.is_proc_macro else false;
        var want_normal = false;
        var want_build = false;
        classifyKinds(d, &want_normal, &want_build);
        if (want_normal) try (if (is_pm) &macros else &deps).append(arena, edge);
        if (want_build) try build_deps.append(arena, edge);
    }
    return .{ .deps = deps.items, .macros = macros.items, .build_deps = build_deps.items };
}

/// Set `normal`/`build` from a dep's `dep_kinds` (kind null = normal, "build" =
/// build-dep, "dev" = dropped). No dep_kinds (older cargo) → assume normal.
fn classifyKinds(dep: std.json.ObjectMap, normal: *bool, build: *bool) void {
    const kinds = (dep.get("dep_kinds") orelse {
        normal.* = true;
        return;
    }).array;
    for (kinds.items) |kv| {
        const kind = kv.object.get("kind") orelse {
            normal.* = true;
            continue;
        };
        if (kind == .null) normal.* = true else if (kind == .string and std.mem.eql(u8, kind.string, "build")) build.* = true;
    }
}

fn isRegistry(p: std.json.ObjectMap) bool {
    const src = p.get("source") orelse return false;
    return src == .string and std.mem.startsWith(u8, src.string, "registry+");
}

fn strField(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// Make an absolute crate `src_path` relative to the crate's mount: strip up to
/// and including the `<name>-<version>/` registry directory component.
fn relativize(arena: Allocator, src_path: []const u8, name: []const u8, version: []const u8) ![]const u8 {
    const needle = try std.fmt.allocPrint(arena, "/{s}-{s}/", .{ name, version });
    const i = std.mem.lastIndexOf(u8, src_path, needle) orelse return error.MalformedMetadata;
    return src_path[i + needle.len ..];
}

// --- tests ---

const testing = std.testing;

// A trimmed but real-shaped `cargo metadata` doc: a registry crate "demo_dep"
// (lib, edition 2018, one feature, one normal + one dev dep) + its registry dep
// "leaf" + a path package (excluded). Exercises every parse path.
const SAMPLE =
    \\{
    \\  "packages": [
    \\    {"name":"leaf","version":"1.2.3","id":"registry+https://x#leaf@1.2.3","source":"registry+https://x",
    \\     "edition":"2021","targets":[{"kind":["lib"],"crate_types":["lib"],"name":"leaf","src_path":"/r/leaf-1.2.3/src/lib.rs","edition":"2021"}]},
    \\    {"name":"demo_dep","version":"0.5.0","id":"registry+https://x#demo_dep@0.5.0","source":"registry+https://x",
    \\     "edition":"2018","targets":[{"kind":["proc-macro"],"crate_types":["proc-macro"],"name":"demo_dep","src_path":"/r/demo_dep-0.5.0/src/lib.rs","edition":"2018"}]},
    \\    {"name":"myapp","version":"0.1.0","id":"path+file:///app#myapp@0.1.0","source":null,
    \\     "edition":"2021","targets":[{"kind":["bin"],"crate_types":["bin"],"name":"myapp","src_path":"/app/src/main.rs","edition":"2021"}]}
    \\  ],
    \\  "resolve": {
    \\    "root":"path+file:///app#myapp@0.1.0",
    \\    "nodes": [
    \\      {"id":"registry+https://x#leaf@1.2.3","dependencies":[],"deps":[],"features":[]},
    \\      {"id":"registry+https://x#demo_dep@0.5.0","dependencies":[],"features":["std","extra"],
    \\       "deps":[
    \\         {"name":"leaf","pkg":"registry+https://x#leaf@1.2.3","dep_kinds":[{"kind":null,"target":null}]},
    \\         {"name":"devonly","pkg":"registry+https://x#leaf@1.2.3","dep_kinds":[{"kind":"dev","target":null}]}
    \\       ]}
    \\    ]
    \\  }
    \\}
;

test "parse extracts edition, features, lib_root, proc-macro kind, and normal deps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const crates = try parse(arena.allocator(), SAMPLE);

    // Two registry crates (leaf, demo_dep); the path package myapp is excluded.
    try testing.expectEqual(@as(usize, 2), crates.len);

    var demo: ?gen.Crate = null;
    var leaf: ?gen.Crate = null;
    for (crates) |c| {
        if (std.mem.eql(u8, c.name, "demo_dep")) demo = c;
        if (std.mem.eql(u8, c.name, "leaf")) leaf = c;
    }
    const d = demo.?;
    try testing.expectEqualStrings("0.5.0", d.version);
    try testing.expectEqualStrings("2018", d.edition);
    try testing.expect(d.is_proc_macro);
    try testing.expectEqualStrings("src/lib.rs", d.lib_root);
    try testing.expectEqual(@as(usize, 2), d.features.len);
    try testing.expectEqualStrings("std", d.features[0]);
    // Only the NORMAL dep (leaf) is wired; the dev dep is dropped.
    try testing.expectEqual(@as(usize, 1), d.deps.len);
    try testing.expectEqualStrings("//crates:leaf-1.2.3", d.deps[0].label);

    try testing.expect(!leaf.?.is_proc_macro);
    try testing.expectEqual(@as(usize, 0), leaf.?.deps.len);
}

test "relativize strips the registry dir prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "src/lib.rs",
        try relativize(a, "/home/u/.cargo/registry/src/idx/serde-1.0.197/src/lib.rs", "serde", "1.0.197"),
    );
    try testing.expectError(error.MalformedMetadata, relativize(a, "/no/match/here.rs", "serde", "1.0.197"));
}
