//! Linux namespace sandbox tier (§7) — the hermetic-leaning tier of the
//! capability ladder. Runs an action inside fresh user + mount + pid + net +
//! ipc + uts namespaces:
//!   - **user ns** (current uid/gid self-mapped to root) so we can mount without
//!     privileges — survives hosts where unprivileged userns is allowed;
//!   - **mount ns**: the host `/` is bind-mounted **read-only**; the execroot is
//!     an **overlayfs** (materialized inputs as the read-only lower, a writable
//!     upper for the action's writes), then `pivot_root` makes the contained tree
//!     the root — so the action can read the toolchain, its inputs are tamper-
//!     proof, and it can only write to its overlay upper + the private `/tmp`;
//!   - **pid ns**: the command runs as PID 1 (a thin reaper relays its status);
//!   - **net ns**: no network;
//!   - **ipc/uts ns**: isolated SysV IPC and hostname.
//!
//! stdout/stderr are captured to files (not pipes) to avoid pipe-buffer
//! deadlock without a poll loop. uid/gid maps are written by the child itself
//! (the `unshare --map-root-user` trick), so no parent handshake is needed.
//!
//! Hardening done here: the host bind is made read-only **recursively**
//! (`mount_setattr AT_RECURSIVE`, ≥5.12) so submounts like `/home`, `/run`, and
//! `/dev/shm` can't be written either — not just the top mount; a fresh `/proc`
//! for the new PID namespace (host `/proc` would otherwise leak through the
//! bind); a private tmpfs `/tmp`; and `MS_NOSUID|MS_NODEV` throughout. The work
//! dir is bound onto a fixed `/tmp/exec` execroot (decoupled from the host path),
//! so a workspace under `/tmp` still works and `getcwd()`-based tool paths stay
//! valid. `timeout_ns` is enforced in the reaper (it `pidfd`/`ppoll`s the action
//! and SIGKILLs PID 1 — collapsing the namespace — on overrun), and a CLOEXEC
//! status pipe lets the parent tell a sandbox *setup* failure from the action's
//! own exit code (`error.SandboxSetupFailed` vs a real exit).
//!
//! Known limitations (tracked, deferred): full *input* hermeticity still reads
//! the toolchain from the host (it isn't a declared input yet) — recursive-ro
//! makes that read-only but not content-addressed. The toolchain must be pointed
//! at writable scratch (the work dir or tmpfs `/tmp`) for its caches via env,
//! since `$HOME` is now read-only. Also deferred: the Landlock tier's setup-status
//! pipe, bringing loopback up, seccomp, and a defensive `close_range` before exec
//! (Zig's Io opens all fds O_CLOEXEC, so there is no current fd leak).

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = @import("log");

pub const Error = error{ ForkFailed, RealPathFailed, SandboxSetupFailed } || Allocator.Error;

/// True if a raw syscall return value is an error (-errno).
fn failed(rc: usize) bool {
    return @as(isize, @bitCast(rc)) < 0;
}

/// A sandbox setup stage failed in the child: report it out-of-band on the status
/// pipe (so the parent can tell a *setup* failure from the action's own exit code)
/// and exit with the stage code. Never returns.
fn setupFail(status_fd: i32, stage: u8) noreturn {
    var b = [_]u8{stage};
    _ = linux.write(@intCast(status_fd), &b, 1);
    linux.exit(stage);
}

/// Per-action subprocess resource usage (from wait4). `cpu_ns` is user+system CPU;
/// `maxrss_kb` is peak resident set size in KiB. Rolled up over the action's whole
/// process subtree (the kernel folds a waited child's descendants into its usage).
pub const Usage = struct { cpu_ns: u64 = 0, maxrss_kb: u64 = 0, measured: bool = false };

/// A spawned action's result + its measured resource usage.
pub const Spawned = struct { result: std.process.RunResult, usage: Usage = .{} };

fn usageFrom(ru: linux.rusage) Usage {
    const ns = struct {
        fn f(t: linux.timeval) u64 {
            const sec: u64 = @intCast(@max(0, t.sec));
            const usec: u64 = @intCast(@max(0, t.usec));
            return sec * 1_000_000_000 + usec * 1_000;
        }
    }.f;
    return .{ .cpu_ns = ns(ru.utime) + ns(ru.stime), .maxrss_kb = @intCast(@max(0, ru.maxrss)), .measured = true };
}

