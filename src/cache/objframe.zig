//! Remote-object envelope: a small self-describing frame wrapping every blob
//! stored in a remote cache. Backends (cmd/fs/s3/gcs) treat the frame as opaque
//! bytes — the envelope is applied/stripped entirely in the `RemoteStore` layer,
//! so a feature like compression is added once and benefits every backend, and a
//! dumb helper never has to understand it.
//!
//! Layout (little-endian), the `<…><metadata><payload>` shape:
//!
//!     magic "zob1" (4) | flags u32 | meta_len u32 | meta[meta_len] | orig_len u64 | payload
//!
//! - `flags` is a bitset of encodings applied to `payload` (today: deflate).
//! - `meta` is a reserved, length-prefixed extension slot (empty for now) — future
//!   home for content-type, an original-digest cross-check, chunking, etc., without
//!   a format break (readers skip unknown meta; old readers still parse via len).
//! - `orig_len` is the *decoded* payload size (lets the reader size its buffer and
//!   sanity-check), and `payload` is the stored (possibly compressed) bytes.
//!
//! Integrity is the CAS's job: the decoded payload is verified against its digest
//! after `decode`, so the frame itself needs no checksum.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

const magic = "zob1";

pub const Flags = struct {
    pub const deflate: u32 = 1 << 0;
};

pub const Error = error{BadFrame} || Allocator.Error;

/// Only bother compressing payloads at least this large (small blobs — digests,
/// trees, short results — rarely shrink and the overhead isn't worth it).
const compress_threshold = 512;

/// Wrap `payload` in an envelope, deflating it when that's a net win. Returns
/// freshly-allocated framed bytes (caller frees).
pub fn encode(gpa: Allocator, payload: []const u8) Error![]u8 {
    var flags: u32 = 0;
    var stored: []const u8 = payload;
    var owned: ?[]u8 = null;
    defer if (owned) |o| gpa.free(o);

    if (payload.len >= compress_threshold) {
        if (deflate(gpa, payload)) |z| {
            if (z.len < payload.len) {
                owned = z;
                stored = z;
                flags |= Flags.deflate;
            } else gpa.free(z); // didn't help — store raw
        } else |_| {} // compression failure → store raw (never fatal)
    }

    const out = try gpa.alloc(u8, magic.len + 4 + 4 + 8 + stored.len);
    @memcpy(out[0..magic.len], magic);
    std.mem.writeInt(u32, out[4..8], flags, .little);
    std.mem.writeInt(u32, out[8..12], 0, .little); // meta_len (none yet)
    std.mem.writeInt(u64, out[12..20], @intCast(payload.len), .little); // orig_len
    @memcpy(out[20..], stored);
    return out;
}

/// Unwrap an envelope, inflating if needed. Returns the original payload (caller
/// frees). `BadFrame` on a malformed/incompatible frame.
pub fn decode(gpa: Allocator, framed: []const u8) Error![]u8 {
    if (framed.len < 20 or !std.mem.eql(u8, framed[0..4], magic)) return error.BadFrame;
    const flags = std.mem.readInt(u32, framed[4..8], .little);
    const meta_len = std.mem.readInt(u32, framed[8..12], .little);
    const orig_len = std.mem.readInt(u64, framed[12..20], .little);
    const body_start = 20 + @as(usize, meta_len);
    if (body_start > framed.len) return error.BadFrame;
    const payload = framed[body_start..];

    if (flags & Flags.deflate != 0) {
        return inflate(gpa, payload, orig_len) catch error.BadFrame;
    }
    if (payload.len != orig_len) return error.BadFrame;
    return gpa.dupe(u8, payload);
}

fn deflate(gpa: Allocator, data: []const u8) ![]u8 {
    // Fixed output buffer sized a touch above the input; if compression would
    // exceed it (incompressible data), the writer overflows → we bail and the
    // caller stores the payload raw. (compress_threshold ≥ 512 > the 8-byte min
    // the flate compressor asserts on its output buffer.)
    const cap = data.len + data.len / 64 + 128;
    const buf = try gpa.alloc(u8, cap);
    defer gpa.free(buf);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var out: Io.Writer = .fixed(buf);
    var comp = try flate.Compress.init(&out, window, .raw, .level_6);
    try comp.writer.writeAll(data);
    try comp.finish();
    return gpa.dupe(u8, out.buffered());
}

fn inflate(gpa: Allocator, compressed: []const u8, orig_len: u64) ![]u8 {
    const out = try gpa.alloc(u8, @intCast(orig_len));
    errdefer gpa.free(out);
    var in: Io.Reader = .fixed(compressed);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var dec = flate.Decompress.init(&in, .raw, window);
    try dec.reader.readSliceAll(out);
    return out;
}

// --- tests ---

const testing = std.testing;

test "envelope round-trips raw (small) and compressed (large) payloads" {
    const a = testing.allocator;

    // Small payload: stored raw (below the compress threshold).
    {
        const orig = "tiny";
        const framed = try encode(a, orig);
        defer a.free(framed);
        try testing.expect(std.mem.eql(u8, framed[0..4], magic));
        try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, framed[4..8], .little)); // no deflate flag
        const back = try decode(a, framed);
        defer a.free(back);
        try testing.expectEqualStrings(orig, back);
    }
    // Large compressible payload: deflate flag set, frame smaller than original.
    {
        const orig = try a.alloc(u8, 64 * 1024);
        defer a.free(orig);
        for (orig, 0..) |*b, i| b.* = @intCast((i / 97) & 0xff); // highly compressible
        const framed = try encode(a, orig);
        defer a.free(framed);
        try testing.expect(std.mem.readInt(u32, framed[4..8], .little) & Flags.deflate != 0);
        try testing.expect(framed.len < orig.len); // actually shrank
        const back = try decode(a, framed);
        defer a.free(back);
        try testing.expectEqualSlices(u8, orig, back);
    }
    // Incompressible large payload: deflate didn't help → stored raw, still round-trips.
    {
        var prng = std.Random.DefaultPrng.init(0xC0FFEE);
        const orig = try a.alloc(u8, 4096);
        defer a.free(orig);
        prng.random().bytes(orig);
        const framed = try encode(a, orig);
        defer a.free(framed);
        const back = try decode(a, framed);
        defer a.free(back);
        try testing.expectEqualSlices(u8, orig, back);
    }
}

test "decode rejects a malformed frame" {
    try testing.expectError(error.BadFrame, decode(testing.allocator, "nope"));
    try testing.expectError(error.BadFrame, decode(testing.allocator, "zob1\x00\x00\x00\x00")); // truncated header
}
