<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Name the ticket in hints outside its folder

## Motivation

- `gg do publish` is meant to run in the workspace root and names its ticket
  with `-i`: at the end the ticket folder is moved, and Windows refuses that
  while a terminal sits in it
- When a publish failed, the hint left the ticket out:
  `gg do publish --continue`. In the workspace root this command fails with
  `Not inside a ticket folder`
- A failed release is the worst moment to look up the right command

## Strategy

- Outside the ticket folder every hint names the ticket, inside of it nothing
  changes
- All hints go through `ticketCommand` of gg_multi_core
- `-i` comes last: `gg do publish --continue -i my_ticket`

## The hints

- After a failed repo: how to resume with `--continue` or start over with
  `--restart`, also for `--merge-only`
- When a repo was put back but its commits were kept: how to resume
- When a run is unfinished or there is nothing to continue
- When the configuration of a repo is incomplete: `gg do configure-publish`
- When `--merge-only` finds references to local repos: `gg do publish`
- When the workspace state could not be restored: `gg do localize`. The hint
  no longer adds "in the ticket", the command says so itself

## Dependency updates

- gg_multi_core: `ticketCommand` appends `-i <ticket>` outside the ticket
  folder
- gg_one_core: `unfinishedPublishMessage` takes a function that completes its
  commands

## Tests

- The tests run the publish from the folder above the ticket and check the
  hints with `-i`; one runs in the ticket folder and expects none

## Open Points

- The publish of a single repo prints hints of its own, for example when
  origin already has the tag of the version. They come from gg_one_do_publish
  and do not name the ticket yet
