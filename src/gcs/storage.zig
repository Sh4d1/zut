//! Google Cloud Storage object client (XML API), authenticated with an OAuth2
//! bearer token. SDK-shaped — `getObject`/`putObject`/`headObject` by
//! `(bucket, object)` — over `std.http.Client` + TLS, knowing nothing of zut.
//!
//! Auth today is a caller-supplied bearer token (`Authorization: Bearer …`); the
//! growth path is real token sourcing (service-account JWT exchange, the metadata
//! server) behind a `Credentials`/`tokenProvider` seam.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const endpoint = "storage.googleapis.com";

pub const Error = error{ RequestFailed, BadStatus } || Allocator.Error;

pub const Client = struct {
    /// Caller-owned, long-lived HTTP client (keep-alive pool + CA bundle reused).
    http: *std.http.Client,
    /// OAuth2 access token (without the "Bearer " prefix).
    token: []const u8,

    /// GET an object; null on 404. Caller owns the returned bytes (from `gpa`).
    pub fn getObject(self: Client, gpa: Allocator, bucket: []const u8, object: []const u8) Error!?[]u8 {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var body: Io.Writer.Allocating = .init(gpa);
        errdefer body.deinit();
        const res = self.http.fetch(.{
            .location = .{ .url = try url(arena_state.allocator(), bucket, object) },
            .method = .GET,
            .extra_headers = try self.authHeaders(arena_state.allocator()),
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

    /// HEAD an object: true if it exists. Low-level request API (see the note in the
    /// S3 client): receive only the response head; `Request.deinit` knows a HEAD has
    /// no body, so it pools the connection without draining — no hang.
    pub fn headObject(self: Client, gpa: Allocator, bucket: []const u8, object: []const u8) Error!bool {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const uri = std.Uri.parse(try url(arena, bucket, object)) catch return error.RequestFailed;
        var req = self.http.request(.HEAD, uri, .{ .extra_headers = try self.authHeaders(arena) }) catch return error.RequestFailed;
        defer req.deinit();
        req.sendBodiless() catch return error.RequestFailed;
        var redirect_buf: [8 * 1024]u8 = undefined;
        const res = req.receiveHead(&redirect_buf) catch return error.RequestFailed;
        return res.head.status == .ok;
    }

    pub fn putObject(self: Client, gpa: Allocator, bucket: []const u8, object: []const u8, body: []const u8) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const res = self.http.fetch(.{
            .location = .{ .url = try url(arena_state.allocator(), bucket, object) },
            .method = .PUT,
            .payload = body,
            .extra_headers = try self.authHeaders(arena_state.allocator()),
        }) catch return error.RequestFailed;
        if (res.status != .ok and res.status != .created) return error.BadStatus;
    }

    fn authHeaders(self: Client, arena: Allocator) ![]const std.http.Header {
        const h = try arena.alloc(std.http.Header, 1);
        h[0] = .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.token}) };
        return h;
    }
};

/// `https://storage.googleapis.com/<bucket>/<object>` (XML API, path-style).
fn url(arena: Allocator, bucket: []const u8, object: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "https://{s}/{s}/{s}", .{ endpoint, bucket, object });
}

// --- tests ---

const testing = std.testing;

test "url is path-style under storage.googleapis.com" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "https://storage.googleapis.com/mybucket/cas/blake3/ab",
        try url(arena_state.allocator(), "mybucket", "cas/blake3/ab"),
    );
}