/// Wait for `pid`, killing it if `timeout_ns` (when non-zero) elapses first.
/// Used in the reaper (where `pid` is PID 1 of the action's namespace — killing
/// it tears the whole namespace down) and the Landlock parent. Raw syscalls only
/// (safe in the forked, allocation-free child). Fills `usage` (wait4) when given.
/// Returns the wait status.
fn waitTimed(pid: i32, timeout_ns: u64, usage: ?*linux.rusage) u32 {
    if (timeout_ns > 0) {
        const pfd = linux.pidfd_open(pid, 0);
        if (!failed(pfd)) {
            var pfds = [_]linux.pollfd{.{ .fd = @intCast(pfd), .events = linux.POLL.IN, .revents = 0 }};
            var ts = linux.timespec{
                .sec = @intCast(timeout_ns / std.time.ns_per_s),
                .nsec = @intCast(timeout_ns % std.time.ns_per_s),
            };
            const pr = linux.ppoll(&pfds, 1, &ts, null);
            // Signal via the pidfd (not the raw pid) — immune to pid recycling if
            // another thread reaps `pid` concurrently (relevant once the scheduler
            // runs actions in parallel). Send before closing the pidfd.
            if (!failed(pr) and pr == 0) _ = linux.pidfd_send_signal(@intCast(pfd), .KILL, null, 0); // timed out
            _ = linux.close(@intCast(pfd));
        }
    }
    var st: u32 = 0;
    _ = linux.wait4(pid, &st, 0, usage);
    return st;
}

const unshare_flags: usize = linux.CLONE.NEWUSER | linux.CLONE.NEWNS |
    linux.CLONE.NEWPID | linux.CLONE.NEWNET | linux.CLONE.NEWIPC | linux.CLONE.NEWUTS;

// `mount_setattr(2)` for recursive read-only. The std helper is a 3-arg stub
// (missing the `attr`/`size` params the real syscall needs), so we issue the
// raw syscall5 with our own `struct mount_attr`.
const AT_RECURSIVE: usize = 0x8000;
const MOUNT_ATTR_RDONLY: u64 = 0x00000001;
const MOUNT_ATTR_NOSUID: u64 = 0x00000002;
const MOUNT_ATTR_NODEV: u64 = 0x00000004;
const MountAttr = extern struct {
    attr_set: u64,
    attr_clr: u64 = 0,
    propagation: u64 = 0,
    userns_fd: u64 = 0,
};

/// Recursively mark everything under `path` read-only (+nosuid/nodev), closing
/// the writable-submount holes (`/home`, `/run`, `/dev/shm`, …) that a single
/// top-level RDONLY remount leaves open. Best-effort: returns false on kernels
/// without `mount_setattr` (≥5.12), where the top-level remount is the floor.
fn remountRecursiveRo(path: [*:0]const u8) bool {
    const attr = MountAttr{ .attr_set = MOUNT_ATTR_RDONLY | MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV };
    const dfd: usize = @bitCast(@as(isize, linux.AT.FDCWD));
    const r = linux.syscall5(.mount_setattr, dfd, @intFromPtr(path), AT_RECURSIVE, @intFromPtr(&attr), @sizeOf(MountAttr));
    return !failed(r);
}

/// Everything the forked child needs, fully prepared in the parent (the child
/// must not allocate — it shares the forked address space but not the threaded
/// allocator's invariants).
const ChildArgs = struct {
    out_fd: i32,
    err_fd: i32,
    argv0: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    newroot: [*:0]const u8,
    /// `<newroot>/tmp` — where the writable tmpfs is mounted.
    newroot_tmp: [*:0]const u8,
    /// `<newroot>/tmp/exec` — the overlay (execroot) mount point.
    newroot_exec: [*:0]const u8,
    /// overlayfs options: `lowerdir=<inputs>,upperdir=<scratch>,workdir=<ovwork>`
    /// — inputs are the read-only lower, the action's writes go to the upper.
    overlay_opts: [*:0]const u8,
    uid_map: []const u8,
    gid_map: []const u8,
    /// Write end of the setup-status pipe (CLOEXEC: auto-closed on a successful
    /// execve, so the parent reads EOF; written-to with a stage code on failure).
    status_fd: i32,
    /// Kill the action after this many ns (0 = no limit). Enforced in the reaper.
    timeout_ns: u64,
};

/// The work dir's fixed path *inside* the sandbox. Decoupling the action's cwd
/// from the host work-dir path keeps tools that build absolute paths from
/// `getcwd()` (e.g. rustc's temp dirs) working regardless of where the workspace
/// lives — including under `/tmp`, which we shadow with a private tmpfs.
const exec_path: [*:0]const u8 = "/tmp/exec";

