//! The `zut` command-line entry point. Today it wires the Starlark front-end to
//! the content-addressed executor for a single command:
//!
//!     zut build //:target [--sandbox=prep|namespace]
//!
//! It reads the `BUILD` file in the current directory, evaluates it (with `load()`
//! of sibling `.bzl` modules), analyzes the target graph on DICE, runs the
//! resulting actions through the action cache, and materializes the target's
//! declared outputs into `zut-out/`. Build state (CAS, action cache, work dir)
//! lives under `.zut/`, so a second run with nothing changed does zero work.

const std = @import("std");
const Io = std.Io;
const zut = @import("zut");

const Cas = zut.cas.Cas;
const ActionCache = zut.action_cache.ActionCache;
const Executor = zut.executor.Executor;
const Tier = zut.executor.Tier;
const Evaluator = zut.starlark.eval.Evaluator;
const BuildContext = zut.starlark.rules.BuildContext;
const ActionOutcome = zut.starlark.rules.ActionOutcome;
const RemoteStore = zut.remote.RemoteStore;
const toolchain = zut.toolchain;
const merkle = zut.merkle;
const crates = zut.crates;
const log = zut.log;
const config = @import("config.zig");

test {
    _ = config; // pull config.zig's tests into the CLI test binary
}

/// Remote-cache credentials read once from the environment (process-global, like
/// the env itself). Consumed by `prepare` when a native s3/gcs `--remote-cache` is
/// given; empty for fs/cmd backends.
var creds: zut.remote.Creds = .{};

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.page_allocator;
    // Seed the Io with the process environ so toolchain actions can resolve
    // HOME (rustup) and PATH (the `zig cc` link driver).
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = init.environ });
    defer threaded.deinit();
    const io = threaded.io();

    // Initial logger threshold from the environment; --log-level / .zutrc refine
    // it once a command resolves its config.
    if (init.environ.getPosix("ZUT_LOG")) |lvl| _ = log.setLevelName(lvl);

    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // Resolve remote-cache credentials once: AWS via the SDK's provider chain
    // (env → ~/.aws/credentials + ~/.aws/config), GCS via a bearer-token env var.
    const home = init.environ.getPosix("HOME") orelse "";
    if (zut.aws.credentials.resolve(arena, io, home, .{
        .access_key = init.environ.getPosix("AWS_ACCESS_KEY_ID") orelse "",
        .secret_key = init.environ.getPosix("AWS_SECRET_ACCESS_KEY") orelse "",
        .session_token = init.environ.getPosix("AWS_SESSION_TOKEN") orelse "",
        .region = init.environ.getPosix("AWS_REGION") orelse init.environ.getPosix("AWS_DEFAULT_REGION") orelse "",
        .profile = init.environ.getPosix("AWS_PROFILE") orelse "",
    })) |c| creds = .{
        .aws_access_key = c.access_key,
        .aws_secret_key = c.secret_key,
        .aws_region = c.region,
        .aws_session_token = c.session_token,
        .gcs_token = init.environ.getPosix("GOOGLE_OAUTH_TOKEN") orelse "",
    } else creds = .{ .gcs_token = init.environ.getPosix("GOOGLE_OAUTH_TOKEN") orelse "" };

    const argv = try init.args.toSlice(arena);
    run(arena, io, &threaded, argv) catch |err| {
        // Errors the command paths already reported with a specific message:
        // don't print the raw name again (it's just noise). Anything else is
        // unexpected — surface its name so a failure is never silent. Either
        // way the name is available as detail under --log-level=debug.
        const reported = switch (err) {
            error.NoTarget, error.NoLockfile, error.NoTestBinary, error.TestFailed, error.StarlarkError, error.UnknownFlag, error.BadFlagValue, error.TooManyTargets => true,
            else => false,
        };
        if (reported) log.debug("exited with {s}", .{@errorName(err)}) else log.err("{s}", .{@errorName(err)});
        std.process.exit(1);
    };
}

/// What a subcommand receives. A struct (not loose params) so future additions
/// don't churn every command signature.
const Cli = struct {
    arena: std.mem.Allocator,
    io: Io,
    threaded: *std.Io.Threaded,
    /// Args after the command name.
    args: []const [:0]const u8,
};

