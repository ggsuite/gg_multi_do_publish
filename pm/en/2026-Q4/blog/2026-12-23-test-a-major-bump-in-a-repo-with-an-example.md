<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Test a major bump in a repo with an example

## Motivation

- A repo with an `example/` in its pub workspace could not be published
  after one of its dependencies got a new major version: the example kept
  the old constraint, and pub resolves both together
- Setting the version is the job of `gg_localize_refs`; whether a publish
  really carries it through was covered by no test, because the tests
  replace that step by a mock

## Strategy

- Run the publish of two repos with the real commands that read and set the
  version, and with real git
- Keep pub, the registries and the upload out of the test
- Look at the manifests twice: when the repo is about to be released, and
  after its publish failed

## Implementation

- Repo `B` depends on `A` with `^0.9.0`, in its root and in its example.
  `A` is published as 1.0.0 first
- When the publish of `B` starts, both manifests ask for `^1.0.0`; the `path:`
  of the example to `B` is unchanged
- The publish of `B` then commits the change and fails. The rollback resets
  the repo, and both manifests are back to `^0.9.0`
- The rollback needed no change: it restores the whole repo with git, not
  single files

## Dependency updates

- `gg_localize_refs`: `set-ref-version` updates the members of a pub
  workspace too, and `get-ref-version` finds a dependency only a member
  declares

## Open Points

- The test does not run pub itself, it checks the constraints
