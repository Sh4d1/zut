# Design: crates.io importer

Status: **builds real crates.io projects end-to-end.** `zut fetch` downloads each
locked crate (built-in TLS, parallel), checksum-verifies + unpacks into a CAS Tree,
runs `cargo metadata` for the blueprint (edition, resolved features, deps/macros,
build scripts), writes `.zut/crates.lock` + generates `//crates/BUILD`. `zut build`
then builds the vendored graph hermetically under the namespace sandbox.

Verified building + running, from crates.io:
- **serde + serde_json + `#[derive(Serialize)]`** (11 crates, build scripts +
  proc-macro) → `{"x":3,…}`.
- **regex** (5 crates) → extracts emails; rebuild fully cached.
- **clap with derive** (21 crates: clap_derive proc-macro + 2 build scripts) → a
  `#[derive(Parser)]` CLI with generated `--help`.
- **tokio with `#[tokio::main]`** (rt-multi-thread/macros/time/sync; tokio-macros
  proc-macro + proc-macro2/quote build scripts) → an async mpsc/spawn/timer program.

**Benchmark (clean tokio build, 22 cores, debug rustc output, deps pre-fetched).**
With a **ReleaseFast-built `zut`** (the fair comparison — cargo is release too):
cargo ~3.2s · zut namespace (hermetic) **~3.1s** · no-op zut 0.06s / cargo 0.02s ·
touch-app zut 0.22s / cargo 0.10s. zut's hermetic build is on par with cargo. (A
Debug-built zut was ~4.4s; build `zut` with `-Doptimize=ReleaseFast` for real use.)
Two fixes got here: (1) pure-Rust links use rustc's default linker, not `zig cc`
(whose runtime rebuilt against the sandbox's ephemeral cache every link, ~10s/link
→ namespace tokio was 44s); (2) introspection via `zut build --profile` (per-action
wall time + total CPU + peak RSS from getrusage) confirmed `syn`+`tokio` dominate.

Implemented: HTTPS+parallel fetch, manifest, source-Tree graft primitive, cargo
metadata (edition/features/deps/macros), build scripts (cfg + OUT_DIR + the cargo
env incl. CARGO_CFG_*/CARGO_PKG_*/RUSTC), absolute-OUT_DIR compile wrapper,
proc-macro `--extern proc_macro` + transitive dylib propagation, input dedup for
diamond deps.

