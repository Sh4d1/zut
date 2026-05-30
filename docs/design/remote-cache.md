# Design: remote caching (GCS / S3)

Status: **in progress.** zut already has the two REAPI-shaped local caches — a
content-addressed store (`core/cas.zig`, blobs keyed by `Digest`) and an action
cache (`core/action_cache.zig`, action-digest → `ActionResult`). Remote caching is
the natural extension the locked architecture anticipated ("REAPI-shaped so remote
drops in later", "local == remote interface"): back both local caches with a shared
remote blob store so a clean build on one machine (or CI) is a cache *hit* on
another.

This is **remote caching**, not remote execution — actions still run locally in the
sandbox. The remote is a dumb blob store (GCS/S3); we never trust it to run code.

## The seam

A blob store is exactly what CAS + AC need, and exactly what S3/GCS provide:
content addressed by key. We add one small interface and thread it as an *optional*
backing tier into the existing caches:

```
RemoteStore = interface {
    get(io, key, gpa) -> ?[]u8     // object bytes, or null if absent
    put(io, key, bytes) -> void    // idempotent (content-addressed) upload
    head(io, key) -> bool          // existence check (HEAD), cheap
}
```

Object keys are derived from the digest, namespaced by kind + hash function so two
functions never collide:

- CAS blob → `cas/<function>/<hex>`     (e.g. `cas/blake3/ab12…`)
- action result → `ac/<function>/<hex>`

Both are immutable, content-addressed objects → safe to cache forever, dedup by
key, and serve from any CDN. (The AC key is the *action* digest; its value is the
encoded `ActionResult`, which references CAS blobs by digest — so an AC hit must be
followed by CAS reads, already how the local path works.)

## Tiering: read-through + write-through

`Cas` and `ActionCache` gain an optional `remote: ?RemoteStore`. Behavior:

- **get**: local hit → return. Local miss → `remote.get` → **verify the digest** →
  populate local → return. (Verification is non-negotiable: a remote blob is
  untrusted bytes; we recompute the hash before trusting it, reusing the same
  self-healing check `Cas.get` already does locally.)
- **has**: local → else `remote.head`.
- **put**: always write local; **write-through** to remote (idempotent). 

**Graceful degradation is a hard requirement.** A build must never fail because the
remote is slow/down/misconfigured. Remote `get`/`head` errors → treated as a miss
(fall through to local/run). Remote `put` errors → logged + skipped (the local
cache still has it). A `--remote-cache=...` with bad creds degrades to local-only
with a warning, not a broken build. Counters (remote hits/misses/uploads/errors)
surface in `--profile`.

Write policy: **write-through** by default (upload as blobs are produced).
`--remote-cache-mode=read` (download-only, never upload — for untrusted CI reading a
trusted cache) and `read-write` (default) are the two modes; `--remote-upload-async`
(fire-and-forget uploads off the critical path) is a later optimization.

## Backends — and the plug-and-play escape hatch

The headline goal is **plug-and-play from the user's side**: a user should be able
to point zut at *their* caching however they already do it, without zut shipping a
client for every store. So the primary backend is a **user-provided command** —
zut speaks a tiny, language-agnostic protocol to a helper the user supplies. Built-in
backends are just conveniences for the common stores.

1. **`cmd` — user-provided helper (the universal adapter).** The user gives a
   command; zut invokes it per operation over a dead-simple stdio protocol:
   - `<helper> get <key>`  → write blob to **stdout**, exit 0 = hit; **exit 100 =
     miss** (any other non-zero = error → treated as miss + warned).
   - `<helper> put <key>`  → blob arrives on **stdin**; exit 0 = stored.
   - `<helper> has <key>`  → exit 0 = present, 100 = absent.

   `<key>` is `cas/<fn>/<hex>` or `ac/<fn>/<hex>`. That's the whole contract. A user
   backs it with anything in ~5 lines — `aws s3 cp`, `gcloud storage cp`, `rclone`,
   `redis-cli`, a corporate cache, an SSH `cat`/`tee`. No zut rebuild, no plugin ABI.
   Example helper:
   ```sh
   #!/bin/sh   # zut-cache.sh s3://my-bucket
   case "$1" in
     get) aws s3 cp "s3://my-bucket/$2" - 2>/dev/null || exit 100 ;;
     put) aws s3 cp - "s3://my-bucket/$2" ;;
     has) aws s3 ls "s3://my-bucket/$2" >/dev/null 2>&1 || exit 100 ;;
   esac
   ```
   `zut build //:t --remote-cache='cmd:./zut-cache.sh'`. The helper runs OUTSIDE the
   action sandbox (it needs the network/creds); it's user-trusted code, like the
   toolchain. This is the same shape as git clean/smudge filters or `GIT_SSH`.

2. **`fs`** — a local directory standing in for a remote (`get`/`put`/`head` = file
   ops under a dir). Production-usable as a shared-NFS/mounted cache, and it makes
   the *tiering logic* fully unit-testable offline. `--remote-cache=fs:///path`.

3. **`s3` / `gcs` (built-in, native).** Implemented from the spec (`core/sigv4.zig`,
   `core/s3.zig`): AWS S3 / any S3-compatible store (MinIO, R2, GCS S3-interop) via
   HTTPS GET/PUT/HEAD + **SigV4** (std.crypto HMAC-SHA256 — verified offline against
   AWS's `get-vanilla` test vector); GCS via OAuth2 **bearer token**.
   `--remote-cache=s3://bucket?region=R` (creds from `AWS_ACCESS_KEY_ID` /
   `AWS_SECRET_ACCESS_KEY` / `AWS_REGION`, or `~/.aws/credentials`) or
   `gcs://bucket` / `gs://bucket` (`GOOGLE_OAUTH_TOKEN`, e.g.
   `gcloud auth print-access-token`).
   Virtual-hosted URL for S3, path-style for GCS; PUT uses `UNSIGNED-PAYLOAD`
   (integrity from TLS + the CAS digest check). The `cmd` backend remains the
   escape hatch for anything else. Transport reuses the `std.http.Client` +
   `std.crypto.tls` from the crates.io fetcher.

## Integrity & security

- **Verify every downloaded blob** against its digest before use (untrusted remote).
- **Never put secrets in a cache key or a cached blob.** The action digest already
  hashes argv+env+inputs+platform; credentials live only in the HTTP layer.
- **TLS always** for s3/gcs; the fs backend is local-only.
- AC poisoning: a writable remote AC shared with untrusted writers can serve a
  malicious `ActionResult`. Mitigations: `read`-only mode for untrusted consumers;
  the CAS-blob-presence + digest verification already catches *corrupt* outputs;
  signed/namespaced caches per trust domain are future work. Document the trust model.
- Reproducibility caveat (pre-existing): zut's toolchains aren't byte-reproducible
  yet, so a *cross-machine* AC hit assumes the same toolchain identity — already in
  the action digest via the `ZUT_*_TOOLCHAIN` marker, but a different rustc build at
  the same version+stamp could collide. Pinned/CAS toolchains (tracked) close this.

## Config

```
zut build //:t \
  --remote-cache=s3://my-bucket?region=us-east-1     # or gcs://bucket, fs:///path
  --remote-cache-mode=read-write                     # read | read-write (default)
```
Creds via env (AWS_*/GOOGLE_*). A repo can pin the remote in a config file later.

## Build order

1. The `RemoteStore` seam + the `fs` and **`cmd`** backends; wire read-through/
   write-through + verify + graceful degradation into Cas + ActionCache; CLI
   `--remote-cache` + remote counters in `--profile`. Test the tiering end-to-end
   (clean build on cache A → populate B → B is all-hits) with `fs`, and the `cmd`
   protocol with a shell helper over a temp dir. ← **first slice (plug-and-play)**
2. AWS **SigV4** signer (offline test vectors) + the `s3` HTTP backend (GET/PUT/HEAD)
   — convenience for the common case; `cmd` already covers it via `aws s3 cp`.
3. `gcs` (bearer token; HMAC reuses the SigV4 signer).
4. Later: async write-back, a `zut cache gc`, batch existence checks (REAPI
   `FindMissingBlobs`-style) to cut round-trips, compression.
