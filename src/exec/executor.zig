//! The local executor (§7).
//!
//! Runs an action: materialize its Merkle input root from the CAS into a fresh
//! work directory, run the command under a sandbox, capture the declared
//! outputs back into the CAS, and return an `ActionResult`. The executor is the
//! only impure part of the system; correctness rests on the sandbox making
//! *only* the declared inputs visible.
//!
//! Sandbox tiers form a capability ladder (§7). The materialize→capture spine is
//! tier-independent; only *how the process is spawned and what filesystem it
//! sees* varies, so that — and only that — lives behind the `Sandbox` seam.
//! This file implements the **prep** tier: a private work directory with a
//! scrubbed environment and no ambient inheritance. Prep mode is **not
//! hermetic** (it cannot block reads of absolute paths from inside the child),
//! so it is a fallback, not the goal; the namespace and Landlock tiers plug into
//! the same seam.
//!
//! Contract: `execute` returns an `ActionResult` for any *exit* (including
//! non-zero — REAPI caches failures too); declared-output presence is enforced
//! only on success (exit 0). Honoring `do_not_cache`, treating signal deaths as
//! non-cacheable, and the check-cache→run→store loop are the caller's job.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const dg = @import("../core/digest.zig");
const Digest = dg.Digest;
const cas_mod = @import("../core/cas.zig");
const Cas = cas_mod.Cas;
const merkle = @import("../core/merkle.zig");
const ac = @import("../core/action_cache.zig");
const Command = ac.Command;
const ActionResult = ac.ActionResult;
const OutputFile = ac.OutputFile;
const OutputDirectory = ac.OutputDirectory;

/// Caps so a runaway action can't OOM the executor.
const max_log_bytes = 64 * 1024 * 1024; // stdout/stderr
const max_output_bytes = 1024 * 1024 * 1024; // a single output file

pub const Tier = enum { prep, namespace, landlock };

/// What a sandbox needs to spawn a process. Carries the run dir (where the
/// command executes), the work-dir name under `work_root`, and the work dir's
/// absolute path (the namespace tier needs it for `pivot_root`/bind mounts).
pub const RunSpec = struct {
    work_root: Io.Dir,
    work_name: []const u8,
    /// Absolute path of the materialized input dir (the overlay's read-only lower
    /// for the namespace tier; the cwd directly for prep/landlock).
    work_abs: []const u8,
    run_dir: Io.Dir,
    argv: []const []const u8,
    env: *std.process.Environ.Map,
    /// Namespace tier only: absolute paths of the overlay upper (writable scratch
    /// where the action's writes land) and the overlay workdir. "" elsewhere.
    upper_abs: []const u8 = "",
    ovwork_abs: []const u8 = "",
    /// 0 = no timeout.
    timeout_ns: u64,
    stdout_limit: Io.Limit,
    stderr_limit: Io.Limit,
};

/// The seam the capability ladder plugs into: spawn `spec.argv` under some
/// filesystem/process view and return the captured result (caller owns
/// stdout/stderr).
pub const Sandbox = union(Tier) {
    /// Non-hermetic: private work dir + scrubbed env, no filesystem isolation.
    prep,
    /// Linux user+mount+pid+net+ipc+uts namespaces: read-only host, an overlayfs
    /// execroot (read-only inputs + writable upper), isolated process/network.
    /// See `sandbox_linux.zig`.
    namespace,
    /// Landlock LSM: filesystem write-containment (writes only under the work
    /// dir) without userns — for hosts where namespaces are blocked.
    landlock,

    pub fn spawn(self: Sandbox, io: Io, gpa: Allocator, spec: RunSpec) !sandbox_linux.Spawned {
        return switch (self) {
            .prep => sandbox_linux.runPlain(io, gpa, spec),
            .namespace => sandbox_linux.run(io, gpa, spec),
            .landlock => sandbox_linux.runLandlock(io, gpa, spec),
        };
    }
};
const sandbox_linux = @import("sandbox_linux.zig");
pub const Usage = sandbox_linux.Usage;

