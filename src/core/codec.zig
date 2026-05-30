//! A tiny deterministic binary codec shared by zut's on-disk encodings (Merkle
//! `Directory` blobs, `Command`/`Action`/`ActionResult`). Little-endian,
//! length-prefixed, no padding — chosen purely for a stable, canonical byte
//! image so digests are reproducible. (The REAPI protobuf encodings layer on
//! top later; this is the internal format.)

const std = @import("std");
const digest = @import("digest.zig");
const Digest = digest.Digest;
const Allocator = std.mem.Allocator;

pub const Error = error{Malformed};

/// Appends canonically-encoded values to a growable byte list.
pub const Writer = struct {
    list: *std.ArrayList(u8),
    gpa: Allocator,

    pub fn putByte(self: Writer, v: u8) Allocator.Error!void {
        try self.list.append(self.gpa, v);
    }
    pub fn putBool(self: Writer, v: bool) Allocator.Error!void {
        try self.putByte(@intFromBool(v));
    }
    pub fn putU32(self: Writer, v: u32) Allocator.Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try self.list.appendSlice(self.gpa, &b);
    }
    pub fn putU64(self: Writer, v: u64) Allocator.Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try self.list.appendSlice(self.gpa, &b);
    }
    /// Raw bytes, no length prefix (e.g. a format magic).
    pub fn putRaw(self: Writer, s: []const u8) Allocator.Error!void {
        try self.list.appendSlice(self.gpa, s);
    }
    /// Length-prefixed byte string.
    pub fn putBytes(self: Writer, s: []const u8) Allocator.Error!void {
        try self.putU32(@intCast(s.len));
        try self.list.appendSlice(self.gpa, s);
    }
    pub fn putDigest(self: Writer, d: Digest) Allocator.Error!void {
        try self.putByte(d.len);
        try self.list.appendSlice(self.gpa, d.bytes[0..d.len]);
        try self.putU64(d.size);
    }
};

pub fn writer(list: *std.ArrayList(u8), gpa: Allocator) Writer {
    return .{ .list = list, .gpa = gpa };
}

/// Reads values written by `Writer`. Bounds-checked; returns `error.Malformed`
/// on any truncation or invalid field. Byte slices returned alias the input.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn atEnd(self: Reader) bool {
        return self.pos == self.bytes.len;
    }
    pub fn remaining(self: Reader) usize {
        return self.bytes.len - self.pos;
    }
    /// Read a u32 element count and reject it if even the *minimum* encoding of
    /// that many elements (`min_bytes_each` per element) could not fit in the
    /// remaining bytes. This bounds `alloc(count)` against the input so a corrupt
    /// length field can't trigger a huge allocation before any element is read.
    pub fn readCount(self: *Reader, min_bytes_each: usize) Error!usize {
        const n = try self.readU32();
        if (min_bytes_each != 0 and n > self.remaining() / min_bytes_each) return error.Malformed;
        return n;
    }
    pub fn slice(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.bytes.len - self.pos) return error.Malformed; // pos <= len invariant
        const s = self.bytes[self.pos..][0..n];
        self.pos += n;
        return s;
    }
    pub fn expect(self: *Reader, literal: []const u8) Error!void {
        if (!std.mem.eql(u8, try self.slice(literal.len), literal)) return error.Malformed;
    }
    pub fn readByte(self: *Reader) Error!u8 {
        return (try self.slice(1))[0];
    }
    pub fn readBool(self: *Reader) Error!bool {
        return (try self.readByte()) != 0;
    }
    pub fn readU32(self: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try self.slice(4))[0..4], .little);
    }
    pub fn readU64(self: *Reader) Error!u64 {
        return std.mem.readInt(u64, (try self.slice(8))[0..8], .little);
    }
    pub fn readBytes(self: *Reader) Error![]const u8 {
        return self.slice(try self.readU32());
    }
    pub fn readDigest(self: *Reader) Error!Digest {
        const len = try self.readByte();
        if (len > digest.max_hash_len) return error.Malformed;
        var d = Digest{ .len = len, .size = 0 };
        @memcpy(d.bytes[0..len], try self.slice(len));
        d.size = try self.readU64();
        return d;
    }
};

test "round-trip primitives" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var w = writer(&buf, a);
    try w.putRaw("MAG");
    try w.putU32(0xdeadbeef);
    try w.putU64(0x0102030405060708);
    try w.putBool(true);
    try w.putBytes("hello");
    try w.putDigest(digest.compute(.blake3, "x"));

    var r = Reader{ .bytes = buf.items };
    try r.expect("MAG");
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), try r.readU32());
    try std.testing.expectEqual(@as(u64, 0x0102030405060708), try r.readU64());
    try std.testing.expectEqual(true, try r.readBool());
    try std.testing.expectEqualStrings("hello", try r.readBytes());
    try std.testing.expect((try r.readDigest()).eql(digest.compute(.blake3, "x")));
    try std.testing.expect(r.atEnd());
}

test "truncation is rejected" {
    var r = Reader{ .bytes = "ab" };
    try std.testing.expectError(error.Malformed, r.readU32());
}
