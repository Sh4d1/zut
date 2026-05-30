//! A small Google Cloud Storage SDK for Zig — standalone (no dependency on its
//! embedding program). Today: an object client over the XML API with bearer-token
//! auth. Growth path: real token sourcing (service-account JWT, metadata server)
//! and more GCS surface. Intended to eventually live as its own package.

pub const storage = @import("storage.zig");

test {
    _ = storage;
}
