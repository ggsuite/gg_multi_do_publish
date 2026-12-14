# gg_multi_do_publish

The multi-repo publish orchestrator of the gg_multi tool family -
publishing all ticket repos in dependency order with skip checks,
resume and rollback.

`gg_multi` manages multi-package workspaces and orchestrates editing,
reviewing and publishing across all repos of a ticket. This package
holds the publish flow; the workspace model lives in `gg_multi_core`
and the daily flows it builds on in `gg_multi_commit`.

## What it provides

- **`do publish`** — publishes every publishable repo of a ticket in
  dependency order: review gate (`did review`), up-front interactive
  configuration, ticket-wide checks, then per repo unlocalize refs,
  propagate published versions, resolve (`dart pub get`, never an
  upgrade) and analyze — the tests passed at the commit —, publish via
  gg_one (version bump → registry upload → auto-merge pull request →
  tag), and restore the workspace state so the ticket stays workable.
  A repo starts as soon as the repos it depends on are released, so
  repos that need nothing from one another are published at the same
  time, up to four; `GG_PARALLEL=1` publishes one repo after the other.
  A TypeScript repo whose tests passed for its committed state is built
  without running them again. At the end the run tells how long each
  repo took — preparation, release, restore — and the whole run.
- **`do publish --merge-only`** — the same flow with every release
  step left out: no version bump, no registry upload, no tag. There is
  no separate `do merge` command.
- **`do configure-publish`** (`DoConfigurePublishCommand`, called
  automatically when no configuration exists) — asks per repo for the
  version increment and merge message up front and writes
  `<ticket>/.gg/.gg-publish.json`; no prompt ever sits between two
  publishes.
- **`can publish`** — the ticket-wide preflight (uncommitted changes,
  `did commit`, `do push`, all repos in the ticket — a repo between the
  ticket repos or an organization repo missing from the ocean stops the
  run with `gg do add <repos>` —, `can merge`, npm login — the npm login is
  skipped for `--merge-only`, which uploads nothing) plus the per-repo
  gate `do publish` runs right before each repo's release.
- **Skip checks** — unchanged repos are not published:
  `PublishSkipCheck` (gg_multi_core) decides, `--publish-unchanged`
  overrides.
- **First-publish gate** (`EnsureInRegistry`) — a package that was
  never published must be published manually once; the gate prints the
  commands, waits, re-checks and continues.
- **Progress & resume** — each repo's status is recorded in
  `.gg/.gg-publish.json`; a failing repo lets the repos of its level
  finish; `--continue` resumes after a failure,
  `--restart` discards the recorded progress.
- **Registry checkers** (`pub_dev_checker.dart`,
  `npm_registry_checker.dart`) — published-version lookups for pub.dev
  and npm. A repo is waited for only on the registries it publishes to:
  a private package (`publish_to: none`, `private: true`) on none.
- **Repos without a manifest** — a git repo without `pubspec.yaml` and
  `package.json` (a Helm chart, …) is released by gg_one as a git tag.
  It has no references to unlocalize or restore, nothing depends on it,
  and no registry is asked about it.

## License

`gg_multi_do_publish` is licensed under the terms specified in the
`LICENSE` file.