/// A subcommand. The dispatch table is the single source of truth: adding a command
/// is one entry here, and `usage` is generated from it (no drift).
const Command = struct {
    name: []const u8,
    summary: []const u8, // one line, shown in the command list
    help: []const u8, // detailed block, shown by `zut help` / on error
    run: *const fn (Cli) anyerror!void,
};

const commands = [_]Command{
    .{ .name = "build", .summary = "build a target and materialize its outputs into ./zut-out/", .run = cmdBuild, .help =
    \\  zut build <label> [options]
    \\      Evaluate ./BUILD, analyze and build <label> (e.g. //:hello), and
    \\      materialize its declared outputs into ./zut-out/.
    \\    --sandbox=prep|namespace|landlock   hermeticity tier (default: strongest)
    \\    --jobs=N                            parallel actions (default: CPU count)
    \\    --profile                           per-action wall/cpu/peak-rss table
    \\    --remote-cache=<spec>               back the caches with a shared store:
    \\        cmd:<helper>  a user command (get|put|has <key>) — plug in any store
    \\        fs:///path    a directory (shared NFS / local testing)
    \\        s3://bucket?region=R   native S3 (creds: env or ~/.aws/credentials)
    \\        gs://bucket            native GCS (token: GOOGLE_OAUTH_TOKEN)
    \\    --remote-cache-mode=read|read-write  (default: read-write)
    \\    --log-level=error|warn|info|debug|trace   diagnostics verbosity
    \\    --verbose                           shorthand for --log-level=debug
    },
    .{ .name = "test", .summary = "build a target and run its test binary (a cached action)", .run = cmdTest, .help =
    \\  zut test <label> [options]
    \\      Build <label> and run its (test) binary as a cached action — an
    \\      unchanged passing test is a cache hit, not re-run. Accepts the same
    \\      options as `build`.
    },
    .{ .name = "fetch", .summary = "download crates.io deps into the CAS + generate //crates/BUILD", .run = cmdFetch, .help =
    \\  zut fetch [Cargo.lock] [--jobs=N]
    \\      Download + checksum-verify + unpack each crates.io dependency into the
    \\      CAS (the only networked step), write .zut/crates.lock, and generate
    \\      //crates/BUILD. `zut build` then consumes it network-free.
    },
};

fn run(arena: std.mem.Allocator, io: Io, threaded: *std.Io.Threaded, argv: []const [:0]const u8) !void {
    if (argv.len < 2) return banner();
    const cmd = argv[1];
    if (eqlAny(cmd, &.{ "help", "--help", "-h" })) return usage();
    for (commands) |c| {
        if (std.mem.eql(u8, cmd, c.name))
            return c.run(.{ .arena = arena, .io = io, .threaded = threaded, .args = argv[2..] });
    }
    log.err("unknown command '{s}'", .{cmd});
    return usage();
}

fn eqlAny(s: []const u8, options: []const []const u8) bool {
    for (options) |o| if (std.mem.eql(u8, s, o)) return true;
    return false;
}

/// A loaded+analyzed+built workspace: shared setup for `build` and `test`. Heap-
/// allocated so the executor/cache pointers the BuildContext holds stay stable.
const Session = struct {
    arena: std.mem.Allocator,
    io: Io,
    cwd: Io.Dir,
    cas: Cas,
    cache: ActionCache,
    work: Io.Dir,
    exe: Executor,
    bctx: *BuildContext,
    tc: *toolchain.Toolchain,
    target: []const u8,
    tier: Tier,
    /// `--profile`: print a per-action timing table + resource summary.
    profile: bool = false,
    /// Whole-build subprocess resource usage (getrusage RUSAGE_CHILDREN delta
    /// around the build): total CPU and peak RSS across all actions' processes.
    cpu_ns: u64 = 0,
    maxrss_kb: u64 = 0,
    /// Remote cache tier, if `--remote-cache` was given (for the stats report).
    remote: ?*RemoteStore = null,

    fn deinit(self: *Session) void {
        self.cache.close(self.io);
        self.cas.close(self.io);
        self.work.close(self.io);
    }

    /// Print the sandbox / toolchain / per-action header common to both commands.
    fn reportHeader(self: *Session, cmd: []const u8) void {
        log.out("zut {s} {s}\n", .{ cmd, self.target });
        log.out("  sandbox: {s}{s}\n", .{ @tagName(self.tier), switch (self.tier) {
            .prep => " (non-hermetic)",
            .namespace => " (recursive ro host, net+pid isolated)",
            .landlock => " (write-contained)",
        } });
        if (self.tc.rust.available() or self.tc.zig.available()) {
            log.out("  toolchain:", .{});
            if (self.tc.rust.available()) log.out(" rust[{s}]", .{self.tc.rust.version});
            if (self.tc.cargo.available()) log.out(" cargo[{s}]", .{self.tc.cargo.version});
            if (self.tc.zig.available()) log.out(" zig[{s}]", .{self.tc.zig.version});
            log.out("\n", .{});
        }
        log.out("  jobs: {d}\n", .{@max(1, @min(self.bctx.jobs, self.bctx.actions.items.len))});
        if (self.remote) |r| log.out("  remote cache ({s}): {d} hit, {d} miss, {d} uploaded, {d} error\n", .{
            @tagName(r.mode), r.stats.hits, r.stats.misses, r.stats.uploads, r.stats.errors,
        });
        if (self.profile) {
            self.reportProfile();
        } else for (self.bctx.action_log.items) |o|
            log.out("  {s:<28} [{s}]  {s}\n", .{ o.output, o.tool, if (o.cached) "cache hit" else "built" });
    }

    /// `--profile`: per-action wall times (slowest first) + a resource summary —
    /// total wall, summed action wall (vs total → parallelism), subprocess CPU,
    /// and peak RSS.
    fn reportProfile(self: *Session) void {
        const acts = self.bctx.action_log.items;
        const order = self.arena.alloc(usize, acts.len) catch return;
        for (order, 0..) |*o, i| o.* = i;
        std.sort.block(usize, order, acts, struct {
            fn gt(l: []const ActionOutcome, a: usize, b: usize) bool {
                return l[a].wall_ns > l[b].wall_ns;
            }
        }.gt);
        var sum_wall: u64 = 0;
        var built: usize = 0;
        for (acts) |o| {
            sum_wall += o.wall_ns;
            if (!o.cached) built += 1;
        }
        log.out("  profile (per action, slowest first) — wall · cpu · peak-rss:\n", .{});
        var b1: [32]u8 = undefined;
        var bc: [32]u8 = undefined;
        var br: [32]u8 = undefined;
        for (order) |i| {
            const o = acts[i];
            log.out("    {s:>8} {s:>8} {s:>9}  {s:<28} [{s}] {s}\n", .{
                fmtMs(&b1, o.wall_ns),
                if (o.cached) "·" else fmtMs(&bc, o.cpu_ns),
                if (o.cached) "·" else fmtRss(&br, o.maxrss_kb),
                o.output,
                o.tool,
                if (o.cached) "cached" else "built",
            });
        }
        var b2: [32]u8 = undefined;
        log.out("  ── {d} actions ({d} built, {d} cached) · action-wall Σ {s} · cpu {s} · peak rss {d:.1} MiB\n", .{
            acts.len, built, acts.len - built, fmtMs(&b1, sum_wall), fmtMs(&b2, self.cpu_ns), @as(f64, @floatFromInt(self.maxrss_kb)) / 1024.0,
        });
    }
};

/// Sum of user+system CPU time (ns) consumed between two RUSAGE_CHILDREN samples.
fn cpuDeltaNs(a: std.posix.rusage, b: std.posix.rusage) u64 {
    const tv = struct {
        fn ns(t: std.posix.timeval) i128 {
            return @as(i128, t.sec) * 1_000_000_000 + @as(i128, t.usec) * 1_000;
        }
    };
    const d = (tv.ns(b.utime) + tv.ns(b.stime)) - (tv.ns(a.utime) + tv.ns(a.stime));
    return if (d > 0) @intCast(d) else 0;
}

/// Format nanoseconds as a compact "12.3ms" / "1.45s" into `buf`.
fn fmtMs(buf: []u8, ns: u64) []const u8 {
    const ms = @as(f64, @floatFromInt(ns)) / 1_000_000.0;
    if (ms >= 1000.0) return std.fmt.bufPrint(buf, "{d:.2}s", .{ms / 1000.0}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.1}ms", .{ms}) catch "?";
}

/// Format KiB as "123MiB" / "1.2GiB" into `buf`.
fn fmtRss(buf: []u8, kb: u64) []const u8 {
    const mib = @as(f64, @floatFromInt(kb)) / 1024.0;
    if (mib >= 1024.0) return std.fmt.bufPrint(buf, "{d:.1}GiB", .{mib / 1024.0}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0}MiB", .{mib}) catch "?";
}

/// Parse args, set up `.zut/` state + toolchain, evaluate ./BUILD and build the
/// requested target's graph. Shared by `build` and `test`. Configuration (CLI +
/// .zutrc, layered) is resolved in config.zig.
fn prepare(arena: std.mem.Allocator, io: Io, threaded: *std.Io.Threaded, args: []const [:0]const u8, cmd: []const u8) !*Session {
    const cwd = Io.Dir.cwd();
    const home = threaded.environString("HOME") orelse "";
    const cfg = try config.resolve(arena, io, cwd, home, args);
    if (cfg.log_level) |name| _ = log.setLevelName(name);
    const target = cfg.target orelse {
        log.err("{s} requires a target label, e.g. zut {s} //:hello", .{ cmd, cmd });
        return error.NoTarget;
    };
    log.debug("config: sandbox={s} jobs={?d} remote-cache={?s} ({s})", .{
        @tagName(cfg.sandbox orelse defaultTier()), cfg.jobs, cfg.remote_cache, @tagName(cfg.remote_cache_mode),
    });

    const s = try arena.create(Session);
    s.* = .{
        .arena = arena,
        .io = io,
        .cwd = cwd,
        .target = target,
        .tier = cfg.sandbox orelse defaultTier(),
        .profile = cfg.profile,
        .cas = undefined,
        .cache = undefined,
        .work = undefined,
        .exe = undefined,
        .bctx = undefined,
        .tc = undefined,
    };

    // Persistent build state under .zut/ (so caching survives across runs).
    const zut_dir = try cwd.createDirPathOpen(io, ".zut", .{});
    s.cas = try Cas.open(io, zut_dir, "cas", .blake3);
    s.cache = try ActionCache.open(io, zut_dir, "ac", .blake3);
    s.work = try zut_dir.createDirPathOpen(io, "work", .{});

    // Attach the remote cache tier (if any) to both local caches before they're
    // copied into the executor/build context. A bad spec degrades to local-only.
    if (cfg.remote_cache) |spec| {
        if (zut.remote.open(arena, io, spec, cfg.remote_cache_mode, creds)) |store| {
            s.remote = store;
            s.cas.remote = store;
            s.cache.remote = store;
        } else |err| log.warn("ignoring --remote-cache ({s}): {s}", .{ spec, @errorName(err) });
    }
    // The executor + build context allocate from a thread-safe gpa during parallel
    // execution (the per-command `arena` is single-threaded). page_allocator is
    // thread-safe and these allocations are all freed, so it won't leak.
    const tsa = std.heap.page_allocator;
    s.exe = Executor.init(tsa, io, s.cas, s.work);
    s.exe.sandbox = s.tier;

    // Discover the host toolchain once; rules consume it via ctx.toolchain.
    s.tc = try arena.create(toolchain.Toolchain);
    s.tc.* = toolchain.discover(arena, io, .{
        .home = threaded.environString("HOME") orelse "",
        .path = threaded.environString("PATH") orelse "/usr/bin:/bin",
    });

    const ev = try Evaluator.init(arena);
    s.bctx = try arena.create(BuildContext);
    s.bctx.* = BuildContext.init(arena, tsa, ev, io, s.cas, &s.exe, &s.cache, cwd);
    s.bctx.toolchain = s.tc;
    if (cfg.jobs) |j| s.bctx.jobs = j;
    try s.bctx.install();

    // Register any vendored crate Trees from a prior `zut fetch` (`.zut/crates.lock`)
    // so the generated `//crates/BUILD`'s `crate_tree(...)` calls resolve. Absent
    // manifest → no vendored crates, which is fine.
    try registerVendored(arena, io, s.bctx, cwd);

    // Demand-rooted: load the target's package (reading <pkg>/BUILD), analyze its
    // transitive closure (pulling in dep packages lazily), and build only that.
    // Bracket the build with RUSAGE_CHILDREN: the delta is the total CPU + peak RSS
    // of every action's subprocess (read after the scheduler joins → race-free).
    const ru0 = std.posix.getrusage(std.posix.rusage.CHILDREN);
    s.bctx.buildLabel(s.target) catch |err| {
        const msg = s.bctx.ev.err_msg;
        log.err("{s} failed: {s}", .{ cmd, if (msg.len > 0) msg else @errorName(err) });
        return err;
    };
    const ru1 = std.posix.getrusage(std.posix.rusage.CHILDREN);
    s.cpu_ns = cpuDeltaNs(ru0, ru1);
    s.maxrss_kb = if (ru1.maxrss > 0) @intCast(ru1.maxrss) else 0;
    return s;
}

fn cmdBuild(cli: Cli) !void {
    const arena = cli.arena;
    const io = cli.io;
    const s = try prepare(arena, io, cli.threaded, cli.args, "build");
    defer s.deinit();

    const outputs = s.bctx.outputsFor(s.target) catch |err| {
        const msg = s.bctx.ev.err_msg;
        log.err("{s}", .{if (msg.len > 0) msg else @errorName(err)});
        return err;
    };
    s.reportHeader("build");

    // Materialize the target's declared outputs into zut-out/.
    const out_dir = try s.cwd.createDirPathOpen(io, "zut-out", .{});
    for (outputs) |o| {
        const bytes = try s.cas.get(io, arena, o.digest);
        var atomic = try out_dir.createFileAtomic(io, o.path, .{ .make_path = true, .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, bytes);
        try atomic.replace(io);
        if (o.executable) try out_dir.setFilePermissions(io, o.path, .executable_file, .{});
        log.out("  -> zut-out/{s}\n", .{o.path});
    }

    var executed: usize = 0;
    for (s.bctx.action_log.items) |o| {
        if (!o.cached) executed += 1;
    }
    if (s.bctx.action_log.items.len == 0) {
        log.out("  nothing to build\n", .{});
    } else if (executed == 0) {
        log.out("  up to date — {d} action(s), all cached\n", .{s.bctx.action_log.items.len});
    } else {
        log.out("  done — {d} built, {d} cached\n", .{ executed, s.bctx.action_log.items.len - executed });
    }
}

/// `zut test //:t` — build the target, then run its output binary as a cached
/// action (an unchanged passing test is a cache hit, not re-run).
fn cmdTest(cli: Cli) !void {
    const arena = cli.arena;
    const io = cli.io;
    const s = try prepare(arena, io, cli.threaded, cli.args, "test");
    defer s.deinit();

    const outputs = s.bctx.outputsFor(s.target) catch |err| {
        const msg = s.bctx.ev.err_msg;
        log.err("{s}", .{if (msg.len > 0) msg else @errorName(err)});
        return err;
    };
    if (outputs.len == 0) {
        log.err("target '{s}' produces no test binary", .{s.target});
        return error.NoTestBinary;
    }
    s.reportHeader("test");

    var all_ok = true;
    var ran = false;
    for (outputs) |o| {
        if (!o.executable) continue; // only run executable outputs (skip data files)
        ran = true;
        // Run the test binary as a cached action: input tree = {the binary}.
        var tree = try merkle.Builder.init(arena);
        defer tree.deinit();
        try tree.addFile(o.path, o.digest, true);
        const root = try tree.build(io, s.cas);
        const argv0 = try std.fmt.allocPrint(arena, "./{s}", .{o.path});
        var argv = [_][]const u8{argv0};
        const oc = try s.bctx.cached.run(arena, .{ .argv = &argv, .env = s.tc.testEnv(arena) catch &.{} }, root, .{});
        const out = s.cas.get(io, arena, oc.result.stdout_digest) catch "";
        if (oc.result.exit_code == 0) {
            log.out("  {s}: PASS{s}\n", .{ o.path, if (oc.cached) " (cached)" else "" });
            // Echo the test harness's own summary line(s).
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
            while (it.next()) |line| if (std.mem.indexOf(u8, line, "test result") != null)
                log.out("    {s}\n", .{line});
        } else {
            all_ok = false;
            const err_log = s.cas.get(io, arena, oc.result.stderr_digest) catch "";
            log.out("  {s}: FAIL (exit {d})\n{s}{s}\n", .{ o.path, oc.result.exit_code, out, err_log });
        }
    }
    if (!ran) {
        log.err("target '{s}' produced no executable test binary", .{s.target});
        return error.NoTestBinary;
    }
    if (!all_ok) return error.TestFailed;
}

/// Read the vendored-crate manifest (`.zut/crates.lock`) written by `zut fetch`
/// and register each crate's source Tree on the BuildContext, keyed
/// "<name> <version>" to match the generated `crate_tree(...)` calls. A missing
/// manifest is not an error (a workspace with no crates.io deps).
fn registerVendored(arena: std.mem.Allocator, io: Io, bctx: *BuildContext, cwd: Io.Dir) !void {
    const text = cwd.readFileAlloc(io, crates.fetch.manifest_path, arena, .unlimited) catch return;
    const entries = crates.fetch.parseManifest(arena, text) catch |err| {
        log.warn("ignoring malformed {s}: {s}", .{ crates.fetch.manifest_path, @errorName(err) });
        return;
    };
    for (entries) |e| {
        const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ e.name, e.version });
        try bctx.addVendoredTree(key, e.tree);
    }
}