pub fn run(io: Io, gpa: Allocator, spec: anytype) !Spawned {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Capture files + the new-root mount point, all under work_root.
    const name_root = try std.fmt.allocPrint(arena, "{s}-root", .{spec.work_name});
    const out_name = try std.fmt.allocPrint(arena, "{s}.out", .{spec.work_name});
    const err_name = try std.fmt.allocPrint(arena, "{s}.err", .{spec.work_name});
    try spec.work_root.createDirPath(io, name_root);
    defer spec.work_root.deleteTree(io, name_root) catch {};

    var out_file = try spec.work_root.createFile(io, out_name, .{});
    // Close out_file if the second createFile fails (covers the gap before the
    // combined defer below is registered — no double-close on the happy path).
    var err_file = spec.work_root.createFile(io, err_name, .{}) catch |e| {
        out_file.close(io);
        return e;
    };
    defer {
        out_file.close(io);
        err_file.close(io);
        spec.work_root.deleteFile(io, out_name) catch {};
        spec.work_root.deleteFile(io, err_name) catch {};
    }

    // Prepare C strings / paths.
    const argv = try arena.allocSentinel(?[*:0]const u8, spec.argv.len, null);
    for (spec.argv, 0..) |a, i| argv[i] = (try arena.dupeZ(u8, a)).ptr;

    var env_count: usize = 0;
    var it = spec.env.iterator();
    while (it.next()) |_| env_count += 1;
    const envp = try arena.allocSentinel(?[*:0]const u8, env_count, null);
    it = spec.env.iterator();
    var ei: usize = 0;
    while (it.next()) |kv| : (ei += 1) {
        envp[ei] = (try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }, 0)).ptr;
    }

    const newroot_s = try std.fmt.allocPrint(arena, "{s}-root", .{spec.work_abs});
    const args = ChildArgs{
        .out_fd = @intCast(out_file.handle),
        .err_fd = @intCast(err_file.handle),
        .argv0 = argv[0].?,
        .argv = argv.ptr,
        .envp = envp.ptr,
        .newroot = try arena.dupeZ(u8, newroot_s),
        .newroot_tmp = try std.fmt.allocPrintSentinel(arena, "{s}/tmp", .{newroot_s}, 0),
        .newroot_exec = try std.fmt.allocPrintSentinel(arena, "{s}/tmp/exec", .{newroot_s}, 0),
        .overlay_opts = try std.fmt.allocPrintSentinel(arena, "lowerdir={s},upperdir={s},workdir={s}", .{ spec.work_abs, spec.upper_abs, spec.ovwork_abs }, 0),
        .uid_map = try std.fmt.allocPrint(arena, "0 {d} 1\n", .{linux.getuid()}),
        .gid_map = try std.fmt.allocPrint(arena, "0 {d} 1\n", .{linux.getgid()}),
        .status_fd = undefined, // set below, after the pipe exists
        .timeout_ns = spec.timeout_ns,
    };

    // A CLOEXEC pipe to distinguish a sandbox *setup* failure (the child writes a
    // stage byte, then exits) from the action's own exit code (a successful
    // execve closes the write end via CLOEXEC, so the parent reads EOF).
    var status_fds: [2]i32 = undefined;
    if (failed(linux.pipe2(&status_fds, .{ .CLOEXEC = true }))) return error.SandboxSetupFailed;
    var mut_args = args;
    mut_args.status_fd = status_fds[1];

    const child_pid = linux.fork();
    if (failed(child_pid)) {
        _ = linux.close(@intCast(status_fds[0]));
        _ = linux.close(@intCast(status_fds[1]));
        return error.ForkFailed;
    }
    if (child_pid == 0) childMain(&mut_args); // noreturn

    // Parent: drop our write end (so the read sees EOF once the child's ends are
    // gone), reap, then check whether setup failed.
    _ = linux.close(@intCast(status_fds[1]));
    var status: u32 = 0;
    var ru: linux.rusage = std.mem.zeroes(linux.rusage);
    _ = linux.wait4(@intCast(child_pid), &status, 0, &ru);
    var stage: [1]u8 = undefined;
    const got = linux.read(@intCast(status_fds[0]), &stage, 1);
    _ = linux.close(@intCast(status_fds[0]));
    if (!failed(got) and got == 1) return error.SandboxSetupFailed;

    // (out_file/err_file are closed + deleted by the defer above; the child
    // wrote through its own dup'd fds, so the bytes are already on disk.)
    const exit_code: u8 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 128 +% @as(u8, @intCast(status & 0x7f));

    const stdout = try spec.work_root.readFileAlloc(io, out_name, gpa, spec.stdout_limit);
    errdefer gpa.free(stdout);
    const stderr = try spec.work_root.readFileAlloc(io, err_name, gpa, spec.stderr_limit);

    return .{ .result = .{ .term = .{ .exited = exit_code }, .stdout = stdout, .stderr = stderr }, .usage = usageFrom(ru) };
}

// === Landlock tier ===
//
// For hosts where unprivileged userns is blocked, Landlock (kernel 5.13+)
// restricts filesystem access for the current process and its children without
// any privilege. We *handle* (restrict) the write-ish access rights and *allow*
// them only under the work dir — so the action can read/execute anywhere (like
// the namespace tier today) but can only write inside its work dir. No process
// or network isolation (Landlock is filesystem-only); no mounts needed.
//
// Handled write rights are masked to the kernel's Landlock ABI (incl. TRUNCATE
// and REFER where supported, so an action can't zero or reparent host files).
// Writable paths: the work dir plus specific device leaves (/dev/null, …).
// Limitations (tracked): a toolchain needing `/tmp` or `$HOME/.cache` writable
// would need those allowed too; IOCTL_DEV is not yet handled; reads are
// unrestricted (write-containment, not input-hermeticity); no process/network
// isolation (Landlock is filesystem-only).

/// ABI-1 write-ish access rights (all present since the first Landlock release).
const fs_write_rights_v1: u64 =
    (1 << 1) | // WRITE_FILE
    (1 << 4) | // REMOVE_DIR
    (1 << 5) | // REMOVE_FILE
    (1 << 6) | // MAKE_CHAR
    (1 << 7) | // MAKE_DIR
    (1 << 8) | // MAKE_REG
    (1 << 9) | // MAKE_SOCK
    (1 << 10) | // MAKE_FIFO
    (1 << 11) | // MAKE_BLOCK
    (1 << 12); // MAKE_SYM
