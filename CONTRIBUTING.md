# Contributing to zut

Thanks for your interest in zut! It's early and experimental, so contributions,
issues, and discussion are all welcome.

## Getting set up

You need **Zig 0.16.0** exactly (zut tracks the 0.16 `std.Io` API). Optionally a
host `rustc`/`cargo` and/or `zig` if you want to build Rust/Zig targets — they're
discovered at runtime and not needed to build zut itself.

```console
$ git clone https://github.com/Sh4d1/zut && cd zut
$ zig build                     # build the CLI → zig-out/bin/zut
$ zig build test --summary all  # unit tests + sandbox smoketests
```

The sandbox smoketests fork real processes and may print `SKIP` where the host
lacks unprivileged user namespaces or Landlock — that's expected, not a failure.

## Before you open a PR

- **The suite stays green.** `zig build test --summary all` must pass. Add tests
  for new behavior.
- **Format.** Run `zig fmt` on changed files.
- **Small, focused commits** with a clear message explaining the *why*. A pure
  move (e.g. splitting a file) should carry **no** logic change so it's trivially
  reviewable.

## Conventions

- **No raw `std.debug.print`.** Use the logger: `const log = @import("log");`
  then `log.out(...)` for program output and
  `log.err`/`warn`/`info`/`debug`/`trace(...)` for diagnostics. See the
  [logging guide](https://sh4d1.github.io/zut/guide/logging.html).
- **Tests live with their code.** When a file grows large, its tests move to a
  sibling `<name>_test.zig`, pulled in via `test { _ = @import("<name>_test.zig"); }`.
  Tests are white-box but drive code through its public API.
- **Layers point downward.** Respect the
  [source layout](https://sh4d1.github.io/zut/internals/layout.html):
  `aws`, `gcs`, and `log` are standalone modules that must not reach into zut.
- **Comment the why.** zut's source is heavily commented with rationale, not
  restatement. Match the surrounding density, naming, and idiom.

## Understanding the codebase

Read [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) first — it's the design
contract and explains why the pieces are shaped the way they are. The
[Internals](https://sh4d1.github.io/zut/internals/architecture.html) section of
the book is a friendlier tour. The phased plan (and good first areas) is in
[`docs/ROADMAP.md`](docs/ROADMAP.md).

## Editing the docs

The book lives in `docs/book/` (mdBook). To preview locally:

```console
$ cargo install mdbook    # once
$ mdbook serve docs/book  # http://localhost:3000
```

CI builds and deploys it to GitHub Pages on merge to `main`.

## Licensing

By contributing you agree that your contributions are dual-licensed under
MIT OR Apache-2.0, matching the project (see [README](README.md#license)).

Be kind and constructive in issues and reviews — that's the whole policy.