/// `zut fetch [Cargo.lock]` — the one networked step. Reads the lockfile,
/// downloads + checksum-verifies + unpacks each registry crate into the CAS as a
/// Tree, writes the `.zut/crates.lock` manifest, and generates `//crates/BUILD`.
/// Idempotent: a crate already present in the CAS (per the prior manifest) is not
/// re-downloaded. The hermetic `zut build` then consumes the result network-free.
fn cmdFetch(cli: Cli) !void {
    const arena = cli.arena;
    const io = cli.io;
    const cwd = Io.Dir.cwd();
    // Shares the config layer with build/test: the positional is the lockfile and
    // `--jobs` is honored; other build options are accepted (e.g. from .zutrc) but
    // ignored here.
    const cfg = try config.resolve(arena, io, cwd, cli.threaded.environString("HOME") orelse "", cli.args);
    if (cfg.log_level) |name| _ = log.setLevelName(name);
    const lock_path = cfg.target orelse "Cargo.lock";

    const src = cwd.readFileAlloc(io, lock_path, arena, .unlimited) catch {
        log.err("cannot read lockfile '{s}'", .{lock_path});
        return error.NoLockfile;
    };
    const lf = crates.lock.parse(arena, src) catch |err| {
        log.err("malformed lockfile: {s}", .{@errorName(err)});
        return err;
    };

    const zut_dir = try cwd.createDirPathOpen(io, ".zut", .{});
    var cas = try Cas.open(io, zut_dir, "cas", .blake3);
    defer cas.close(io);

    // Prior manifest → reuse already-fetched Trees still present in the CAS.
    var prior = std.StringHashMapUnmanaged(zut.digest.Digest){};
    if (cwd.readFileAlloc(io, crates.fetch.manifest_path, arena, .unlimited) catch null) |ptext| {
        if (crates.fetch.parseManifest(arena, ptext) catch null) |pe| {
            for (pe) |e| try prior.put(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ e.name, e.version }), e.tree);
        }
    }

    log.out("zut fetch {s}\n", .{lock_path});
    var entries: std.ArrayListUnmanaged(crates.fetch.Entry) = .empty;
    var reused: usize = 0;

    // Split registry packages into reuse (Tree still in CAS) vs download. The
    // entry slots are filled in lockfile order; download requests carry their
    // entry index so parallel results land in the right place.
    var to_fetch: std.ArrayListUnmanaged(crates.fetch.Req) = .empty;
    var fetch_slot: std.ArrayListUnmanaged(usize) = .empty;
    for (lf.packages) |pkg| {
        if (!pkg.isRegistry()) continue; // path/workspace members build from their own BUILD
        const idx = entries.items.len;
        try entries.append(arena, .{ .name = pkg.name, .version = pkg.version, .checksum = pkg.checksum, .tree = undefined });
        const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ pkg.name, pkg.version });
        if (prior.get(key)) |t| {
            if (cas.has(io, t)) {
                entries.items[idx].tree = t;
                reused += 1;
                log.out("  reuse  {s} {s}\n", .{ pkg.name, pkg.version });
                continue;
            }
        }
        try to_fetch.append(arena, .{ .name = pkg.name, .version = pkg.version, .checksum = pkg.checksum });
        try fetch_slot.append(arena, idx);
    }

    // Download the rest in parallel; abort on the first failure.
    const jobs = cfg.jobs orelse (std.Thread.getCpuCount() catch 1);
    const outcomes = try crates.fetch.fetchMany(std.heap.page_allocator, io, cas, to_fetch.items, jobs);
    for (outcomes, fetch_slot.items) |oc, idx| switch (oc) {
        .tree => |t| entries.items[idx].tree = t,
        .err => |err| return err,
    };
    const downloaded = to_fetch.items.len;

    // Build the //crates/BUILD model. Prefer `cargo metadata` (real edition +
    // resolved features + lib/proc-macro kind); fall back to a lockfile-only model
    // (edition 2021, no features) if cargo or the host triple is unavailable.
    const models = blueprint(arena, io, cli.threaded, lf, lock_path) catch |err| blk: {
        log.out("  note: cargo metadata unavailable ({s}); using lockfile-only model\n", .{@errorName(err)});
        break :blk try lockBlueprint(arena, lf);
    };

    // Write the manifest + the generated //crates/BUILD.
    try zut_dir_writeManifest(io, cwd, arena, entries.items);
    const build_text = try crates.gen.render(arena, models);
    try cwd.createDirPath(io, "crates");
    try writeFileAtomic(io, cwd, "crates/BUILD", build_text);

    log.out(
        "  {d} crate(s): {d} fetched, {d} reused → {s} + //crates/BUILD\n",
        .{ entries.items.len, downloaded, reused, crates.fetch.manifest_path },
    );
}

