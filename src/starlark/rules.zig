//! Rule-authoring layer + loading/analysis/execution driver (Phase 1, §5/§2) —
//! the bridge from Starlark to a real build graph.
//!
//!   loading  — evaluate the BUILD/.bzl module; `rule(...)` defines rules and
//!              calling a rule (e.g. `lib(name=…, …)`) registers a *target*.
//!   analysis — runs on the DICE engine: each target is a key whose `compute`
//!              demands its label deps first, so DICE supplies dependency
//!              ordering, dedups a shared dep to a single analysis, and detects
//!              cycles. Each gets a `ctx`
//!              (ctx.label / ctx.attr.<name> / ctx.actions) and its
//!              `implementation(ctx)` runs, declaring outputs (`declare_file`),
//!              registering actions (`ctx.actions.run`), and returning providers
//!              (`DefaultInfo`). Providers are collected and a dependent reads a
//!              dependency's providers through a `label`/`label_list` attr.
//!   execution — actions run in dependency order through the `CachedExecutor`
//!              (action digest → ActionCache → run/store). An action input that
//!              is a generated artifact resolves to the producing action's output
//!              digest (output→input chaining); a string input is a workspace
//!              source. A cold rebuild over the same cache skips work (§10 #3).
//!
//! Honest remaining gaps: `ctx.label` is a bare name (no real //pkg:name Label);
//! attr types aren't validated (only label/label_list are interpreted); analysis
//! memoization is within a single build invocation (the engine is rebuilt each
//! run — cross-run incrementality is a daemon concern).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const e = @import("eval.zig");
const Evaluator = e.Evaluator;
const Value = e.Value;
const Builtin = e.Builtin;
const KwArg = e.KwArg;
const NamedValue = e.NamedValue;
const Error = e.Error;

const lex = @import("lexer.zig");
const parser = @import("parser.zig");
const dg = @import("../core/digest.zig");
const Digest = dg.Digest;
const Cas = @import("../core/cas.zig").Cas;
const merkle = @import("../core/merkle.zig");
const ac = @import("../core/action_cache.zig");
const Command = ac.Command;
const StringPair = ac.StringPair;
const ActionCache = ac.ActionCache;
const exec = @import("../exec/executor.zig");
const Executor = exec.Executor;
const isExecutable = exec.isExecutable;
const CachedExecutor = @import("../exec/cached.zig").CachedExecutor;
const Label = @import("../graph/label.zig").Label;
const dice = @import("../dice/engine.zig");
const tcfg = @import("../toolchain.zig");

/// An attribute's schema entry. Only the kind is interpreted today; `label`/
/// `label_list` attrs resolve to dependency providers during analysis.
const AttrSpec = struct { name: []const u8, kind: []const u8 };

const Rule = struct {
    ctx: *BuildContext,
    impl: Value,
    attrs: []AttrSpec,
};

const Target = struct {
    name: []const u8,
    /// Canonical identity (`//:name` for a single-package build).
    label: Label,
    rule: *Rule,
    /// Raw attribute values from the rule call (keyword args, sans `name`).
    attrs: []NamedValue,
};

/// A file in the build: either a workspace source or an action output. Its
/// content digest is known up front for sources (read on demand) and filled in
/// after the producing action runs for generated artifacts.
const Artifact = struct {
    path: []const u8,
    generated: bool,
    digest: ?Digest = null,
    executable: bool = false,
    /// A directory artifact (its `digest` is a captured REAPI Tree digest, not a
    /// file blob). Materialized as a grafted subtree; declared via declare_directory.
    is_dir: bool = false,
};

const ActionDecl = struct {
    argv: [][]const u8,
    input_ids: []usize,
    /// Declared output *file* artifacts.
    output_ids: []usize,
    /// Declared output *directory* artifacts (captured as Trees).
    output_dir_ids: []usize,
    env: []StringPair,
};

/// What happened when an action ran — for the CLI's build report.
pub const ActionOutcome = struct {
    /// The action's first declared output path (its handle in messages).
    output: []const u8,
    /// Basename of the executable that ran (e.g. "rustc", "zig").
    tool: []const u8,
    /// Whether the result came from the action cache (no execution).
    cached: bool,
    /// Wall-clock nanoseconds this action took (input materialization + the
    /// cache check + execution). A cache hit is ~the materialization cost.
    wall_ns: u64 = 0,
    /// Subprocess user+system CPU nanoseconds (0 for a cache hit — nothing ran).
    cpu_ns: u64 = 0,
    /// Peak resident set size of the action's process in KiB (0 for a cache hit).
    maxrss_kb: u64 = 0,
};

