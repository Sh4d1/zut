# zut — Roadmap

Phased plan. Each phase ends with a **demoable, tested capability** and exercises
the [invariants](./ARCHITECTURE.md#10-invariants-the-contract-every-component-upholds).
Order is chosen so the hardest, most novel engineering (engine, CAS, sandbox) is
de-risked first and the Starlark front-end slots onto a stable graph contract.

---

## Phase 0 — Vertical slice (no interpreter)

**Goal:** build one Rust+Zig "hello world" end-to-end through the real engine,
with the build graph hand-written as Zig structs. Proves the spine.

The graph is authored directly against `graph/action.zig` and provider types —
the exact types the Starlark front-end will later emit. This is the slice where
all the genuinely hard parts get built.

Workstreams:
1. **`core/digest` + `core/cas`** — BLAKE3 digests; on-disk CAS with atomic
   writes and verified reads.
2. **`core/merkle`** — build an input-root directory tree from a file set; hash it.
3. **`graph/action` + `graph/provider`** — the `Action`/`ActionResult`/provider
   records.
4. **`dice/engine`** — minimal demand graph: keys, memoization, parallel compute,
   transitive invalidation, early cutoff. (Single-process, in-memory first.)
5. **`exec/executor` + sandbox capability ladder** — materialize input root,
   run the action, capture declared outputs to CAS, write the action cache entry.
   Build the ladder in order of value: `sandbox_namespace` (user+mount+pid+ipc+uts
   namespaces, PID-1 reaper, `pivot_root`, `setgroups`/`gid_map` ordering),
   then the **`sandbox_landlock`** tier (the one that holds in CI), then
   `prep_mode` explicitly marked non-hermetic. Probe + report the active tier.
6. **`langs/zig` + `langs/rust`** — drive `zig build-lib` and `rustc` for a single
   crate each. Treat the **cross-language link as its own de-risking task**:
   `-fPIC` policy, `zig cc` as the link driver, and the Rust `panic = "abort"` /
   compiler_rt decision are exactly the "not ordinary" parts that belong in
   Phase 0 (`rust_binary` ← `zig_library` staticlib over the C ABI).
7. **`cli build`** — assemble the hand-written graph, run it through DICE.

**Done when:** `zut build //hello` compiles a Zig static lib and a Rust binary
that calls into it, sandboxed at the namespace *or* Landlock tier (not prep
mode); a no-op rebuild does zero work; touching the Zig source rebuilds only the
Zig lib + the final link (early-cutoff/backdating verified); and a CI run on a
userns-restricted container still gets a real sandbox.

**✅ DONE.** The slice builds **and runs** a Rust binary linking a Zig library
**under the namespace sandbox tier** (sandbox smoketest: `zut_add(2,40) = 42`),
no-op rebuild does zero work, and editing a source rebuilds only the affected
chain (early cutoff verified — via DICE). The sandbox ladder (prep | namespace |
landlock) is in.

> **Integration status:** ✅ both drivers run actions through the
> `CachedExecutor` (action digest → `ActionCache` → run/store; cross-invocation
> hits skip execution — invariant #3, live). ✅ the rules layer is now a real
> **build graph**: `declare_file` artifacts, rule-impl **providers** captured and
> propagated, `attrs.label`/`label_list` deps resolved to dependency providers,
> **topological** analysis order (cycle-detected), and **output→input chaining**
> (one target's generated output is another's action input). Remaining: the rules
> front-end still doesn't go through **DICE** (no in-process analysis
> memoization), `ctx.label` is a bare name (no real `//pkg:name` Label), and
> `load()` is unresolved. Those are the next steps.

Earlier status notes retained below.

**Namespace tier** is implemented + smoketested (PID-ns, read-only host w/
NOSUID|NODEV, writable workdir, fresh `/proc`, private tmpfs `/tmp`, inputs).
Remaining namespace hardening (tracked, deferred): **recursive read-only** of
the other host submounts (needs `mount_setattr AT_RECURSIVE` + toolchain/caches
as declared inputs, since the toolchain currently writes `$HOME/.cache`),
**`timeout_ns` enforcement** in the reaper, bringing **loopback up**, and seccomp.
Still to do for the slice's "done when": run the slice itself under the namespace
tier, and the **Landlock tier** (for hosts where userns is blocked).

---

## Phase 1 — Starlark front-end

**Goal:** replace hand-written graph structs with real BUILD/.bzl evaluation.

> **Decided: write our own Starlark in Zig** (rationale in ARCHITECTURE.md §5).
> This is the largest single phase, contained by a subset-first tree-walker
> graded against the `bazelbuild/starlark` conformance suite — not full
> starlark-rust parity.

The phase splits into independently shippable workstreams:
1. **lexer + parser (AST).**
2. **value model + frozen heap** (the GC-free immutability story).
3. **evaluator + `load()` resolution.** Recursion stays disabled (termination
   guarantee); document the divergence from Buck2's recursion extension.
4. **rule-authoring builtins** — `rule()`, `ctx.actions.run`/`cmd_args`,
   `attrs.*` combinators, `DefaultInfo`/`RunInfo` (Buck2 shapes, not Bazel's).
5. **type-annotation stance** — parse-and-ignore vs. check; decide and document.
6. **Loading on DICE** — `LoadBuildFile(pkg)`/`.bzl` eval as memoized keys.
7. **Unconfigured target graph** from BUILD evaluation; move Phase-0 native
   rust/zig logic into a `//rules:*.bzl` prelude.

**Done when:** the Phase-0 demo builds from real `BUILD` files with rules defined
in `.bzl`, producing a byte-identical action graph to the hand-written one.

**✅ DONE.** The front-end is real end to end: a hand-written Starlark lexer/
parser/evaluator, `rule()`/`provider()`/`attrs.*`/`ctx.actions`, real `//pkg:name`
**Labels**, `load()` of `.bzl` modules (path-contained, cycle-guarded), and
**analysis on DICE** (dependency order, single-analysis-per-target memoization,
cycle detection). A **`zut build //:target` CLI** ties it together: it evaluates
`./BUILD`, builds through the content-addressed `CachedExecutor`, and materializes
outputs into `zut-out/` — a cold build runs the actions, a warm rebuild is all
cache hits ("up to date"), and editing a source rebuilds only the affected chain.
Verified on a real workspace: `rust_binary` ← `zig_library` over the C ABI runs
and prints `zut_add(2,40) = 42`.

> **Notes / carried forward:** the CLI now defaults to the **namespace** tier
> (recursive read-only host via `mount_setattr`, net+pid isolation, fixed
> `/tmp/exec` execroot) — write-hermetic; falls back to Landlock then prep.
> **Toolchain configuration** has a first cut: the CLI discovers the host
> rustc/zig (absolute path + probed version + env), exposes it to rules as
> `ctx.toolchain.{rust,zig}.{compiler,version,env}`, and folds the toolchain
> identity — version line **plus a BLAKE3 of the driver binary** — into each
> action's cache key (via a `ZUT_<LANG>_TOOLCHAIN` env marker), so BUILD/`.bzl`
> files are portable (no baked `$HOME`/tool paths) and any compiler change
> invalidates cached actions. **Not yet:** the toolchain is content-addressed in
> the cache *key* but still *read from* the host — not materialized into the CAS,
> and the sysroot/std libs aren't tracked (full input-hermeticity is a later
> step). "Byte-identical action graph" isn't asserted, and it's single-package
> (`//:name`); multi-package loading-on-DICE is Phase 2/3.

---

## Phase 2 — Real Rust & Zig depth

**Goal:** go from "one crate" to real projects. The blockers here are
build scripts and proc macros — without them the importer cannot build most of
crates.io, so they are *in* this phase, not deferred.

1. **rustc pipelining** — split `--emit=metadata` (`.rmeta`) and `--emit=link`
   (`.rlib`) actions; metadata consumers edge to dep `.rmeta`, codegen/final-link
   to dep `.rlib`. Disable compiler-internal incremental (omit the flag).
2. **`build.rs` subsystem** — compile-script action + sandboxed run-script action
   (network denied), parse `cargo::rustc-cfg/-env/-link-*` into a provider; a
   **fixups** mechanism for non-hermetic scripts. (Highest-priority item.)
3. **Minimal host/exec transition** — pulled forward from Phase 3 so proc-macro
   and build-script tools build for the host. `proc-macro` crates as host dylibs.
4. **crates.io importer** — `cargo metadata` as *resolver* only; **separate
   fetch** vendored/CAS-fetched keyed by `Cargo.lock` checksums (network off);
   **per-platform feature resolution** matching resolver v2; scrub absolute paths.
5. **Sysroot + link policy** — std rlibs as declared inputs; pin
   `-Csplit-debuginfo`; `--remap-path-prefix` for byte-repro.
6. **Zig modules & multi-file** — full `-M`/`--dep` module graphs (with the
   ordering rules), build-time codegen as declared inputs.
7. **`rust_test` / `zig_test`** + `zut test` with cached results.
8. **Toolchain pinning** — exact `rustc`/`zig`/std as declared action inputs.

**Done when:** a multi-crate Rust workspace with crates.io deps **including
proc-macro and `build.rs` crates** (serde/tokio class), plus Zig modules, plus
cross-language edges, all build and test incrementally.

**🔶 IN PROGRESS.** Core Rust is real and hermetic: `rust_library` → `.rlib` with
cross-crate `--extern` linking and **transitive rlib propagation** (a binary
several crates deep links them all); `rust_test` + **`zut test`** with cached
results (an unchanged passing test is a cache hit, not re-run); and a **`build.rs`**
subsystem for `cargo::rustc-cfg` directives AND `OUT_DIR` codegen (build scripts
run network-denied with the cargo env; cfg directives become a rustc `@argfile`,
generated files are captured as a REAPI **Tree** and `include!`d); **proc-macros**
(`--crate-type=proc-macro` dylibs loaded at compile time, host==target); and
**output-directory (Tree) capture** in the executor. All build incrementally and
in parallel (worker-pool scheduler, `--jobs=N`). **Remaining:** the **crates.io
importer** (`Cargo.lock` → a separate network-on *fetch* phase → vendored/CAS,
resolver-v2 feature unification) — the largest single piece; **`.rmeta`/`.rlib`
pipelining for build speed** (needs rustc's metadata-ready `--json=artifacts`
signal — separate-invocation splitting is a pessimization on stable rustc, which
demands deps' MIR for codegen even against a `.rmeta`); **link-arg / `rustc-env`
build-script directives**; and the **host/exec transition** for cross-compiling
proc-macros/build-scripts.

---

## Phase 3 — Configuration & query

**Goal:** multi-platform builds and graph introspection.

1. **Platforms + `select()`** resolution → configured target graph.
2. **Full transitions** — generalize the minimal host/exec transition from
   Phase 2 (proc-macros/build-scripts) to arbitrary configuration transitions.
3. **`zut query` / `cquery`** — `deps()`, `rdeps()`, `somepath()` over the graph
   for debugging and CI scoping.

**Done when:** the same targets cross-compile under a named platform and `query`
answers dependency questions over the configured graph.

---

## Phase 4 — Remote cache & execution

**Goal:** cash in the REAPI shape built since Phase 0.

1. **Remote CAS + ActionCache** behind the existing interfaces (gRPC/REAPI).
2. **Remote executor** as a drop-in alternative to the local one.
3. **Cache sharing** — populate/read a shared cache so CI and devs reuse results.

**Done when:** a warm shared cache turns a clean build into mostly cache hits,
and actions can execute remotely without graph changes.

---

## Phase 5 — Daemon & polish

**Goal:** the responsive, long-lived experience Buck2/Bazel users expect.

1. **Persistent daemon** holding the warm DICE graph across invocations.
   **Risk, designed-for here:** the DICE graph grows monotonically and now
   persists *across* builds — ship a graph eviction/GC policy (LRU on memoized
   values, retaining edges; or a version-window) with the daemon, not after.
2. **Filesystem watching** for precise invalidation without a full rescan.
3. **Profiling/UX** — build traces (fed by `ExecutedActionMetadata` timings
   captured since Phase 0), structured event stream, good error output.

---

## Cross-cutting (every phase)

- **Tests:** each component ships with Zig unit tests; the vertical slice has an
  end-to-end test that the invariants hold (no-op = zero work, early cutoff,
  sandbox denies undeclared reads).
- **Determinism CI:** build twice, assert byte-identical outputs. **Open gap
  found in the Phase-0 slice:** zig bakes a randomized cache temp path into `.a`
  archive members and neither toolchain is path-remapped, so outputs are not yet
  reproducible. This is harmless until the action cache re-runs unchanged actions
  — so it **must** be fixed (stable work-dir path + `--remap-path-prefix`/zig
  path remap + deterministic archives) before action-cache orchestration lands.
- **No invariant regressions:** §10 of the architecture is the review checklist.

---

## Sequencing rationale

- **Engine/CAS/sandbox before the language** — these are where the project either
  works or doesn't. (The Starlark front-end is *not* cheap — see the Phase 1
  decision gate — but it sits on a stable graph contract, so it can be sequenced
  after the engine is proven rather than blocking it.)
- **REAPI shape from day one, remote backend last** — costs almost nothing to
  shape actions correctly early, and avoids a painful retrofit.
- **Own the Rust graph from Phase 0** (single crate) **before the importer** —
  prove the `rustc` driver on one crate before automating hundreds.
