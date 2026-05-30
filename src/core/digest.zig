//! Content digests — the identity of every byte string in zut (§3.2).
//!
//! A `Digest` is `{ hash, size }`, mirroring the Bazel Remote Execution API
//! (REAPI) so the same identity works locally and, later, against a remote
//! CAS. The hash function is a single build-global choice: BLAKE3 by default
//! (a first-class REAPI digest function), SHA-256 only for interop with a
//! backend that advertises no BLAKE3.

const std = @import("std");

/// The digest function. One global choice per build — the CAS, action cache,
/// and all Action/Command digests must share it.
pub const Function = enum(u8) {
    blake3,
    sha256,

    /// The REAPI `DigestFunction.Value` wire number.
    pub fn reapiValue(self: Function) u8 {
        return switch (self) {
            .blake3 => 9,
            .sha256 => 1,
        };
    }

    /// Output length in bytes.
    pub fn hashLen(self: Function) usize {
        return switch (self) {
            .blake3, .sha256 => 32,
        };
    }

    /// Stable lowercase name, also used as a CAS directory component.
    pub fn name(self: Function) []const u8 {
        return @tagName(self);
    }
};

/// The widest hash we currently store. BLAKE3 and SHA-256 are both 32 bytes;
/// the representation is length-tagged (not a bare `[32]u8`) so a future wider
/// function does not change the type.
pub const max_hash_len = 32;

pub const Digest = struct {
    bytes: [max_hash_len]u8 = undefined,
    /// Number of active bytes in `bytes` (the chosen function's output length).
    len: u8,
    /// Size in bytes of the content this digest names. REAPI carries this as a
    /// signed `int64`; we keep it unsigned internally and convert at the wire.
    size: u64,

    pub fn eql(a: Digest, b: Digest) bool {
        return a.size == b.size and a.len == b.len and
            std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]);
    }

    /// Number of bytes `toHex` will write.
    pub fn hexLen(self: Digest) usize {
        return @as(usize, self.len) * 2;
    }

    /// Lowercase-hex encode the hash into `buf` (which must be at least
    /// `hexLen()` bytes) and return the written slice.
    pub fn toHex(self: Digest, buf: []u8) []u8 {
        const hex = "0123456789abcdef";
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            buf[i * 2] = hex[self.bytes[i] >> 4];
            buf[i * 2 + 1] = hex[self.bytes[i] & 0x0f];
        }
        return buf[0 .. self.len * 2];
    }

    /// Reconstruct a `Digest` from its lowercase-hex hash + content `size` (the
    /// pair persisted in e.g. the crates fetch manifest). The hash length implies
    /// `len`. Inverse of `toHex` (+ `size`).
    pub fn fromHex(hex: []const u8, size: u64) error{InvalidDigest}!Digest {
        if (hex.len == 0 or hex.len % 2 != 0 or hex.len > max_hash_len * 2) return error.InvalidDigest;
        var d = Digest{ .len = @intCast(hex.len / 2), .size = size };
        var i: usize = 0;
        while (i < d.len) : (i += 1) {
            d.bytes[i] = (try nibble(hex[i * 2]) << 4) | try nibble(hex[i * 2 + 1]);
        }
        return d;
    }

    fn nibble(c: u8) error{InvalidDigest}!u8 {
        return switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => error.InvalidDigest,
        };
    }
};

/// Hash `data` in one shot.
pub fn compute(function: Function, data: []const u8) Digest {
    var d = Digest{ .len = @intCast(function.hashLen()), .size = data.len };
    switch (function) {
        .blake3 => std.crypto.hash.Blake3.hash(data, d.bytes[0..32], .{}),
        .sha256 => std.crypto.hash.sha2.Sha256.hash(data, d.bytes[0..32], .{}),
    }
    return d;
}

/// Incremental hasher for streaming large inputs (e.g. files) without holding
/// the whole content in memory.
pub const Hasher = struct {
    size: u64 = 0,
    state: State,

    const State = union(Function) {
        blake3: std.crypto.hash.Blake3,
        sha256: std.crypto.hash.sha2.Sha256,
    };

    pub fn init(func: Function) Hasher {
        return .{ .state = switch (func) {
            .blake3 => .{ .blake3 = std.crypto.hash.Blake3.init(.{}) },
            .sha256 => .{ .sha256 = std.crypto.hash.sha2.Sha256.init(.{}) },
        } };
    }

    pub fn function(self: Hasher) Function {
        return std.meta.activeTag(self.state);
    }

    pub fn update(self: *Hasher, data: []const u8) void {
        self.size += data.len;
        switch (self.state) {
            inline else => |*h| h.update(data),
        }
    }

    pub fn final(self: *Hasher) Digest {
        var d = Digest{ .len = @intCast(self.function().hashLen()), .size = self.size };
        switch (self.state) {
            inline else => |*h| h.final(d.bytes[0..32]),
        }
        return d;
    }
};

test "blake3 known-answer" {
    const d = compute(.blake3, "hello");
    var buf: [max_hash_len * 2]u8 = undefined;
    try std.testing.expectEqualStrings(
        "ea8f163db38682925e4491c5e58d4bb3506ef8c14eb78a86e908c5624a67200f",
        d.toHex(&buf),
    );
    try std.testing.expectEqual(@as(u64, 5), d.size);
    try std.testing.expectEqual(@as(u8, 32), d.len);

    // fromHex is the inverse of toHex (+ size).
    var hb: [max_hash_len * 2]u8 = undefined;
    const round = try Digest.fromHex(d.toHex(&hb), d.size);
    try std.testing.expect(round.eql(d));
    try std.testing.expectError(error.InvalidDigest, Digest.fromHex("xy", 0));
    try std.testing.expectError(error.InvalidDigest, Digest.fromHex("abc", 0)); // odd length
}

test "eql distinguishes content and size" {
    const a = compute(.blake3, "x");
    const b = compute(.blake3, "x");
    const c = compute(.blake3, "y");
    try std.testing.expect(a.eql(b));
    try std.testing.expect(!a.eql(c));
}

test "incremental hasher matches one-shot" {
    var h = Hasher.init(.blake3);
    h.update("hel");
    h.update("lo");
    const streamed = h.final();
    try std.testing.expect(streamed.eql(compute(.blake3, "hello")));
}

test "sha256 maps to the REAPI wire number" {
    try std.testing.expectEqual(@as(u8, 1), Function.sha256.reapiValue());
    try std.testing.expectEqual(@as(u8, 9), Function.blake3.reapiValue());
}
