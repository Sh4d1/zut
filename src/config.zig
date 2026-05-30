//! Build configuration — resolved from layered sources with a single source of
//! truth per option.
//!
//! Precedence (low → high): built-in defaults → `~/.zutrc` → `./.zutrc` → CLI flags.
//! Every option is defined ONCE, in `Config.set`: the CLI parser and the `.zutrc`
//! loader both funnel through it, so a new option is one `set` case + one help
//! line — never edits in three places, and CLI/.zutrc/precedence stay consistent.
//!
//! `.zutrc` is flat `key = value` (`#` comments); CLI flags are `--key[=value]`
//! (a bare `--flag` is a boolean). The key names are identical across both.

const std = @import("std");
const Io = std.Io;
const zut = @import("zut");

pub const Tier = zut.executor.Tier;
pub const Mode = zut.remote.Mode;
pub const Level = zut.log.Level;

pub const Config = struct {
    /// Positional target label (e.g. `//:hello`). Not settable via `.zutrc`.
    target: ?[]const u8 = null,
    sandbox: ?Tier = null, // null → the host's strongest available tier
    jobs: ?usize = null, // null → CPU count
    profile: bool = false,
    remote_cache: ?[]const u8 = null,
    remote_cache_mode: Mode = .read_write,
    /// Logger threshold name (`error`/`warn`/`info`/`debug`/`trace`/`off`), or
    /// null to leave whatever was set from `ZUT_LOG` / the default. Validated
    /// here, applied by the caller via `zut.log.setLevelName`.
    log_level: ?[]const u8 = null,

    pub const SetError = error{ UnknownOption, BadValue };

    /// Apply one option. `value` is null for a bare boolean flag (`--profile`).
    /// The ONLY place an option's name + parsing lives.
    pub fn set(self: *Config, key: []const u8, value: ?[]const u8) SetError!void {
        if (eq(key, "profile")) {
            self.profile = parseBool(value) orelse return error.BadValue;
        } else if (eq(key, "sandbox")) {
            self.sandbox = parseTier(try req(value)) orelse return error.BadValue;
        } else if (eq(key, "jobs")) {
            const n = std.fmt.parseInt(usize, try req(value), 10) catch return error.BadValue;
            if (n == 0) return error.BadValue;
            self.jobs = n;
        } else if (eq(key, "remote-cache")) {
            self.remote_cache = try req(value);
        } else if (eq(key, "remote-cache-mode")) {
            self.remote_cache_mode = parseMode(try req(value)) orelse return error.BadValue;
        } else if (eq(key, "log-level")) {
            const v = try req(value);
            if (!isLevelName(v)) return error.BadValue;
            self.log_level = v;
        } else if (eq(key, "verbose")) {
            self.log_level = if (parseBool(value) orelse return error.BadValue) "debug" else "info";
        } else if (eq(key, "quiet")) {
            self.log_level = if (parseBool(value) orelse return error.BadValue) "off" else "info";
        } else return error.UnknownOption;
    }

    fn eq(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
    /// A value-bearing option requires a value; reject a bare flag.
    fn req(value: ?[]const u8) SetError![]const u8 {
        return value orelse error.BadValue;
    }
    fn parseBool(value: ?[]const u8) ?bool {
        const v = value orelse return true; // bare `--profile` → on
        if (eq(v, "true") or eq(v, "1") or eq(v, "yes")) return true;
        if (eq(v, "false") or eq(v, "0") or eq(v, "no")) return false;
        return null;
    }
    pub fn parseTier(v: []const u8) ?Tier {
        if (eq(v, "prep")) return .prep;
        if (eq(v, "namespace")) return .namespace;
        if (eq(v, "landlock")) return .landlock;
        return null;
    }
    pub fn parseMode(v: []const u8) ?Mode {
        if (eq(v, "read")) return .read;
        if (eq(v, "read-write")) return .read_write;
        return null;
    }
    /// A valid `log-level` value: a Level name or the silence synonyms.
    fn isLevelName(v: []const u8) bool {
        const ci = std.ascii.eqlIgnoreCase;
        return Level.parse(v) != null or ci(v, "off") or ci(v, "silent") or ci(v, "none");
    }
};

pub const ResolveError = error{ UnknownFlag, BadFlagValue, TooManyTargets } || std.mem.Allocator.Error;

/// Resolve the config for a build/test command: defaults ← ~/.zutrc ← ./.zutrc ←
/// CLI. A malformed `.zutrc` value warns and is ignored (config never hard-fails);
/// a malformed/unknown CLI flag is an error.
pub fn resolve(arena: std.mem.Allocator, io: Io, cwd: Io.Dir, home: []const u8, args: []const [:0]const u8) ResolveError!Config {
    var c = Config{};
    applyRc(&c, readRc(arena, io, cwd, home, true), home); // ~/.zutrc (lowest)
    applyRc(&c, readRc(arena, io, cwd, home, false), ""); // ./.zutrc overrides ~
    try applyCli(&c, args);
    return c;
}

fn applyCli(c: *Config, args: []const [:0]const u8) ResolveError!void {
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "--")) {
            const body = a[2..];
            const eqi = std.mem.indexOfScalar(u8, body, '=');
            const key = if (eqi) |i| body[0..i] else body;
            const value: ?[]const u8 = if (eqi) |i| body[i + 1 ..] else null;
            c.set(key, value) catch |err| {
                zut.log.err("{s} for --{s}", .{ switch (err) {
                    error.UnknownOption => "unknown flag",
                    error.BadValue => "bad value",
                }, key });
                return if (err == error.UnknownOption) error.UnknownFlag else error.BadFlagValue;
            };
        } else if (c.target == null) {
            c.target = a;
        } else {
            zut.log.err("expected a single target (got extra '{s}')", .{a});
            return error.TooManyTargets;
        }
    }
}