/// The cargo-metadata-backed blueprint: discover the toolchain (for cargo + host
/// triple), run `cargo metadata`, parse it into generator models. Errors if cargo
/// or the host triple is missing (caller falls back to the lockfile-only model).
fn blueprint(arena: std.mem.Allocator, io: Io, threaded: *std.Io.Threaded, lf: crates.lock.Lockfile, lock_path: []const u8) ![]crates.gen.Crate {
    _ = lf;
    const tc = toolchain.discover(arena, io, .{
        .home = threaded.environString("HOME") orelse "",
        .path = threaded.environString("PATH") orelse "/usr/bin:/bin",
    });
    if (!tc.cargo.available() or tc.rust.host.len == 0) return error.NoCargoMetadata;
    const manifest = manifestForLock(lock_path);
    const json = try crates.metadata.run(arena, io, tc.cargo.exe, manifest, tc.rust.host);
    return crates.metadata.parse(arena, json);
}

/// The Cargo.toml beside a Cargo.lock path.
fn manifestForLock(lock_path: []const u8) []const u8 {
    if (std.fs.path.dirname(lock_path)) |dir|
        return std.fs.path.join(std.heap.page_allocator, &.{ dir, "Cargo.toml" }) catch "Cargo.toml";
    return "Cargo.toml";
}

