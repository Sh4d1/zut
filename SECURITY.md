# Security policy

zut is early, experimental software and is **not yet recommended for production
use**. That said, security reports are very welcome — sandbox escapes and cache
poisoning are especially relevant, since hermeticity and content-addressed
caching are core guarantees.

## Reporting a vulnerability

Please **do not** open a public issue for security problems. Instead use GitHub's
private vulnerability reporting:

- Go to the [Security tab](https://github.com/Sh4d1/zut/security/advisories) →
  **Report a vulnerability**.

Include enough to reproduce: the affected version/commit, the platform, and a
minimal proof of concept. You'll get an acknowledgement and, once a fix is
ready, credit in the release notes (unless you'd prefer to stay anonymous).

## Scope of interest

- **Sandbox escapes** — an action reading or writing outside its declared
  inputs/outputs under the `namespace` or `landlock` tiers.
- **Cache poisoning** — making the content-addressed store return bytes that
  don't match the requested digest, or otherwise subverting action-key integrity.
- **Remote-cache transport** — auth handling for the S3/GCS/`cmd` backends, or
  trusting unverified remote blobs.

Bugs in the `prep` tier's isolation are expected — it is documented as
non-hermetic and is the fallback when stronger tiers are unavailable.
