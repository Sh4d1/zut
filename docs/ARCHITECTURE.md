# zut — Architecture

> A state-of-the-art build system in Zig 0.16, with Rust and Zig as first-class
> languages. Hermetic, incremental, content-addressed, sandboxed, and built to
> grow into remote caching/execution.

This document is the design contract. It describes *what* the system is and
*why* the pieces fit together. The phased plan lives in [ROADMAP.md](./ROADMAP.md).

---

## 1. Design goals & non-goals

### Goals
- **Correctness by construction.** A build's output is a pure function of its
  declared inputs. Undeclared inputs are *physically unavailable* to actions
  (sandboxing), so "works on my machine" bugs become build errors.
- **Fine-grained incrementality.** Rebuild exactly what changed, no more. The
  unit of caching is the *action*, not the target or the crate.
- **Speed.** Parallel by default, content-addressed caching, early cutoff, and
  pipelined compilation (rustc metadata, zig objects).
- **Rust & Zig as peers.** A `rust_binary` may depend on a `zig_library` and
  vice versa, linked through the C ABI. Neither is a second-class bolt-on.
- **Remote-ready.** The local execution path is shaped like the Bazel Remote
  Execution API (REAPI) so remote caching and remote execution drop in without
  reworking the core.
- **Extensible.** Rules (`rust_binary`, `zig_library`, …) are *definitions* over
  primitives (providers + actions), authored in Starlark — not hardcoded into
  the engine.

### Non-goals (initially)
- Windows/macOS sandbox parity. Linux first (namespaces); other OSes get a
  weaker symlink-tree sandbox.
- Distributed remote execution cluster. We build the *protocol shape*, not the
  scheduler, in early phases.
- Full Bazel rule compatibility. We target Starlark *dialect* compatibility and
  rules that are portable in spirit, not bug-for-bug parity.

---

## 2. The big picture: five layers

A build flows through five layers. Each layer is a pure function of the previous
one, and **loading, configuration, and analysis are DICE keys** (see §4), so all
of it is incrementally memoized. Execution is keyed separately by the
content-addressed action cache (§3.3), not by a versioned DICE key.

```
  BUILD / .bzl files
        │   (Starlark evaluation — Phase 1; hand-written structs — Phase 0)
        ▼
  ┌──────────────────────┐
  │ Unconfigured target  │   nodes = (rule, attrs, dep labels)
  │ graph                │   "what targets exist"
  └──────────────────────┘
        │   (apply configuration: platform, flags, select())
        ▼
  ┌──────────────────────┐
  │ Configured target    │   nodes resolved under a concrete configuration
  │ graph                │   select() resolved, toolchains chosen
  └──────────────────────┘
        │   (analysis: run rule impl fns → providers + actions)
        ▼
  ┌──────────────────────┐
  │ Action graph         │   DAG of actions: (argv, env, inputs, outputs)
  │                      │   every input/output is a content digest
  └──────────────────────┘
        │   (execution: sandboxed, cached, parallel)
        ▼
  ┌──────────────────────┐
  │ Outputs in CAS       │   artifacts addressed by content hash
  └──────────────────────┘
```

The **loading → analysis → execution** split is the single most important
structural idea, inherited from Bazel/Buck2:

- **Loading & analysis are pure.** No process spawns, no clock, no network, no
  undeclared file reads. They turn source + config into an action graph and
  nothing else. This is what makes the action graph cacheable and the build
  deterministic.
- **Execution is the only impure phase**, and it is confined to sandboxes whose
  inputs are exactly the declared inputs.

---

## 3. Core data model

All names below are the canonical types; Zig modules mirror them (§9).

### 3.1 Labels
A `Label` names a target: `//path/to/pkg:name`, or `@repo//pkg:name` for an
external repo. Labels are the identity used throughout the graph and are how
dependencies are expressed in BUILD files.

### 3.2 Digests & the CAS
- **`Digest = { hash, size_bytes: i64 }`.** Matching REAPI, `hash` is a
  lowercase-hex string of the chosen digest function's output and `size_bytes`
  is signed. The internal representation is length-tagged, not a fixed `[32]u8`,
  so it survives a digest-function change.
