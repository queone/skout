# skout History

> One section per release that made a decision or accepted a risk, newest first, with the reason for each. What a release changed is in `CHANGELOG.md` and git, and settled design is in `arch.md`. Search this file before you ask to reopen a decision.

The full text up to v0.17.0, with the blocks that some bullets here refer to, is in
`git show v0.17.0:./history.md`, run from this folder.

## v0.17.1

Decisions:
- The Director adopted `gavel` v0.65.0, so `history.md` keeps only decisions and accepted risks.
- Each top-level test calls `t.Parallel()`, except 9 that change process-wide state; those carry
  `//gavel:serial` with the reason, because the `gavel` build now requires one or the other.
- A test that shares state is marked serial, not rewritten, so the change stays inside test files.
- Users see no change, so the release is a PATCH.

Risks:
- A timing-based test can flake under parallel load more often than before; three race runs passed.

## v0.17.0

Decisions:
- The Director put the store fix in scope, because the full build runs a test that failed at random on this
  bug, about 1 run in 11.
- Users can see the fix, so the release is a MINOR.

Risks:
- Reads outside a write transaction still use the shared connection, so they can see uncommitted rows.
- `Close` does not wait for an open transaction.

## v0.16.3

Decisions:
- The Director moved skout from Govna to `gavel`, so the shared contract, guides, and `build.sh` come
  from `gavel`.
- Users see no change, so the release is a PATCH.

## v0.16.0

Decisions:
- The Director chose gkit's `update` package over an in-repo port, as the program conventions name for Go programs.
- The Director accepted the Go directive and SQLite driver upgrades that gkit `v0.96.0` brings.
- Only `st` runs the check, so scripted commands stay free of update-check network requests.

Risks:
- A cold network can exceed the two-second timeout; `st` then shows `unknown` and retries one hour later.