pub const BuildContext = struct {
    ev: *Evaluator,
    arena: Allocator,
    /// Thread-safe base allocator for parallel execution (per-action scratch + the
    /// cached executor). The build `arena` is single-threaded and only touched
    /// under `exec_mu` during execution.
    gpa: Allocator,
    io: Io,
    cas: Cas,
    cached: CachedExecutor,
    /// Source tree that string (source) action inputs are read from.
    workspace: Io.Dir,
    /// Max actions to run concurrently (default: CPU count).
    jobs: usize = 1,
    /// First action failure's message (built on the thread-safe gpa), surfaced as
    /// the evaluator error after the scheduler joins.
    exec_err: ?[]const u8 = null,
    /// Discovered host toolchain, exposed to rules as `ctx.toolchain`. Optional:
    /// tests and toolchain-free builds leave it null (then `ctx.toolchain` is absent).
    toolchain: ?*const tcfg.Toolchain = null,

    targets: std.ArrayListUnmanaged(Target) = .empty,
    artifacts: std.ArrayListUnmanaged(Artifact) = .empty,
    /// Path → artifact id, so each path is one artifact (interning) and a
    /// duplicate generated output is caught at declaration.
    artifact_by_path: std.StringHashMapUnmanaged(usize) = .empty,
    actions: std.ArrayListUnmanaged(ActionDecl) = .empty,
    /// Providers (the DefaultInfo value, or .none) each analyzed target returned.
    target_providers: std.StringHashMapUnmanaged(Value) = .empty,
    /// Produced outputs by path → content digest in the CAS (test/inspection API).
    produced: std.StringHashMapUnmanaged(Digest) = .empty,
    parsed: ?parser.Parsed = null,
    /// ASTs of loaded .bzl modules (kept alive for the build); freed in deinit.
    loaded: std.ArrayListUnmanaged(parser.Parsed) = .empty,
    /// load() memoization: resolved module path → its evaluated global environment.
    module_cache: std.StringHashMapUnmanaged(*e.Env) = .empty,
    /// The package currently being evaluated (for parsing target names + relative
    /// deps in `rule()` calls). Set while a `<pkg>/BUILD` evaluates.
    current_pkg: []const u8 = "",
    /// True only while a BUILD body is running (not while a loaded `.bzl` evaluates).
    /// A rule *instance* call (`my_rule(name=...)`) is only legal in a BUILD: a
    /// `.bzl` is cached by path and evaluated once, so a target instantiated at
    /// its top level would register under whichever package loaded it first and
    /// silently vanish for every other package. Gate it here.
    in_build: bool = false,
    /// Packages whose BUILD has been evaluated (lazy, on-demand across packages).
    loaded_packages: std.StringHashMapUnmanaged(void) = .empty,
    /// Fetched crate source Trees, keyed by "<name> <version>" — populated by
    /// `zut fetch` from the lockfile + CAS. The generated `//crates/BUILD` calls
    /// `crate_tree("<name> <version>", mount)` to graft a crate's pinned, verified
    /// source tree in as a `srcs` input instead of copying thousands of files.
    vendored_trees: std.StringHashMapUnmanaged(Digest) = .empty,
    /// Modules whose evaluation is in progress, by resolved path — detects load
    /// cycles (a.bzl → b.bzl → a.bzl) before they recurse into a stack overflow.
    loading: std.StringHashMapUnmanaged(void) = .empty,
    /// Number of target analyses DICE actually ran (one per target — a shared
    /// dep is analyzed once even when several targets depend on it).
    analysis_computes: u64 = 0,
    /// One entry per action executed, in execution order (CLI build report).
    action_log: std.ArrayListUnmanaged(ActionOutcome) = .empty,

    /// `gpa` must be thread-safe (e.g. page_allocator) — it backs the cached
    /// executor and each action's scratch arena during parallel execution. The
    /// `executor` passed in must likewise use a thread-safe gpa.
    pub fn init(arena: Allocator, gpa: Allocator, ev: *Evaluator, io: Io, cas: Cas, executor: *Executor, cache: *ActionCache, workspace: Io.Dir) BuildContext {
        return .{
            .ev = ev,
            .arena = arena,
            .gpa = gpa,
            .io = io,
            .cas = cas,
            .cached = CachedExecutor.init(gpa, io, cas, executor, cache, .blake3),
            .workspace = workspace,
            .jobs = std.Thread.getCpuCount() catch 1,
        };
    }

    pub fn deinit(self: *BuildContext) void {
        if (self.parsed) |*p| p.deinit();
        self.parsed = null;
        for (self.loaded.items) |*p| p.deinit();
        self.loaded.clearRetainingCapacity();
    }

    pub fn install(self: *BuildContext) !void {
        try self.installOn(self.ev);
    }

    /// Bind the rule-authoring builtins (and the load() hook) into `ev`'s
    /// globals. Used for both the BUILD evaluator and each loaded .bzl evaluator,
    /// all bound to this same BuildContext (one shared target/artifact registry).
    pub fn installOn(self: *BuildContext, ev: *Evaluator) !void {
        try ev.bindGlobal("struct", try ev.makeBuiltin("struct", biStruct, null));
        try ev.bindGlobal("provider", try ev.makeBuiltin("provider", biProvider, null));
        try ev.bindGlobal("rule", try ev.makeBuiltin("rule", biRule, self));
        try ev.bindGlobal("DefaultInfo", try makeProvider(ev, "DefaultInfo"));
        try ev.bindGlobal("attrs", try self.makeAttrsModule(ev));
        try ev.bindGlobal("crate_tree", try ev.makeBuiltin("crate_tree", biCrateTree, self));
        ev.load_ctx = self;
        ev.load_fn = loadModule;
    }

    /// Register a fetched crate's source Tree (called by `zut fetch`). `key` is
    /// "<name> <version>"; `tree` is the verified, unpacked source root in the CAS.
    pub fn addVendoredTree(self: *BuildContext, key: []const u8, tree: Digest) !void {
        try self.vendored_trees.put(self.arena, try self.arena.dupe(u8, key), tree);
    }

    fn makeAttrsModule(self: *BuildContext, ev: *Evaluator) !Value {
        const names = [_][]const u8{ "string", "string_list", "int", "bool", "label", "label_list", "output", "file" };
        const fields = try self.arena.alloc(NamedValue, names.len);
        for (names, 0..) |n, i| {
            fields[i] = .{ .name = n, .value = try ev.makeBuiltin(n, biAttr, null) };
        }
        return ev.makeStruct(fields, "attrs");
    }

    /// load() hook: resolve `module` to a workspace `.bzl`, evaluate it in a
    /// fresh evaluator (sharing this build's arena + rule builtins), memoize, and
    /// return its globals. Diamond loads hit the cache.
    const builtin_prefix = "@builtin//";

    fn loadModule(ctx_ptr: ?*anyopaque, parent: *Evaluator, module: []const u8) Error!*e.Env {
        const self: *BuildContext = @ptrCast(@alignCast(ctx_ptr.?));
        // `@builtin//:rust.bzl` resolves to an embedded prelude module (zut ships
        // its rules; a workspace needn't vendor them). Everything else is a
        // workspace-relative path, validated to stay inside the workspace
        // (`//../etc/passwd`, absolute paths, `..` segments are rejected).
        const builtin = std.mem.startsWith(u8, module, builtin_prefix);
        const path = if (builtin) blk: {
            const rest = module[builtin_prefix.len..]; // ":rust.bzl" or "rust.bzl"
            break :blk try self.arena.dupe(u8, if (rest.len > 0 and rest[0] == ':') rest[1..] else rest); // → "rust.bzl"
        } else try resolveModulePath(self.arena, module);
        if (!builtin and !merkle.isValidRelPath(path)) return parent.failFmt("invalid module path '{s}'", .{module});
        // Cache + cycle guard key on the resolved path, so `//:m.bzl`, `:m.bzl`
        // and `m.bzl` are one module (not re-evaluated, and not a false cycle).
        // Builtin modules get a `@builtin//`-namespaced key so a workspace file
        // named `rust.bzl` can never collide with (or shadow) the embedded one.
        const key = if (builtin) try std.fmt.allocPrint(self.arena, "@builtin//{s}", .{path}) else path;
        if (self.module_cache.get(key)) |env| return env;
        if (self.loading.contains(key)) return parent.failFmt("load cycle through module '{s}'", .{module});
        try self.loading.put(self.arena, key, {});

        const content = if (builtin)
            (@import("../prelude.zig").get(path) orelse return parent.failFmt("no builtin module '{s}'", .{module}))
        else
            self.workspace.readFileAlloc(self.io, path, self.arena, .unlimited) catch
                return parent.failFmt("cannot load module '{s}'", .{module});
        const toks = lex.tokenize(self.arena, content, null) catch return parent.failFmt("lex error in module '{s}'", .{module});
        const parsed = parser.parse(self.arena, toks, null) catch return parent.failFmt("syntax error in module '{s}'", .{module});
        try self.loaded.append(self.arena, parsed);

        const ev = try Evaluator.init(self.arena);
        try self.installOn(ev);
        // A `.bzl` defines rules/functions; it must not instantiate targets (see
        // `in_build`). Clear the flag across its evaluation, even when reached via
        // a `load()` from inside a BUILD body.
        const prev_in_build = self.in_build;
        self.in_build = false;
        defer self.in_build = prev_in_build;
        ev.run(parsed.module) catch |err| {
            parent.err_msg = ev.err_msg; // surface the .bzl's error
            return err;
        };
        _ = self.loading.remove(key);
        try self.module_cache.put(self.arena, key, ev.globals);
        return ev.globals;
    }

    /// Intern an artifact by path (one artifact per path). A second *generated*
    /// declaration of a path is a duplicate-output error; declaring an output over
    /// an existing source path is a conflict. A source reference to an existing
    /// path reuses it — including chaining a string input to a generated output.
    fn addArtifact(self: *BuildContext, path: []const u8, generated: bool) !usize {
        if (self.artifact_by_path.get(path)) |id| {
            if (generated) {
                if (self.artifacts.items[id].generated)
                    return self.ev.failFmt("duplicate output '{s}' (declared by more than one action)", .{path});
                return self.ev.failFmt("output '{s}' conflicts with a source input of the same path", .{path});
            }
            return id;
        }
        const id = self.artifacts.items.len;
        try self.artifacts.append(self.arena, .{ .path = path, .generated = generated });
        try self.artifact_by_path.put(self.arena, path, id);
        return id;
    }

    /// Evaluate `<pkg>/BUILD` (root pkg "" → "BUILD") in its own global env,
    /// registering its targets. Lazy + memoized: a cross-package dep triggers the
    /// load of its package. Each package is isolated (own evaluator/globals); rule
    /// calls during it use `current_pkg` so target names + relative deps resolve
    /// to this package.
    fn loadPackage(self: *BuildContext, pkg: []const u8) !void {
        if (self.loaded_packages.contains(pkg)) return;
        try self.loaded_packages.put(self.arena, pkg, {});
        const path = if (pkg.len == 0) "BUILD" else try std.fmt.allocPrint(self.arena, "{s}/BUILD", .{pkg});
        if (!merkle.isValidRelPath(path)) return self.ev.failFmt("invalid package '{s}'", .{pkg});
        const src = self.workspace.readFileAlloc(self.io, path, self.arena, .unlimited) catch
            return self.ev.failFmt("no BUILD file for package '//{s}' (expected {s})", .{ pkg, path });
        // Each package is isolated: its own evaluator/globals (the shared registry
        // collects targets via the rule builtins, which point at this BuildContext).
        const ev = try Evaluator.init(self.arena);
        try self.installOn(ev);
        try self.evalBuildIn(ev, pkg, src);
    }

    /// Evaluate a BUILD `src` as package `pkg` in evaluator `ev`.
    fn evalBuildIn(self: *BuildContext, ev: *Evaluator, pkg: []const u8, src: []const u8) Error!void {
        // Convert lex/parse errors to StarlarkError so analysis (which loads
        // packages on demand) keeps the engine's narrow error set.
        const toks = lex.tokenize(self.arena, src, null) catch return self.ev.failFmt("lex error in package '//{s}' BUILD", .{pkg});
        const parsed = parser.parse(self.arena, toks, null) catch return self.ev.failFmt("syntax error in package '//{s}' BUILD", .{pkg});
        try self.loaded.append(self.arena, parsed);
        const prev = self.current_pkg;
        self.current_pkg = pkg;
        const prev_in_build = self.in_build;
        self.in_build = true;
        defer {
            self.current_pkg = prev;
            self.in_build = prev_in_build;
        }
        ev.run(parsed.module) catch |err| {
            if (ev != self.ev) self.ev.err_msg = ev.err_msg; // surface the BUILD's diagnostic
            return err;
        };
    }

    /// Run loading + analysis + execution for a self-contained root `BUILD` source
    /// (no workspace file read). Used by tests; the root evaluates in `self.ev` (so
    /// its globals are inspectable) and every target in the root package is analyzed
    /// (cross-package deps are pulled in + loaded on demand).
    pub fn loadAndBuild(self: *BuildContext, src: []const u8) !void {
        try self.loaded_packages.put(self.arena, "", {}); // root pkg provided inline
        try self.evalBuildIn(self.ev, "", src);
        try self.analyze(null);
        try self.execute();
    }

    /// Build a single requested target label (e.g. "//crates:serde") demand-rooted:
    /// load its package, analyze its transitive closure (loading dep packages
    /// lazily), and execute only the actions that closure registered.
    pub fn buildLabel(self: *BuildContext, target_str: []const u8) !void {
        const lbl = Label.parse(self.arena, target_str, "") catch return self.ev.failFmt("invalid label '{s}'", .{target_str});
        try self.loadPackage(lbl.pkg);
        try self.analyze(try lbl.toString(self.arena));
        try self.execute();
    }

    /// Analysis runs on DICE: each target is a key (its index); `compute` demands
    /// its label deps first (loading their packages on demand), so DICE supplies
    /// dependency ordering, single-analysis-per-target memoization, and cycle
    /// detection. `root` null = analyze every target in the loaded packages (whole
    /// root build); otherwise demand-root just that target's closure.
    fn analyze(self: *BuildContext, root: ?[]const u8) !void {
        var engine = AnalysisEngine.init(self.arena, self);
        defer engine.deinit();
        if (root) |canonical| {
            var idx: ?usize = null;
            for (self.targets.items, 0..) |t, i| {
                if (std.mem.eql(u8, try t.label.toString(self.arena), canonical)) idx = i;
            }
            _ = engine.demand(idx orelse return self.ev.failFmt("no such target '{s}'", .{canonical})) catch |err| switch (err) {
                error.Cycle => return self.ev.fail("dependency cycle between targets"),
                else => |er| return er,
            };
        } else {
            for (0..self.targets.items.len) |i| {
                _ = engine.demand(i) catch |err| switch (err) {
                    error.Cycle => return self.ev.fail("dependency cycle between targets"),
                    else => |er| return er,
                };
            }
        }
        self.analysis_computes = engine.stats.computes;
    }

    /// A built output ready to materialize: its workspace-relative path, content
    /// digest in the CAS, and whether it should be made executable.
    pub const Output = struct { path: []const u8, digest: Digest, executable: bool };

    /// The outputs a target advertises via `DefaultInfo(files=[…])`, resolved from
    /// a label string (e.g. "//:hello"). Errors if the target is unknown or a
    /// declared file was never produced.
    pub fn outputsFor(self: *BuildContext, label_str: []const u8) ![]const Output {
        const lbl = Label.parse(self.arena, label_str, "") catch return self.ev.failFmt("invalid label '{s}'", .{label_str});
        const canonical = try lbl.toString(self.arena);
        const providers = self.target_providers.get(canonical) orelse
            return self.ev.failFmt("no such target '{s}'", .{canonical});
        const files = switch (providers) {
            .strukt => |s| s.get("files") orelse return &.{},
            else => return &.{},
        };
        const items = switch (files) {
            .list => |l| l.items.items,
            else => return self.ev.fail("DefaultInfo.files is not a list"),
        };
        const out = try self.arena.alloc(Output, items.len);
        for (items, 0..) |f, i| {
            const fs = switch (f) {
                .strukt => |s| s,
                else => return self.ev.fail("DefaultInfo.files entry is not a File"),
            };
            const path = switch (fs.get("path") orelse return self.ev.fail("File has no path")) {
                .string => |str| str,
                else => return self.ev.fail("File.path is not a string"),
            };
            const digest = self.produced.get(path) orelse
                return self.ev.failFmt("output '{s}' was declared but never produced", .{path});
            const executable = if (self.artifact_by_path.get(path)) |id| self.artifacts.items[id].executable else false;
            out[i] = .{ .path = path, .digest = digest, .executable = executable };
        }
        return out;
    }

    /// Resolve a dep label string (relative to the depending target's package
    /// `from_pkg`) to a target index, loading the dep's package on demand.
    fn targetIndex(self: *BuildContext, name_val: Value, from_pkg: []const u8) !usize {
        const s = try expectStr(self.ev, name_val, "dependency label");
        const lbl = Label.parse(self.arena, s, from_pkg) catch return self.ev.failFmt("invalid label '{s}'", .{s});
        try self.loadPackage(lbl.pkg); // pull in the dep's package if not yet loaded
        for (self.targets.items, 0..) |t, i| if (t.label.eql(lbl)) return i;
        return self.ev.failFmt("unknown dependency target '{s}'", .{s});
    }
    /// Providers of the target named by a label string (relative to `from_pkg`).
    fn providersFor(self: *BuildContext, dep_str: []const u8, from_pkg: []const u8) !Value {
        const lbl = Label.parse(self.arena, dep_str, from_pkg) catch return self.ev.failFmt("invalid label '{s}'", .{dep_str});
        const canonical = try lbl.toString(self.arena);
        // During analysis `compute` demands every label dep (via targetIndex)
        // before makeCtx resolves it here, so a missing entry means the demand-set
        // and resolve-set drifted — surface it loudly rather than passing .none.
        return self.target_providers.get(canonical) orelse
            self.ev.failFmt("dependency '{s}' was not analyzed before its dependent", .{canonical});
    }

    /// The value an omitted attribute of `kind` defaults to (Starlark behavior:
    /// every declared attr is present on `ctx.attr`).
    fn defaultAttr(self: *BuildContext, kind: []const u8) !Value {
        if (std.mem.eql(u8, kind, "int")) return .{ .int = 0 };
        if (std.mem.eql(u8, kind, "bool")) return .{ .bool = false };
        if (std.mem.eql(u8, kind, "string_list")) return .{ .list = try self.ev.newList() };
        if (std.mem.eql(u8, kind, "file")) return .none; // a File handle; no sensible default
        return .{ .string = "" }; // string / output
    }

    fn makeCtx(self: *BuildContext, t: Target) !Value {
        // ctx.attr has a field for *every* declared attr — its provided value, or
        // a kind default if omitted (so `ctx.attr.deps` etc. are always present).
        // label/label_list values resolve to the dependencies' providers, relative
        // to this target's package.
        const from_pkg = t.label.pkg;
        var attr_fields: std.ArrayListUnmanaged(NamedValue) = .empty;
        for (t.rule.attrs) |spec| {
            const provided = attrValue(t, spec.name);
            const value: Value = if (std.mem.eql(u8, spec.kind, "label")) blk: {
                break :blk if (provided) |v| try self.providersFor(try expectStr(self.ev, v, "label"), from_pkg) else .none;
            } else if (std.mem.eql(u8, spec.kind, "label_list")) blk: {
                const out = try self.ev.newList();
                if (provided) |v| for (try listItems(self.ev, v)) |d|
                    try out.items.append(self.arena, try self.providersFor(try expectStr(self.ev, d, "label"), from_pkg));
                break :blk Value{ .list = out };
            } else provided orelse try self.defaultAttr(spec.kind);
            try attr_fields.append(self.arena, .{ .name = spec.name, .value = value });
        }
        const attr_struct = try self.ev.makeStruct(attr_fields.items, "ctx.attr");

        // ctx.actions.{run, declare_file, declare_directory}
        const actions_fields = try self.arena.alloc(NamedValue, 3);
        actions_fields[0] = .{ .name = "run", .value = try self.ev.makeBuiltin("run", biActionsRun, self) };
        actions_fields[1] = .{ .name = "declare_file", .value = try self.ev.makeBuiltin("declare_file", biDeclareFile, self) };
        actions_fields[2] = .{ .name = "declare_directory", .value = try self.ev.makeBuiltin("declare_directory", biDeclareDir, self) };
        const actions_struct = try self.ev.makeStruct(actions_fields, "ctx.actions");

        // ctx fields: label, attr, actions, and (when configured) toolchain.
        var ctx_fields: std.ArrayListUnmanaged(NamedValue) = .empty;
        try ctx_fields.append(self.arena, .{ .name = "label", .value = .{ .string = t.name } });
        try ctx_fields.append(self.arena, .{ .name = "attr", .value = attr_struct });
        try ctx_fields.append(self.arena, .{ .name = "actions", .value = actions_struct });
        if (self.toolchain) |tc| try ctx_fields.append(self.arena, .{ .name = "toolchain", .value = try self.makeToolchain(tc) });
        return self.ev.makeStruct(ctx_fields.items, "ctx");
    }

    /// Expose the discovered toolchain to a rule as
    /// `ctx.toolchain.{rust,zig}.{compiler, version, env}` — so rule code uses
    /// these instead of baking `$HOME` / `/usr/bin/rustc`. The per-tool `env`
    /// carries the version marker that ties the action's cache key to the
    /// compiler version.
    fn makeToolchain(self: *BuildContext, tc: *const tcfg.Toolchain) !Value {
        const langs = [_]struct { name: []const u8, tool: tcfg.Tool }{
            .{ .name = "rust", .tool = tc.rust },
            .{ .name = "zig", .tool = tc.zig },
        };
        const fields = try self.arena.alloc(NamedValue, langs.len);
        for (langs, 0..) |l, i| {
            const env_pairs = try tc.env(self.arena, l.name);
            const env_dict = try self.ev.newDict();
            for (env_pairs) |kv| try env_dict.put(self.arena, .{ .string = kv.name }, .{ .string = kv.value });
            // The rust language struct carries an extra `cargo` field (path to the
            // cargo driver) — used by the crates.io importer, not the compile rules.
            const is_rust = std.mem.eql(u8, l.name, "rust");
            const tf = try self.arena.alloc(NamedValue, if (is_rust) 5 else 4);
            tf[0] = .{ .name = "compiler", .value = .{ .string = l.tool.exe } };
            tf[1] = .{ .name = "version", .value = .{ .string = l.tool.version } };
            tf[2] = .{ .name = "env", .value = .{ .dict = env_dict } };
            tf[3] = .{ .name = "host", .value = .{ .string = l.tool.host } }; // target triple ("" for zig)
            if (is_rust) tf[4] = .{ .name = "cargo", .value = .{ .string = tc.cargo.exe } };
            fields[i] = .{ .name = l.name, .value = try self.ev.makeStruct(tf, "toolchain") };
        }
        return self.ev.makeStruct(fields, "ctx.toolchain");
    }

    /// Producer→consumer ordering of actions: an action that consumes a generated
    /// artifact runs after the action that produces it. DFS topo sort over the
    /// output→input edges (don't trust the order actions were registered in).
    fn actionOrder(self: *BuildContext) ![]usize {
        const producer = try self.arena.alloc(?usize, self.artifacts.items.len);
        @memset(producer, null);
        for (self.actions.items, 0..) |a, i| {
            for (a.output_ids) |oid| producer[oid] = i;
            for (a.output_dir_ids) |oid| producer[oid] = i;
        }
        const n = self.actions.items.len;
        const state = try self.arena.alloc(u2, n); // 0=unvisited 1=on-stack 2=done
        @memset(state, 0);
        var order: std.ArrayListUnmanaged(usize) = .empty;
        for (0..n) |i| try self.actionVisit(i, producer, state, &order);
        return order.items;
    }
    fn actionVisit(self: *BuildContext, i: usize, producer: []const ?usize, state: []u2, order: *std.ArrayListUnmanaged(usize)) !void {
        switch (state[i]) {
            2 => return,
            1 => return self.ev.fail("cycle in action graph (an output feeds its own input chain)"),
            else => {},
        }
        state[i] = 1;
        for (self.actions.items[i].input_ids) |iid| {
            if (self.artifacts.items[iid].generated) {
                if (producer[iid]) |p| {
                    if (p != i) try self.actionVisit(p, producer, state, order);
                }
            }
        }
        state[i] = 2;
        try order.append(self.arena, i);
    }

    /// Run all actions, honoring producer→consumer dependencies, on up to `jobs`
    /// worker threads. Independent actions run concurrently; the result is
    /// content-addressed so it's identical regardless of execution order.
    fn execute(self: *BuildContext) !void {
        const n = self.actions.items.len;
        if (n == 0) return;
        _ = try self.actionOrder(); // validate the action graph is acyclic

        // Build the dependency graph: indegree[i] = #distinct producer actions i
        // consumes; dependents[p] = actions that consume an output of p.
        const producer = try self.arena.alloc(?usize, self.artifacts.items.len);
        @memset(producer, null);
        for (self.actions.items, 0..) |a, i| {
            for (a.output_ids) |oid| producer[oid] = i;
            for (a.output_dir_ids) |oid| producer[oid] = i;
        }
        const indegree = try self.arena.alloc(usize, n);
        const dependents = try self.arena.alloc(std.ArrayListUnmanaged(usize), n);
        @memset(indegree, 0);
        for (dependents) |*d| d.* = .empty;
        for (self.actions.items, 0..) |a, i| {
            var prereqs: std.ArrayListUnmanaged(usize) = .empty;
            for (a.input_ids) |iid| {
                if (!self.artifacts.items[iid].generated) continue;
                const p = producer[iid] orelse continue;
                if (p == i or contains(prereqs.items, p)) continue;
                try prereqs.append(self.arena, p);
            }
            indegree[i] = prereqs.items.len;
            for (prereqs.items) |p| try dependents[p].append(self.arena, i);
        }

        // One ActionOutcome slot per action (workers write their own slot).
        try self.action_log.resize(self.arena, n);

        var sched = Sched{
            .bctx = self,
            .indegree = indegree,
            .dependents = dependents,
            .remaining = n,
        };
        for (0..n) |i| if (indegree[i] == 0) try sched.ready.append(self.arena, i);

        const jobs = @max(1, @min(self.jobs, n));
        if (jobs == 1) {
            sched.runSerial();
        } else {
            const threads = try self.gpa.alloc(std.Thread, jobs);
            defer self.gpa.free(threads);
            for (threads) |*t| t.* = try std.Thread.spawn(.{}, Sched.worker, .{&sched});
            for (threads) |t| t.join();
        }
        if (sched.err) |er| {
            if (self.exec_err) |msg| self.ev.err_msg = msg; // surface the action's diagnostics
            return er;
        }
    }

    /// Run one action: materialize its input tree (per-action scratch arena),
    /// run it through the cache, and record its outputs. Allocation is on
    /// `scratch` (thread-safe) except `produced`/`action_log`, guarded by `mu`.
    /// Returns false on action failure (the diagnostic is stored in `exec_err`).
    fn runAction(self: *BuildContext, ai: usize, mu: *Io.Mutex) anyerror!void {
        const started = Io.Clock.now(.awake, self.io); // monotonic; for per-action wall time
        var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const a = self.actions.items[ai];

        var tree = try merkle.Builder.init(scratch);
        // Dedup inputs by artifact id: a transitive dependency reachable via more
        // than one path (a diamond, e.g. syn → quote → proc-macro2 and syn →
        // proc-macro2) is listed multiple times by the rules' rlib propagation.
        // The same artifact = same path + digest, so collapsing duplicates is
        // sound; without it the Builder rejects the repeated path as a conflict.
        var seen = std.AutoHashMapUnmanaged(usize, void){};
        for (a.input_ids) |id| {
            if ((try seen.getOrPut(scratch, id)).found_existing) continue;
            const art = self.artifacts.items[id];
            if (art.is_dir) {
                // A generated directory input: graft its captured tree as a subtree.
                const td = art.digest orelse return self.execFail(mu, "directory input '{s}' has no producing action", .{art.path});
                try tree.addTree(art.path, td);
                continue;
            }
            var is_exec = art.executable;
            const digest = if (art.generated)
                art.digest orelse return self.execFail(mu, "input '{s}' has no producing action", .{art.path})
            else blk: {
                if (!merkle.isValidRelPath(art.path)) return self.execFail(mu, "invalid input path '{s}'", .{art.path});
                const st = self.workspace.statFile(self.io, art.path, .{}) catch
                    return self.execFail(mu, "cannot stat source input '{s}'", .{art.path});
                is_exec = isExecutable(st.permissions);
                const content = self.workspace.readFileAlloc(self.io, art.path, scratch, .unlimited) catch
                    return self.execFail(mu, "cannot read source input '{s}'", .{art.path});
                break :blk try self.cas.put(self.io, content);
            };
            try tree.addFile(art.path, digest, is_exec);
        }
        const root = try tree.build(self.io, self.cas);

        const outputs = try scratch.alloc([]const u8, a.output_ids.len);
        for (a.output_ids, 0..) |id, i| outputs[i] = self.artifacts.items[id].path;
        const out_dirs = try scratch.alloc([]const u8, a.output_dir_ids.len);
        for (a.output_dir_ids, 0..) |id, i| out_dirs[i] = self.artifacts.items[id].path;

        const oc = try self.cached.run(scratch, .{ .argv = a.argv, .output_paths = outputs, .output_dirs = out_dirs, .env = a.env }, root, .{});
        if (oc.result.exit_code != 0) {
            const log = self.cas.get(self.io, scratch, oc.result.stderr_digest) catch "";
            const tool = std.fs.path.basename(a.argv[0]);
            return self.execFail(mu, "{s} failed (exit {d})\n{s}", .{ tool, oc.result.exit_code, tailBytes(log, 4096) });
        }
        const finished = Io.Clock.now(.awake, self.io);
        self.action_log.items[ai] = .{
            .output = if (outputs.len > 0) outputs[0] else "(no output)",
            .tool = std.fs.path.basename(a.argv[0]),
            .cached = oc.cached,
            .wall_ns = @intCast(@max(0, started.durationTo(finished).nanoseconds)),
            .cpu_ns = oc.usage.cpu_ns,
            .maxrss_kb = oc.usage.maxrss_kb,
        };

        // Record produced digests onto the output artifacts (disjoint per action,
        // so the writes don't alias) + the `produced` map (guarded — shared arena).
        for (a.output_ids) |id| {
            const art = &self.artifacts.items[id];
            for (oc.result.output_files) |f| {
                if (std.mem.eql(u8, f.path, art.path)) {
                    art.digest = f.digest;
                    art.executable = f.is_executable;
                    mu.lockUncancelable(self.io);
                    defer mu.unlock(self.io);
                    try self.produced.put(self.arena, art.path, f.digest);
                }
            }
        }
        // Captured output-directory trees → the dir artifact's digest (a Tree digest).
        for (a.output_dir_ids) |id| {
            const art = &self.artifacts.items[id];
            for (oc.result.output_directories) |d| {
                if (std.mem.eql(u8, d.path, art.path)) {
                    art.digest = d.tree_digest;
                    mu.lockUncancelable(self.io);
                    defer mu.unlock(self.io);
                    try self.produced.put(self.arena, art.path, d.tree_digest);
                }
            }
        }
    }

    /// Record the first execution error's message (built on the thread-safe gpa)
    /// and return a StarlarkError. The scheduler stops dispatching on first error.
    fn execFail(self: *BuildContext, mu: *Io.Mutex, comptime fmt: []const u8, args: anytype) Error {
        // Build the message under the lock, on the (single-threaded) build arena —
        // serialized, so the arena access is safe, and freed at teardown (no leak).
        // Only the first failure allocates; later ones short-circuit.
        mu.lockUncancelable(self.io);
        defer mu.unlock(self.io);
        if (self.exec_err == null) self.exec_err = std.fmt.allocPrint(self.arena, fmt, args) catch "action failed";
        return error.StarlarkError;
    }
};