- **Digest function is one build-global choice**, not per-call. Default
  **BLAKE3** (REAPI `DigestFunction` value `9` — it *is* a first-class REAPI
  function, so this is not an interop liability against a BLAKE3-capable
  backend), falling back to **SHA-256** (`1`) only when a remote backend
  advertises no BLAKE3 via `GetCapabilities`. The CAS, action cache, and all
  Action/Command digests **must** share one function; switching means a full
  re-hash (disjoint key space), so it is a deploy-time decision.
- **CAS (content-addressable store):** an on-disk store mapping `Digest → bytes`.
  Files, action outputs, serialized trees — everything addressable lives here.
  Writes are atomic (write-to-temp + rename); reads are verified on first load
  (BLAKE3's chunked tree enables streaming verification of large blobs).
- **Merkle directory trees:** a directory is a REAPI `Directory` with **three
  sorted, repeated fields** — `files` (`FileNode{name, digest, is_executable}`),
  `directories` (`DirectoryNode{name, digest}`), and `symlinks`
  (`SymlinkNode{name, target}`) — plus optional `node_properties`. Entries are
  sorted lexicographically by UTF-8 bytes of `name`; `is_executable` is part of
  the node, so the +x bit participates in the digest. Any deviation from this
  canonical form yields a different input-root digest and a total cache miss
  against a REAPI peer, so it is covered by a digest-stability conformance test.
  An action's *input root* is a single directory digest.

### 3.3 Actions
The execution primitive, split into `Command` and `Action` exactly as REAPI does
— the indirection lets actions that share a command but differ in inputs dedupe
the command blob, and it is part of what the canonical action digest hashes.

```
Command = {                      // stored as its own CAS blob
  argv:             [][]const u8,
  env:              []{name, value},  // explicit; no ambient inheritance
  output_paths:     [][]const u8,     // declared outputs (files OR dirs)
  working_directory:[]const u8,       // relative to input root; pinned
}

Action = {
  command_digest:   Digest,      // → the Command blob above
  input_root_digest:Digest,      // Merkle tree of all declared inputs
  timeout:          ?u64,
  salt:             ?[]const u8, // cache-namespace key; lets us evict a
                                 // poisoned shared cache without touching inputs
  do_not_cache:     bool,        // escape hatch for unavoidably non-det actions
  platform:         []{name, value},  // sorted Properties (OSFamily, etc.) —
                                 // REAPI v2.2 carries platform on the Action
}
```

The **action digest** = hash of the canonicalized `Action`. This is the cache
key. The **action cache** maps `action_digest → ActionResult`:

```
ActionResult = {
  output_files:       []{path, Digest, is_executable},
  output_directories: []{path, tree_digest},  // tree_digest → a Tree proto
  output_symlinks:    []{path, target},
  exit_code:          i32,
  stdout_digest:      Digest,
  stderr_digest:      Digest,
  execution_metadata: ExecutedActionMetadata,  // timings → Phase-5 traces
}
```

Output **directories** are full subtrees (`Tree` = root `Directory` + all
children), not flat file lists — `rustc` out-dirs and codegen dirs need this.
If the action digest is in the action cache (and `do_not_cache` is false), the
action does not run — its outputs are materialized from the CAS. This is the
same key whether the result came from a local run, a previous run, or (later) a
remote cache.

### 3.4 Providers
Analysis output. A rule's implementation returns **providers** — typed records
that downstream rules consume. E.g. a `RustLibraryInfo` provider carries the
`.rlib` artifact + its `--extern` name + transitive dep info; `DefaultInfo`
carries the default output(s). Providers are how rules compose without knowing
each other's internals.

---

## 4. DICE — the incremental computation engine

The heart of the system. DICE — the *dynamic* incremental computation engine
concept from Buck2, itself inspired by **Adapton** and **Salsa** (rust-analyzer)
— is a general memoizing graph that *all* phases run on top of.

**Model:**
- A **key** identifies a computation (e.g. `LoadBuildFile(pkg)`,
  `AnalyzeTarget(label, cfg)`). Each key type supplies an **equality function**
  on its value — this is a hard API requirement (see early cutoff below), not an
  optional detail.
- Computing a key may *demand* other keys; those demands are recorded as edges
  automatically (the **monadic** dependency model). The programmer never declares
  dependencies by hand. Tradeoff, stated plainly: dependencies are known only
  *after* execution (a verifying/constructive trace, in *Build Systems à la
  Carte* terms), so the engine cannot statically pre-schedule — we trade static
  schedulability for expressiveness, the same choice Buck2/Salsa/Shake make.
- Results are memoized. A global **revision** counter advances on input change;
  each memoized value carries `changed_at` and `verified_at` revisions.

**Invalidation with early cutoff (backdating):**
- Validation walks a dirty key's dependencies, comparing each dependency's
  `changed_at` to the dependent's `verified_at`. A key recomputes **only when
  demanded** and only if a dependency actually changed.
- When a recomputed value equals its previous value (per the key's equality
  function), the engine **backdates** its `changed_at` so dependents see
  "unchanged" and skip — this is *early cutoff*. The highest-leverage instance
  for us is the **`.rmeta` boundary**: a change that doesn't alter a crate's
  metadata cuts off before downstream type-checking.

**Durability tiers:** keys are tagged by durability — pinned toolchains and
third-party crates are *high* durability (change rarely), workspace sources
*low*. Validation can skip walking high-durability subgraphs when no
high-durability input moved, which is the single biggest win for the Rust use
case (thousands of crate nodes that almost never change).

**Concurrency, cancellation, cycles:**
- Keys compute in parallel up to a worker pool; the graph deduplicates concurrent
  demands (one computation, many waiters) and never speculatively computes.
- Computations **suspend and resume** (coroutine model) rather than restart —
  deliberately *unlike* Bazel's Skyframe, whose restart-on-missing-dep model is
  quadratic without careful state caching.
- A new revision arriving mid-build must **cancel** in-flight tasks cleanly
  (matters most for the Phase-5 daemon).
- Cycles are detected at runtime (stack-based, during demand), since the monadic
  model only reveals them on execution.

**GC / memory:** the DICE graph grows monotonically and, in the persistent
daemon (Phase 5), persists *across* builds — so it needs an explicit eviction
policy (LRU on memoized values, retaining edges; or a version-window). This is a
known Salsa/rust-analyzer pain point and is treated as a first-class Phase-5
risk, not an afterthought.

**Relationship to the action cache:** `ExecuteAction` is *not* a versioned DICE
key. DICE memoizes the *analysis* that produces an action digest; the
content-addressed **action cache** (§3.3) memoizes the action's *result*. Early
cutoff at analysis (same action digest ⇒ same result) is what avoids
re-execution — DICE and the action cache are two distinct, complementary caches.

Why a general engine rather than a static action DAG: it makes *loading and
analysis* incremental too, not just execution. Editing one BUILD file re-loads
one package and re-analyzes only affected targets — the Buck2 property that keeps
graphs with hundreds of thousands of targets responsive.

---

## 5. Front-end: Starlark

Starlark is the authored surface. zut targets the Starlark **core language**
(per the bazelbuild/starlark spec) plus a **subset of Buck2's rule-authoring
API** — explicitly *not* BXL, not a full type checker, not bug-for-bug provider
parity. "Buck2-compatible" is scoped to that subset; the rule API is a large,
evolving surface and chasing full parity would be a treadmill.

It is chosen because it is *designed* for the constraints loading/analysis
demand:

- **No `while`, finite `for` only:** all iteration is over finite sequences.
- **Recursion policy is a deliberate knob.** Vanilla Starlark forbids recursion
  entirely (making it non-Turing-complete and guaranteed-terminating); Buck2's
  starlark-rust *enables* recursion as an extension. These pull against each
  other — we **keep recursion disabled** to preserve the termination guarantee,
  accepting that some recursion-relying Buck2 prelude code won't port verbatim.
- **No ambient I/O — but this is an obligation on *us*.** Starlark cannot read
  the clock, network, or arbitrary files; the guarantee only holds if zut's
  *builtins* (the `ctx.actions`, provider constructors, importer surface we
  expose) are themselves pure. That is an explicit invariant (§10).
- **Frozen immutability:** once a module finishes loading, its values are frozen
  and shareable across threads — which is exactly what DICE wants.

**Decision: we write our own Starlark in Zig** (not embed starlark-rust over FFI).
The usual "embed the mature library" wisdom is weak here: the interpreter's output
is the *live object graph the whole analysis phase walks* — providers, `attrs`,
`cmd_args`, frozen values — and those values must integrate with DICE's per-key
equality functions and content-hashing for early cutoff. An FFI boundary runs
straight through the core data model, taxing the hottest path; and embedding Rust
would force a cargo/rustc dependency into zut's own bootstrap (a Zig tool that
builds Rust shouldn't *need* Rust to build itself). Owning the value
representation is a requirement, not duplicated effort. We do not target running
unmodified Buck2 preludes — the one case where embedding would clearly win — so
that argument doesn't apply.

Scope strategy that makes this tractable:
- **Subset-first, grow on demand.** Implement only what the prelude needs:
  `load()`, `def`, core types, `if`/`for`/comprehensions, `struct`, `rule()`,
  `attrs.*`, `glob()`, `select()`. **Parse-and-ignore type annotations** at first.
  Defer bignum (start i64 + checked overflow), floats (Bazel disabled them
  historically), and the gradual type checker — possibly indefinitely.
- **Tree-walker, not a VM.** Lexer → recursive-descent parser → name-resolution
  pass → AST tree-walk over a frozen-value heap. Correct before fast; loading is
  DICE-memoized and never the build bottleneck, so a bytecode VM is a later,
  optional optimization.
- **Grade against the spec suite.** Wire the `bazelbuild/starlark` conformance
  `.star` corpus in as our test target so correctness is a number, not a vibe.

**Pipeline:** `lexer → parser (AST) → evaluator → values`. Two file roles:
- **BUILD files** call rule functions to *declare targets* (data).
- **`.bzl` files** define rules and macros, loaded via `load()`.

**Rules as code.** `rust_binary` is a Starlark `rule()` whose `impl` function
receives an `AnalysisContext` (`ctx`) and returns providers + registered actions.
We mirror Buck2's API shapes, *not* Bazel's: attributes via composable
combinators (`attrs.list(attrs.source(), default=[])`, not Bazel's `attr.*`);
actions via `ctx.actions.run(cmd_args(...))` where `cmd_args` captures inputs and
outputs; providers like `DefaultInfo`/`RunInfo`. The rule prelude
(`//rules:rust.bzl`, `//rules:zig.bzl`) supplies the language logic. Phase 0
hardcodes these in Zig — and the Zig provider/action API is shaped like the Buck2
signatures *now*, so Phase 1 lifts them to Starlark without reshaping the graph
contract.

**Staging:** Phase 0 skips the interpreter — the build graph is hand-written Zig
structs feeding the same `Action`/provider types. The interpreter, when written,
simply *produces* those types, so nothing downstream changes.

---

## 6. Configuration

Between loading and analysis, the unconfigured graph is resolved under a
**configuration** — a set of typed key/values (target OS/arch, opt level,
feature flags). This is what makes `select({...})` work and what lets the same
target build for multiple platforms.

- **Phase 0–1:** a single implicit host configuration. `select()` parses but
  resolves trivially.
- **Later:** platforms, `select()`, and **transitions** (a dep built under a
  *different* configuration, e.g. a build-script tool compiled for the host while
  its consumer targets another arch). Transitions are why the configured graph
  is distinct from the unconfigured one.

---

## 7. Execution & sandboxing

Execution is the only impure phase and is the source of all the correctness
guarantees, so it is sandboxed from day one.

**Local executor:**
1. Materialize the action's input root (Merkle tree) into a work directory —
   from the CAS, using hardlinks where safe to avoid copies.
2. Run the command **inside a sandbox** with only those inputs visible.
3. Capture declared outputs back into the CAS; record the `ActionResult` in the
   action cache.
4. Undeclared outputs are discarded; reads of undeclared paths fail.

**Sandbox strategy — a capability ladder, probed at startup, with the active
tier surfaced to the user.** Unprivileged user namespaces are *frequently
blocked* in 2026 (Ubuntu 23.10+/24.04 restrict them via AppArmor; default
Docker/CI seccomp blocks `CLONE_NEWUSER`), so namespaces cannot be the only real
sandbox. Note: only **Bazel** ships a local namespace sandbox; **Buck2 has none**
and enforces hermeticity on the remote path — so this is Bazel-precedented, not
Buck2-precedented.

1. **Namespace tier (best).** `unshare` into user + mount + **PID + IPC + UTS**
   (+ optional **net**) namespaces, action running as **PID 1 with a reaper** so
   leaked subprocesses (proc-macro servers, test daemons) are reliably killed.
   Sequence matters and is easy to get silently wrong: remount root
   `MS_REC|MS_PRIVATE` first; write `/proc/self/setgroups = "deny"` *before*
   `gid_map`; `pivot_root` (not `chroot`) into the input tree; bring `lo` up if
   the net namespace is "deny" rather than "absent." Bind the input tree
   read-only, a fresh writable `/tmp`, the toolchain, nothing else.
2. **Landlock(+seccomp) tier (key addition).** When userns is blocked but the
   kernel is ≥5.13, **Landlock** restricts filesystem access *unprivileged* —
   it survives Ubuntu's AppArmor restriction and works in many CI containers.
   ABI-probed at runtime; a small seccomp allowlist adds syscall-level
   determinism. This is the tier that makes "sandbox from day one" hold in CI.
3. **Prep mode (non-hermetic, last resort).** A symlink/hardlink input tree +
   `chdir` + scrubbed env. This is **not a sandbox** — it cannot block
   absolute-path reads, network, or stray writes — so it is labelled as such,
   emits a visible warning, and **fails `--strict-hermetic` builds**.

**Determinism aids (ordered by impact for Rust/Zig):** path remapping
(`--remap-path-prefix` / a stable work-dir path) first — this, not timestamps, is
what makes rustc/zig output reproducible; then pinned toolchain digest, explicit
env only (no inherited environment), stable `PATH`, fixed locale.
`SOURCE_DATE_EPOCH` is a secondary aid (rustc embeds no build timestamp by
default; it mostly affects user code).

**REAPI shape:** because an action is `(input-root digest, command, platform) →
ActionResult`, the local and remote executors share one interface. The action
cache is REAPI's `ActionCache`; the CAS is its `ContentAddressableStorage`. But
"swap the executor" is the *direction*, not a free lunch — three things differ
and are designed for from the start:
- **Not all actions are remotable.** The executor exposes a capability
  (remotable / local-only) and a hybrid policy (à la Buck2's
  `--prefer-local`/`--remote-only`); local-only toolchains or absolute-path deps
  stay local.
- **Materialization is asymmetric.** Local hardlinks from CAS; remote *uploads*
  missing blobs (`FindMissingBlobs` + ByteStream) and the worker materializes —
  an "ensure-present-remotely" step with no local analog.
- **Outputs are digests, fetched lazily.** Outputs are modelled as digests with
  **deferred materialization** (download only when a local consumer needs them);
  a virtual/FUSE filesystem (Buck2's approach) makes this transparent. This is a
  Phase-4/5 concern but the output model accommodates it now rather than
  assuming outputs are always local bytes.

---

## 8. Language support

### 8.1 Rust (own the graph)
We do **not** shell out to cargo for builds. The engine drives `rustc`
per-crate, which is what unlocks fine-grained caching and hermeticity.

- **Rules:** `rust_library`, `rust_binary`, `rust_test`, `rust_proc_macro`.
- **Invocation:** `rustc --crate-name N --edition E --emit=… --extern dep=<rlib>
  -L … --out-dir … --error-format=json --json=artifacts src/lib.rs`, with
  compiler-internal incremental **disabled by omitting `-Cincremental` entirely**
  (`-Cincremental=no` would create a dir literally named "no"). Caching is zut's
  job, not rustc's.
- **Pipelined compilation (two actions, two edges).** Unlike cargo (which emits
  rmeta+rlib from *one* process), zut splits — as Buck2's prelude does — into a
  **`--emit=metadata`** action (`.rmeta`) and a **`--emit=link`** action
  (`.rlib`). Type-check/metadata consumers edge to a dep's `.rmeta` (so B's
  type-checking starts before A's codegen); codegen and the final link still edge
  to the dep's `.rlib`. The `--json=artifacts` stream tells zut exactly when the
  `.rmeta` lands to release downstream consumers.
- **Build scripts (`build.rs`) — a first-class subsystem, not a footnote.** Most
  of crates.io (`*-sys`, `serde_derive`, `prost`, …) runs a build script that
  emits `cargo::rustc-cfg/-env/-link-*` directives that *change* how the crate
  compiles. Modelled (like reindeer/`rules_rust`'s `cargo_build_script`) as a
  **compile-script** action + a **sandboxed run-script** action (network denied,
  scrubbed env) whose parsed stdout becomes a provider feeding the crate's rustc
  action — plus a **fixups** mechanism for scripts that probe the host and can't
  run hermetically.
- **Proc macros need a host transition.** A `proc-macro` crate is built
  `--crate-type proc-macro` (host dylib, dlopen'd by rustc during the consumer's
  compile), so it builds under the *exec/host* configuration — the same
  transition kind build-script tools need. This is pulled forward (see Roadmap),
  since serde/tokio/thiserror all pull proc-macro deps.
- **Third-party (crates.io):** resolve with `cargo metadata` (the **resolver**,
  never the builder), then **fetch separately** — vendored / CAS-fetched keyed by
  the `Cargo.lock` SHA-256 checksums, network off at build. Feature resolution is
  done **per target platform** to match Cargo's resolver-v2 unification (host vs
  target split), and absolute paths in `cargo metadata` output are scrubbed.
- **Linking & sysroot:** rustc itself drives the final link of rlibs + native
  libs (consuming build-script `-link-*` flags); the pinned **sysroot `std`/`core`
  rlibs are declared inputs** to every link action (the *host* std for
  proc-macros/build-scripts). `-Csplit-debuginfo` is pinned for byte-repro.
- **Toolchain:** a pinned `rustc`/`rust-std` is a declared input to every Rust
  action, so a toolchain bump invalidates precisely the Rust actions.
- **Input cross-check:** `--emit=dep-info` lets zut verify its declared input
  root matches what rustc actually read (strengthens invariant #2).

### 8.2 Zig
- **Rules:** `zig_library`, `zig_binary`, `zig_test`, `zig_object`.
- **Invocation:** drive the Zig 0.16 CLI, e.g. `zig build-lib -static -fPIC
  -femit-bin=<out.a> --dep helper -Mmain=root.zig -Mhelper=helper.zig`. The
  driver must encode the 0.16 module-flag rules precisely: `--dep` binds to the
  *next* `-M`; the first `-M` is the main module; `-Mstd` (no src) wires std;
  per-module flags (`-O`, `-target`, `-mcpu`) reset at each `-M` boundary;
  `-femit-bin` names the output. (`--mod=` does not exist in 0.16.) The pinned
  `zig` compiler is a declared input.
- Build-time codegen and `@import` graphs are expressed as action inputs so they
  cache correctly.

### 8.3 Cross-language linking (the "first-class" payoff)
Both languages emit relocatable objects / static libraries and speak the C ABI,
so `rust_binary → zig_library` (or the reverse) is an edge in the same graph —
but it is **not** a no-policy "ordinary link." Real, reproducible complications
force explicit decisions:

- **`zig cc` is the cross-language link driver.** It resolves PIE relocation
  cases the bare system linker rejects and bundles `compiler_rt`; it's the proven
  path (`cargo-zigbuild` is built on it).
- **PIC/PIE is a configuration-level invariant.** Relocatable Zig libs are built
  `-fPIC`; a non-PIC `.a` fails to link into Rust's PIE-default output with an
  `R_X86_64_32S … can not be used when making a PIE object` error.
- **Rust runtime symbols.** A Rust `staticlib` consumed by Zig drags in
  libunwind symbols; cross-linked Rust staticlibs default to **`panic =
  "abort"`** to drop the unwinder (else add `unwind`/libc++, with a musl caveat).
- **One `compiler_rt` provider.** Zig and Rust both ship runtime intrinsics;
  the link action picks a single provider (`-fno-compiler-rt` on the Zig side
  where libc/Rust already supplies them) to avoid duplicate-symbol collisions.
- **C-ABI contract.** Boundary functions are `export fn … callconv(.c)` (Zig — it
  is lowercase `.c` in 0.16; `.C` is a hard error) / `#[no_mangle] extern "C"`
  (Rust), passing only C-ABI types (pointer+len, no Zig slices/error-unions).

These are realized as providers (`CcInfo`-like: the archive + link flags + the
runtime/PIC policy) plus a `zig cc` link action — cached and sandboxed like any
other, but with the policy above baked into the rule, not left to chance.

> **Toolchain stability note:** zut is itself written in Zig 0.16, which is
> pre-1.0 and breaks across minors (the `.C`→`.c` removal and the new `Io`
> interface are concrete examples). Pin an exact `0.16.x` and expect churn on
> bumps — for zut's own source and for any Zig it generates.

---

## 9. Code layout (Zig)

> **Status:** this is the *target* layout. The current tree is flatter —
> `Action`/`ActionResult` live in `core/action_cache.zig` (not `graph/`), the rule
> prelude is in-Zig (`starlark/rules.zig`, not `//rules:*.bzl` yet), and
> `graph/`, `config/`, `cli/` don't exist yet. It's the destination, not a
> description of HEAD.

```
zut/
  build.zig
  build.zig.zon
  src/
    main.zig              # entry point
    cli/                  # build | run | test | query | clean, arg parsing
    core/
      digest.zig          # BLAKE3 (pluggable hasher), Digest
      cas.zig             # content-addressable store (on disk)
      action_cache.zig    # action_digest -> ActionResult
      merkle.zig          # Directory trees / input roots
    dice/
      engine.zig          # demand graph, versions, early cutoff
      key.zig             # key identity + interning
      graph.zig           # node/edge storage, invalidation
    graph/
      label.zig           # //pkg:name parsing & interning
      target.zig          # unconfigured & configured nodes
      provider.zig        # provider records (DefaultInfo, RustInfo, CcInfo…)
      action.zig          # Action, ActionResult
    config/
      configuration.zig   # platforms, select(), (transitions later)
    starlark/             # Phase 1: lexer, parser, eval, value, frozen heap
    rules/                # Phase 0: native rule impls; Phase 1: prelude bridge
    exec/
      executor.zig        # local executor interface (+ remote later)
      sandbox_linux.zig   # namespace sandbox
      sandbox_symlink.zig # portable fallback
      spawn.zig           # process spawn, output capture
    langs/
      rust.zig            # rustc driver + cargo-metadata importer
      zig.zig             # zig compiler driver
  rules/                  # Phase 1: rust.bzl, zig.bzl, cc.bzl (Starlark prelude)
  docs/
    ARCHITECTURE.md
    ROADMAP.md
```

---

## 10. Invariants (the contract every component upholds)

1. **Loading & analysis never touch the world.** No spawn, no clock, no network,
   no undeclared read — including via zut's *own* builtins: every host-provided
   Starlark builtin (`ctx.actions`, provider constructors, importer surface) is
   pure. Violations are bugs, not features.
2. **Every action input is declared and content-addressed.** If an action reads
   it, it is in the input root. The sandbox enforces this — and only the
   namespace and Landlock tiers actually *do*; "prep mode" is non-hermetic and
   fails `--strict-hermetic`.
3. **A cacheable action's digest fully determines its result.** Same digest ⇒
   reuse from cache, no execution, no hidden state in keys. Genuinely
   non-deterministic actions must set `do_not_cache` rather than lie about it.
4. **DICE keys are pure functions of their demanded keys**, with an explicit
   per-key equality function. No memoized value depends on anything not recorded
   as an edge.
5. **Local and remote execution share one interface — with declared
   capabilities.** Each action is tagged remotable or local-only; a remotable
   action is expressible as a REAPI action. Compiler-internal incremental state
   is disabled (rustc/zig) so results carry no cross-invocation hidden state.

These are what "state of the art" reduces to operationally: break one and you've
reintroduced the class of bug the whole design exists to prevent.