Remaining for broader coverage: package-scoped output paths (two versions of one
crate — see prereq #4); build scripts with their OWN build-dependencies; build-script
`rustc-env`/`rustc-link-*` directives; the fixups mechanism for crates that hit the
network / need system libs (bindgen→libclang); cross-compile host/exec transition;
pinned toolchain for cross-machine cache.
The goal: build a multi-crate Rust workspace whose dependencies come from
crates.io — serde/tokio-class, including `build.rs` and proc-macro crates —
hermetically and incrementally, on top of the rules zut already has
(`rust_library`/`rust_binary`/`rust_test`/`rust_proc_macro`/`rust_build_script`,
output-directory capture, the parallel scheduler).

## The core tension: network vs hermeticity

zut's build sandbox is **network-denied** (a fresh net namespace) — that's a
feature. But fetching crates needs the network. The resolution: a **two-phase**
design with a hard boundary.

1. **`zut fetch` — network ON, build OFF.** Reads `Cargo.lock`, downloads each
   locked crate, verifies its checksum, unpacks it into the CAS. This is the only
   step that touches the network, it produces nothing but content-addressed blobs,
   and it's fully reproducible (every artifact is checksum-pinned by the lockfile).
2. **`zut build` — build ON, network OFF.** The hermetic sandbox builds the
   fetched sources. No network, no surprises.

This mirrors Bazel `crate_universe` / Buck2 `reindeer`: resolve+fetch is a
separate, vendoring step; the build graph only ever sees vendored, pinned inputs.

## Resolution: reuse cargo (as a toolchain tool), don't reimplement

The dependency/feature resolver (SemVer selection, resolver-v2 feature
unification, per-platform `cfg(...)` dep activation) is large and subtle. **Do not
reimplement it.** Use the lockfile + `cargo metadata` — but **cargo is not an
ungoverned host binary, it's part of the rust toolchain.** `cargo` ships in the
same rustup toolchain directory as `rustc` (it's in the sysroot `bin/`), so it's
discovered + version/stamp-tracked as `ctx.toolchain.rust.cargo` exactly like
`rustc`, folded into the cache identity, and a CAS input once the pinned-toolchain
work lands. `cargo metadata` runs in the **network-on `fetch` phase** (where the
downloads happen anyway); with a committed `Cargo.lock` it runs `--offline
--frozen` (resolution purely from the lockfile — no network), which becomes fully
hermetic once the registry index is vendored too. The hermetic *build* phase never
invokes cargo.

- `Cargo.lock` gives the exact pinned set: `[[package]] name, version, source,
  checksum`. This is our fetch list and the integrity source.
- `cargo metadata --format-version 1 --filter-platform <host-triple>
  --frozen` gives the resolved graph for the target platform: per package, its
  dependencies (renamed/optional resolved), the **resolved feature set**, the
  targets (lib/bin/build-script/proc-macro), edition, and `links`. `--frozen`
  forbids network + lockfile changes (we've already fetched).

`cargo metadata` runs once at import time (it may touch the registry index unless
the index is vendored; run it inside `zut fetch` where network is allowed, or
require a pre-existing `Cargo.lock` + offline index). Its JSON is the blueprint for
the generated graph.

## Fetch phase detail

For each `[[package]]` with a registry source:

- Download `https://static.crates.io/crates/<name>/<name>-<version>.crate`
  (a gzipped tar). Honor the lockfile `checksum` (sha256) — **verify before use**;
  a mismatch is a hard error.
- Unpack into a CAS **Tree** (we have `merkle.snapshotDir` / Tree capture). The
  crate's source tree becomes a content-addressed input, keyed by
  `(name, version, checksum)` — so fetch is idempotent and shareable.
- Record a small lockfile→tree manifest under `.zut/` (or derive it deterministically)
  so `zut build` can map each crate to its source Tree without re-fetching.

Git and path sources: git deps pin a rev (fetch + checksum the tree); path deps
are local (already in the workspace). Both later; registry first.

## Generated build graph

From `cargo metadata`, emit a **committed, generated `BUILD` file** (e.g.
`//crates/BUILD`) — rule *calls*, one target per crate — that `load()`s the
shipped rust-rules prelude (`//rules:rust.bzl`). It's a `BUILD`, not a `.bzl`,
because these are targets, not definitions; first-party code depends on them via
ordinary labels (`//crates:serde`), and the file is reviewable in a PR (you see
exactly what's built, with which features). (This is also the forcing function to
finally ship the rules as a committed `//rules` prelude instead of test consts.)
Targets use the rules we already have:

- **lib** → `rust_library(crate_name, crate_root=<lib target src>, srcs=<the
  crate's source Tree>, edition, deps=[resolved deps], features→`--cfg
  feature="x"`)`. The source Tree is materialized via the output-dir/`addTree`
  mechanism (an input subtree), so we don't copy thousands of files.
- **proc-macro** → `rust_proc_macro` (host==target today; needs the host/exec
  transition to cross-compile).
- **build script** → `rust_build_script`: compile `build.rs`, run it
  network-denied with the cargo env (`CARGO_MANIFEST_DIR`, `CARGO_PKG_*`,
  `TARGET`/`HOST`, `OPT_LEVEL`, `PROFILE`, `CARGO_FEATURE_*`), capture
  `cargo::rustc-cfg`/`rustc-env`/`rustc-link-*` directives + `OUT_DIR` codegen.
  This is where most real-world friction lives (see Fixups).
- Features become `--cfg feature="<f>"` on the crate compile (and
  `CARGO_FEATURE_<F>=1` in the build-script env). Optional deps gated by features
  are included/excluded per the resolved set.

`deps` edges use crate Trees + the existing transitive `.rlib` propagation. The
parallel scheduler then builds the (often wide) third-party graph concurrently.

## Hard parts / open questions (where this gets real)

1. **Feature unification correctness.** `--filter-platform` + resolver v2 from
   `cargo metadata` is the source of truth; we must apply exactly the features it
   reports per crate, and set `CARGO_FEATURE_*` consistently for build scripts.
   Workspace-wide unification means a crate's feature set depends on the whole
   graph — so it's computed once, globally, not per-target.
2. **`build.rs` in the wild.** Common patterns we handle: cfg detection (`autocfg`),
   version stamping, `OUT_DIR` codegen (bindgen-lite, `prost`/`tonic` generators
   that only need the toolchain). Patterns that break hermeticity and need a
   **fixups** mechanism (per-crate overrides, like reindeer's `fixups.toml`):
   scripts that hit the network, read absolute system paths, need extra tools
   (e.g. `bindgen` → libclang as a declared tool dep), or emit
   `rustc-link-lib`/`-search` for **system** libraries (must become declared inputs
   or documented system deps). `rustc-env` + link directives need the same
   `@argfile`/env wiring as cfg (a small extension of the current build-script rule)
   plus an output-file capture, not just OUT_DIR.
3. **Sysroot / std.** Crates link `std` from the toolchain sysroot. Today the
   toolchain is read from the (read-only) host, not a CAS input — so cross-machine
   cache sharing isn't sound yet (the pinned-toolchain work). Local builds are fine.
4. **proc-macro / build-script host transition.** When the target ≠ host
   (cross-compiling), proc-macros and build scripts must be built for the host.
   Single-platform works now; the transition is its own (Phase-3) feature.
5. **Scale.** A real dep tree is hundreds of crates → hundreds of `rustc`
   invocations. The parallel scheduler + content-addressed cache make this
   tractable; the importer must generate the graph efficiently (don't re-run
   `cargo metadata` per build — cache the blueprint keyed by the `Cargo.lock` hash).

## Remaining build order (concrete)

The offline core is done. The rest, smallest shippable step first:

1. ~~**HTTPS download**~~ **DONE.** `crates/fetch.zig` `download()` GETs the crate
   over HTTPS (`std.http.Client`, system CA bundle rescanned up front) → bytes →
   `archive.unpackToTree` (checksum-verified). URL construction + manifest are unit-
   tested; the unpack path is tested against a real fixture; verified live.
2. ~~**Fetch manifest**~~ **DONE.** `.zut/crates.lock` — one TSV line per crate
   (`name version checksum tree_hex tree_size`), sorted/deterministic. `zut build`
   reads it (registerVendored) → `addVendoredTree`. Fetch is idempotent: a crate
   whose Tree is still in the CAS is reused, not re-downloaded.
3. ~~**Source-Tree input primitive**~~ **DONE.** A `crate_tree("<name> <version>",
   mount)` builtin resolves a fetched, checksum-pinned source Tree (registered by
   `addVendoredTree`, keyed `"<name> <version>"`) and returns a directory File
   handle; listing it as an action input grafts the whole subtree at `mount` via
   the existing `merkle.addTree`, so no files are copied. Consumed by the new
   `crate_library` rule (`src_tree = attrs.file()`, `crate_root` relative to the
   mount, `features` → `--cfg feature="x"`). Proven end-to-end (offline, with a
   real `.crate` fixture standing in for the download): unpack → register → a
   `crate_library` builds from the grafted Tree → a `rust_binary` links and runs
   it. The `attrs.file()` kind was added to pass a File handle through `ctx.attr`.
4. **`cargo metadata` blueprint** (`fetch` phase, `--frozen --filter-platform`):
   per crate → edition, lib/bin/proc-macro/build-script targets, resolved features,
   `links`. Cache keyed by the `Cargo.lock` hash (don't re-run per build).
5. ~~**`//crates/BUILD` generator**~~ **DONE (libraries).** `crates/gen.zig`
   renders a deterministic, sorted `//crates/BUILD` of `crate_library(...)` calls
   from a `[]Crate` model: per crate the `crate_tree(...)` src graft, `crate_root`
   under the mount, `features`, and `deps` labels (`//crates:<name>-<version>`).
   Proven end-to-end: render the model → write `crates/BUILD` → a first-party
   binary deps on the generated target → it loads the package on demand and builds
   hermetically. proc-macro/build-script crates extend the per-crate `kind` once
   their metadata plumbing lands; still needs prerequisite #4 (package-scoped
   output paths) before two versions of one crate can coexist.
6. ~~**`zut fetch` CLI**~~ **DONE.** `zut fetch [Cargo.lock]` orchestrates parse-lock
   → download/reuse each registry crate → unpack → write manifest → generate
   `//crates/BUILD` (deps wired from the lock's edges; edition/features are the
   `cargo metadata` step #4, still pending). `zut build` auto-registers the manifest.
   Downloads are currently sequential — parallelizing them is a follow-up.

## Suggested first slice

Smallest end-to-end vertical: a workspace depending on **one** small, pure-Rust,
no-build-script crate (e.g. `cfg-if` or `itoa`):
`zut fetch` (download + checksum + CAS Tree) → generate a `rust_library` for it →
a `rust_binary` that uses it → hermetic build. Then add: a crate with features, a
crate with a simple `build.rs` (cfg only), then a proc-macro crate (e.g. a small
derive), then the fixups mechanism for the messy ones.

## Decisions (resolved)

- **Vendoring target:** a committed, generated **`BUILD`** file (`//crates/BUILD`)
  of rule calls — auditable in review, composes via normal labels, reuses the
  loading path. Not a `.bzl` (that's for rule *definitions*). Requires shipping the
  rust rules as a committed `//rules` prelude.
- **Resolution:** reuse `cargo metadata`, but **cargo is a toolchain tool**
  (`ctx.toolchain.rust.cargo`), discovered + version-tracked like rustc and a CAS
  input under the pinned-toolchain plan — not an ungoverned host dependency. Run it
  in the network-on `fetch` phase (`--offline --frozen` with a committed
  `Cargo.lock`; fully hermetic once the index is vendored). Don't reimplement the
  resolver.
- **Fetch transport:** built-in HTTPS (`std.http.Client` + `std.crypto.tls`), so
  the fetch tool has no external dependency.

## Prerequisites this surfaces (do before/with the importer)

1. ~~**Ship the `//rules` prelude**~~ **DONE.** `rules/rust.bzl`/`rules/zig.bzl` are
   embedded and resolved via `load("@builtin//:…")`; the generated `//crates/BUILD`
   and real workspaces both load them.
2. ~~**Multi-package labels.**~~ **DONE.** A `BUILD` per package, loaded on demand;
   `//crates:serde` resolves and `load()`s across packages; analysis is demand-rooted.
3. **cargo as a toolchain tool** + the host triple (already probed) — small. NEXT.
4. **Package-scoped output paths.** Output paths are currently derived from the bare
   target name (`lib<crate_name>.rlib`, `<name>_out`), so two packages that declare
   the same output path collide. This *fails loudly* today (duplicate-output error,
   no corruption) and doesn't bite single-name workspaces, but vendoring **two
   versions of the same crate** (`//crates/foo-1.2.3` and `//crates/foo-2.0.0`, both
   `crate_name = "foo"` → both `libfoo.rlib`) will hit it. Fix when the importer
   lands: scope declared outputs under the target's package (and thread the matching
   `-Ldependency=<pkgdir>` into `_wire`, since rlibs would no longer be flat at the
   execroot root). Until then, target names are validated to a safe charset so the
   names are at least filesystem/shell-safe.