pub const Executor = struct {
    gpa: Allocator,
    io: Io,
    cas: Cas,
    /// Directory under which per-action work directories are created.
    work_root: Io.Dir,
    sandbox: Sandbox = .prep,
    /// Monotonic counter for unique work-dir names, bumped atomically — so one
    /// shared Executor is safe across the parallel scheduler's worker threads.
    next_id: u64 = 0,

    pub const Error = error{
        /// A declared output path is absolute or contains `.`/`..` segments.
        InvalidOutputPath,
        /// A declared output was not produced by a successful action.
        MissingOutput,
        /// A declared output is a directory/symlink — not yet supported.
        UnsupportedOutputKind,
        /// The work-root path contains characters unsafe for overlayfs options.
        UnsafeWorkPath,
    };

    pub fn init(gpa: Allocator, io: Io, cas: Cas, work_root: Io.Dir) Executor {
        return .{ .gpa = gpa, .io = io, .cas = cas, .work_root = work_root };
    }

    /// Run `command` with `input_root_digest` as its sandboxed input tree.
    /// `timeout_ns` of 0 means no timeout. Output-path slices in the result
    /// alias `command`'s (caller-owned); the `output_files` array is allocated
    /// from `result_arena`.
    pub fn execute(
        self: *Executor,
        result_arena: Allocator,
        command: Command,
        input_root_digest: Digest,
        timeout_ns: u64,
        usage_out: ?*Usage,
    ) !ActionResult {
        // Reject traversal-unsafe declared outputs before doing any work.
        for (command.output_paths) |path| {
            if (!merkle.isValidRelPath(path)) return Error.InvalidOutputPath;
        }

        var name_buf: [32]u8 = undefined;
        const id = @atomicRmw(u64, &self.next_id, .Add, 1, .monotonic);
        const name = std.fmt.bufPrint(&name_buf, "work-{d}", .{id}) catch unreachable;

        var work = try self.work_root.createDirPathOpen(self.io, name, .{});
        defer {
            work.close(self.io);
            self.work_root.deleteTree(self.io, name) catch {};
        }

        var abs_buf: [4096]u8 = undefined;
        const work_abs = abs_buf[0..try work.realPath(self.io, &abs_buf)];

        // The materialized input dir is the action's read-only inputs. The
        // namespace tier overlays it (lower) under a writable upper so the action
        // can't mutate its inputs and outputs land in the upper; prep/landlock run
        // in `work` directly. Outputs are read from `output_dir`.
        try self.materializeDir(input_root_digest, work);

        var opened_run_dir: ?Io.Dir = null;
        defer if (opened_run_dir) |*d| d.close(self.io);
        const run_dir = if (command.working_directory.len == 0) work else blk: {
            const d = try work.openDir(self.io, command.working_directory, .{});
            opened_run_dir = d;
            break :blk d;
        };

        // Overlay dirs for the namespace tier (read-only inputs): a writable upper
        // for the action's writes and the overlay's own workdir.
        const overlay = self.sandbox == .namespace;
        var upper_abs: []const u8 = "";
        var ovwork_abs: []const u8 = "";
        var upper_buf: [4096]u8 = undefined;
        var ow_buf: [4096]u8 = undefined;
        var opened_upper: ?Io.Dir = null;
        defer if (opened_upper) |*d| d.close(self.io);
        const up_name = try std.fmt.allocPrint(self.gpa, "{s}-up", .{name});
        defer self.gpa.free(up_name);
        const ow_name = try std.fmt.allocPrint(self.gpa, "{s}-ow", .{name});
        defer self.gpa.free(ow_name);
        defer if (overlay) {
            self.work_root.deleteTree(self.io, up_name) catch {};
            self.work_root.deleteTree(self.io, ow_name) catch {};
        };
        if (overlay) {
            // overlayfs options are comma-delimited and use ':'/'\\' as separators/
            // escapes; a work-root path containing them would silently re-parse into
            // unintended layers (a hermeticity break) or fail the mount. Reject it.
            if (std.mem.indexOfAny(u8, work_abs, ",:\\") != null) return Error.UnsafeWorkPath;
            var up = try self.work_root.createDirPathOpen(self.io, up_name, .{});
            opened_upper = up;
            var ow = try self.work_root.createDirPathOpen(self.io, ow_name, .{});
            defer ow.close(self.io);
            upper_abs = upper_buf[0..try up.realPath(self.io, &upper_buf)];
            ovwork_abs = ow_buf[0..try ow.realPath(self.io, &ow_buf)];
        }
        // Outputs land in the overlay upper (namespace) or directly in run_dir.
        const output_dir = if (opened_upper) |u| u else run_dir;

        // Explicit environment only — no ambient inheritance.
        var env = std.process.Environ.Map.init(self.gpa);
        defer env.deinit();
        for (command.env) |e| try env.put(e.name, e.value);

        const res = try self.sandbox.spawn(self.io, self.gpa, .{
            .work_root = self.work_root,
            .work_name = name,
            .work_abs = work_abs,
            .run_dir = run_dir,
            .argv = command.argv,
            .env = &env,
            .upper_abs = upper_abs,
            .ovwork_abs = ovwork_abs,
            .timeout_ns = timeout_ns,
            .stdout_limit = .limited(max_log_bytes),
            .stderr_limit = .limited(max_log_bytes),
        });
        defer self.gpa.free(res.result.stdout);
        defer self.gpa.free(res.result.stderr);
        if (usage_out) |u| u.* = res.usage;

        const exit_code: i32 = switch (res.result.term) {
            .exited => |c| c,
            .signal => |s| 128 +% @as(i32, @intCast(@intFromEnum(s))),
            else => -1,
        };
        const stdout_digest = try self.cas.put(self.io, res.result.stdout);
        const stderr_digest = try self.cas.put(self.io, res.result.stderr);

        // Capture outputs. On success, every declared output must exist and be a
        // regular file (or, for output_dirs, a directory snapshotted to a Tree).
        // On failure, capture whatever exists and skip the rest — a failed action
        // still yields a result with its real exit code. (output_symlinks — REAPI
        // symlink outputs — are deferred until a rule needs them.)
        const succeeded = exit_code == 0;
        var dirs: std.ArrayListUnmanaged(OutputDirectory) = .empty;
        for (command.output_dirs) |path| {
            var od = output_dir.openDir(self.io, path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => {
                    if (succeeded) return Error.MissingOutput;
                    continue;
                },
                else => return err,
            };
            defer od.close(self.io);
            try dirs.append(result_arena, .{ .path = path, .tree_digest = try merkle.snapshotDir(self.io, self.cas, od, self.gpa) });
        }
        var files: std.ArrayListUnmanaged(OutputFile) = .empty;
        for (command.output_paths) |path| {
            const st = output_dir.statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => {
                    if (succeeded) return Error.MissingOutput;
                    continue;
                },
                else => return err,
            };
            if (st.kind != .file) {
                if (succeeded) return Error.UnsupportedOutputKind;
                continue;
            }
            const content = try output_dir.readFileAlloc(self.io, path, self.gpa, .limited(max_output_bytes));
            defer self.gpa.free(content);
            try files.append(result_arena, .{
                .path = path,
                .digest = try self.cas.put(self.io, content),
                .is_executable = isExecutable(st.permissions),
            });
        }

        // NOTE: ExecutedActionMetadata timings are left default for now; the
        // 0.16 Io.Clock API makes them non-trivial and they are unhashed — a
        // Phase-5 (tracing) concern.
        return .{
            .output_files = files.items,
            .output_directories = dirs.items,
            .exit_code = exit_code,
            .stdout_digest = stdout_digest,
            .stderr_digest = stderr_digest,
        };
    }

    /// Recursively write a Merkle `Directory` (by digest) into `dest`. Symlinks
    /// are materialized verbatim; the prep tier does not enforce that their
    /// targets stay within the work dir — target containment is the namespace
    /// tier's job (materialize after `pivot_root`).
    fn materializeDir(self: *Executor, dir_digest: Digest, dest: Io.Dir) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const bytes = try self.cas.get(self.io, a, dir_digest);
        const directory = try merkle.Directory.decode(a, bytes);

        for (directory.files) |f| {
            // TODO(perf): hardlink from the CAS instead of copying, once the
            // namespace tier makes the input tree read-only (§7).
            const content = try self.cas.get(self.io, a, f.digest);
            try dest.writeFile(self.io, .{ .sub_path = f.name, .data = content });
            if (f.is_executable) {
                try dest.setFilePermissions(self.io, f.name, .executable_file, .{});
            }
        }
        for (directory.symlinks) |s| {
            try dest.symLink(self.io, s.target, s.name, .{});
        }
        for (directory.directories) |sub| {
            try dest.createDirPath(self.io, sub.name);
            var sd = try dest.openDir(self.io, sub.name, .{});
            defer sd.close(self.io);
            try self.materializeDir(sub.digest, sd);
        }
    }
};