/// Worker-pool scheduler over the action DAG. `mu` guards the ready queue,
/// indegree, remaining count, and first error; workers run actions concurrently.
const Sched = struct {
    bctx: *BuildContext,
    mu: Io.Mutex = .init,
    cond: Io.Condition = .init,
    ready: std.ArrayListUnmanaged(usize) = .empty,
    indegree: []usize,
    dependents: []const std.ArrayListUnmanaged(usize),
    remaining: usize,
    err: ?anyerror = null,

    fn runSerial(self: *Sched) void {
        self.worker(); // a single worker drains the whole DAG (no threads spawned)
    }

    fn worker(self: *Sched) void {
        const bctx = self.bctx;
        const io = bctx.io;
        while (true) {
            self.mu.lockUncancelable(io);
            while (self.ready.items.len == 0 and self.remaining > 0 and self.err == null)
                self.cond.waitUncancelable(io, &self.mu);
            if (self.err != null or self.remaining == 0) {
                self.mu.unlock(io);
                return;
            }
            const ai = self.ready.items[self.ready.items.len - 1];
            self.ready.items.len -= 1;
            self.mu.unlock(io);

            bctx.runAction(ai, &self.mu) catch |er| {
                self.mu.lockUncancelable(io);
                if (self.err == null) self.err = er;
                self.cond.broadcast(io);
                self.mu.unlock(io);
                continue;
            };

            self.mu.lockUncancelable(io);
            self.remaining -= 1;
            for (self.dependents[ai].items) |d| {
                self.indegree[d] -= 1;
                if (self.indegree[d] == 0) self.ready.append(bctx.arena, d) catch {
                    if (self.err == null) self.err = error.OutOfMemory;
                };
            }
            self.cond.broadcast(io);
            self.mu.unlock(io);
        }
    }
};