/// Lockfile-only fallback model (no cargo): one crate per registry package.
fn lockBlueprint(arena: std.mem.Allocator, lf: crates.lock.Lockfile) ![]crates.gen.Crate {
    var models: std.ArrayListUnmanaged(crates.gen.Crate) = .empty;
    for (lf.packages) |pkg| {
        if (!pkg.isRegistry()) continue;
        try models.append(arena, try crateModel(arena, lf, pkg));
    }
    return models.items;
}

/// Build a generator model for a registry crate from the lockfile: edition 2021
/// (cargo metadata will refine), lib at src/lib.rs, deps wired from the lock's
/// dependency edges (resolved to their registry version, path/dev deps dropped).
fn crateModel(arena: std.mem.Allocator, lf: crates.lock.Lockfile, pkg: crates.lock.Package) !crates.gen.Crate {
    var deps: std.ArrayListUnmanaged(crates.gen.Dep) = .empty;
    for (pkg.dependencies) |entry| {
        const nv = crates.lock.depNameVersion(entry);
        const ver = if (nv.version.len > 0) nv.version else uniqueVersion(lf, nv.name) orelse continue;
        if (!isRegistryNamed(lf, nv.name, ver)) continue; // skip path/workspace deps
        try deps.append(arena, .{
            .crate_name = try rustCrateName(arena, nv.name),
            .label = try crates.gen.targetLabel(arena, nv.name, ver),
        });
    }
    return .{
        .name = pkg.name,
        .version = pkg.version,
        .crate_name = try rustCrateName(arena, pkg.name),
        .edition = "2021",
        .deps = deps.items,
    };
}