const FS_REFER: u64 = 1 << 13; // ABI 2 (cross-dir link/rename)
const FS_TRUNCATE: u64 = 1 << 14; // ABI 3 (truncate — else any host file can be zeroed)

/// Write-ish rights supported by the running ABI. Masking off bits the kernel
/// doesn't know avoids `EINVAL` from `landlock_create_ruleset` on older kernels;
/// handling the bits it *does* know (esp. TRUNCATE) closes containment holes.
fn handledWriteRights(abi: u32) u64 {
    var r = fs_write_rights_v1;
    if (abi >= 2) r |= FS_REFER;
    if (abi >= 3) r |= FS_TRUNCATE;
    return r;
}

const LANDLOCK_CREATE_RULESET_VERSION: usize = 1;
const LANDLOCK_RULE_PATH_BENEATH: usize = 1;

/// Device-node leaves made writable in addition to the work dir, so common
/// commands work (`/dev/null` etc.) without opening all of `/dev`.
const dev_leaves = [_][*:0]const u8{ "/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom", "/dev/tty" };

const RulesetAttr = extern struct { handled_access_fs: u64 };
const PathBeneathAttr = extern struct { allowed_access: u64, parent_fd: i32 };
comptime {
    // The kernel reads a fixed packed sizeof == 12; our extern struct is 16 but
    // its first 12 bytes must match the packed layout. Enforce, don't hope.
    std.debug.assert(@offsetOf(PathBeneathAttr, "allowed_access") == 0);
    std.debug.assert(@offsetOf(PathBeneathAttr, "parent_fd") == 8);
}

/// Landlock ABI version supported by the kernel, or 0 if unavailable.
pub fn landlockAbi() u32 {
    const v = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (failed(v)) return 0;
    return @intCast(v);
}

const LandlockArgs = struct {
    out_fd: i32,
    err_fd: i32,
    argv0: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    workdir: [*:0]const u8,
    handled_fs: u64,
};

pub fn runLandlock(io: Io, gpa: Allocator, spec: anytype) !Spawned {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out_name = try std.fmt.allocPrint(arena, "{s}.out", .{spec.work_name});
    const err_name = try std.fmt.allocPrint(arena, "{s}.err", .{spec.work_name});
    var out_file = try spec.work_root.createFile(io, out_name, .{});
    var err_file = spec.work_root.createFile(io, err_name, .{}) catch |e| {
        out_file.close(io);
        return e;
    };
    defer {
        out_file.close(io);
        err_file.close(io);
        spec.work_root.deleteFile(io, out_name) catch {};
        spec.work_root.deleteFile(io, err_name) catch {};
    }

    const argv = try arena.allocSentinel(?[*:0]const u8, spec.argv.len, null);
    for (spec.argv, 0..) |a, i| argv[i] = (try arena.dupeZ(u8, a)).ptr;
    var env_count: usize = 0;
    var it = spec.env.iterator();
    while (it.next()) |_| env_count += 1;
    const envp = try arena.allocSentinel(?[*:0]const u8, env_count, null);
    it = spec.env.iterator();
    var ei: usize = 0;
    while (it.next()) |kv| : (ei += 1) {
        envp[ei] = (try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }, 0)).ptr;
    }

    const args = LandlockArgs{
        .out_fd = @intCast(out_file.handle),
        .err_fd = @intCast(err_file.handle),
        .argv0 = argv[0].?,
        .argv = argv.ptr,
        .envp = envp.ptr,
        .workdir = try arena.dupeZ(u8, spec.work_abs),
        .handled_fs = handledWriteRights(landlockAbi()),
    };

    const pid = linux.fork();
    if (failed(pid)) return error.ForkFailed;
    if (pid == 0) childMainLandlock(&args); // noreturn

    // Enforce the timeout (kill the action if it overruns). The Landlock tier has
    // no setup-status pipe yet — its setup is much smaller (no mounts) — so a
    // setup-stage exit (101–106) still surfaces as an exit code for now.
    var ru: linux.rusage = std.mem.zeroes(linux.rusage);
    const status = waitTimed(@intCast(pid), spec.timeout_ns, &ru);
    const exit_code: u8 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 128 +% @as(u8, @intCast(status & 0x7f));

    const stdout = try spec.work_root.readFileAlloc(io, out_name, gpa, spec.stdout_limit);
    errdefer gpa.free(stdout);
    const stderr = try spec.work_root.readFileAlloc(io, err_name, gpa, spec.stderr_limit);
    return .{ .result = .{ .term = .{ .exited = exit_code }, .stdout = stdout, .stderr = stderr }, .usage = usageFrom(ru) };
}

const PlainArgs = struct {
    out_fd: i32,
    err_fd: i32,
    argv0: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    workdir: [*:0]const u8,
};

