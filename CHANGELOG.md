# Changelog

## Unreleased

### Changed

- Start a repo once the repos it needs are out

Repos start as soon as the repos they depend on are released, not when their whole dependency level is
The 10 s margin follows each repo a later repo resolves against
Tell gg_one whether the tests passed before the references change, so an npm upload does not test again
Log the time of each repo and of the whole run at the end
## 4.11.1 - 2026-12-06

### Changed

- Name a missing ticket folder instead of reporting not inside a ticket

## 4.11.0 - 2026-12-02

## 4.10.0 - 2026-12-02

### Changed

- Upgrade the SDK and the DNA and run migrate_doc_structure.dart
- Publish git repositories without a manifest with a git tag and wait only for the registries a package publishes to
- Run the checks before an npm upload in a check slot instead of under the upload lock

## 4.9.1 - 2026-11-19

### Added

- Add the repos between a breaking release on publish

## 4.9.0 - 2026-11-15

### Added

- Add the blog post about the lean publish

### Changed

- Resolve and analyze before a publish, upgrade nothing

## 4.8.0 - 2026-11-14

### Added

- Add the blog post and describe the levels

### Changed

- Publish the repos of a dependency level at once
- Depend on gg_one_do_publish for its publish options

## 4.7.2 - 2026-11-10

### Added

- Add a blog post about using ReadSettings from gg_multi_core

### Changed

- Use ReadSettings from gg_multi_core

## 4.7.1 - 2026-11-06

### Changed

- Tighten dependencies

### Fixed

- Fix az CLI UTF-8 encoding, auto-generate ticket id/title/description, add only-PM-repo option, skip ticket cleanup prompt by default, stop auto-opening PR URLs
- Code review and simplify fixes: guard malformed az JSON, fix tickets/ path and add retry/sanitization notes, dedupe ticket-cleanup persistence

## 4.7.0 - 2026-10-30

### Changed

- Demand the repos between the ticket repos only above a breaking release

## 4.6.0 - 2026-10-29

### Changed

- Make sure the organization repos a ticket depends on are in the ocean
- Merge main

## 4.5.0 - 2026-10-29

### Changed

- Edit commit messages, merge messages and version increments of all repos in one JSON file in VS Code

## 4.4.7 - 2026-10-19

### Changed

- Check stdin and stdout before asking

## 4.4.6 - 2026-10-16

## 4.4.5 - 2026-10-14

### Changed

- Check the localized refs again after the push of a merge-only publish

## 4.4.4 - 2026-10-14

### Changed

- Expect the shorter publish skip line in the tests

## 4.4.3 - 2026-10-07

### Changed

- Hint to set the pub.dev publisher after a manual first publish

## 4.4.2 - 2026-10-07

### Changed

- gg do publish waits 10s after every repo publish before the next repo starts

## 4.4.1 - 2026-10-06

### Changed

- Name how far a failed release got in the rollback warning
- Upgrade_dependencies

## 4.4.0 - 2026-09-30

### Changed

- Retry the remote branch lookup of the publish rollback on transient transport errors via gg_git's GitRetry

## 4.3.2 - 2026-09-14

### Changed

- `gg do publish` asks what should happen to the ticket in the colors of the other prompts; the `gg do rm ticket` command in its option is bold instead of blue

## 4.3.1 - 2026-09-11

### Changed

- Depend on gg_localize_refs 5, whose pnpm localization links TypeScript dependencies through shims leading to the sibling sources.

## 4.3.0 - 2026-09-11

### Fixed

- `gg do publish` merges back, checks and rolls back the repository's default branch instead of assuming `main`/`master`

## 4.2.1 - 2026-09-11

### Fixed

- Update the dependencies to the fixes of ticket 137

## 4.2.0 - 2026-09-02

### Changed

- Install the dna_ggsuite DNA

## 4.1.2 - 2026-09-02

### Fixed

- Fix Windows-specific test failures that blocked the review

## 4.1.1 - 2026-08-18

### Changed

- Use ggwsm in pipelines

### Fixed

- Fix issues in gg

## 4.1.0 - 2026-08-14

### Changed

- Rework copyright headers

### Fixed

- Cleanup copy right headers. Update to dart 3.13. Auto fixes.
- Cleanup copy right headers. Update to dart 3.13. Auto fixes. Setup quick-check pipeline.

## 4.0.0 - 2026-08-13

## 3.1.1 - 2026-08-11

### Changed

- Provide gg via npm
- Fix shell changes

## 3.1.0 - 2026-08-10

### Changed

- The publish state is kept per repository (`.gg/publish_state.json`); the ticket-wide `gg-publish.json` is only read for migration
- Refactor commit messages, version increment

## 3.0.1 - 2026-08-10

### Changed

- `do publish` turns gg_one's new dependency upgrade off (`upgrade: false`): the
ticket-wide flow already upgrades every repo in dependency order
- Make sure »dart pub upgrade --tighten --major-versions« is called before publishing

## 3.0.0 - 2026-08-10

## 2.4.2 - 2026-08-10

### Fixed

- Various log and color fixes across the gg command output
- Various fixes

## 2.4.1 - 2026-08-10

### Fixed

- Fix »gg do rm« issues

## 2.4.0 - 2026-08-10

### Changed

- Don't review skipped packages
- Merge origin/main

## 2.3.1 - 2026-08-10

### Removed

- Merge .ticket with ticket.json. Remove usage of .ticket

## 2.3.0 - 2026-08-09

### Changed

- Improve commit behavior
- Move gg commit conventions from gg_git to gg_one_core
- Answer gg did publish from git tags instead of a marker
- Move the git and process plumbing to gg_git
- Record the doCommit state in system commits again

## 2.2.0 - 2026-08-09

### Changed

- A hybrid is registered under **both** of its names when its version is
propagated — `base_dna` for its Dart dependents and `@tssuite/base-dna` for its
npm ones. Only one of them was recorded, so the other ecosystem's constraint
stayed at the old version.
- A dependent waits for the sibling on **its own** registry. The wait
dispatched on the project type, which reports any hybrid as TypeScript — so a
Dart dependent waited on npm and then resolved a version pub.dev had not seen
yet.
- The first-publish gate asks **per registry**, naming that registry's package
and publish command. A hybrid that is on npm but was never released to pub.dev
used to sail past the gate and die inside `dart pub publish`.
- The per-repo gate turns pana off for a repository whose two manifests
disagree on the version, matching what gg_one does after it reconciles them.
- The npm wait prints the status page of the **resolved** registry instead of
an npmjs.com link that is wrong for every scoped package on a private feed.
- Allow to publish hybrid packages

### Fixed

- A failure that is not an `Exception` is reported instead of being replaced by
a `NoSuchMethodError` — reading `.message` off a `TypeError` hid the real cause.

## 2.1.0 - 2026-08-08

### Added

- `--no-pana` for `can publish` and `do publish`: skips the pana analysis. It
travels through the `options` map of `DirCommand.exec` (`panaOption`).

## 2.0.0 - 2026-08-08

### Changed

- Allow to pass custom options to exec of dir commands.

## 1.0.1 - 2026-08-05

### Changed

- Make pana work: 1.0.0 changelog headings, examples, shorter description

## 1.0.0 - 2026-08-05

### Added

- Initial boilerplate.

### Changed

- Split gg_multi into multiple packages
