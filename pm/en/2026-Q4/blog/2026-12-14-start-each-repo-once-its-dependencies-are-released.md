<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Start each repo once its dependencies are released

## Motivation

- `gg do publish` published the repos of a ticket level by level. A level
  started only when every repo of the level before was through
- A fast branch of the dependency tree waited for a slow branch it does not
  need at all
- The 10 s settle margin was paid once per level, before the next level
- A TypeScript repo ran its tests again during the npm upload, although
  they had already passed for the committed state
- Nobody knew where a release spends its time. A next speed-up could only
  be guessed

## Strategy

- Drop the levels: a repo starts as soon as the repos it depends on are
  released
- Let the settle margin follow the single repo a later repo resolves
  against
- Find out before anything changes whether the tests passed, and tell
  gg_one, so it builds without testing again
- Measure each repo and the whole run, and print the times at the end

## A repo starts once the repos it needs are out

- `_levels` is gone. All repos go to gg_one_core's `runInParallel` at once,
  each with the indices of the repos it depends on
- A repo starts when these are through. Repos that do not depend on each
  other still run side by side, up to `GgParallelism.publishes`
- A dependency that comes later in the order, a cycle, is not waited for,
  just as the levels did not
- Before a repo starts, the registries have to show the packages of the
  repos it depends on. This wait moved from the level into the repo task
- `GG_PARALLEL=1` publishes one repo after the other, in dependency order
- A failing repo still does not stop the repos under way. No further repo
  starts, and `--continue` resumes as before

## The settle margin per repo

- `toSettle` holds the published repos a later repo resolves against
- After such a repo is through, its own task waits the 10 s margin
- Only the repos that depend on it wait for it. Other repos go on

## Tests are not run twice

- `DoPublishCommand` takes an `NpmPrepublish` from gg_one_do_publish
- Before the references are rewritten, it asks `appliesTo` and
  `testsPassed` for the repo. The checks recorded their success for the
  committed state
- The answer goes to gg_one as `testsPassedOption`. gg_one then builds the
  repo without running its tests a second time
- On `--continue` with publish progress the question is not asked

## Time per repo

- `_RepoTimes` records when a repo started, when it was prepared, released
  and restored
- Prepared means references, checks and push are done and gg_one takes
  over. Released means gg_one is through
- At the end, also after a failure, `_logTimes` prints a table: the total
  per repo with prepare, release and restore, and the whole run
- Durations show as minutes and seconds, like `12m 05s`
- The clock is injectable (`now`), so the tests know the times
- New tests cover the early start of a repo, the `testsPassed` hand over
  and the time summary

## Dependency updates

- gg_one_core is now a direct dependency: its `runInParallel` takes
  `dependencies` and starts a task once the tasks it depends on are done
- gg_one_do_publish provides `testsPassedOption` and
  `NpmPrepublish.appliesTo` / `testsPassed`

## Open Points

- No real publish with measured times was run yet. The summary is meant to
  deliver these numbers
- Uploads stay one at a time, because of the one-time password of npm
- The time summary is printed only. It is not stored for comparison
  between runs
