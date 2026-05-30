//! AWS credentials + the resolver (env → shared config/credentials files), the
//! start of the standard AWS default credential provider chain. IMDS / SSO / role
//! assumption come later behind the same `resolve()` seam.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Credentials = struct {
    access_key: []const u8,
    secret_key: []const u8,
    region: []const u8,
    /// STS temporary-credential token (sent as `x-amz-security-token`); "" if none.
    session_token: []const u8 = "",

    pub fn isComplete(self: Credentials) bool {
        return self.access_key.len != 0 and self.secret_key.len != 0 and self.region.len != 0;
    }
};

/// Values the caller already pulled from the environment (env reading is the
/// embedding program's job — it has the process environ). Empty = not set.
pub const Env = struct {
    access_key: []const u8 = "",
    secret_key: []const u8 = "",
    session_token: []const u8 = "",
    region: []const u8 = "",
    /// `AWS_PROFILE` (else "default").
    profile: []const u8 = "",
};

/// Resolve credentials with AWS precedence: environment first, then the shared
/// files `<home>/.aws/credentials` (keys) and `<home>/.aws/config` (region) for the
/// selected profile. Returns null if no access/secret pair is found anywhere.
/// All returned slices are allocated from `gpa`.
pub fn resolve(gpa: Allocator, io: Io, home: []const u8, env: Env) ?Credentials {
    const profile = if (env.profile.len != 0) env.profile else "default";

    var access = env.access_key;
    var secret = env.secret_key;
    var token = env.session_token;
    var region = env.region;

    // Shared credentials file (~/.aws/credentials): section == profile name.
    if ((access.len == 0 or secret.len == 0) and home.len != 0) {
        if (readFile(gpa, io, home, ".aws/credentials")) |text| {
            if (iniGet(text, profile, "aws_access_key_id")) |v| {
                access = dup(gpa, v);
            }
            if (iniGet(text, profile, "aws_secret_access_key")) |v| {
                secret = dup(gpa, v);
            }
            if (token.len == 0) {
                if (iniGet(text, profile, "aws_session_token")) |v| token = dup(gpa, v);
            }
        }
    }
    if (access.len == 0 or secret.len == 0) return null;

    // Shared config file (~/.aws/config): section is "default" or "profile <name>".
    if (region.len == 0 and home.len != 0) {
        if (readFile(gpa, io, home, ".aws/config")) |text| {
            const section = if (std.mem.eql(u8, profile, "default"))
                "default"
            else
                std.fmt.allocPrint(gpa, "profile {s}", .{profile}) catch profile;
            if (iniGet(text, section, "region")) |v| {
                region = dup(gpa, v);
            }
        }
    }
    return .{ .access_key = access, .secret_key = secret, .region = region, .session_token = token };
}

fn dup(gpa: Allocator, s: []const u8) []const u8 {
    return gpa.dupe(u8, s) catch s;
}

fn readFile(gpa: Allocator, io: Io, home: []const u8, rel: []const u8) ?[]const u8 {
    const path = std.fmt.allocPrint(gpa, "{s}/{s}", .{ home, rel }) catch return null;
    defer gpa.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch null;
}

/// Look up `key` inside `[section]` of an INI file. Trims whitespace; ignores
/// comments (`#`/`;`) and other sections. Inline comments are not stripped (AWS
/// files don't use them).
pub fn iniGet(text: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    var in_section = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            const name = std.mem.trim(u8, line[1 .. line.len - (if (line[line.len - 1] == ']') @as(usize, 1) else 0)], " \t");
            in_section = std.mem.eql(u8, name, section);
            continue;
        }
        if (!in_section) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), key))
            return std.mem.trim(u8, line[eq + 1 ..], " \t");
    }
    return null;
}

// --- tests ---

const testing = std.testing;

test "iniGet reads keys from the right profile section" {
    const creds =
        \\[default]
        \\aws_access_key_id = AKIA_DEFAULT
        \\aws_secret_access_key = secretdefault
        \\
        \\[work]
        \\aws_access_key_id=AKIA_WORK
        \\aws_secret_access_key=secretwork
        \\
    ;
    try testing.expectEqualStrings("AKIA_DEFAULT", iniGet(creds, "default", "aws_access_key_id").?);
    try testing.expectEqualStrings("secretwork", iniGet(creds, "work", "aws_secret_access_key").?);
    try testing.expect(iniGet(creds, "default", "aws_session_token") == null);
    try testing.expect(iniGet(creds, "missing", "aws_access_key_id") == null);

    const config =
        \\[default]
        \\region = eu-west-3
        \\[profile work]
        \\region = us-east-1
        \\
    ;
    try testing.expectEqualStrings("eu-west-3", iniGet(config, "default", "region").?);
    try testing.expectEqualStrings("us-east-1", iniGet(config, "profile work", "region").?);
}

test "env credentials take precedence; null when nothing resolves" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // No home, no files → env-only.
    const c = resolve(arena.allocator(), testing.io, "", .{ .access_key = "AKIA", .secret_key = "sec", .region = "eu-west-3" }).?;
    try testing.expectEqualStrings("AKIA", c.access_key);
    try testing.expectEqualStrings("eu-west-3", c.region);
    try testing.expect(c.isComplete());
    // Nothing anywhere → null.
    try testing.expect(resolve(arena.allocator(), testing.io, "", .{}) == null);
}
