const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Standalone cloud SDKs — their own modules so the boundary is compiler-
    // enforced (they can't reach into zut) and they can later be extracted to
    // their own packages. zut depends on them; never the reverse.
    const aws = b.addModule("aws", .{ .root_source_file = b.path("src/aws/aws.zig"), .target = target });
    const gcs = b.addModule("gcs", .{ .root_source_file = b.path("src/gcs/gcs.zig"), .target = target });

    // The leveled logger is its own module too: depends on nothing (just std), so
    // any layer imports it as `@import("log")` — no `../log.zig` reaching across
    // directories. One module instance → one process-global threshold.
    const log = b.addModule("log", .{ .root_source_file = b.path("src/log.zig"), .target = target });

    // The zut core library: everything the engine is built from. Exposed as an
    // importable module so the CLI (and, later, tests/tools) can consume it.
    const mod = b.addModule("zut", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "aws", .module = aws },
            .{ .name = "gcs", .module = gcs },
            .{ .name = "log", .module = log },
        },
    });

    // The `zut` CLI (its own module so its tests — config.zig etc. — can run).
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zut", .module = mod }},
    });
    const exe = b.addExecutable(.{
        .name = "zut",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // `zig build run [-- args...]`
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the zut CLI");
    run_step.dependOn(&run_cmd.step);

    // The namespace-sandbox smoketest: a standalone process (the sandbox forks,
    // which can't run inside the in-process test harness).
    const smoketest = b.addExecutable(.{
        .name = "sandbox-smoketest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exec/sandbox_smoketest.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zut", .module = mod }},
        }),
    });
    const run_smoketest = b.addRunArtifact(smoketest);
    const sandbox_step = b.step("test-sandbox", "Run the namespace-sandbox smoketest");
    sandbox_step.dependOn(&run_smoketest.step);

    // `zig build test` — unit tests plus the sandbox smoketest.
    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_smoketest.step);
    // The cloud SDK modules are independent — test them on their own.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = aws })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gcs })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = log })).step);
    // The CLI module's tests (config.zig: flag/.zutrc layering).
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe_mod })).step);
}
