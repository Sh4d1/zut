//! A small AWS SDK for Zig — standalone (no dependency on its embedding program).
//!
//! Today: SigV4 request signing + an S3 object-storage client. The structure is
//! built to grow — more services drop in beside `s3`, all sharing `sigv4` +
//! `credentials`. Intended to eventually live as its own `build.zig.zon` package.

pub const sigv4 = @import("sigv4.zig");
pub const credentials = @import("credentials.zig");
pub const Credentials = credentials.Credentials;
pub const s3 = @import("s3.zig");

test {
    _ = sigv4;
    _ = credentials;
    _ = s3;
}