/// `.zutrc` keys feed the same `set`; unknown/bad keys warn (config is advisory).
fn applyRc(c: *Config, text: []const u8, _: []const u8) void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eqi = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eqi], " \t");
        const value = std.mem.trim(u8, line[eqi + 1 ..], " \t");
        c.set(key, value) catch zut.log.warn("ignoring .zutrc '{s}'", .{line});
    }
}

fn readRc(arena: std.mem.Allocator, io: Io, cwd: Io.Dir, home: []const u8, comptime home_file: bool) []const u8 {
    if (home_file) {
        if (home.len == 0) return "";
        const path = std.fmt.allocPrint(arena, "{s}/.zutrc", .{home}) catch return "";
        return cwd.readFileAlloc(io, path, arena, .limited(64 * 1024)) catch "";
    }
    return cwd.readFileAlloc(io, ".zutrc", arena, .limited(64 * 1024)) catch "";
}

// --- tests ---

const testing = std.testing;

test "precedence: CLI overrides .zutrc overrides defaults" {
    var c = Config{};
    // simulate ~/.zutrc then ./.zutrc then CLI
    applyRc(&c, "sandbox = prep\njobs = 2\n", "");
    try testing.expectEqual(Tier.prep, c.sandbox.?);
    try testing.expectEqual(@as(usize, 2), c.jobs.?);
    applyRc(&c, "sandbox = landlock\n", ""); // ./.zutrc wins over ~
    try testing.expectEqual(Tier.landlock, c.sandbox.?);
    try applyCli(&c, &.{ "--sandbox=namespace", "--profile", "//:t" }); // CLI wins
    try testing.expectEqual(Tier.namespace, c.sandbox.?);
    try testing.expect(c.profile);
    try testing.expectEqualStrings("//:t", c.target.?);
    try testing.expectEqual(@as(usize, 2), c.jobs.?); // untouched by CLI → from .zutrc
}

test "set rejects unknown options and bad values" {
    var c = Config{};
    try testing.expectError(error.UnknownOption, c.set("nope", "x"));
    try testing.expectError(error.BadValue, c.set("sandbox", "moon"));
    try testing.expectError(error.BadValue, c.set("jobs", "0"));
    try testing.expectError(error.BadValue, c.set("jobs", null)); // value required
    try c.set("remote-cache-mode", "read");
    try testing.expectEqual(Mode.read, c.remote_cache_mode);
}

test "bad .zutrc values are ignored, good ones applied" {
    var c = Config{};
    applyRc(&c, "sandbox = bogus\njobs = 4\n# comment\nremote-cache = s3://b\n", "");
    try testing.expect(c.sandbox == null); // bogus ignored
    try testing.expectEqual(@as(usize, 4), c.jobs.?);
    try testing.expectEqualStrings("s3://b", c.remote_cache.?);
}

test "unknown CLI flag is an error" {
    var c = Config{};
    try testing.expectError(error.UnknownFlag, applyCli(&c, &.{"--bogus"}));
}

test "log-level / verbose / quiet" {
    var c = Config{};
    try c.set("log-level", "trace");
    try testing.expectEqualStrings("trace", c.log_level.?);
    try testing.expectError(error.BadValue, c.set("log-level", "loud"));
    try c.set("verbose", null); // bare flag → debug
    try testing.expectEqualStrings("debug", c.log_level.?);
    try c.set("quiet", "true");
    try testing.expectEqualStrings("off", c.log_level.?);
    try c.set("log-level", "off"); // silence synonym is valid
    try testing.expectEqualStrings("off", c.log_level.?);
}
