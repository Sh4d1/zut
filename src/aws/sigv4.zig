//! AWS Signature Version 4 — the request signer for the native S3 backend (and
//! GCS's S3-interop endpoint). Implemented straight from the AWS spec:
//! https://docs.aws.amazon.com/general/latest/gr/sigv4-create-canonical-request.html
//!
//! The flow: build a *canonical request*, hash it into a *string to sign*, derive
//! a date/region/service-scoped *signing key* by chained HMAC-SHA256, and sign.
//! The result is the `Authorization` header value. Verified offline against AWS's
//! published `get-vanilla` test vector (no live calls needed to trust it).
//!
//! Pure + allocator-driven (no Io): the backend supplies the timestamp + payload
//! hash, so this is deterministic and unit-testable.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// The two SigV4 time strings: `amz` = `YYYYMMDDTHHMMSSZ`, `stamp` = `YYYYMMDD`.
pub const Timestamp = struct { amz: [16]u8, stamp: [8]u8 };

/// Format the current wall-clock time into a `Timestamp` (UTC).
pub fn now(io: Io, out: *Timestamp) void {
    const ns = Io.Clock.now(.real, io).nanoseconds;
    const secs: u64 = @intCast(@max(0, @divFloor(ns, 1_000_000_000)));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    _ = std.fmt.bufPrint(&out.stamp, "{d:0>4}{d:0>2}{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 }) catch unreachable;
    _ = std.fmt.bufPrint(&out.amz, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    method: []const u8, // "GET" / "PUT" / "HEAD"
    /// Canonical URI: the URI-encoded path (segments encoded, `/` preserved). "/" if empty.
    canonical_uri: []const u8,
    /// Canonical query string (sorted, encoded), or "".
    canonical_query: []const u8 = "",
    /// Headers to sign (incl. host). Names are lowercased + values trimmed here.
    headers: []const Header,
    /// Hex SHA-256 of the body, or "UNSIGNED-PAYLOAD".
    payload_hash: []const u8,
    /// `YYYYMMDDTHHMMSSZ`.
    amz_date: []const u8,
    /// `YYYYMMDD` (must be amz_date's date part).
    date_stamp: []const u8,
    region: []const u8,
    service: []const u8, // "s3"
    access_key: []const u8,
    secret_key: []const u8,
};

/// Compute the `Authorization` header value for `req`. Allocates on `arena`.
pub fn authorization(arena: Allocator, req: Request) ![]const u8 {
    // 1) Canonical request. Headers must be sorted by (lowercased) name.
    const hdrs = try arena.dupe(Header, req.headers);
    std.mem.sort(Header, hdrs, {}, lessHeader);

    var cr: std.ArrayListUnmanaged(u8) = .empty;
    try cr.appendSlice(arena, req.method);
    try cr.append(arena, '\n');
    try cr.appendSlice(arena, req.canonical_uri);
    try cr.append(arena, '\n');
    try cr.appendSlice(arena, req.canonical_query);
    try cr.append(arena, '\n');
    for (hdrs) |h| {
        try appendLower(arena, &cr, h.name);
        try cr.append(arena, ':');
        try cr.appendSlice(arena, std.mem.trim(u8, h.value, " "));
        try cr.append(arena, '\n');
    }
    try cr.append(arena, '\n'); // blank line after canonical headers
    const signed_headers = try signedHeaders(arena, hdrs);
    try cr.appendSlice(arena, signed_headers);
    try cr.append(arena, '\n');
    try cr.appendSlice(arena, req.payload_hash);

    // 2) String to sign.
    var cr_hash: [64]u8 = undefined;
    sha256Hex(cr.items, &cr_hash);
    const scope = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/aws4_request", .{ req.date_stamp, req.region, req.service });
    const sts = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ req.amz_date, scope, cr_hash });

    // 3) Signing key (chained HMAC) + signature.
    const k_date = hmac(try std.fmt.allocPrint(arena, "AWS4{s}", .{req.secret_key}), req.date_stamp);
    const k_region = hmac(&k_date, req.region);
    const k_service = hmac(&k_region, req.service);
    const k_signing = hmac(&k_service, "aws4_request");
    const sig = hmac(&k_signing, sts);
    var sig_hex: [64]u8 = undefined;
    toHex(&sig, &sig_hex);

    return std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{
        req.access_key, scope, signed_headers, sig_hex,
    });
}

fn signedHeaders(arena: Allocator, sorted: []const Header) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (sorted, 0..) |h, i| {
        if (i != 0) try out.append(arena, ';');
        try appendLower(arena, &out, h.name);
    }
    return out.items;
}

fn appendLower(arena: Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    for (s) |c| try out.append(arena, std.ascii.toLower(c));
}

fn lessHeader(_: void, a: Header, b: Header) bool {
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

fn hmac(key: []const u8, msg: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    HmacSha256.create(&out, msg, key);
    return out;
}

pub fn sha256Hex(data: []const u8, out: *[64]u8) void {
    var h: [32]u8 = undefined;
    Sha256.hash(data, &h, .{});
    toHex(&h, out);
}

fn toHex(bytes: []const u8, out: []u8) void {
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xf];
    }
}

/// URI-encode a path for the canonical URI: every byte except unreserved
/// (`A-Za-z0-9-._~`) and `/` is percent-encoded (S3 keeps `/` between segments).
pub fn encodePath(arena: Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '/') {
            try out.append(arena, c);
        } else {
            try out.appendSlice(arena, &.{ '%', "0123456789ABCDEF"[c >> 4], "0123456789ABCDEF"[c & 0xf] });
        }
    }
    return out.items;
}

// --- tests ---

const testing = std.testing;

test "get-vanilla: matches the AWS SigV4 test-suite vector" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The canonical "get-vanilla" case from aws-sig-v4-test-suite.
    var empty_hash: [64]u8 = undefined;
    sha256Hex("", &empty_hash);
    const auth = try authorization(arena, .{
        .method = "GET",
        .canonical_uri = "/",
        .canonical_query = "",
        .headers = &.{
            .{ .name = "Host", .value = "example.amazonaws.com" },
            .{ .name = "X-Amz-Date", .value = "20150830T123600Z" },
        },
        .payload_hash = &empty_hash,
        .amz_date = "20150830T123600Z",
        .date_stamp = "20150830",
        .region = "us-east-1",
        .service = "service",
        .access_key = "AKIDEXAMPLE",
        .secret_key = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    });
    try testing.expectEqualStrings(
        "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, " ++
            "SignedHeaders=host;x-amz-date, " ++
            "Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31",
        auth,
    );
}

test "empty-string SHA-256 known answer" {
    var out: [64]u8 = undefined;
    sha256Hex("", &out);
    try testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &out);
}

test "encodePath preserves slashes, percent-encodes the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("/cas/blake3/abc", try encodePath(arena_state.allocator(), "/cas/blake3/abc"));
    try testing.expectEqualStrings("/a%20b/c%2Bd", try encodePath(arena_state.allocator(), "/a b/c+d"));
}