fn childMainPlain(args: *const PlainArgs) noreturn {
    _ = linux.dup3(args.out_fd, 1, 0);
    _ = linux.dup3(args.err_fd, 2, 0);
    if (failed(linux.chdir(args.workdir))) linux.exit(105);
    _ = linux.execve(args.argv0, args.argv, args.envp);
    linux.exit(106);
}

/// The `prep` tier: no isolation — just fork + exec in the work dir, capturing
/// stdout/stderr to files (same machinery as the Landlock tier, minus the
/// ruleset) and reaping with wait4 so per-action CPU/RSS is measured here too.
pub fn runPlain(io: Io, gpa: Allocator, spec: anytype) !Spawned {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out_name = try std.fmt.allocPrint(arena, "{s}.out", .{spec.work_name});
    const err_name = try std.fmt.allocPrint(arena, "{s}.err", .{spec.work_name});
    var out_file = try spec.work_root.createFile(io, out_name, .{});
    var err_file = spec.work_root.createFile(io, err_name, .{}) catch |e| {
        out_file.close(io);
        return e;
    };
    defer {
        out_file.close(io);
        err_file.close(io);
        spec.work_root.deleteFile(io, out_name) catch {};
        spec.work_root.deleteFile(io, err_name) catch {};
    }

    const argv = try arena.allocSentinel(?[*:0]const u8, spec.argv.len, null);
    for (spec.argv, 0..) |a, i| argv[i] = (try arena.dupeZ(u8, a)).ptr;
    var env_count: usize = 0;
    var it = spec.env.iterator();
    while (it.next()) |_| env_count += 1;
    const envp = try arena.allocSentinel(?[*:0]const u8, env_count, null);
    it = spec.env.iterator();
    var ei: usize = 0;
    while (it.next()) |kv| : (ei += 1) {
        envp[ei] = (try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* }, 0)).ptr;
    }

    const args = PlainArgs{
        .out_fd = @intCast(out_file.handle),
        .err_fd = @intCast(err_file.handle),
        .argv0 = argv[0].?,
        .argv = argv.ptr,
        .envp = envp.ptr,
        .workdir = try arena.dupeZ(u8, spec.work_abs),
    };

    const pid = linux.fork();
    if (failed(pid)) return error.ForkFailed;
    if (pid == 0) childMainPlain(&args); // noreturn

    var ru: linux.rusage = std.mem.zeroes(linux.rusage);
    const status = waitTimed(@intCast(pid), spec.timeout_ns, &ru);
    const exit_code: u8 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 128 +% @as(u8, @intCast(status & 0x7f));

    const stdout = try spec.work_root.readFileAlloc(io, out_name, gpa, spec.stdout_limit);
    errdefer gpa.free(stdout);
    const stderr = try spec.work_root.readFileAlloc(io, err_name, gpa, spec.stderr_limit);
    return .{ .result = .{ .term = .{ .exited = exit_code }, .stdout = stdout, .stderr = stderr }, .usage = usageFrom(ru) };
}

/// Allow `rights` beneath `path` (works for a directory or a single file —
/// O_PATH without O_DIRECTORY). Returns false on failure.
fn landlockAllow(ruleset_fd: i32, path: [*:0]const u8, rights: u64) bool {
    const pf = linux.openat(linux.AT.FDCWD, path, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (failed(pf)) return false;
    const pb = PathBeneathAttr{ .allowed_access = rights, .parent_fd = @intCast(pf) };
    const r = linux.syscall4(.landlock_add_rule, @intCast(ruleset_fd), LANDLOCK_RULE_PATH_BENEATH, @intFromPtr(&pb), 0);
    _ = linux.close(@intCast(pf));
    return !failed(r);
}

fn childMainLandlock(args: *const LandlockArgs) noreturn {
    _ = linux.dup3(args.out_fd, 1, 0);
    _ = linux.dup3(args.err_fd, 2, 0);

    const attr = RulesetAttr{ .handled_access_fs = args.handled_fs };
    const rs = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), @sizeOf(RulesetAttr), 0);
    if (failed(rs)) linux.exit(101);
    const rs_fd: i32 = @intCast(rs);

    if (!landlockAllow(rs_fd, args.workdir, args.handled_fs)) linux.exit(102);
    // Specific device leaves only — not all of /dev (avoids device tampering).
    // A rule on a *file* may only carry file-applicable rights (the kernel
    // rejects dir-only rights like MAKE_DIR on a non-directory).
    const dev_file_rights = args.handled_fs & ((1 << 1) | FS_TRUNCATE); // WRITE_FILE | TRUNCATE
    inline for (dev_leaves) |leaf| _ = landlockAllow(rs_fd, leaf, dev_file_rights);

    // restrict_self requires no_new_privs.
    if (failed(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0))) linux.exit(103);
    if (failed(linux.syscall2(.landlock_restrict_self, @intCast(rs_fd), 0))) linux.exit(104);
    _ = linux.close(rs_fd);

    if (failed(linux.chdir(args.workdir))) linux.exit(105);
    _ = linux.execve(args.argv0, args.argv, args.envp);
    linux.exit(106);
}