/// Whether a file's permissions include any execute bit (portable: false where
/// the platform has no executable bit, e.g. Windows/WASI). Shared with the rule
/// layer so the exec bit recorded here and the one hashed into the merkle tree
/// there can never drift apart (which would silently split cache keys).
pub fn isExecutable(perms: std.Io.File.Permissions) bool {
    if (!@TypeOf(perms).has_executable_bit) return false;
    return (perms.toMode() & 0o111) != 0;
}

// --- tests ---

const testing = std.testing;

const TestHarness = struct {
    tmp: testing.TmpDir,
    cas: Cas,
    work: Io.Dir,
    exe: Executor,

    fn init() !TestHarness {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const cas = try Cas.open(testing.io, tmp.dir, "cas", .blake3);
        const work = try tmp.dir.createDirPathOpen(testing.io, "work", .{});
        return .{ .tmp = tmp, .cas = cas, .work = work, .exe = undefined };
    }
    fn executor(self: *TestHarness) *Executor {
        self.exe = Executor.init(testing.allocator, testing.io, self.cas, self.work);
        return &self.exe;
    }
    fn deinit(self: *TestHarness) void {
        self.work.close(testing.io);
        self.cas.close(testing.io);
        self.tmp.cleanup();
    }
};

fn emptyInputRoot(cas: Cas) !Digest {
    var b = try merkle.Builder.init(testing.allocator);
    defer b.deinit();
    return b.build(testing.io, cas);
}

