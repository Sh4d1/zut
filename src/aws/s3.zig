//! AWS S3 object-storage client (also any S3-compatible store via a custom
//! endpoint: MinIO, Cloudflare R2, Backblaze B2, GCS's S3-interop API).
//!
//! A minimal, SDK-shaped surface — `getObject`/`putObject`/`headObject` by
//! `(bucket, key)` — over `std.http.Client` + TLS, authenticated with SigV4. It
//! has no knowledge of zut; a build tool (or anything else) maps its own naming
//! onto buckets/keys and calls this.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sigv4 = @import("sigv4.zig");
const credentials = @import("credentials.zig");

pub const Credentials = credentials.Credentials;

pub const Error = error{ RequestFailed, BadStatus } || Allocator.Error;

pub const Client = struct {
    /// Caller-owned, long-lived HTTP client — reused across calls so its keep-alive
    /// connection pool + CA bundle persist (one TLS handshake + cert load, not one
    /// per object op). The caller controls its lifecycle.
    http: *std.http.Client,
    creds: Credentials,
    /// Where requests go. `.aws` → virtual-hosted `<bucket>.s3.<region>.amazonaws.com`;
    /// `.custom` → an explicit host (S3-compatible), path- or virtual-hosted-style.
    endpoint: Endpoint = .aws,

    pub const Endpoint = union(enum) {
        aws,
        custom: struct { host: []const u8, path_style: bool = true },
    };

    const max_object = 1024 * 1024 * 1024;

    /// GET an object; null on 404. Caller owns the returned bytes (from `gpa`).
    pub fn getObject(self: Client, io: Io, gpa: Allocator, bucket: []const u8, key: []const u8) Error!?[]u8 {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var empty_hash: [64]u8 = undefined;
        sigv4.sha256Hex("", &empty_hash);
        var body: Io.Writer.Allocating = .init(gpa);
        errdefer body.deinit();
        const res = self.http.fetch(.{
            .location = .{ .url = try self.url(arena, bucket, key) },
            .method = .GET,
            .extra_headers = try self.authHeaders(arena, io, "GET", bucket, key, &empty_hash),
            .response_writer = &body.writer,
        }) catch return error.RequestFailed;
        if (res.status == .not_found) {
            body.deinit();
            return null;
        }
        if (res.status != .ok) {
            body.deinit();
            return error.BadStatus;
        }
        return try body.toOwnedSlice();
    }

    /// HEAD an object: true if it exists. Uses the low-level request API (not
    /// `fetch`): send the head, receive the response head, read the status, done.
    /// We never touch the body reader, and `Request.deinit` knows a HEAD response
    /// has no body (`responseHasBody()` is false), so it releases the connection to
    /// the keep-alive pool WITHOUT draining — no body-read hang, still pooled.
    pub fn headObject(self: Client, io: Io, gpa: Allocator, bucket: []const u8, key: []const u8) Error!bool {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var empty_hash: [64]u8 = undefined;
        sigv4.sha256Hex("", &empty_hash);
        const uri = std.Uri.parse(try self.url(arena, bucket, key)) catch return error.RequestFailed;
        var req = self.http.request(.HEAD, uri, .{
            .extra_headers = try self.authHeaders(arena, io, "HEAD", bucket, key, &empty_hash),
        }) catch return error.RequestFailed;
        defer req.deinit();
        req.sendBodiless() catch return error.RequestFailed;
        var redirect_buf: [8 * 1024]u8 = undefined;
        const res = req.receiveHead(&redirect_buf) catch return error.RequestFailed;
        return res.head.status == .ok;
    }

    /// PUT an object. Signed with `UNSIGNED-PAYLOAD` (TLS provides integrity in
    /// transit; the caller content-addresses, so re-hashing the body is wasteful).
    pub fn putObject(self: Client, io: Io, gpa: Allocator, bucket: []const u8, key: []const u8, body: []const u8) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const res = self.http.fetch(.{
            .location = .{ .url = try self.url(arena, bucket, key) },
            .method = .PUT,
            .payload = body,
            .extra_headers = try self.authHeaders(arena, io, "PUT", bucket, key, "UNSIGNED-PAYLOAD"),
        }) catch return error.RequestFailed;
        if (res.status != .ok and res.status != .created) return error.BadStatus;
    }

    // --- internals ---

    fn isPathStyle(self: Client) bool {
        return switch (self.endpoint) {
            .aws => false, // virtual-hosted
            .custom => |c| c.path_style,
        };
    }

    fn host(self: Client, arena: Allocator, bucket: []const u8) ![]const u8 {
        return switch (self.endpoint) {
            .aws => std.fmt.allocPrint(arena, "{s}.s3.{s}.amazonaws.com", .{ bucket, self.creds.region }),
            .custom => |c| if (c.path_style) c.host else std.fmt.allocPrint(arena, "{s}.{s}", .{ bucket, c.host }),
        };
    }

    fn url(self: Client, arena: Allocator, bucket: []const u8, key: []const u8) ![]const u8 {
        const h = try self.host(arena, bucket);
        return if (self.isPathStyle())
            std.fmt.allocPrint(arena, "https://{s}/{s}/{s}", .{ h, bucket, key })
        else
            std.fmt.allocPrint(arena, "https://{s}/{s}", .{ h, key });
    }

    /// The SigV4 canonical URI path (bucket appears in the path only path-style).
    fn canonicalPath(self: Client, arena: Allocator, bucket: []const u8, key: []const u8) ![]const u8 {
        const raw = if (self.isPathStyle())
            try std.fmt.allocPrint(arena, "/{s}/{s}", .{ bucket, key })
        else
            try std.fmt.allocPrint(arena, "/{s}", .{key});
        return sigv4.encodePath(arena, raw);
    }

    fn authHeaders(self: Client, arena: Allocator, io: Io, method: []const u8, bucket: []const u8, key: []const u8, payload_hash: []const u8) ![]const std.http.Header {
        var ts: sigv4.Timestamp = undefined;
        sigv4.now(io, &ts);
        const h_host = try self.host(arena, bucket);

        var signed: std.ArrayListUnmanaged(sigv4.Header) = .empty;
        try signed.append(arena, .{ .name = "host", .value = h_host });
        try signed.append(arena, .{ .name = "x-amz-content-sha256", .value = payload_hash });
        try signed.append(arena, .{ .name = "x-amz-date", .value = &ts.amz });
        if (self.creds.session_token.len != 0)
            try signed.append(arena, .{ .name = "x-amz-security-token", .value = self.creds.session_token });

        const auth = try sigv4.authorization(arena, .{
            .method = method,
            .canonical_uri = try self.canonicalPath(arena, bucket, key),
            .headers = signed.items,
            .payload_hash = payload_hash,
            .amz_date = &ts.amz,
            .date_stamp = &ts.stamp,
            .region = self.creds.region,
            .service = "s3",
            .access_key = self.creds.access_key,
            .secret_key = self.creds.secret_key,
        });

        var out: std.ArrayListUnmanaged(std.http.Header) = .empty;
        try out.append(arena, .{ .name = "x-amz-date", .value = try arena.dupe(u8, &ts.amz) });
        try out.append(arena, .{ .name = "x-amz-content-sha256", .value = payload_hash });
        if (self.creds.session_token.len != 0)
            try out.append(arena, .{ .name = "x-amz-security-token", .value = self.creds.session_token });
        try out.append(arena, .{ .name = "Authorization", .value = auth });
        return out.items;
    }
};

// --- tests ---

const testing = std.testing;

test "url + canonical path: AWS virtual-hosted vs custom path-style" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const aws = Client{ .http = undefined, .creds = .{ .access_key = "x", .secret_key = "y", .region = "us-east-1" } };
    try testing.expectEqualStrings("https://b.s3.us-east-1.amazonaws.com/cas/blake3/ab", try aws.url(arena, "b", "cas/blake3/ab"));
    try testing.expectEqualStrings("/cas/blake3/ab", try aws.canonicalPath(arena, "b", "cas/blake3/ab"));

    const minio = Client{
        .http = undefined,
        .creds = .{ .access_key = "x", .secret_key = "y", .region = "us-east-1" },
        .endpoint = .{ .custom = .{ .host = "localhost:9000", .path_style = true } },
    };
    try testing.expectEqualStrings("https://localhost:9000/b/k", try minio.url(arena, "b", "k"));
    try testing.expectEqualStrings("/b/k", try minio.canonicalPath(arena, "b", "k"));
}