/// Write `data` to a `/proc/self/*` control file. Returns false on failure.
fn writeProc(path: [*:0]const u8, data: []const u8) bool {
    const fd = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY }, 0);
    if (failed(fd)) return false;
    const w = linux.write(@intCast(fd), data.ptr, data.len);
    _ = linux.close(@intCast(fd));
    return !failed(w);
}

/// Runs in the forked child. Sets up namespaces + a contained filesystem and
/// execs the command. On any failure it `_exit`s with a per-stage code (1xx) so
/// a failing setup is diagnosable from the parent's exit status. Never returns.
fn childMain(args: *const ChildArgs) noreturn {
    _ = linux.dup3(args.out_fd, 1, 0);
    _ = linux.dup3(args.err_fd, 2, 0);

    const sfd = args.status_fd;
    if (failed(linux.unshare(unshare_flags))) setupFail(sfd, 101);

    // Self-map current uid/gid to root inside the new user ns. setgroups must be
    // denied before gid_map for an unprivileged mapping.
    _ = writeProc("/proc/self/setgroups", "deny");
    if (!writeProc("/proc/self/gid_map", args.gid_map)) setupFail(sfd, 102);
    if (!writeProc("/proc/self/uid_map", args.uid_map)) setupFail(sfd, 102);

    // Fork so the grandchild is PID 1 of the new PID namespace; this process
    // becomes a thin reaper relaying the grandchild's status (and enforcing the
    // timeout — killing PID 1 collapses the whole namespace).
    const gc = linux.fork();
    if (failed(gc)) setupFail(sfd, 103);
    if (gc != 0) {
        // Reaper: the parent's wait4 of this reaper rolls up the grandchild's
        // usage, so we don't need it here.
        const st = waitTimed(@intCast(gc), args.timeout_ns, null);
        const code: u8 = if (st & 0x7f == 0) @intCast((st >> 8) & 0xff) else 128 +% @as(u8, @intCast(st & 0x7f));
        linux.exit(code);
    }

    // --- grandchild (PID 1): build a contained root ---
    const MS = linux.MS;
    // Make mount changes private to this namespace.
    if (failed(linux.mount(null, "/", null, MS.REC | MS.PRIVATE, 0))) setupFail(sfd, 110);
    // Mirror the host root at newroot, then remount it read-only. The top-level
    // REMOUNT is the floor (always works); mount_setattr extends read-only
    // *recursively* to the host's submounts (/home, /run, /dev/shm, …) so the
    // action genuinely cannot write anywhere on the host — true write-hermeticity.
    if (failed(linux.mount("/", args.newroot, null, MS.BIND | MS.REC, 0))) setupFail(sfd, 111);
    if (failed(linux.mount(null, args.newroot, null, MS.REMOUNT | MS.BIND | MS.RDONLY | MS.NOSUID | MS.NODEV, 0))) setupFail(sfd, 112);
    _ = remountRecursiveRo(args.newroot);
    // A private writable tmpfs over <newroot>/tmp (the host /tmp is now read-only
    // like the rest of the host, so tools that need /tmp — rustc temp dirs, the
    // zig cache — get fresh scratch here). The work dir is bound read-write onto a
    // fixed path *on that tmpfs* (<newroot>/tmp/exec): mounting + binding before
    // pivot, while host paths still resolve, means the bind source works even when
    // the work dir lives under /tmp. The action's cwd is the stable /tmp/exec, so
    // getcwd()-based absolute paths stay valid.
    if (failed(linux.mount("tmpfs", args.newroot_tmp, "tmpfs", MS.NOSUID | MS.NODEV, 0))) setupFail(sfd, 118);
    if (failed(linux.mkdirat(linux.AT.FDCWD, args.newroot_exec, 0o700))) setupFail(sfd, 122);
    // The execroot is an overlay: read-only inputs (lower) + writable scratch
    // (upper). lower/upper/workdir are original-host paths — still resolvable and
    // (for the upper) writable here, since recursive-ro only marked `newroot`.
    if (failed(linux.mount("overlay", args.newroot_exec, "overlay", 0, @intFromPtr(args.overlay_opts)))) setupFail(sfd, 123);
    // pivot_root(".", ".") + detach the old root (the runc idiom).
    if (failed(linux.chdir(args.newroot))) setupFail(sfd, 114);
    if (failed(linux.pivot_root(".", "."))) setupFail(sfd, 115);
    if (failed(linux.umount2(".", linux.MNT.DETACH))) setupFail(sfd, 116);
    // Fresh /proc for the new PID namespace (else host /proc leaks through bind).
    if (failed(linux.mount("proc", "/proc", "proc", MS.NOSUID | MS.NODEV | MS.NOEXEC, 0))) setupFail(sfd, 117);
    if (failed(linux.chdir(exec_path))) setupFail(sfd, 119);

    // execve replaces this single-threaded child; linux.exit below is the
    // thread-exit syscall, which terminates the (single-threaded) process.
    _ = linux.execve(args.argv0, args.argv, args.envp);
    setupFail(sfd, 120); // exec itself failed — also a setup failure, not the action
}