/// The single registry version of `name`, or null if absent/ambiguous.
fn uniqueVersion(lf: crates.lock.Lockfile, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (lf.packages) |p| {
        if (p.isRegistry() and std.mem.eql(u8, p.name, name)) {
            if (found != null) return null; // ambiguous; the entry should carry a version
            found = p.version;
        }
    }
    return found;
}
fn isRegistryNamed(lf: crates.lock.Lockfile, name: []const u8, version: []const u8) bool {
    for (lf.packages) |p|
        if (p.isRegistry() and std.mem.eql(u8, p.name, name) and std.mem.eql(u8, p.version, version)) return true;
    return false;
}
/// rustc crate name: crates.io name with '-' → '_'.
fn rustCrateName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, name);
    for (out) |*c| if (c.* == '-') {
        c.* = '_';
    };
    return out;
}

fn zut_dir_writeManifest(io: Io, cwd: Io.Dir, arena: std.mem.Allocator, entries: []const crates.fetch.Entry) !void {
    const text = try crates.fetch.renderManifest(arena, entries);
    try writeFileAtomic(io, cwd, crates.fetch.manifest_path, text);
}

fn writeFileAtomic(io: Io, dir: Io.Dir, path: []const u8, data: []const u8) !void {
    var atomic = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, data);
    try atomic.replace(io);
}

