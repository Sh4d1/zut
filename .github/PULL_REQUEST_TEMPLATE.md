<!-- Thanks for contributing to zut! Keep PRs small and focused. -->

## What & why

<!-- What does this change, and what problem does it solve? Link any issue. -->

## Checklist

- [ ] `zig build test --summary all` passes
- [ ] `zig fmt` run on changed files
- [ ] New behavior has tests
- [ ] Diagnostics go through the logger (`@import("log")`), not `std.debug.print`
- [ ] Comments explain the *why* where it isn't obvious
- [ ] If this is a pure move/refactor, it carries no logic change