fn contains(items: []const usize, v: usize) bool {
    for (items) |x| if (x == v) return true;
    return false;
}

/// DICE Spec for the analysis phase. Key = target index; Value = the providers
/// the target's implementation returned. `compute` demands the target's label
/// deps before running its impl, so the engine gives us dependency ordering,
/// single-analysis-per-target memoization, and cycle detection.
const AnalysisSpec = struct {
    pub const Key = usize;
    pub const Value = e.Value;
    pub const Context = *BuildContext;
    pub const ComputeError = error{ StarlarkError, Recursion };

    // Analysis runs once per build invocation (fresh engine), so early-cutoff
    // backdating never fires; never claim equality.
    pub fn eql(_: e.Value, _: e.Value) bool {
        return false;
    }

    pub fn compute(ctx: anytype, key: Key) !e.Value {
        const self = ctx.context;
        const t = self.targets.items[key];
        const from_pkg = t.label.pkg; // resolve relative deps against this target's package
        for (t.rule.attrs) |spec| {
            const is_label = std.mem.eql(u8, spec.kind, "label");
            const is_label_list = std.mem.eql(u8, spec.kind, "label_list");
            if (!is_label and !is_label_list) continue;
            const val = attrValue(t, spec.name) orelse continue;
            if (is_label) {
                _ = try ctx.demand(try self.targetIndex(val, from_pkg));
            } else for (try listItems(self.ev, val)) |dep| {
                _ = try ctx.demand(try self.targetIndex(dep, from_pkg));
            }
        }
        const ctx_val = try self.makeCtx(t);
        const providers = try self.ev.callValue(t.rule.impl, &.{ctx_val}, &.{});
        try self.target_providers.put(self.arena, try t.label.toString(self.arena), providers);
        return providers;
    }
};
const AnalysisEngine = dice.Engine(AnalysisSpec);