// --- smoketests ---
//
// These can't run as in-process `test` blocks: a raw `fork()` inside Zig's
// multithreaded `--listen` test harness re-enters the runner and aborts. So the
// namespace tier is exercised by a dedicated single-process executable
// (`sandbox_smoketest.zig`, wired into `zig build test`) calling `runSmoketests`.

const Digest = @import("../core/digest.zig").Digest;
const Cas = @import("../core/cas.zig").Cas;
const merkle = @import("../core/merkle.zig");
const Command = @import("../core/action_cache.zig").Command;
const Executor = @import("executor.zig").Executor;

/// userns may be administratively disabled; callers skip if this is false.
pub fn nsAvailable() bool {
    const pid = linux.fork();
    if (failed(pid)) return false;
    if (pid == 0) {
        if (failed(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS))) linux.exit(1);
        linux.exit(0);
    }
    var st: u32 = 0;
    _ = linux.waitpid(@intCast(pid), &st, 0);
    return (st & 0x7f) == 0 and ((st >> 8) & 0xff) == 0;
}

pub const SmoketestError = error{
    PidNamespaceFailed,
    WorkDirNotWritable,
    HostNotReadOnly,
    SubmountNotReadOnly,
    InputNotMaterialized,
    ProcNamespaceStale,
    TimeoutNotEnforced,
    OverlayCopyUpFailed,
    InputCorrupted,
} || anyerror;

/// Exercise the namespace tier end to end in a clean process. Returns an error
/// on the first failed assertion; a no-op (prints SKIP) if userns is disabled.
pub fn runSmoketests(gpa: Allocator, io: Io) !void {
    if (!nsAvailable()) {
        log.out("sandbox smoketest: unprivileged userns unavailable — SKIP\n", .{});
        return;
    }

    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, ".zig-cache/sandbox-smoke") catch {};
    var dir = try cwd.createDirPathOpen(io, ".zig-cache/sandbox-smoke", .{});
    defer {
        dir.close(io);
        cwd.deleteTree(io, ".zig-cache/sandbox-smoke") catch {};
    }
    var cas = try Cas.open(io, dir, "cas", .blake3);
    defer cas.close(io);
    var work = try dir.createDirPathOpen(io, "work", .{});
    defer work.close(io);
    var exe = Executor.init(gpa, io, cas, work);
    exe.sandbox = .namespace;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const empty = blk: {
        var b = try merkle.Builder.init(gpa);
        defer b.deinit();
        break :blk try b.build(io, cas);
    };

    // 1. The command is PID 1 in its own PID namespace. This first run also
    // probes whether the environment can actually set the sandbox up: some hosts
    // (restricted CI runners, nested containers, AppArmor `restrict_unprivileged
    // _userns`) let us create a user namespace — so `nsAvailable()` is true — but
    // then deny the mounts/pivot_root the tier needs. That surfaces as
    // `SandboxSetupFailed`; treat it as SKIP, not a test failure (it's an
    // environment capability gap, not a zut bug — the tier still runs wherever it
    // genuinely can).
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "echo $$" };
        const r = exe.execute(a, .{ .argv = &argv }, empty, 0, null) catch |err| switch (err) {
            error.SandboxSetupFailed => {
                log.out("sandbox smoketest: namespace setup unavailable in this environment — SKIP\n", .{});
                return;
            },
            else => return err,
        };
        const out = try cas.get(io, a, r.stdout_digest);
        if (!std.mem.eql(u8, out, "1\n")) return error.PidNamespaceFailed;
    }
    // 2. The work dir is writable and the output is captured.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "echo ok > out.txt" };
        var outs = [_][]const u8{"out.txt"};
        const r = try exe.execute(a, .{ .argv = &argv, .output_paths = &outs }, empty, 0, null);
        if (r.exit_code != 0) return error.WorkDirNotWritable;
        const content = try cas.get(io, a, r.output_files[0].digest);
        if (!std.mem.eql(u8, content, "ok\n")) return error.WorkDirNotWritable;
    }
    // 3. The host filesystem is read-only (write to /etc fails).
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "echo x > /etc/zut_should_fail" };
        const r = try exe.execute(a, .{ .argv = &argv }, empty, 0, null);
        if (r.exit_code == 0) return error.HostNotReadOnly;
    }
    // 3b. Recursive read-only: a host *submount* (/dev/shm is a separate tmpfs on
    //     virtually every Linux host) is not writable either. A single top-level
    //     RDONLY remount would leave this writable — this guards the regression.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "echo x > /dev/shm/zut_should_fail" };
        const r = try exe.execute(a, .{ .argv = &argv }, empty, 0, null);
        if (r.exit_code == 0) return error.SubmountNotReadOnly;
    }
    // 4. /proc reflects the new PID namespace (fresh procfs, not the host's).
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "cut -d' ' -f1 /proc/self/stat" };
        const r = try exe.execute(a, .{ .argv = &argv }, empty, 0, null);
        const out = try cas.get(io, a, r.stdout_digest);
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, out, "\n"), "1")) return error.ProcNamespaceStale;
    }
    // 5. Declared inputs are materialized and readable inside the sandbox.
    {
        const in = try cas.put(io, "sealed");
        var b = try merkle.Builder.init(gpa);
        defer b.deinit();
        try b.addFile("in.txt", in, false);
        const root = try b.build(io, cas);
        var argv = [_][]const u8{ "/bin/sh", "-c", "cat in.txt > out.txt" };
        var outs = [_][]const u8{"out.txt"};
        const r = try exe.execute(a, .{ .argv = &argv, .output_paths = &outs }, root, 0, null);
        const content = try cas.get(io, a, r.output_files[0].digest);
        if (!std.mem.eql(u8, content, "sealed")) return error.InputNotMaterialized;
    }

    // 6. timeout_ns kills a runaway action (PID-1 SIGKILL collapses the namespace).
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "sleep 30" };
        const r = try exe.execute(a, .{ .argv = &argv }, empty, 100 * std.time.ns_per_ms, null);
        if (r.exit_code == 0) return error.TimeoutNotEnforced;
    }
    // 7. Read-only inputs (overlay): an action may rewrite an input *in its own
    //    view* (copy-up to the writable upper) without error, and the change is
    //    contained — a later action re-reading the same declared input still sees
    //    the original (the materialized lower / the CAS were never mutated).
    {
        const in = try cas.put(io, "original");
        var b = try merkle.Builder.init(gpa);
        defer b.deinit();
        try b.addFile("in.txt", in, false);
        const root = try b.build(io, cas);
        var outs = [_][]const u8{"out.txt"};
        var a1 = [_][]const u8{ "/bin/sh", "-c", "printf CLOBBERED > in.txt; cat in.txt > out.txt" };
        const r1 = try exe.execute(a, .{ .argv = &a1, .output_paths = &outs }, root, 0, null);
        if (!std.mem.eql(u8, try cas.get(io, a, r1.output_files[0].digest), "CLOBBERED")) return error.OverlayCopyUpFailed;
        var a2 = [_][]const u8{ "/bin/sh", "-c", "cat in.txt > out.txt" };
        const r2 = try exe.execute(a, .{ .argv = &a2, .output_paths = &outs }, root, 0, null);
        if (!std.mem.eql(u8, try cas.get(io, a, r2.output_files[0].digest), "original")) return error.InputCorrupted;
    }

    log.out("sandbox smoketest: namespace tier OK (PID-ns, ro-host, ro-inputs+overlay, timeout)\n", .{});
}

