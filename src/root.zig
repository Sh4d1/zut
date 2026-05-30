//! zut — the core library. The CLI and tools build on the modules re-exported
//! here. See docs/ARCHITECTURE.md for how the pieces fit together.

pub const version = "0.0.0-dev";

/// The internal leveled logger (debug/trace/info/warn/error + the always-on
/// `out` report channel). Everything writes here, not `std.debug.print`.
pub const log = @import("log");

/// Content hashing and the `Digest` type (§3.2).
pub const digest = @import("core/digest.zig");
/// Deterministic binary codec shared by the on-disk encodings.
pub const codec = @import("core/codec.zig");
/// The content-addressable store (§3.2).
pub const cas = @import("core/cas.zig");
/// Merkle directory trees / action input roots (§3.2).
pub const merkle = @import("core/merkle.zig");
/// Actions, action results, and the action cache (§3.3).
pub const action_cache = @import("core/action_cache.zig");
/// Remote cache backing tier (CAS + AC over a pluggable blob store).
pub const remote = @import("cache/remote.zig");
/// Remote-object envelope (framing + compression).
pub const objframe = @import("cache/objframe.zig");
/// Standalone cloud SDKs (separate modules; see docs/design/layout.md).
pub const aws = @import("aws");
pub const gcs = @import("gcs");
/// DICE — the demand-driven incremental computation engine (§4).
pub const dice = @import("dice/engine.zig");
/// The local sandboxed executor (§7).
pub const executor = @import("exec/executor.zig");
/// Linux namespace sandbox tier (§7).
pub const sandbox_linux = @import("exec/sandbox_linux.zig");
/// Action-cache orchestration: check-cache → execute → store (§3.3, §7).
pub const cached = @import("exec/cached.zig");
/// Labels — target identity (§3.1).
pub const label = @import("graph/label.zig");
/// Host toolchain discovery + configuration (§8).
pub const toolchain = @import("toolchain.zig");
/// crates.io importer: lockfile parsing, crate-tarball unpacking, BUILD
/// generation (Phase 2).
pub const crates = struct {
    pub const lock = @import("crates/lock.zig");
    pub const archive = @import("crates/archive.zig");
    pub const gen = @import("crates/gen.zig");
    pub const fetch = @import("crates/fetch.zig");
    pub const metadata = @import("crates/metadata.zig");
};
/// Starlark front-end (Phase 1, §5).
pub const starlark = struct {
    pub const lexer = @import("starlark/lexer.zig");
    pub const ast = @import("starlark/ast.zig");
    pub const parser = @import("starlark/parser.zig");
    pub const eval = @import("starlark/eval.zig");
    pub const rules = @import("starlark/rules.zig");
};

test {
    // Pull every component's `test` blocks into the test binary.
    _ = digest;
    _ = codec;
    _ = cas;
    _ = merkle;
    _ = action_cache;
    _ = remote;
    _ = objframe;
    _ = dice;
    _ = executor;
    _ = sandbox_linux;
    _ = cached;
    _ = label;
    _ = toolchain;
    _ = crates.lock;
    _ = crates.archive;
    _ = crates.gen;
    _ = crates.fetch;
    _ = crates.metadata;
    _ = starlark.lexer;
    _ = starlark.ast;
    _ = starlark.parser;
    _ = starlark.eval;
    _ = starlark.rules;
}