// --- helpers ---

fn ptr(comptime T: type, self: *const Builtin) *T {
    return @ptrCast(@alignCast(self.data.?));
}

/// The last `n` bytes of `s`, snapped to a line boundary so a truncated log
/// doesn't start mid-line.
fn tailBytes(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    const cut = s[s.len - n ..];
    if (std.mem.indexOfScalar(u8, cut, '\n')) |nl| return cut[nl + 1 ..];
    return cut;
}

/// Map a load() module string to a workspace-relative file path:
/// `//rules:defs.bzl` → `rules/defs.bzl`, `:defs.bzl` → `defs.bzl`.
fn resolveModulePath(arena: Allocator, module: []const u8) ![]const u8 {
    var s = module;
    if (std.mem.startsWith(u8, s, "//")) s = s[2..];
    if (s.len > 0 and s[0] == ':') s = s[1..];
    const buf = try arena.dupe(u8, s);
    for (buf) |*c| {
        if (c.* == ':') c.* = '/';
    }
    return buf;
}

fn attrValue(t: Target, name: []const u8) ?Value {
    for (t.attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
    return null;
}
fn makeFile(ev: *Evaluator, id: usize, path: []const u8) !Value {
    const fields = try ev.arena.alloc(NamedValue, 2);
    fields[0] = .{ .name = "path", .value = .{ .string = path } };
    fields[1] = .{ .name = "_id", .value = .{ .int = @intCast(id) } };
    return ev.makeStruct(fields, "File");
}
fn fileId(ev: *Evaluator, v: Value) Error!usize {
    if (v != .strukt) return ev.fail("expected a File artifact");
    const idv = v.strukt.get("_id") orelse return ev.fail("not a File artifact");
    return @intCast(idv.int);
}

// --- builtins ---

fn biStruct(ev: *Evaluator, _: *const Builtin, args: []const Value, kw: []const KwArg) Error!Value {
    if (args.len != 0) return ev.fail("struct() takes only keyword arguments");
    const fields = try ev.arena.alloc(NamedValue, kw.len);
    for (kw, 0..) |k, i| fields[i] = .{ .name = k.name, .value = k.value };
    return ev.makeStruct(fields, "struct");
}

const ProviderDef = struct { name: []const u8 };

fn makeProvider(ev: *Evaluator, name: []const u8) !Value {
    const def = try ev.arena.create(ProviderDef);
    def.* = .{ .name = name };
    return ev.makeBuiltin(name, biProviderInstance, def);
}

fn biProvider(ev: *Evaluator, _: *const Builtin, _: []const Value, kw: []const KwArg) Error!Value {
    var name: []const u8 = "provider";
    for (kw) |k| if (std.mem.eql(u8, k.name, "name")) {
        if (k.value != .string) return ev.fail("provider(name=) must be a string");
        name = k.value.string;
    };
    return makeProvider(ev, name);
}

fn biProviderInstance(ev: *Evaluator, self: *const Builtin, args: []const Value, kw: []const KwArg) Error!Value {
    if (args.len != 0) return ev.fail("providers take only keyword arguments");
    const def = ptr(ProviderDef, self);
    const fields = try ev.arena.alloc(NamedValue, kw.len);
    for (kw, 0..) |k, i| fields[i] = .{ .name = k.name, .value = k.value };
    return ev.makeStruct(fields, def.name);
}

fn biAttr(ev: *Evaluator, self: *const Builtin, _: []const Value, _: []const KwArg) Error!Value {
    const fields = try ev.arena.alloc(NamedValue, 1);
    fields[0] = .{ .name = "kind", .value = .{ .string = self.name } };
    return ev.makeStruct(fields, "attr");
}

fn isKnownAttrKind(kind: []const u8) bool {
    const known = [_][]const u8{ "string", "string_list", "int", "bool", "label", "label_list", "output", "file" };
    for (known) |k| if (std.mem.eql(u8, k, kind)) return true;
    return false;
}

fn biRule(ev: *Evaluator, self: *const Builtin, _: []const Value, kw: []const KwArg) Error!Value {
    const bctx = ptr(BuildContext, self);
    var impl: ?Value = null;
    var specs: []AttrSpec = &.{};
    for (kw) |k| {
        if (std.mem.eql(u8, k.name, "implementation")) {
            if (k.value != .function and k.value != .builtin) return ev.fail("rule implementation must be a function");
            impl = k.value;
        } else if (std.mem.eql(u8, k.name, "attrs")) {
            if (k.value != .dict) return ev.fail("rule attrs must be a dict");
            const entries = k.value.dict.entries.items;
            const out = try ev.arena.alloc(AttrSpec, entries.len);
            for (entries, 0..) |entry, i| {
                if (entry.key != .string) return ev.fail("attr names must be strings");
                // The value must be an attrs.* marker (a struct carrying "kind").
                const kind_v = if (entry.value == .strukt) entry.value.strukt.get("kind") else null;
                const kind = if (kind_v) |kv| (if (kv == .string) kv.string else null) else null;
                if (kind == null or !isKnownAttrKind(kind.?))
                    return ev.failFmt("attr '{s}' must be an attrs.* value (string/string_list/int/bool/label/label_list/output/file)", .{entry.key.string});
                out[i] = .{ .name = entry.key.string, .kind = kind.? };
            }
            specs = out;
        }
    }
    if (impl == null) return ev.fail("rule() requires an 'implementation'");
    const r = try ev.arena.create(Rule);
    r.* = .{ .ctx = bctx, .impl = impl.?, .attrs = specs };
    return ev.makeBuiltin("rule_instance", biRuleCall, r);
}

/// A target name may contain only letters, digits, and `. _ + -`, and must be
/// non-empty. Keeps names safe to embed in output paths and shell command lines.
fn isValidTargetName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '+' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn biRuleCall(ev: *Evaluator, self: *const Builtin, _: []const Value, kw: []const KwArg) Error!Value {
    const r = ptr(Rule, self);
    if (!r.ctx.in_build) return ev.fail("targets can only be defined in a BUILD file, not in a loaded .bzl module");
    var name: ?[]const u8 = null;
    var attrs: std.ArrayListUnmanaged(NamedValue) = .empty;
    for (kw) |k| {
        if (std.mem.eql(u8, k.name, "name")) {
            if (k.value != .string) return ev.fail("target 'name' must be a string");
            name = k.value.string;
        } else try attrs.append(ev.arena, .{ .name = k.name, .value = k.value });
    }
    if (name == null) return ev.fail("a target requires a 'name'");
    // Restrict target names to a safe charset. Output paths are derived from the
    // name (e.g. declare_file(name + ".cfg")) and some rules interpolate those
    // paths into a `/bin/sh -c` action (rust_build_script), so a name with shell
    // or path metacharacters would break quoting or inject. This also keeps names
    // filesystem-safe across packages.
    if (!isValidTargetName(name.?)) return ev.failFmt("invalid target name '{s}' (allowed: letters, digits, and . _ + -)", .{name.?});
    const label = Label.parse(ev.arena, name.?, r.ctx.current_pkg) catch return ev.failFmt("invalid target name '{s}'", .{name.?});
    for (r.ctx.targets.items) |t| {
        if (t.label.eql(label)) return ev.failFmt("duplicate target name '{s}'", .{name.?});
    }
    try r.ctx.targets.append(ev.arena, .{ .name = name.?, .label = label, .rule = r, .attrs = attrs.items });
    return .none;
}

fn biDeclareFile(ev: *Evaluator, self: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    const bctx = ptr(BuildContext, self);
    if (args.len != 1 or args[0] != .string) return ev.fail("declare_file(name) requires a string");
    const id = try bctx.addArtifact(args[0].string, true);
    return makeFile(ev, id, args[0].string);
}

fn biDeclareDir(ev: *Evaluator, self: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    const bctx = ptr(BuildContext, self);
    if (args.len != 1 or args[0] != .string) return ev.fail("declare_directory(name) requires a string");
    const id = try bctx.addArtifact(args[0].string, true);
    bctx.artifacts.items[id].is_dir = true;
    return makeFile(ev, id, args[0].string); // a {path,_id} handle; the artifact carries is_dir
}

/// crate_tree("<name> <version>", mount) → a directory File handle that grafts a
/// fetched crate's pinned source Tree at `mount` in any action that lists it as an
/// input. The tree must have been registered by `zut fetch` (addVendoredTree); a
/// miss is a hard error pointing the user at fetch. The mount path keeps each
/// crate's sources in its own subtree so crate_root (e.g. "<mount>/src/lib.rs")
/// resolves and crates can't collide at the execroot root.
fn biCrateTree(ev: *Evaluator, self: *const Builtin, args: []const Value, _: []const KwArg) Error!Value {
    const bctx = ptr(BuildContext, self);
    if (args.len != 2 or args[0] != .string or args[1] != .string)
        return ev.fail("crate_tree(key, mount) requires two strings");
    const key = args[0].string;
    const mount = args[1].string;
    const tree = bctx.vendored_trees.get(key) orelse
        return ev.failFmt("no vendored crate '{s}' — run `zut fetch` first", .{key});
    if (!merkle.isValidRelPath(mount)) return ev.failFmt("invalid crate_tree mount '{s}'", .{mount});
    const id = try bctx.addArtifact(mount, false);
    const art = &bctx.artifacts.items[id];
    art.is_dir = true;
    art.digest = tree;
    return makeFile(ev, id, mount);
}

/// ctx.actions.run(executable=, arguments=[], inputs=[], outputs=[], env={}).
/// inputs/outputs are File artifacts (from declare_file / a dep's providers) or
/// plain strings (workspace source paths for inputs, output paths for outputs).
fn biActionsRun(ev: *Evaluator, self: *const Builtin, _: []const Value, kw: []const KwArg) Error!Value {
    const bctx = ptr(BuildContext, self);
    var executable: ?[]const u8 = null;
    var arguments: []const Value = &.{};
    var inputs: []const Value = &.{};
    var outputs: []const Value = &.{};
    var env_val: ?Value = null;
    for (kw) |k| {
        if (std.mem.eql(u8, k.name, "executable")) {
            executable = try expectStr(ev, k.value, "executable");
        } else if (std.mem.eql(u8, k.name, "arguments")) {
            arguments = try listItems(ev, k.value);
        } else if (std.mem.eql(u8, k.name, "inputs")) {
            inputs = try listItems(ev, k.value);
        } else if (std.mem.eql(u8, k.name, "outputs")) {
            outputs = try listItems(ev, k.value);
        } else if (std.mem.eql(u8, k.name, "env")) {
            env_val = k.value;
        }
    }
    if (executable == null) return ev.fail("ctx.actions.run requires 'executable'");

    const argv = try ev.arena.alloc([]const u8, 1 + arguments.len);
    argv[0] = executable.?;
    for (arguments, 0..) |a, i| argv[i + 1] = try expectStr(ev, a, "argument");

    const input_ids = try ev.arena.alloc(usize, inputs.len);
    for (inputs, 0..) |v, i| input_ids[i] = try coerceArtifact(bctx, ev, v, false);

    // Split declared outputs into files vs directories (a directory output is one
    // whose artifact was created by declare_directory).
    var out_files: std.ArrayListUnmanaged(usize) = .empty;
    var out_dirs: std.ArrayListUnmanaged(usize) = .empty;
    for (outputs) |v| {
        const id = try coerceArtifact(bctx, ev, v, true);
        if (bctx.artifacts.items[id].is_dir) try out_dirs.append(ev.arena, id) else try out_files.append(ev.arena, id);
    }

    try bctx.actions.append(ev.arena, .{
        .argv = argv,
        .input_ids = input_ids,
        .output_ids = out_files.items,
        .output_dir_ids = out_dirs.items,
        .env = try envPairs(ev, env_val),
    });
    return .none;
}

/// A File value → its artifact id; a string → a fresh source (input) or
/// generated (output) artifact at that path.
fn coerceArtifact(bctx: *BuildContext, ev: *Evaluator, v: Value, output: bool) Error!usize {
    if (v == .strukt) return fileId(ev, v);
    if (v == .string) return bctx.addArtifact(v.string, output);
    return ev.fail("action inputs/outputs must be File artifacts or strings");
}

fn listItems(ev: *Evaluator, v: Value) Error![]const Value {
    return switch (v) {
        .list => |l| l.items.items,
        .tuple => |t| t,
        else => ev.fail("expected a list"),
    };
}
fn expectStr(ev: *Evaluator, v: Value, what: []const u8) Error![]const u8 {
    if (v != .string) return ev.failFmt("{s} must be a string", .{what});
    return v.string;
}
fn envPairs(ev: *Evaluator, v: ?Value) Error![]StringPair {
    const dict = v orelse return &.{};
    if (dict != .dict) return ev.fail("env must be a dict");
    const entries = dict.dict.entries.items;
    const out = try ev.arena.alloc(StringPair, entries.len);
    for (entries, 0..) |entry, i| {
        out[i] = .{ .name = try expectStr(ev, entry.key, "env key"), .value = try expectStr(ev, entry.value, "env value") };
    }
    return out;
}
// Tests + their embedded source fixtures live in rules_test.zig (white-box, but
// driven entirely through the public BuildContext API). Pulled in here so they
// run as part of this module's test binary.
test {
    _ = @import("rules_test.zig");
}