/// Exercise the Landlock tier in a clean process. No-op (SKIP) if Landlock is
/// unavailable on this kernel.
pub fn runLandlockSmoketests(gpa: Allocator, io: Io) !void {
    if (landlockAbi() == 0) {
        log.out("landlock smoketest: Landlock unavailable — SKIP\n", .{});
        return;
    }

    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, ".zig-cache/landlock-smoke") catch {};
    var dir = try cwd.createDirPathOpen(io, ".zig-cache/landlock-smoke", .{});
    defer {
        dir.close(io);
        cwd.deleteTree(io, ".zig-cache/landlock-smoke") catch {};
    }
    var cas = try Cas.open(io, dir, "cas", .blake3);
    defer cas.close(io);
    var work = try dir.createDirPathOpen(io, "work", .{});
    defer work.close(io);
    var exe = Executor.init(gpa, io, cas, work);
    exe.sandbox = .landlock;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const empty = blk: {
        var b = try merkle.Builder.init(gpa);
        defer b.deinit();
        break :blk try b.build(io, cas);
    };

    // 1. Writing inside the work dir is allowed and captured. As in the namespace
    // smoketest, this first run probes for environments that report Landlock
    // available but can't actually set it up — treat a setup failure as SKIP.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "echo ok > out.txt" };
        var outs = [_][]const u8{"out.txt"};
        const r = exe.execute(a, .{ .argv = &argv, .output_paths = &outs }, empty, 0, null) catch |err| switch (err) {
            error.SandboxSetupFailed => {
                log.out("landlock smoketest: setup unavailable in this environment — SKIP\n", .{});
                return;
            },
            else => return err,
        };
        if (r.exit_code != 0) return error.WorkDirNotWritable;
        const content = try cas.get(io, a, r.output_files[0].digest);
        if (!std.mem.eql(u8, content, "ok\n")) return error.WorkDirNotWritable;
    }
    // 2. Writing outside the work dir is denied by Landlock.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "echo x > /tmp/zut_landlock_should_fail" };
        const r = try exe.execute(a, .{ .argv = &argv }, empty, 0, null);
        if (r.exit_code == 0) return error.HostNotReadOnly;
    }
    // 3. Reads outside the work dir remain allowed (Landlock handles writes only).
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "cat /etc/hostname > /dev/null" };
        const r = try exe.execute(a, .{ .argv = &argv }, empty, 0, null);
        if (r.exit_code != 0) return error.InputNotMaterialized; // read unexpectedly blocked
    }

    log.out("landlock smoketest: tier OK (ABI {d}: rw-workdir, writes-elsewhere-denied, reads-allowed)\n", .{landlockAbi()});
}