test "runs a command and captures stdout" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "printf hello" };
    const cmd = Command{ .argv = &argv };
    const result = try h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null);

    try testing.expectEqual(@as(i32, 0), result.exit_code);
    const out = try h.cas.get(testing.io, arena.allocator(), result.stdout_digest);
    try testing.expectEqualStrings("hello", out);
}

test "captures a declared output file" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "printf world > out.txt" };
    var outs = [_][]const u8{"out.txt"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    const result = try h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null);

    try testing.expectEqual(@as(usize, 1), result.output_files.len);
    try testing.expectEqualStrings("out.txt", result.output_files[0].path);
    const content = try h.cas.get(testing.io, arena.allocator(), result.output_files[0].digest);
    try testing.expectEqualStrings("world", content);
}

test "materializes inputs so the command can read them" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const in_digest = try h.cas.put(testing.io, "payload");
    var b = try merkle.Builder.init(testing.allocator);
    defer b.deinit();
    try b.addFile("in.txt", in_digest, false);
    const root = try b.build(testing.io, h.cas);

    var argv = [_][]const u8{ "/bin/sh", "-c", "cat in.txt > out.txt" };
    var outs = [_][]const u8{"out.txt"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    const result = try h.executor().execute(arena.allocator(), cmd, root, 0, null);

    const content = try h.cas.get(testing.io, arena.allocator(), result.output_files[0].digest);
    try testing.expectEqualStrings("payload", content);
}

test "preserves the executable bit on a captured output" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "printf '#!/bin/sh\\n' > s.sh; chmod +x s.sh" };
    var outs = [_][]const u8{"s.sh"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    const result = try h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null);
    try testing.expect(result.output_files[0].is_executable);
}

test "reports a non-zero exit code" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "exit 3" };
    const cmd = Command{ .argv = &argv };
    const result = try h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null);
    try testing.expectEqual(@as(i32, 3), result.exit_code);
}

test "a missing declared output is an error only on success" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // Success but missing output → error.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "true" };
        var outs = [_][]const u8{"never_written"};
        const cmd = Command{ .argv = &argv, .output_paths = &outs };
        try testing.expectError(error.MissingOutput, h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null));
    }
    // Failure with missing output → result with the real exit code, no error.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "exit 5" };
        var outs = [_][]const u8{"never_written"};
        const cmd = Command{ .argv = &argv, .output_paths = &outs };
        const result = try h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null);
        try testing.expectEqual(@as(i32, 5), result.exit_code);
        try testing.expectEqual(@as(usize, 0), result.output_files.len);
    }
}

test "rejects traversal-unsafe output paths" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const bad = [_][]const u8{ "../escape", "/etc/passwd", "a/../../b", "" };
    for (bad) |p| {
        var argv = [_][]const u8{ "/bin/sh", "-c", "true" };
        var outs = [_][]const u8{p};
        const cmd = Command{ .argv = &argv, .output_paths = &outs };
        try testing.expectError(error.InvalidOutputPath, h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null));
    }
}

test "a symlink output is not silently dereferenced" {
    var h = try TestHarness.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var argv = [_][]const u8{ "/bin/sh", "-c", "ln -s /etc/hostname link" };
    var outs = [_][]const u8{"link"};
    const cmd = Command{ .argv = &argv, .output_paths = &outs };
    try testing.expectError(error.UnsupportedOutputKind, h.executor().execute(arena.allocator(), cmd, try emptyInputRoot(h.cas), 0, null));
}
