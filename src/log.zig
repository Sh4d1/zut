//! zut's internal leveled logger.
//!
//! Two channels, both to stderr (stdout is reserved for machine-readable output):
//!
//!   - `out(fmt, args)` — the command's *product* (the build report, help, the
//!     fetch summary). Always printed, no level, no prefix; a verbatim drop-in for
//!     what used to be `std.debug.print`.
//!   - `err/warn/info/debug/trace(fmt, args)` — diagnostics, gated by a global
//!     threshold and tagged (`error: `, `warning: `, …). A trailing newline is
//!     added for you.
//!
//! The threshold defaults to `.info` (errors, warnings, and info show; debug and
//! trace are hidden). Raise it with `--log-level=debug|trace` / `verbose = true`
//! in `.zutrc`, or the `ZUT_LOG` environment variable; `off` silences everything.
//!
//! Color is decided per write from the locked stderr's terminal mode, so it
//! honors `NO_COLOR`, a non-tty, and redirection automatically — no global flag.
//! Locking goes through `std.debug`'s stderr lock so log lines never interleave
//! with a panic/stack trace.

const std = @import("std");

pub const Level = enum(u8) {
    err = 0,
    warn = 1,
    info = 2,
    debug = 3,
    trace = 4,

    /// The tag printed before the message (empty for none).
    fn tag(self: Level) []const u8 {
        return switch (self) {
            .err => "error: ",
            .warn => "warning: ",
            .info => "info: ",
            .debug => "debug: ",
            .trace => "trace: ",
        };
    }

    /// ANSI SGR for the tag, applied only when stderr is a color terminal.
    fn ansi(self: Level) []const u8 {
        return switch (self) {
            .err => "\x1b[1;31m", // bold red
            .warn => "\x1b[1;33m", // bold yellow
            .info => "\x1b[36m", // cyan
            .debug, .trace => "\x1b[2m", // dim
        };
    }

    /// Parse a level name, accepting common synonyms. Returns null if unknown.
    pub fn parse(name: []const u8) ?Level {
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(name, "error") or eq(name, "err")) return .err;
        if (eq(name, "warn") or eq(name, "warning")) return .warn;
        if (eq(name, "info")) return .info;
        if (eq(name, "debug")) return .debug;
        if (eq(name, "trace")) return .trace;
        return null;
    }
};

/// Messages with `@intFromEnum(level) <= threshold` print. Default: info. A value
/// below `err` (i.e. -1) silences everything, including errors. Process-global,
/// like the stderr it writes to.
var threshold: i16 = @intFromEnum(Level.info);

pub fn setLevel(level: Level) void {
    threshold = @intFromEnum(level);
}

pub fn silence() void {
    threshold = -1;
}

/// Apply a level by name (`error`/`warn`/`info`/`debug`/`trace`, or
/// `off`/`silent`/`none`). Returns false on an unknown name (level unchanged).
pub fn setLevelName(name: []const u8) bool {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(name, "off") or eq(name, "silent") or eq(name, "none")) {
        silence();
        return true;
    }
    if (Level.parse(name)) |lvl| {
        setLevel(lvl);
        return true;
    }
    return false;
}

pub fn enabled(level: Level) bool {
    return @intFromEnum(level) <= threshold;
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    emit(.err, fmt, args);
}
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    emit(.warn, fmt, args);
}
pub fn info(comptime fmt: []const u8, args: anytype) void {
    emit(.info, fmt, args);
}
pub fn debug(comptime fmt: []const u8, args: anytype) void {
    emit(.debug, fmt, args);
}
pub fn trace(comptime fmt: []const u8, args: anytype) void {
    emit(.trace, fmt, args);
}

/// The always-on output channel: the command's product. Verbatim — no tag, no
/// added newline (the caller's format string carries its own, like the
/// `std.debug.print` calls this replaced).
pub fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const ls = std.debug.lockStderr(&buf);
    defer std.debug.unlockStderr();
    ls.file_writer.interface.print(fmt, args) catch return;
}

fn emit(comptime level: Level, comptime fmt: []const u8, args: anytype) void {
    if (!enabled(level)) return;
    var buf: [256]u8 = undefined;
    const ls = std.debug.lockStderr(&buf);
    defer std.debug.unlockStderr();
    const w = &ls.file_writer.interface;
    const color = ls.terminal_mode == .escape_codes;
    if (color) w.writeAll(level.ansi()) catch return;
    w.writeAll(level.tag()) catch return;
    if (color) w.writeAll("\x1b[0m") catch return;
    w.print(fmt, args) catch return;
    w.writeByte('\n') catch return;
}

// --- tests ---

const testing = std.testing;

test "level threshold gates messages" {
    const saved = threshold;
    defer threshold = saved;

    setLevel(.info);
    try testing.expect(enabled(.err));
    try testing.expect(enabled(.info));
    try testing.expect(!enabled(.debug));
    try testing.expect(!enabled(.trace));

    setLevel(.trace);
    try testing.expect(enabled(.trace));

    silence();
    try testing.expect(!enabled(.err));
}

test "setLevelName accepts names and synonyms" {
    const saved = threshold;
    defer threshold = saved;

    try testing.expect(setLevelName("debug"));
    try testing.expectEqual(@intFromEnum(Level.debug), threshold);
    try testing.expect(setLevelName("WARN"));
    try testing.expectEqual(@intFromEnum(Level.warn), threshold);
    try testing.expect(setLevelName("off"));
    try testing.expectEqual(@as(i16, -1), threshold);
    try testing.expect(!setLevelName("bogus"));
    try testing.expectEqual(@as(i16, -1), threshold); // unchanged
}

test "Level.parse" {
    try testing.expectEqual(Level.err, Level.parse("error").?);
    try testing.expectEqual(Level.trace, Level.parse("trace").?);
    try testing.expect(Level.parse("loud") == null);
}