/// The strongest sandbox tier this host supports.
fn defaultTier() Tier {
    if (zut.sandbox_linux.nsAvailable()) return .namespace;
    if (zut.sandbox_linux.landlockAbi() != 0) return .landlock;
    return .prep;
}

/// Short banner (no args) — version + the command summaries (from the table).
fn banner() void {
    log.out("zut {s} — a hermetic, incremental build system (digest: {s}, REAPI #{d})\n\nCommands:\n", .{
        zut.version, zut.digest.Function.blake3.name(), zut.digest.Function.blake3.reapiValue(),
    });
    for (commands) |c| log.out("  {s:<7} {s}\n", .{ c.name, c.summary });
    log.out("\nRun `zut help` for details.\n", .{});
}

/// Full help — generated from the command table so it never drifts from reality.
fn usage() void {
    log.out("zut {s} — a hermetic, incremental build system\n\nCommands:\n", .{zut.version});
    for (commands) |c| log.out("  {s:<7} {s}\n", .{ c.name, c.summary });
    log.out("\n", .{});
    for (commands) |c| log.out("{s}\n\n", .{c.help});
    log.out(
        \\Defaults can live in .zutrc (cwd overrides ~/.zutrc) as `key = value`,
        \\with the same names as the flags (CLI always wins):
        \\    remote-cache = s3://my-bucket?region=eu-west-3
        \\    sandbox = namespace
        \\    jobs = 8
        \\    log-level = info
        \\
        \\The ZUT_LOG environment variable sets the initial log level too.
        \\
    , .{});
}
