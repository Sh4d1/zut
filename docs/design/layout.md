# Repo & source layout

zut grew feature-first; `src/core/` in particular became a grab-bag (content
addressing *and* remote-cache transport *and* an AWS signer). This documents the
intended structure and the boundaries between layers.

## Principle

Each top-level dir under `src/` is a **layer with one job**, and dependencies point
*downward* only:

```
main.zig / root.zig        CLI + library root (the only place that wires layers together)
  │
  ├── starlark/            the Starlark front-end (lexer → parser → eval → rules)
  ├── crates/              the crates.io importer (lock, fetch, metadata, gen)
  ├── exec/                the sandboxed executor + cache orchestration
  ├── dice/                the incremental engine
  ├── graph/               target identity (labels) and the build graph
  ├── core/                the content-addressed substrate: digest, codec, cas,
  │                          merkle, action_cache
  ├── cache/               the remote-cache tier on top of core: remote.zig
  │                          (RemoteStore tiering + backends), objframe.zig (envelope)
  ├── aws/                 STANDALONE AWS SDK — sigv4, credentials, s3 (own module)
  ├── gcs/                 STANDALONE GCS SDK — storage (own module)
  └── log.zig              STANDALONE leveled logger (own module, std-only)
```

`log.zig` is its own module for the same reason the SDKs are: it depends on
nothing but `std`, so every layer imports it as `@import("log")` — no
`../log.zig` reaching across directories — and there is exactly one module
instance, hence one process-global threshold.

The arrows matter: the `aws`/`gcs` SDKs know nothing about zut (general SDKs, their
own modules); `cache/` uses them as backends but doesn't leak them and adds the
zut-only concerns (the RemoteStore tiering + the objframe envelope); `core/` is the
content-addressed substrate `cache/` builds on; the front-end and importer sit on
top. Nothing imports `main`.

## Why `cloud/` is its own thing (the SDKs)

S3/GCS support started inside `core/` (`sigv4.zig`, `s3.zig`), but it's really the
seed of two reusable SDKs that have nothing to do with build systems. Isolating
them as **separate Zig modules** (`aws`, `gcs`) buys:

- a hard boundary the compiler enforces — the SDK can't reach into zut internals;
- a clean, SDK-shaped API (`aws.s3.Client.getObject(bucket, key)`), not zut's
  cache-key vocabulary — usable by any Zig program;
- a trivial future extraction: each becomes its own repo / a `build.zig.zon`
  package, and zut depends on it like any third-party dependency.

zut's remote-cache backend (`cache/remote`) becomes a thin *adapter*: it maps a
cache key → `(bucket, object)` and calls the SDK. Compression/framing
(`objframe`) stay on zut's side — the SDK only moves opaque bytes.

### SDK shape

```
aws/
  aws.zig          # package root: re-exports Credentials, sigv4, s3
  credentials.zig  # Credentials{access_key, secret_key, region, session_token};
                   #   fromEnv() now, profile/IMDS later
  sigv4.zig        # AWS SigV4 request signer (any AWS service, not just S3)
  s3.zig           # s3.Client: getObject/putObject/headObject (+ deleteObject…),
                   #   AWS virtual-hosted or a custom endpoint (MinIO/R2/…)
gcs/
  gcs.zig          # package root
  storage.zig      # storage.Client: getObject/putObject/headObject (bearer auth)
```

Growth path: more AWS services drop in beside `s3.zig` (sharing `sigv4`/
`credentials`); GCS gains real token sourcing (service-account JWT, metadata
server) beside the bearer path.

## Migration

Done incrementally, each step its own green commit:

1. ✅ Carved out `aws` + `gcs` as standalone modules; moved `sigv4`/`s3` out of
   `core/`; the remote backend became a thin adapter over the SDKs.
2. ✅ Moved the remote tier (`remote.zig` + `objframe.zig`) out of `core/` into
   `cache/` (pure move + import fixups). `core/` is left as the cohesive
   content-addressed substrate — it didn't need to move, so it didn't.

Both steps were isolated, low-churn commits — big directory moves are reviewable
only when they carry no logic change.
