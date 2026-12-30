// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:gg_git/gg_git.dart';

import 'dart:io';

import 'package:gg_args/gg_args.dart';
import 'package:gg_console_colors/gg_console_colors.dart';
import 'package:gg_lang/gg_lang.dart' as gg_lang;
// ignore: lines_longer_than_80_chars
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_localize_refs/gg_localize_refs.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_publish/gg_publish.dart' show PublishedVersion;
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_one_do_publish/gg_one_do_publish.dart'
    show
        NpmPrepublish,
        runChecksOption,
        testsPassedOption,
        uploadExclusivelyOption,
        waitUntilPublishedOption;
import 'package:gg_process/gg_process.dart';
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:path/path.dart' as path;

import 'package:gg_multi_do_publish/src/backend/ensure_in_registry.dart';
import 'package:gg_multi_do_publish/src/backend/npm_registry_checker.dart';
import 'package:gg_multi_do_publish/src/backend/pub_dev_checker.dart';
import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_do_publish/src/commands/can/publish.dart';
import 'package:gg_multi_commit/gg_multi_commit.dart';

/// Snapshot of a repository's state taken before its publish starts.
class _RepoPublishSnapshot {
  _RepoPublishSnapshot({
    required this.directory,
    required this.branch,
    required this.head,
    required this.status,
    required this.version,
    required this.mainBranch,
    required this.mainHead,
    required this.remoteMainHead,
    required this.remoteFeatureHead,
    required this.tags,
    this.stash,
  });

  /// The repository directory.
  final Directory directory;

  /// The branch the repository was on (usually the ticket feature branch).
  final String branch;

  /// The commit hash HEAD pointed to.
  final String head;

  /// The `git status --porcelain` output at snapshot time.
  final String status;

  /// The package version at snapshot time (null when unreadable).
  final String? version;

  /// The name of the repository's default branch — what `origin/HEAD`
  /// declares (`develop`, `main`, `master`, …) — null when the repository has
  /// none.
  final String? mainBranch;

  /// The local commit hash of [mainBranch], null when absent.
  final String? mainHead;

  /// The remote commit hash of [mainBranch], null when unreachable/absent.
  final String? remoteMainHead;

  /// The remote commit hash of the feature branch, null when the snapshot was
  /// taken in detached HEAD or the branch is absent/unreachable. Used to skip
  /// resetting a feature branch whose commit already reached the remote.
  final String? remoteFeatureHead;

  /// All local tags at snapshot time.
  final Set<String> tags;

  /// Commit created via `git stash create` holding uncommitted changes,
  /// or null when there were none to preserve.
  final String? stash;
}

/// Command to publish all repos in the ticket.
///
/// With `--merge-only` ([mergeOnly]) the exact same flow runs, minus the two
/// steps that release the packages: nothing is uploaded to a package registry
/// and no version tags are created. Because the merged state is therefore
/// never resolvable against a registry, that mode refuses to run while any
/// repository of the ticket still redirects a dependency to a local working
/// copy (a `pubspec_overrides.yaml` with a `path:` override); such a ticket
/// has to be published. `--force` merges anyway.
///
/// Since a merge leaves no tag behind, the work it puts on the main branch is
/// unreleased. `PublishSkipCheck` therefore compares against the last **tag**,
/// not against the main branch — so the next `gg do publish` still sees those
/// commits instead of mistaking the repository for unchanged.
///
/// There is no `gg do merge` command anymore — it was folded into this one, so
/// there is exactly one flow.
///
/// A release that breaks its dependents needs the ocean repos between it and
/// the ticket repos depending on it in the ticket. When they are missing —
/// the recorded increments before the checks, or the increments of the plan
/// after them, say so — the publish adds them with [AddReposBetween], when
/// it is handed over, reviews the ticket again with them and starts over.
/// Without it, the checks stop the publish.
///
/// Flags, in more detail than their one-line help texts carry:
/// - `--message` is the default merge message and only takes effect when the
///   configuration is written interactively (a fresh run or `--restart`); it
///   takes precedence over the ticket description and is ignored once a
///   configuration exists or was supplied via `--config`.
/// - `--config` is resolved as given (relative to the CWD), then below the
///   ticket folder. The file is only read — progress is written to the
///   runtime `.gg/gg-publish.json`.
/// - `--no-delete-remote-branch` keeps the remote feature branches; the local
///   folders are moved to the trash either way, because the ticket folder is
///   removed regardless.
/// - `--no-pr` performs a local merge instead of waiting for the provider.
/// - `--continue` reuses `.gg/gg-publish.json` and skips the repos already
///   published.
/// - `--publish-unchanged` releases every repo; by default a repo without
///   manual changes and without an out-of-range dependency bump is skipped.
/// - `--restart` discards the saved configuration *and* the recorded
///   progress, so the publish starts from the beginning.
class DoPublishCommand extends DirCommand<void> {
  /// Constructor
  DoPublishCommand({
    required super.ggLog,
    super.name = 'publish',
    super.description = 'Publish all repos of the current ticket',
    this.mergeOnly = false,
    gg.GgSystemCommit? systemCommit,
    gg.Analyze? ggAnalyze,
    ChangeRefsToPubDev? unlocalizeRefs,
    ChangeRefsToLocal? localizeRefs,
    RestorePublishTo? restorePublishTo,
    gg.DoPush? ggDoPush,
    gg.DoPublish? ggDoPublish,
    SortedProcessingList? sortedProcessingList,
    ProcessRunner? processRunner,
    CanPublishCommand? canPublishCommand,
    DidReviewCommand? didReviewCommand,
    GetVersion? getVersionCommand,
    SetRefVersion? setRefVersionCommand,
    GetRefVersion? getRefVersionCommand,
    PubDevChecker? pubDevChecker,
    NpmRegistryChecker? npmChecker,
    PublishSkipCheck? publishSkipCheck,
    PublishedVersion? publishedVersion,
    PublishPlanner? publishPlanner,
    gg.EnsurePublishConfigIgnored? ensureIgnored,
    EnsureInRegistry? ensureInRegistry,
    TicketState? ticketState,
    gg.InteractAdapter? interactAdapter,
    gg.HasTerminal? hasTerminal,
    gg.EditText? editText,
    DefaultBranch? defaultBranch,
    this._gitRetry = const GitRetry(),
    Future<void> Function(Duration duration)? delay,
    ReadSettings? readSettings,
    TicketLocalizer? ticketLocalizer,
    DoReviewCommand? doReviewCommand,
    AddReposBetween? addReposBetween,
    NpmPrepublish? npmPrepublish,
    DateTime Function()? now,
  }) : _addBetween = addReposBetween,
       _npmPrepublish = npmPrepublish ?? NpmPrepublish(ggLog: ggLog),
       _now = now ?? DateTime.now,
       _ticketLocalizer = ticketLocalizer ?? TicketLocalizer(ggLog: ggLog),
       _doReviewCommand =
           doReviewCommand ??
           DoReviewCommand(ggLog: ggLog, addReposBetween: addReposBetween),
       _systemCommit = systemCommit ?? gg.GgSystemCommit(ggLog: ggLog),
       _ggAnalyze = ggAnalyze ?? gg.Analyze(ggLog: ggLog),
       _unlocalizeRefs = unlocalizeRefs ?? ChangeRefsToPubDev(ggLog: ggLog),
       _localizeRefs = localizeRefs ?? ChangeRefsToLocal(ggLog: ggLog),
       _restorePublishTo = restorePublishTo ?? RestorePublishTo(ggLog: ggLog),
       _ggDoPush = ggDoPush ?? gg.DoPush(ggLog: ggLog),
       _ggDoPublish = ggDoPublish ?? gg.DoPublish(ggLog: ggLog),
       _sortedProcessingList =
           sortedProcessingList ?? SortedProcessingList(ggLog: ggLog),
       _canPublishCommand =
           canPublishCommand ?? CanPublishCommand(ggLog: ggLog),
       _didReviewCommand = didReviewCommand ?? DidReviewCommand(ggLog: ggLog),
       _getVersion = getVersionCommand ?? GetVersion(ggLog: ggLog),
       _setRefVersion = setRefVersionCommand ?? SetRefVersion(ggLog: ggLog),
       _getRefVersion = getRefVersionCommand ?? GetRefVersion(ggLog: ggLog),
       _pubDevChecker = pubDevChecker ?? PubDevChecker(),
       _npmChecker = npmChecker ?? NpmRegistryChecker(),
       _publishPlanner =
           publishPlanner ??
           PublishPlanner(
             ggLog: ggLog,
             publishSkipCheck: publishSkipCheck,
             publishedVersion: publishedVersion,
             editText: editText,
             hasTerminal: hasTerminal,
           ),
       _ensureIgnored =
           ensureIgnored ?? gg.EnsurePublishConfigIgnored(ggLog: ggLog),
       _ensureInRegistry = ensureInRegistry ?? EnsureInRegistry(ggLog: ggLog),
       _ticketState = ticketState ?? TicketState(ggLog: ggLog),
       // coverage:ignore-start
       _interactAdapter = interactAdapter ?? gg.DefaultInteractAdapter(),
       // coverage:ignore-end
       _hasTerminal = hasTerminal ?? gg.stdioHasTerminal,
       _defaultBranch = defaultBranch ?? DefaultBranch(ggLog: ggLog),
       _processRunner = processRunner ?? defaultProcessRunner,
       // coverage:ignore-start
       _delay = delay ?? ((duration) => Future<void>.delayed(duration)),
       _readSettings = readSettings ?? GgRc.load {
    // coverage:ignore-end
    _addArgs();
  }

  /// Whether the run merges without releasing: no registry upload, no tags.
  ///
  /// Set by `--merge-only` (resolved in [get] before the flow starts) or by
  /// the constructor for programmatic callers; false for a regular publish.
  bool mergeOnly;

  /// The command name used in user-facing hints (`gg do publish` /
  /// `gg do publish --merge-only`).
  String get _command =>
      mergeOnly ? 'gg do publish --merge-only' : 'gg do publish';

  /// [_command] with [option], the way the user has to type it to act on the
  /// ticket in [ticketDir].
  String _commandFor(Directory ticketDir, {String? option}) => ticketCommand(
    option == null ? _command : '$_command $option',
    ticketDir: ticketDir,
  );

  /// The past participle used in user-facing messages.
  String get _done => mergeOnly ? 'merged' : 'published';

  /// The noun used in user-facing messages.
  String get _action => mergeOnly ? 'merge' : 'publish';

  /// Writes gg's bookkeeping commits — pathspec-limited to gg-owned files,
  /// with any pending user work saved in its own commit first.
  final gg.GgSystemCommit _systemCommit;

  /// Analyzes a repo after its references point at the registry again.
  ///
  /// A publish neither upgrades nor tests: the tests passed at the commit,
  /// and the sibling versions this run publishes are the very commits that
  /// were tested through the local references. What can still break is the
  /// resolution against the registry — that is what get and analyze check.
  final gg.Analyze _ggAnalyze;

  /// Instance of UnlocalizeRefs
  final ChangeRefsToPubDev _unlocalizeRefs;

  /// Re-localizes a repo after its publish: `pubspec_overrides.yaml` path
  /// overrides for Dart, `link:` overrides in `pnpm-workspace.yaml` for
  /// pnpm-managed TypeScript — so the repo keeps resolving against the
  /// sibling checkouts.
  final ChangeRefsToLocal _localizeRefs;

  /// Restores the original `publish_to` value captured by `do add`.
  final RestorePublishTo _restorePublishTo;

  /// Instance of gg DoPush
  final gg.DoPush _ggDoPush;

  /// Instance of gg DoPublish
  final gg.DoPublish _ggDoPublish;

  /// Instance of SortedProcessingList
  final SortedProcessingList _sortedProcessingList;

  /// Instance of CanPublishCommand
  final CanPublishCommand _canPublishCommand;

  /// Answers whether the current ticket state was reviewed (`didReview`).
  final DidReviewCommand _didReviewCommand;

  /// Reads the current package version from pubspec.yaml
  final GetVersion _getVersion;

  /// Sets the version/spec of a dependency in pubspec.yaml
  final SetRefVersion _setRefVersion;

  /// Reads the version/spec of a dependency from pubspec.yaml
  final GetRefVersion _getRefVersion;

  /// Checks whether versions are visible on pub.dev.
  final PubDevChecker _pubDevChecker;

  /// Checks whether versions are visible on npm (TypeScript packages).
  final NpmRegistryChecker _npmChecker;

  /// Decides which repos need a release and collects the answers the run
  /// needs — the pass `gg do review` runs too, so a reviewed ticket publishes
  /// without asking anything again.
  final PublishPlanner _publishPlanner;

  /// Adds the repo-level `.gg/gg-publish.json` to each repo's `.gitignore`
  /// before the pre-publish commit, so gg_one's runtime file rides along.
  final gg.EnsurePublishConfigIgnored _ensureIgnored;

  /// Makes sure a repo has at least one version on its registry before it
  /// is published — a first-time publish is done manually by the user.
  final EnsureInRegistry _ensureInRegistry;

  /// Ticket-level state (`<ticket>/.gg.json`) — re-blesses `didReview`
  /// after a successful run, whose commits are gg bookkeeping only.
  final TicketState _ticketState;

  /// Interactive selection for the cleanup offer at the end of a run in
  /// which every repo was already published.
  final gg.InteractAdapter _interactAdapter;

  /// Whether stdin and stdout are a terminal — without one the cleanup
  /// offer is skipped and the ticket is kept.
  final gg.HasTerminal _hasTerminal;

  /// Runs shell commands such as branch deletion.
  final ProcessRunner _processRunner;

  /// Retries a git network command the remote dropped.
  final GitRetry _gitRetry;

  /// Resolves the repository's default branch — what `origin/HEAD` declares,
  /// falling back to `main`/`master` — so the snapshot, the merge-back and
  /// the rollback work on `develop` exactly as on `main`.
  final DefaultBranch _defaultBranch;

  /// Waits [duration] before the next repo in the ticket starts publishing.
  /// Injectable so tests need not actually sleep.
  final Future<void> Function(Duration duration) _delay;

  /// Tells whether the tests passed for the committed state of a
  /// TypeScript repo, see [testsPassedOption].
  final NpmPrepublish _npmPrepublish;

  /// The clock of the time summary at the end of the run. Injectable, so
  /// tests know the times.
  final DateTime Function() _now;

  /// Reads `~/.gg_rc` — `do.publish.askTicketCleanup` decides whether the
  /// cleanup offer below is asked at all.
  final ReadSettings _readSettings;

  /// Adds the repos a breaking release strands; null adds none, and the
  /// checks stop the publish instead.
  final AddReposBetween? _addBetween;

  /// Finds the repos a breaking release strands.
  final TicketLocalizer _ticketLocalizer;

  /// Reviews the ticket again once repos were added to it.
  final DoReviewCommand _doReviewCommand;

  /// Safety buffer after a repo that a repo published later in the run
  /// depends on, before that repo starts.
  /// [PubDevChecker]/[NpmRegistryChecker] already wait for a dependent
  /// repo's specific version to become visible; this is a flat margin on
  /// top, because a registry can report a version as visible while it is
  /// still propagating (the same class of race pnpm guards against with
  /// `minimumReleaseAge`). A repo nothing later resolves against needs no
  /// margin: nobody asks the registry for it during the run.
  static const Duration _publishSettleDelay = Duration(seconds: 10);

  @override
  Future<void> exec({
    required Directory directory,
    required GgLog ggLog,
    bool? verbose,
    bool? deleteRemoteBranch,
    bool? mergeOnly,
    Map<String, dynamic> options = const {},
  }) => get(
    directory: directory,
    ggLog: ggLog,
    verbose: verbose,
    deleteRemoteBranch: deleteRemoteBranch,
    mergeOnly: mergeOnly,
    pana: options[gg.panaOption] as bool?,
  );

  /// Reports why the ticket wide checks failed — [e], plain — and stops the
  /// run with `Cannot publish.`.
  static Never _cannotPublish(Object e, GgLog ggLog) {
    ggLog(cError(rmControls('$e')));
    ggLog(cAction('\nPlease fix the issues above.\n'));
    throw Exception(cDetail('Cannot publish.'));
  }

  @override
  Future<void> get({
    required Directory directory,
    required GgLog ggLog,
    bool? verbose,
    bool? deleteRemoteBranch,
    bool? mergeOnly,
    bool? pana,
  }) async {
    ggLog(cH1('Publishing ...'));

    // »--merge-only« replaces the former »gg do merge« command. The resolved
    // value drives every merge-only branch of the flow below, so it is
    // settled before anything else runs.
    this.mergeOnly =
        mergeOnly ??
        (this.mergeOnly || (argResults?['merge-only'] as bool? ?? false));
    final bool isMergeOnly = this.mergeOnly;
    verbose ??= argResults?['verbose'] as bool? ?? false;
    final continueRun = argResults?['continue'] as bool? ?? false;
    final restart = argResults?['restart'] as bool? ?? false;
    final publishUnchanged = argResults?['publish-unchanged'] as bool? ?? false;
    // Turns the pana analysis of every »can publish« off — the ticket wide
    // one, the per-repo gate and the one inside gg_one's »do publish«.
    final usePana = pana ?? (argResults?[gg.panaOption] as bool? ?? true);
    final force = this.mergeOnly && (argResults?['force'] as bool? ?? false);
    final String? configArg = argResults?['config'] as String?;
    final String? messageArg = argResults?['message'] as String?;
    deleteRemoteBranch ??= argResults?['delete-remote-branch'] as bool? ?? true;

    // Only an explicitly passed --pr/--no-pr is forwarded to the repos; when
    // absent, each repo's persisted .gg/gg-publish.json (on resume) or the
    // default (pr = true) decides.
    final bool? prArg = (argResults?.wasParsed('pr') ?? false)
        ? (argResults?['pr'] as bool?)
        : null;

    final GgLog taskLog = verbose ? ggLog : <String>[].add;

    // Step 1: Detect ticket folder
    final String ticketPath = WorkspaceUtils.requireTicketPath(
      path.absolute(directory.path),
      ggLog: ggLog,
    );

    final ticketDir = Directory(ticketPath);
    // The ticket-wide half of the run state — currently only the
    // delete-the-ticket answer, which belongs to no single repository.
    final ticketStateFile = gg.publishStateFile(ticketDir);

    // Step 2: Get sorted repos.
    final subs = await _sortedProcessingList.get(
      directory: ticketDir,
      ggLog: ggLog,
    );

    if (subs.isEmpty) {
      ggLog(cWarn('⚠️ No repos in this ticket'));
      return;
    }

    // A merge brings the ticket onto the main branches without releasing it.
    // A repository that still redirects a dependency to a local working copy
    // would therefore land on main referencing something nobody can resolve —
    // that ticket has to be published, not merged. Checked before the review
    // gate: no review can fix it, so its message must win.
    if (isMergeOnly && !force) {
      _throwOnLocalizedRefs(ticketDir: ticketDir, repos: subs);
    }

    // Step 3: Load the configuration from the files that may supply it.
    // This stays up front: the runtime file is the resume anchor, and a
    // leftover one carrying progress markers must be reported before anything
    // else happens. Only the *interactive* branch moves behind the checks.
    await _loadExistingPublishConfig(
      ticketDir: ticketDir,
      subs: subs,
      configArg: configArg,
      continueRun: continueRun,
      restart: restart,
    );

    // --restart discards the run state of every repository — the answers
    // stay, they are what the user chose rather than what the run did. A
    // legacy `gg-publish.json` goes with the state: it carries progress and
    // answers in one, so leaving it would resurrect the very progress that
    // was just discarded.
    if (restart) {
      for (final repo in subs) {
        for (final file in <File>[
          gg.publishStateFile(repo.directory),
          gg.legacyPublishConfigFile(repo.directory),
        ]) {
          if (file.existsSync()) {
            file.deleteSync();
          }
        }
      }
      for (final file in <File>[
        ticketStateFile,
        legacyTicketPublishConfigFile(ticketDir),
      ]) {
        if (file.existsSync()) {
          file.deleteSync();
        }
      }
    }

    /// The recorded run state of [repoDir].
    gg.PublishState stateOf(Directory repoDir) => loadTicketRepoPublishFiles(
      repoDir: repoDir,
      ticketDir: ticketDir,
    ).state;

    /// Records [status] for [repoDir] — the marker a `--continue` reads.
    Future<void> recordStatus(Directory repoDir, String status) =>
        stateOf(repoDir)
            .withStatus(status)
            .save(file: gg.publishStateFile(repoDir));

    // Step 4: The review gate and the ticket wide validation. The per-repo
    // `gg can publish` gate is NOT part of this — it runs inside
    // _publishRepo, right before the repo is published (see there).
    // Skipped when genuinely resuming a run that already made irreversible
    // progress: a repo finished ('published'), or a repo's own
    // .gg/gg-publish.json records completed publish steps — e.g. the FIRST
    // repo failed after its registry publish or merge. Re-running the ticket
    // wide checks — whose push step merges main into the feature branches —
    // on such a partially merged ticket would fail and permanently block the
    // resume; the mid-publish commits would also fail the `did review` hash.
    // A `--continue` after a failure without progress still runs both, so an
    // unreviewed state is never published. gg_one re-checks `did commit` per
    // repo on resume, so raw commits added after the failure are still caught.
    final resumingMidPublish =
        continueRun &&
        (subs.any((repo) => stateOf(repo.directory).status == 'published') ||
            subs.any((repo) => repoHasPublishStepProgress(repo.directory)));

    /// Runs the publish again from the start, with the repos just added.
    Future<void> startOver() => get(
      directory: directory,
      ggLog: ggLog,
      verbose: verbose,
      deleteRemoteBranch: deleteRemoteBranch,
      mergeOnly: isMergeOnly,
      pana: usePana,
    );

    if (!resumingMidPublish) {
      await _throwUnlessReviewed(ticketDir: ticketDir, ggLog: ggLog);

      // Only a reviewed state gets here: the review below adds nothing but
      // the repos between a recorded release that breaks.
      if (await _addReposBetweenAndReview(
        ticketDir: ticketDir,
        ggLog: ggLog,
        verbose: verbose,
      )) {
        return startOver();
      }

      try {
        await _canPublishCommand.checkTicket(
          directory: ticketDir,
          ggLog: ggLog,
          pana: usePana,
          includeCanPublish: false,
          // A merge-only run releases nothing, so it needs no npm login.
          mergeOnly: isMergeOnly,
        );
      } on MergeConflictException {
        // Conflicts are resolved by the user; the report the push threw
        // carries the actionable instructions, so do not bury it in a
        // publish error.
        rethrow;
      } catch (e) {
        // The push of the checks merged the main branches in, which can put
        // a repo between: then the check of the repos in the ticket failed.
        if (await _addReposBetweenAndReview(
          ticketDir: ticketDir,
          ggLog: ggLog,
          verbose: verbose,
        )) {
          return startOver();
        }
        _cannotPublish(e, ggLog);
      }

      // The push above may have localized a new edge the main merge brought.
      if (isMergeOnly && !force) {
        _throwOnLocalizedRefs(ticketDir: ticketDir, repos: subs);
      }
    }

    // Step 5: Plan the run. Only now is the state up to date — »do push« has
    // merged the main branches in and refreshed the dependencies — so only
    // now can the skip check be trusted. The pass decides per repo whether it
    // needs a release and asks the version/message questions for exactly the
    // repos that do.
    final plan = await _publishPlanner.plan(
      ticketDir: ticketDir,
      subs: subs,
      ggLog: ggLog,
      continueRun: continueRun,
      publishUnchanged: publishUnchanged,
      mergeOnly: isMergeOnly,
      defaultMergeMessage: messageArg,
      wording: isMergeOnly
          ? PublishPlanWording.merge
          : PublishPlanWording.publish,
    );
    // The answers the pass collected are what the per-repo publishes read.
    await plan.save();

    // An increment asked only now may break what the gate of step 4 let
    // through: the repos above it must be in the ticket before anything is
    // released. The plan knows which releases break — a recorded increment
    // of a repo it skips does not count. The answers are saved above, so
    // the run that starts over with the added repos does not ask them again.
    if (!resumingMidPublish && plan.breaking.isNotEmpty) {
      if (await _addReposBetweenAndReview(
        ticketDir: ticketDir,
        ggLog: ggLog,
        verbose: verbose,
        breaking: plan.breaking,
      )) {
        return startOver();
      }
      try {
        await _canPublishCommand.checkReposInTicket(
          ticketDir: ticketDir,
          ggLog: ggLog,
          breaking: plan.breaking,
        );
      } catch (e) {
        _cannotPublish(e, ggLog);
      }
    }

    // A run that neither publishes anything nor finishes a partly published
    // ticket is a no-op: the ticket carries nothing but gg's own bookkeeping.
    final anyAlreadyPublished =
        continueRun &&
        subs.any((repo) => stateOf(repo.directory).status == 'published');
    final isNoOpRun = !plan.anyPublishes && !anyAlreadyPublished;

    // Step 6: What happens to the ticket once everything is published. Asked
    // here — when asked at all — so no prompt sits between the irreversible
    // publish steps or at the very end of a long unattended run. A no-op run
    // is not asked at all: the user expected a release, nothing happened, and
    // offering to trash the ticket would be a surprising side effect of doing
    // nothing.
    //
    // `do.publish.askTicketCleanup` in `~/.gg_rc` decides whether this is
    // asked at all; its built-in default is `false`, because the answer is
    // the same (»move to .trash«) for almost every run. Set it to `true` to
    // get the interactive question back.
    //
    // The answer is persisted in the runtime file, so a `--continue` after a
    // failure resumes with the decision already made. A no-op run answers
    // »keep« without recording it — that is the absence of a decision, not
    // one, and a later real run must still get to decide.
    final ticketState = loadTicketPublishState(ticketDir);
    final bool closeTicketWhenDone;
    if (ticketState.deleteTicket != null) {
      closeTicketWhenDone = ticketState.deleteTicket!;
    } else if (isNoOpRun) {
      closeTicketWhenDone = false;
    } else {
      closeTicketWhenDone =
          !_readSettings(ggLog: ggLog)
              .flag(['do', 'publish', 'askTicketCleanup'])
          ? true
          : await _offerTicketCleanup(
              ticketName: path.basename(ticketDir.path),
            );
      await ticketState
          .copyWith(deleteTicket: closeTicketWhenDone)
          .save(file: ticketStateFile);
    }

    final publishedPackages = <String, _PublishedPackageState>{};

    // The folders of the repos this ticket released — in this run or, on a
    // resume, in the one before. Only their versions are new on a registry.
    final releasedRepoDirs = <String>{};

    // Which repo of the ticket depends on which.
    final dependencies = _directDependencies(subs);
    final confirmedPubDevVersions = <String>{};

    // Map of reference name to version captured from repos processed so far.
    final refVersions = <String, String>{};

    // Whether this run released (or merged) anything at all. A run in which
    // every repo was skipped must not claim otherwise — the ticket carries
    // nothing but gg's own bookkeeping and everything is already out there.
    var anythingProcessed = false;

    // What repos that are published at the same time must do one at a time.
    final locks = _PublishLocks();

    // The published repos whose upload a later repo resolves against: the
    // registry has to settle before that repo starts.
    final toSettle = <Node>{};

    // When the repos this run publishes went through which phase, for the
    // summary at the end of the run.
    final runStarted = _now();
    final times = <String, _RepoTimes>{};

    final isVerbose = verbose;

    // The log of the run itself. A repo logs to a log of its own, which is
    // held back while a repo before it is still under way — a question to
    // the user must not wait in there.
    final GgLog runLog = ggLog;

    /// Whether this run publishes [repo]: the plan says so and no earlier run
    /// did it already.
    bool publishes(Node repo) =>
        !(continueRun && stateOf(repo.directory).status == 'published') &&
        plan.publishes.contains(path.basename(repo.directory.path));

    /// Publishes [repo] — or skips it, or notes that an earlier run published
    /// it — and captures its version for the repos that depend on it.
    Future<void> processRepo(Node repo, GgLog ggLog) async {
      final GgLog taskLog = isVerbose ? ggLog : <String>[].add;
      final repoDir = repo.directory;
      final repoName = path.basename(repoDir.path);

      final alreadyPublished =
          continueRun && stateOf(repoDir).status == 'published';

      // A repo without manual changes whose dependencies all stay inside
      // their published constraints needs no release. The decision is made
      // fresh on every run — also on --continue, where a repo marked
      // 'skipped' earlier is re-evaluated instead of trusted, so commits
      // added after a failed run are never lost to a stale marker.
      // The planning pass already decided and — for a publishing repo — has
      // the answers. It may only be tightened, never loosened: it asked the
      // questions for everything it marked as publishing, so a repo that
      // meanwhile turned skippable is published anyway rather than leaving
      // those answers unused.
      final skip = !alreadyPublished && !plan.publishes.contains(repoName);

      if (alreadyPublished) {
        ggLog('\n${cH1(repoName)} already $_done — skipping.');
        releasedRepoDirs.add(repoDir.path);
      } else if (skip) {
        // The planning pass already reported the verdict per repo.
        await recordStatus(repoDir, 'skipped');
      } else {
        ggLog('\n${cH1(repoName)}');

        // A registry takes minutes to show a fresh upload. The run only has
        // to sit that out for a repo that one of the repos published later
        // resolves against. The version of every other repo becomes visible
        // while the run goes on, and Step 6b waits for all of them at once.
        final neededLater = subs.any(
          (other) =>
              plan.publishes.contains(path.basename(other.directory.path)) &&
              _allDependencies(other, dependencies).contains(repo),
        );

        final repoTimes = times[repoName] = _RepoTimes(_now());

        // Save the repo state so a failed publish can restore it.
        final snapshot = await _saveRepoState(repoDir: repoDir, ggLog: taskLog);

        try {
          await _publishRepo(
            ticketDir: ticketDir,
            repo: repo,
            refVersions: refVersions,
            config: plan.configs[repoName] ?? gg.RepoPublishConfig(),
            channel: stateOf(repoDir).channel,
            resume: continueRun,
            pr: prArg,
            force: force,
            pana: usePana,
            waitUntilPublished: neededLater,
            locks: locks,
            verbose: isVerbose,
            ggLog: ggLog,
            taskLog: taskLog,
            promptLog: runLog,
            onPrepared: () => repoTimes.prepared = _now(),
          );
          repoTimes.released = _now();
        } catch (e) {
          // Record the failure so `--continue` resumes here, report why,
          // restore the repo towards its pre-publish state, then surface the
          // failure.
          await recordStatus(repoDir, 'failed');
          _logPublishFailure(
            ticketDir: ticketDir,
            repoName: repoName,
            error: e,
            ggLog: ggLog,
          );
          await _restoreRepoStateOnFailure(
            ticketDir: ticketDir,
            snapshot: snapshot,
            ggLog: ggLog,
            taskLog: taskLog,
          );
          rethrow;
        }

        // Record success *now*, before the network-dependent version capture
        // below — so a transient failure there cannot lose the marker and
        // re-run this already-published repo on a later `--continue`.
        anythingProcessed = true;
        releasedRepoDirs.add(repoDir.path);
        await recordStatus(repoDir, 'published');
        taskLog(cDetail('✓ $repoName: $_done successfully.'));

        // The release is irreversible and complete — bring the repo back
        // into its workable workspace state: feature branch, restored
        // references. One repo at a time: re-localizing reads and writes the
        // repos it depends on, and so does the repo next to it.
        await locks.workspace.use(
          () => _restoreWorkspaceState(
            ticketDir: ticketDir,
            repo: repo,
            snapshot: snapshot,
            ggLog: ggLog,
            taskLog: taskLog,
          ),
        );
        repoTimes.restored = _now();

        // A merge-only run uploads nothing to a registry — nothing to settle.
        // Neither is there for a repo no later repo resolves against.
        if (!isMergeOnly && neededLater) {
          toSettle.add(repo);
        }
      }

      // A git-only repo has no version to pass on and none to wait for.
      if (repo.isGitOnly) {
        return;
      }

      // Capture the published version + registry visibility so later repos
      // that depend on this one get the right ref and wait for pub.dev/npm.
      // Runs for skipped repos too. The registry lookup is best-effort: it
      // must not abort a run whose repo already published irreversibly.
      try {
        final version = await _getVersion.get(directory: repoDir);
        if (version != null && version.isNotEmpty) {
          // A hybrid is known under two names — »base_dna« to its Dart
          // dependents and »@tssuite/base-dna« to its npm ones. Registering
          // only one of them left the other ecosystem's constraint at the old
          // version.
          final (:names, :targets) = await _publishPlanner
              .publishedNamesAndTargets(repoDir, repoName);
          for (final name in names.values) {
            refVersions[name] = version;
          }

          try {
            // A merge uploads nothing: no registry will show its version.
            if (!isMergeOnly) {
              for (final entry in names.entries) {
                final target = entry.key;
                // Not its registries: there, its name is somebody else's.
                if (!targets.contains(target)) {
                  continue;
                }
                final packageName = entry.value;
                final publishInfo = target == gg_lang.PublishTarget.npm
                    ? await _npmChecker.getPackagePublishInfo(
                        packageName: packageName,
                        workingDirectory: repoDir.path,
                      )
                    : await _pubDevChecker.getPackagePublishInfo(
                        packageName: packageName,
                      );
                publishedPackages[packageName] = _PublishedPackageState(
                  packageName: packageName,
                  version: version,
                  waitsForPubDev: publishInfo.waitsForPubDev,
                  target: target,
                  repoDirPath: repoDir.path,
                );
              }
            }
          } catch (e) {
            ggLog(
              cWarn(
                'Could not check registry visibility of '
                '${names.values.join(', ')} ($e); dependent repos will not '
                'wait for it. Publish is unaffected.',
              ),
            );
          }
        }
      } catch (e) {
        throw Exception(cError('Failed to get version of $repoName: $e'));
      }
    }

    // Step 6: Publish (or resume) the repositories. A repo starts as soon as
    // the repos it depends on are through — not when every repo of its
    // dependency level is: a fast branch of the dependency tree does not wait
    // for a slow one it does not need. Repos that do not depend on each other
    // are published at the same time: [gg.GgParallelism.publishes] of them,
    // a small number that does not grow with the machine, because every
    // release pushes, opens or merges a pull request and uploads.
    // `GG_PARALLEL=1` publishes one repo after the other, in the order of
    // [subs]. What the repos would trip over each other with is serialized by
    // [_PublishLocks]; their output appears repo by repo. Repos under way at
    // the same time never depend on each other, just as the repos of one
    // dependency level did not.
    //
    // A repo that fails does not stop the repos that are under way: a
    // publish is not something to abandon half way. They finish and are
    // recorded, no further repo starts, and the failure of the first failed
    // repo ends the run. `--continue` picks up every repo that is not
    // published.
    final indexOf = {for (var i = 0; i < subs.length; i++) subs[i]: i};
    try {
      await gg.runInParallel<void>(
        count: subs.length,
        maxParallel: gg.GgParallelism.publishes,
        ggLog: ggLog,
        // A dependency that comes later in the order — a cycle — is not
        // waited for, as the dependency levels did not.
        dependencies: [
          for (var i = 0; i < subs.length; i++)
            [
              for (final dependency in dependencies[subs[i]]!)
                if (indexOf[dependency]! < i) indexOf[dependency]!,
            ],
        ],
        task: (index, ggLog) async {
          final repo = subs[index];

          // The repo resolves against what the repos it depends on released:
          // wait until the registries show it — every package at the same
          // time, each one only until it was seen once.
          if (publishes(repo)) {
            final repoDependencies = {
              for (final dependency in _allDependencies(repo, dependencies))
                dependency.directory.path,
            };
            await _waitForPublishedPackages(
              states: publishedPackages.values.where(
                (state) => repoDependencies.contains(state.repoDirPath),
              ),
              confirmedPubDevVersions: confirmedPubDevVersions,
              ggLog: ggLog,
            );
          }

          await processRepo(repo, ggLog);

          // The margin before a repo that depends on this one resolves
          // against its upload.
          if (toSettle.remove(repo)) {
            await _delay(_publishSettleDelay);
          }
        },
      );
    } finally {
      _logTimes(times: times, runStarted: runStarted, ggLog: ggLog);
    }

    // Repos the run left unpublished on purpose are reported per repo while
    // they are skipped — a summary line adds nothing and reads like a
    // failure.

    // Step 6b: Wait for the released versions no later repo had to wait for
    // — all of them at the same time, so the run pays for the slowest
    // registry answer once instead of once per repo. Everything is released
    // at this point; a version that does not show up in time fails the run
    // before the ticket is closed, and `--continue` waits for it again. The
    // version of a skipped repo is not waited for: this ticket uploaded
    // nothing for it.
    await _waitForPublishedPackages(
      states: publishedPackages.values.where(
        (state) => releasedRepoDirs.contains(state.repoDirPath),
      ),
      confirmedPubDevVersions: confirmedPubDevVersions,
      ggLog: ggLog,
    );

    // Step 7: All repos processed — the resume anchors are no longer needed.
    // The per-repo files are removed by gg_one's publish; what is left here
    // is the ticket-wide state and the state of repos this run skipped.
    var removedAnyState = false;
    for (final file in <File>[
      ticketStateFile,
      for (final repo in subs) gg.publishStateFile(repo.directory),
      legacyTicketPublishConfigFile(ticketDir),
    ]) {
      if (file.existsSync()) {
        file.deleteSync();
        removedAnyState = true;
      }
    }
    if (removedAnyState) {
      taskLog(cDetail('✓ Removed the publish state after the $_action.'));
    }

    // Step 8: Re-bless the review state. Every commit this run added to the
    // ticket is gg bookkeeping — version bumps, changelog releases, restored
    // references, state markers. The content the reviewer approved is
    // unchanged, so the next publish must not demand a new review for it.
    try {
      await _ticketState.writeSuccess(
        ticketDir: ticketDir,
        subs: subs,
        key: DidReviewCommand.stateKey,
      );
    } catch (e) {
      ggLog(cWarn('Could not refresh the didReview state: $e'));
    }

    ggLog(
      anythingProcessed
          ? '\nAll repos $_done\n'
          : '\nNothing to $_action — every repo is already $_done\n',
    );

    // A no-op run leaves the ticket exactly as it was; the hint below already
    // says so, and there is nothing to clean up.

    // Step 9: Carry out what the user decided up front (Step 4b). Every
    // repo is $_done at this point — the ones released just now are back on
    // their feature branches with restored references, the skipped ones
    // never left that state — so the ticket can either be closed (whole
    // folder to the trash, remote branches deleted) or kept for further
    // work and another publish from the same branch.
    if (closeTicketWhenDone) {
      await cleanUpTicket(
        ticketDir: ticketDir,
        repoDirs: [for (final repo in subs) repo.directory],
        deleteRemoteBranch: deleteRemoteBranch,
        ggLog: ggLog,
        taskLog: taskLog,
        processRunner: _processRunner,
      );
      return;
    }

    _logTicketKeptHint(ggLog, path.basename(ticketDir.path));
  }

  /// Asks up front what should happen to the ticket once the publish is
  /// through, and returns whether it should be closed then.
  ///
  /// Uses the same cursor-key prompt as the version-increment selection, and
  /// is asked in the same phase: every interactive decision of a run is made
  /// before the first irreversible step. Returns false without asking when
  /// stdin or stdout is no terminal — a headless run must never trash a
  /// ticket on its own.
  Future<bool> _offerTicketCleanup({required String ticketName}) async {
    if (!_hasTerminal()) {
      return false;
    }

    final index = await _interactAdapter.choose(
      // The blank line separates the question from the publish log above it.
      // The prompt theme colors question and options; the command is bold,
      // not blue, because blue marks the option under the cursor.
      message: '\nWhat should happen to the ticket when ready?',
      options: <String>[
        'Move to .trash and delete the remote branches',
        'Remove it manually with ${bold('»gg do rm ticket $ticketName«')}',
      ],
    );
    return index == 0;
  }

  /// Tells the user that the ticket stays workable and how to close it.
  void _logTicketKeptHint(GgLog ggLog, String ticketName) {
    ggLog(
      cAction(
        'The ticket stays in place — every repo is back on its feature '
        'branch with local references restored.\n'
        'Continue working and publish again, or close the ticket with:',
      ),
    );
    ggLog(cCmd('  gg do rm ticket $ticketName'));
  }

  /// Validates the configuration sources of the ticket in [ticketDir] and
  /// seeds the per-repo answers from an explicit `--config` file.
  ///
  /// Precedence: on `--continue` some repository must already record
  /// progress; an explicit `--config` file is split per repository and
  /// written as their answers; otherwise the per-repo
  /// `publish_config.json` files (or a legacy leftover) supply them, and
  /// whatever is missing is asked by the planning pass further down.
  /// `--restart` discards the recorded progress so the questions are asked
  /// again. A leftover progress marker of an unfinished run stops every
  /// fresh source — overwriting it would strand the `--continue` meant to
  /// finish that run.
  Future<void> _loadExistingPublishConfig({
    required Directory ticketDir,
    required List<Node> subs,
    required String? configArg,
    required bool continueRun,
    required bool restart,
  }) async {
    if (continueRun && (configArg != null || restart)) {
      throw Exception(cError(gg.continueConflictMessage));
    }

    final repoDirs = subs.map((node) => node.directory);

    if (continueRun) {
      // A run that failed before it touched a single repository — in the
      // review gate, the push, or the ticket-wide checks — records no
      // progress, and resuming it is simply a normal run. Refusing that
      // would turn a harmless no-op into a dead end, so the answers a
      // `gg do review` left behind are enough to let `--continue` through.
      final hasSomething =
          anyRepoHasStatus(repoDirs: repoDirs, ticketDir: ticketDir) ||
          anyRepoHasAnswers(repoDirs: repoDirs, ticketDir: ticketDir) ||
          subs.any((repo) => repoHasPublishStepProgress(repo.directory));
      if (!hasSomething) {
        throw Exception(
          cError(
            'Nothing to continue: ${path.basename(ticketDir.path)} has no '
            'publish configuration and no recorded progress. Start a normal '
            '"${_commandFor(ticketDir)}" first.',
          ),
        );
      }
      return;
    }

    if (configArg != null) {
      // A fresh --config run must not clobber the progress markers of an
      // unfinished publish (same guard as the implicit path below) — unless
      // `--restart` says the user wants exactly that.
      if (!restart) {
        _throwOnLeftoverTicketProgress(ticketDir: ticketDir, subs: subs);
      }
      final config = gg.PublishConfig.load(
        configArg: configArg,
        fallbackDir: ticketDir.path,
      );
      // The legacy shape is the documented headless entry point; it is split
      // per repository here and never written in its own format again.
      for (final repoDir in repoDirs) {
        final split = config.legacySplit(path.basename(repoDir.path));
        await split.config.save(file: gg.repoPublishConfigFile(repoDir));
      }
      return;
    }

    if (!restart) {
      _throwOnLeftoverTicketProgress(ticketDir: ticketDir, subs: subs);
    }
  }

  /// Adds the ocean repos the ticket in [ticketDir] lacks between its repos
  /// and the releases that break their dependents — [breaking], or the
  /// recorded ones — and reviews the ticket again with them; returns whether
  /// any was added. The added repos are not reviewed yet, so the review gate
  /// would stop the publish without the second review. A merge releases
  /// nothing, so nothing breaks.
  Future<bool> _addReposBetweenAndReview({
    required Directory ticketDir,
    required GgLog ggLog,
    required bool verbose,
    Set<String>? breaking,
  }) async {
    if (mergeOnly) {
      return false;
    }
    final added = await _ticketLocalizer.addMissingBetween(
      ticketDir: ticketDir,
      addReposBetween: _addBetween,
      ggLog: ggLog,
      breaking: breaking,
    );
    if (added.isEmpty) {
      return false;
    }
    ggLog(addedBetweenMessage(added, before: _action));
    await _doReviewCommand.get(
      directory: ticketDir,
      ggLog: ggLog,
      verbose: verbose,
    );
    return true;
  }

  /// Throws when the *current* ticket state was not reviewed.
  ///
  /// Publishing does not review the ticket itself — apart from the repos it
  /// adds between a release that breaks, see [_addReposBetweenAndReview] —
  /// it demands that the state went through `gg do review` (the hash-based
  /// `didReview` state, so a commit made after the review requires a new
  /// review before it can be published). Delegates to `gg did review`, which
  /// checks the chain `did commit` → `did push` → `did review` — so the most
  /// fundamental missing step is what the user is told about (e.g. »Please
  /// run gg do commit« instead of a generic »not reviewed«).
  Future<void> _throwUnlessReviewed({
    required Directory ticketDir,
    required GgLog ggLog,
  }) => _didReviewCommand.exec(directory: ticketDir, ggLog: ggLog);

  /// Whether any repository of the ticket still carries the progress marker
  /// of an unfinished run.
  bool _ticketHasLeftoverProgress({
    required Directory ticketDir,
    required List<Node> subs,
  }) => anyRepoHasStatus(
    repoDirs: subs.map((node) => node.directory),
    ticketDir: ticketDir,
  );

  /// Throws when any repository still carries the progress marker of an
  /// unfinished run — a fresh config source must not clobber it.
  void _throwOnLeftoverTicketProgress({
    required Directory ticketDir,
    required List<Node> subs,
  }) {
    if (_ticketHasLeftoverProgress(ticketDir: ticketDir, subs: subs)) {
      throw Exception(
        cError(
          gg.unfinishedPublishMessage(
            path: ticketDir.path,
            command: _command,
            completeCommand: (command) =>
                ticketCommand(command, ticketDir: ticketDir),
          ),
        ),
      );
    }
  }

  /// Performs the per-repo publish steps: unlocalize refs, restore
  /// publish_to, propagate reference versions, resolve the dependencies
  /// (get, not upgrade), analyze, commit, check that this repo can be
  /// published, push and finally `gg do publish`.
  Future<void> _publishRepo({
    required Directory ticketDir,
    required Node repo,
    required Map<String, String> refVersions,
    required gg.RepoPublishConfig config,
    required String? channel,
    required bool resume,
    required bool? pr,
    required bool force,
    required bool pana,
    required bool waitUntilPublished,
    required _PublishLocks locks,
    required bool verbose,
    required GgLog ggLog,
    required GgLog taskLog,
    required GgLog promptLog,
    required void Function() onPrepared,
  }) async {
    final repoDir = repo.directory;
    final repoName = path.basename(repoDir.path);

    // A repo that already carries gg_one step progress is past the point
    // where validation is meaningful — its version is bumped and possibly
    // uploaded, so re-checking it would touch a mid-publish state. The gate
    // below skips for the same reason.
    final skipValidation = resume && repoHasPublishStepProgress(repoDir);

    // Whether the tests passed for what this repo releases. Asked now,
    // before anything below changes the state: the checks recorded their
    // success for the committed state, and all this run changes on the way
    // to the release are the references — pointed at the versions this very
    // run publishes from the commits the tests ran against — and the
    // version. gg_one then builds without running the tests a second time.
    final testsPassed =
        !skipValidation &&
        _npmPrepublish.appliesTo(repoDir) &&
        await _npmPrepublish.testsPassed(
          directory: repoDir,
          ggLog: <String>[].add,
        );

    // Rewriting the references and resolving the dependencies: one repo at
    // a time, also when several are published side by side.
    await locks.workspace.use(() async {
      // Make sure the repo-level runtime file gg_one writes is gitignored —
      // the entry rides along the force-commit below, no extra commit
      // needed.
      await _ensureIgnored.ensure(directory: repoDir, commit: false);

      // Save the pubspec_overrides.yaml before the unlocalization below
      // deletes it — _restoreWorkspaceState puts it back once the repo is
      // merged, so the workspace wiring survives the publish. On a resume
      // the file is usually gone already; the backup of the first attempt
      // is then left untouched.
      if (gg.backupPubspecOverrides(repoDir)) {
        taskLog(
          cDetail(
            '✓ $repoName: saved pubspec_overrides.yaml to '
            '${gg.pubspecOverridesBackupPath}.',
          ),
        );
      }

      // The refs point at the registry again and carry the versions this
      // run published; »dart pub get« resolves them and changes nothing
      // else. Upgrading the other dependencies is left to maintenance.
      if (!repo.isGitOnly) {
        await _changeRefsToPubDev(
          repoDir: repoDir,
          repoName: repoName,
          refVersions: refVersions,
          taskLog: taskLog,
        );
      }
    });

    // Analyze instead of `gg can commit`: the tests passed at the commit,
    // and nothing but the references changed since. The analysis proves
    // that the code still compiles against the published versions. Each
    // check stays in its own repo, so repos published side by side are
    // checked side by side — as many as the machine takes heavy tasks, the
    // others wait for their turn.
    if (!skipValidation) {
      await locks.checks.use(
        () => _ggAnalyze.exec(directory: repoDir, ggLog: ggLog),
      );
    }

    // Commit — sweeps the reference changes into one bookkeeping commit.
    // A system commit: the ref changes are gg's own. Anything
    // else the tree carries is the user's and gets its own, prefix-less
    // commit first, so the release history says who wrote what.
    await _systemCommit.commit(
      directory: repoDir,
      ggLog: taskLog,
      message: repo.isGitOnly
          ? ggUpdatedFilesCommitMessage
          : '${gg.ggCommitPrefix}changed references to pub.dev',
      userCommitMessage: gg.readTicketDescriptionForRepo,
      // The unlocalization above rewrote the manifests, which is exactly
      // what the recorded »everything is committed« hash covers — the gate
      // right below reads it through `did commit`. Without recording it
      // anew, every repo with a sibling dependency fails with a spurious
      // »Not committed yet« the moment that sibling's version moves.
      stateKey: gg.GgState.doCommitKey,
    );

    // Can this repo be published? Only NOW is the question answerable: the
    // refs point at the registry again and every dependency published
    // earlier in this run is already there, so pana — which analyses the
    // package exactly as it would be published — can resolve it. Asking this
    // ticket wide up front fails for every repo that depends on a sibling
    // version this run has not uploaded yet.
    //
    // Two invariants hold the position:
    //   * AFTER the force-commit — gg can publish contains `did commit`, and
    //     _changeRefsToPubDev leaves the manifests dirty.
    //   * BEFORE the push — nothing irreversible has happened yet, so a
    //     rejected repo takes the full-restore path in _restoreRepoState and
    //     ends up exactly as it started. Moving this below the push would
    //     downgrade a fully recoverable failure to a cleanup restore.
    //
    // A repo that already carries gg_one step progress is past the point
    // where the gate is meaningful — its version is bumped and possibly
    // uploaded, which is precisely what pana and `is feature branch` would
    // now trip over — so a resume skips it and gg_one continues at its own
    // first open step.
    // A hybrid whose two manifests disagree is reconciled inside gg_one's
    // publish, and the reconciled version has no CHANGELOG.md section yet —
    // which pana rejects. gg_one turns pana off for such a run; the gate here
    // runs *before* that, so it has to reach the same conclusion itself.
    final repoPana = pana && !await gg_lang.hybridVersionsDiffer(repoDir);
    if (pana && !repoPana) {
      taskLog(
        cWarn(
          '$repoName: the manifests disagree on the version — publishing '
          'without pana.',
        ),
      );
    }

    // pana analyzes the package with an analyzer of its own: heavy as well.
    if (!skipValidation) {
      await locks.checks.use(
        () => _canPublishCommand.checkRepo(
          directory: repoDir,
          ggLog: ggLog,
          pana: repoPana,
        ),
      );
    }

    // Push
    await _ggDoPush.exec(directory: repoDir, ggLog: taskLog);

    taskLog(cDetail('✓ $repoName: updated with new references.'));

    // At least one version must already be on the registry. A package that
    // was never published is published manually by the user first — right
    // now, while the refs are unlocalized and the publish target is
    // restored, so the current folder is publishable as-is. A merge-only
    // run releases nothing to a registry, so there is nothing to ensure.
    // The gate asks on the terminal — one repo at a time, and through the
    // log of the run: the user has to see the question the moment it is
    // asked, not when the repos before this one are through.
    if (!mergeOnly) {
      await locks.terminal.use(
        () => _ensureInRegistry.ensure(directory: repoDir, ggLog: promptLog),
      );
    }

    // The publish configuration is always resolved up front, so every repo
    // has an explicit merge message and version increment here. A merge-only
    // run bumps no version, so a config written for it carries no increment —
    // demanding one would reject the very file it wrote.
    final publishMessage = config.mergeMessage;
    final publishVersionIncrement = config.versionIncrement?.name;
    if (publishMessage == null ||
        (!mergeOnly && publishVersionIncrement == null)) {
      final configure = ticketCommand(
        'gg do configure-publish',
        ticketDir: ticketDir,
      );
      throw Exception(
        cError(
          'The publish configuration of $repoName is incomplete. Run '
          '${cCmd(configure)} and try again.',
        ),
      );
    }
    final publishChannel = channel;

    onPrepared();

    // gg do publish; multi flow is non-interactive (no confirm prompt).
    // On --continue, gg_one resumes at the first step its repo-level
    // .gg/gg-publish.json marks as not done yet.
    await _ggDoPublish.exec(
      directory: repoDir,
      ggLog: ggLog,
      message: publishMessage,
      deleteFeatureBranch: false,
      verbose: verbose,
      versionIncrement: publishVersionIncrement,
      channel: publishChannel,
      askBeforePublishing: false,
      resume: resume,
      pr: pr,
      mergeOnly: mergeOnly,
      force: force,
      // A publish resolves, it does not upgrade: the only constraints that
      // move are those of the repos this run published.
      upgrade: false,
      options: <String, dynamic>{
        gg.panaOption: repoPana,
        // gg_one waits until the registry shows the upload. That is only
        // needed before a repo that resolves against it; otherwise this run
        // waits for the version at its end.
        waitUntilPublishedOption: waitUntilPublished,
        // An upload can ask for a one-time password on the terminal — one
        // upload at a time.
        uploadExclusivelyOption: locks.uploadExclusively,
        // The tests passed for the content, see above.
        testsPassedOption: testsPassed,
        // The tests and the build before an npm upload are checks like any
        // other: as many at once as the machine takes.
        runChecksOption: locks.checkInTurn,
      },
    );
  }

  /// Brings a freshly published repo back into a workable workspace state:
  /// gg_one's flow left it on the default branch with the localized
  /// references gone.
  ///
  /// Steps, and why each one exists:
  ///   1. Check the feature branch out again — work continues there.
  ///   2. Merge the default branch back into it. Right after the publish
  ///      both branches hold identical content, so the merge is trivially
  ///      clean — but it makes the release the common ancestor of every
  ///      future merge. Without it, the next `do push` (which merges the
  ///      default branch into the feature branch) would see the squash
  ///      commit and the
  ///      feature branch as two competing edits of the same lines and
  ///      conflict — for TypeScript repos on every single publish.
  ///   3. Restore the workspace wiring files (`pubspec_overrides.yaml`,
  ///      `pnpm-workspace.yaml`) from the backups taken in [_publishRepo],
  ///      then re-localize (`ChangeRefsToLocal`): Dart repos get their path
  ///      overrides back, pnpm-managed TypeScript repos their `link:`
  ///      overrides in `pnpm-workspace.yaml` — recomputed on top of the
  ///      restored files, so the freshly published versions also land in
  ///      the `gg_localize_refs` backups.
  ///   4. Refresh the dependencies so lock files and `node_modules` follow
  ///      the restored references.
  ///   5. Commit everything as one gg bookkeeping commit and — for a real
  ///      publish, not a merge. No »published« marker is recorded any more:
  ///      `gg did publish` reads the tags, which cannot go stale.
  ///   6. Push, so the remote feature branch matches and shared workspaces
  ///      stay in sync.
  ///
  /// Failures are reported as warnings and never fail the publish: the
  /// release itself is irreversible and complete at this point.
  Future<void> _restoreWorkspaceState({
    required Directory ticketDir,
    required Node repo,
    required _RepoPublishSnapshot snapshot,
    required GgLog ggLog,
    required GgLog taskLog,
  }) async {
    final repoDir = repo.directory;
    final repoName = path.basename(repoDir.path);
    try {
      final branch = snapshot.branch;
      await _runGit(<String>['checkout', branch], repoDir: repoDir);

      final mainBranch = snapshot.mainBranch;
      if (mainBranch != null) {
        try {
          await _runGit(<String>[
            'merge',
            '-m',
            '${gg.ggMergeBackPrefix}$mainBranch back into $branch',
            mainBranch,
          ], repoDir: repoDir);
        } catch (e) {
          await _runGit(
            <String>['merge', '--abort'],
            repoDir: repoDir,
            allowFailure: true,
          );
          ggLog(
            cWarn(
              '⚠️ Could not merge $mainBranch back into $branch of '
              '$repoName: $e\n'
              'Merge it manually before the next publish.',
            ),
          );
        }
      }

      if (gg.restorePubspecOverrides(repoDir)) {
        taskLog(cDetail('✓ $repoName: restored pubspec_overrides.yaml.'));
      }

      // A repo without a manifest has no refs and no dependencies.
      if (!repo.isGitOnly) {
        await _localizeRefs.get(directory: repoDir, ggLog: taskLog);

        await _refreshDependencies(
          repoDir: repoDir,
          repoName: repoName,
          ggLog: taskLog,
        );
      }

      await _systemCommit.commit(
        directory: repoDir,
        ggLog: taskLog,
        message: repo.isGitOnly
            ? ggUpdatedFilesCommitMessage
            : '${gg.ggCommitPrefix}restored local workspace references',
        userCommitMessage: gg.readTicketDescriptionForRepo,
        // Re-localizing rewrites the manifests again — record the state so
        // the push below and the next command in the ticket do not see a
        // repo that looks uncommitted.
        stateKey: gg.GgState.doCommitKey,
      );

      await _ggDoPush.exec(directory: repoDir, ggLog: taskLog);

      ggLog(
        cDetail('✓ $repoName: back on $branch — local references restored.'),
      );
    } catch (e) {
      ggLog(
        cWarn(
          '⚠️ $repoName is $_done, but its workspace state could not be '
          'restored: $e\n'
          'Restore it manually: check the feature branch out and run '
          '${cCmd(ticketCommand('gg do localize', ticketDir: ticketDir))} '
          'to localize the references again.',
        ),
      );
    }
  }

  /// Points every reference of [repoDir] at the registry again: the localized
  /// refs are unlocalized, the original `publish_to` is restored, every known
  /// [refVersions] entry is written as the dependency's version and the
  /// dependencies are refreshed so the lock file follows.
  ///
  /// While the ticket is worked on, `gg_localize_refs` redirects the
  /// workspace dependencies through `pubspec_overrides.yaml` to the sibling
  /// checkouts. A publish must resolve against the registry instead —
  /// [_restoreWorkspaceState] brings the workspace wiring back once the
  /// release is through.
  Future<void> _changeRefsToPubDev({
    required Directory repoDir,
    required String repoName,
    required Map<String, String> refVersions,
    required GgLog taskLog,
  }) async {
    try {
      await _unlocalizeRefs.get(directory: repoDir, ggLog: taskLog);
      taskLog(cDetail('✓ $repoName: unlocalized refs.'));
    } catch (e) {
      throw Exception(cError('Failed to unlocalize refs for $repoName: $e'));
    }

    try {
      await _restorePublishTo.exec(directory: repoDir, ggLog: taskLog);
    } catch (e) {
      throw Exception(cError('Failed to restore publish_to for $repoName: $e'));
    }

    // Apply all known reference versions to this repo if it depends on them
    for (final entry in refVersions.entries) {
      final refName = entry.key;
      final refVersion = entry.value;
      try {
        final spec = await _getRefVersion.get(directory: repoDir, ref: refName);
        if (spec != null) {
          // Pass the bare published version. set-ref-version preserves the
          // operator (`^`, `~`, or none/exact) the dependency is currently
          // declared with — the refs were just unlocalized back to their
          // original spec — so the user's chosen constraint style survives.
          await _setRefVersion.get(
            directory: repoDir,
            ref: refName,
            version: refVersion,
          );
        }
      } catch (e) {
        throw Exception(
          cError(
            'Failed to update version of $refName '
            'in $repoName: $e',
          ),
        );
      }
    }

    // Refresh deps after manifest edits (refs, publish_to, versions).
    await _refreshDependencies(
      repoDir: repoDir,
      repoName: repoName,
      ggLog: taskLog,
    );
  }

  /// Throws when one of [repos] still redirects a dependency to a local
  /// working copy — a `pubspec_overrides.yaml` with a `path:` override
  /// (Dart) or a `pnpm-workspace.yaml` with a `link:` override (TypeScript).
  ///
  /// Only a `--merge-only` run calls this: it brings the ticket onto the main
  /// branches *without* releasing anything, so a reference that exists only as
  /// a working copy on this machine would never become resolvable for anybody
  /// else. Such a ticket has to be published. `--force` skips the check.
  void _throwOnLocalizedRefs({
    required Directory ticketDir,
    required List<Node> repos,
  }) {
    final localized = repos
        .where(
          (repo) =>
              gg.NoPubspecOverrides.hasLocalizedRefs(repo.directory) ||
              PnpmWorkspaceIo.hasLocalizedRefs(repo.directory),
        )
        .map((repo) => path.basename(repo.directory.path))
        .toList();

    if (localized.isEmpty) {
      return;
    }

    throw Exception(
      cError(
        [
          'These projects depend on other local projects: '
              '${localized.join(', ')}.',
          'Just merging is not possible.',
          '  - Either run '
              '${cCmd(ticketCommand('gg do publish', ticketDir: ticketDir))} ',
          '  - Or merge anyway adding ${cCmd('--force')} option.',
        ].join('\n'),
      ),
    );
  }

  /// Runs git with [args] in [repoDir] and returns the trimmed stdout.
  /// Delegates to the shared [runGit] so `do push` and
  /// `do publish` use one git runner. See there for [allowFailure].
  Future<String> _runGit(
    List<String> args, {
    required Directory repoDir,
    bool allowFailure = false,
  }) => runGit(
    _processRunner,
    args,
    repoDir: repoDir,
    allowFailure: allowFailure,
  );

  /// Returns the commit hash of the local branch [branch] in [repoDir],
  /// or null when the branch does not exist.
  Future<String?> _localBranchHead(Directory repoDir, String branch) async {
    final out = await _runGit(
      <String>['rev-parse', '--verify', '--quiet', 'refs/heads/$branch'],
      repoDir: repoDir,
      allowFailure: true,
    );
    return out.isEmpty ? null : out;
  }

  /// Returns the commit hash of `origin/<branch>` for [repoDir], or null
  /// when the remote branch does not exist or cannot be queried. A lookup
  /// the remote drops is retried before it counts as »cannot be queried«.
  Future<String?> _remoteBranchHead(Directory repoDir, String branch) async {
    final result = await _gitRetry.run(
      () => _processRunner('git', <String>[
        'ls-remote',
        'origin',
        'refs/heads/$branch',
      ], workingDirectory: repoDir.path),
      ggLog: ggLog,
      description: 'git ls-remote origin refs/heads/$branch',
    );
    if (result.exitCode != 0) {
      return null;
    }
    final out = (result.stdout?.toString() ?? '').trim();
    if (out.isEmpty) {
      return null;
    }
    return out.split(RegExp(r'\s+')).first;
  }

  /// Captures the uncommitted changes of [repoDir] in a dangling stash commit,
  /// leaving the working tree unchanged. Delegates to the shared
  /// [captureUncommitted]; returns the stash hash or null.
  Future<String?> _captureUncommitted({
    required Directory repoDir,
    required String status,
  }) => captureUncommitted(_processRunner, repoDir: repoDir, status: status);

  /// Whether [status] (a `git status --porcelain` output) shows an uncommitted
  /// change to the version-bearing manifest. Used to tell a *committed* version
  /// bump apart from an uncommitted half-written one left by a failed publish.
  bool _manifestDirty(String status) =>
      status.contains('pubspec.yaml') || status.contains('package.json');

  /// Records branch, HEAD, working tree, package version, default-branch
  /// position (local + remote), feature-branch remote head and tags of
  /// [repoDir], so a failed publish can be rolled back by [_restoreRepoState].
  Future<_RepoPublishSnapshot> _saveRepoState({
    required Directory repoDir,
    required GgLog ggLog,
  }) async {
    final repoName = path.basename(repoDir.path);
    try {
      final head = await _runGit(<String>[
        'rev-parse',
        'HEAD',
      ], repoDir: repoDir);
      final rawBranch = await _runGit(<String>[
        'rev-parse',
        '--abbrev-ref',
        'HEAD',
      ], repoDir: repoDir);
      final detached = rawBranch == 'HEAD';
      // Detached HEAD: `rev-parse --abbrev-ref` prints the literal "HEAD".
      // Store the commit so restore re-detaches at it instead of running the
      // no-op `git checkout HEAD`.
      final branch = detached ? head : rawBranch;
      final status = await _runGit(<String>[
        'status',
        '--porcelain',
      ], repoDir: repoDir);
      final stash = await _captureUncommitted(repoDir: repoDir, status: status);
      // The version is compared again on restore to detect a committed
      // version bump. Not every repo has a readable version — tolerate that.
      String? version;
      try {
        version = await _getVersion.get(directory: repoDir);
      } catch (_) {
        version = null;
      }
      // The default branch is whatever the repository declares — `develop`
      // is as valid as `main`. An empty name means there is none.
      final defaultBranchName = await _defaultBranch.get(
        directory: repoDir,
        ggLog: ggLog,
      );
      final mainBranch = defaultBranchName.isEmpty ? null : defaultBranchName;
      final mainHead = mainBranch == null
          ? null
          : await _localBranchHead(repoDir, mainBranch);
      final remoteMainHead = mainBranch == null
          ? null
          : await _remoteBranchHead(repoDir, mainBranch);
      final remoteFeatureHead = detached
          ? null
          : await _remoteBranchHead(repoDir, rawBranch);
      final tags = (await _runGit(
        <String>['tag', '--list'],
        repoDir: repoDir,
      )).split('\n').map((t) => t.trim()).where((t) => t.isNotEmpty).toSet();
      ggLog(cDetail('✓ Saved state of $repoName'));
      return _RepoPublishSnapshot(
        directory: repoDir,
        branch: branch,
        head: head,
        status: status,
        version: version,
        mainBranch: mainBranch,
        mainHead: mainHead,
        remoteMainHead: remoteMainHead,
        remoteFeatureHead: remoteFeatureHead,
        tags: tags,
        stash: stash,
      );
    } catch (e) {
      throw Exception(
        cError(
          'Failed to save the state of $repoName before publishing — $repoName '
          'was not changed (repositories published earlier in this run stay '
          'published): $e',
        ),
      );
    }
  }

  /// Prints why publishing [repoName] failed, right where `failed` is recorded
  /// in the ticket's `.gg/gg-publish.json`. Without it the reason only shows
  /// up at the very end of the run, below the rollback output — and the
  /// per-repo detail gg_one logs is swallowed entirely without `--verbose`.
  /// The human-readable part of [error].
  ///
  /// Most failures are `Exception`s carrying a `message`, but not all: a
  /// `TypeError` has none, and reading it blindly used to replace the real
  /// cause with a `NoSuchMethodError`.
  static String _reasonOf(Object error) {
    try {
      final dynamic candidate = error;
      final message = candidate.message;
      if (message != null) {
        return message.toString();
      }
      // Every failure of the publish flows carries a message; the fallback
      // exists so an unexpected error type is reported instead of replacing
      // the real cause with a NoSuchMethodError.
      // coverage:ignore-start
    } catch (_) {
      // No »message« — fall through to toString().
    }
    return error.toString();
    // coverage:ignore-end
  }

  void _logPublishFailure({
    required Directory ticketDir,
    required String repoName,
    required Object error,
    required GgLog ggLog,
  }) {
    final reason = rmControls(_reasonOf(error)).trim();
    ggLog(
      [
        cDetail('✗ ${mergeOnly ? 'Merging' : 'Publishing'} $repoName failed'),
        if (reason.isNotEmpty) cError(reason),
      ].join('\n'),
    );
    ggLog(
      cAction(
        [
          'Fix the problem and resume with:',
          '  ${cCmd(_commandFor(ticketDir, option: '--continue'))}',
          '  ${cCmd(_commandFor(ticketDir, option: '--restart'))}',
        ].join('\n'),
      ),
    );
  }

  /// Restores the repository after a failed publish. Never throws — the
  /// publish failure that triggered the restore must stay the primary error.
  Future<void> _restoreRepoStateOnFailure({
    required Directory ticketDir,
    required _RepoPublishSnapshot snapshot,
    required GgLog ggLog,
    required GgLog taskLog,
  }) async {
    final repoName = path.basename(snapshot.directory.path);
    try {
      await GgStatusPrinter<void>(
        message: 'Restoring $repoName after the failed publish',
        ggLog: ggLog,
      ).run(
        () async => _restoreRepoState(
          ticketDir: ticketDir,
          snapshot: snapshot,
          ggLog: ggLog,
          taskLog: taskLog,
        ),
      );
    } catch (e) {
      final manual = StringBuffer(
        '"git checkout ${snapshot.branch}" + '
        '"git reset --hard ${snapshot.head}"',
      );
      if (snapshot.stash != null) {
        manual.write(' + "git stash apply --index ${snapshot.stash}"');
      }
      ggLog(
        cError(
          'Restoring $repoName after the failed publish failed — restore it '
          'manually ($manual): $e',
        ),
      );
    }
  }

  /// Says how far the failed gg_one publish of [repoDir] got, read from the
  /// step markers it recorded — or null when they cannot tell.
  ///
  /// »may already be published« made a release that stopped between merge
  /// and upload look finished: the pull request was merged, so the user took
  /// the warning for noise, never resumed, and the version never reached its
  /// registry. The markers know which registries accepted the upload, so the
  /// warning names exactly what is still missing.
  Future<String?> _releaseProgress({
    required Directory repoDir,
    required String? version,
    required String? mainBranch,
    required bool remoteMainMoved,
  }) async {
    try {
      final state = gg.loadRepoPublishFiles(repoDir).state;
      // An older gg's single registry marker cannot say which registry it
      // reached, and without any marker there is nothing to read.
      if (!state.hasStepProgress || state.hasLegacyRegistryStep) return null;

      final v = 'version ${version ?? '?'}';
      final main = 'origin/${mainBranch ?? 'main'}';

      if (!state.isStepDone('merge')) {
        // A provider that merged the pull request just before the run died
        // leaves no marker — the moved remote says more than the marker.
        if (remoteMainMoved) return null;
        return '$v is prepared, but neither merged into $main nor uploaded '
            'yet';
      }

      final targets = (await gg_lang.publishTargetsOf(repoDir)).ordered;
      final uploaded = [
        for (final t in targets)
          if (state.isStepDone(gg.publishRegistryStep(t))) t.id,
      ];
      final missing = [
        for (final t in targets)
          if (!state.isStepDone(gg.publishRegistryStep(t))) t.id,
      ];

      if (missing.isEmpty) {
        final on = uploaded.isEmpty ? '' : ' and on ${uploaded.join(' and ')}';
        return '$v is merged into $main$on — only the version tag is missing';
      }

      final on = uploaded.isEmpty ? '' : ', is on ${uploaded.join(' and ')}';
      return '$v is merged into $main$on, but NOT uploaded to '
          '${missing.join(' and ')} yet';
    } catch (_) {
      return null;
    }
  }

  /// Brings the repository back to its snapshot after a failed publish.
  ///
  /// Two modes, because a publish has effects that must not be undone: when the
  /// failed run already *committed* a version bump (the registry release may
  /// exist — pub.dev/npm cannot be unpublished), already moved the remote
  /// default branch (`origin/main`, `origin/develop`, …), or already pushed
  /// the feature branch, only half-done merges/rebases are
  /// ended and the original branch is checked out again; all commits are kept
  /// so a re-run of `gg do publish` resumes. Otherwise nothing irreversible
  /// happened and the full snapshot is restored: HEAD, default-branch
  /// position, tags and stashed changes (with the original staged/unstaged
  /// split).
  Future<void> _restoreRepoState({
    required Directory ticketDir,
    required _RepoPublishSnapshot snapshot,
    required GgLog ggLog,
    required GgLog taskLog,
  }) async {
    final s = snapshot;
    final repoDir = s.directory;
    final repoName = path.basename(repoDir.path);

    final headNow = await _runGit(<String>[
      'rev-parse',
      'HEAD',
    ], repoDir: repoDir);
    final statusNow = await _runGit(<String>[
      'status',
      '--porcelain',
    ], repoDir: repoDir);
    final branchNowFirst = await _runGit(<String>[
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ], repoDir: repoDir);
    if (headNow == s.head &&
        statusNow == s.status &&
        branchNowFirst == s.branch) {
      taskLog('Unchanged: $repoName');
      return;
    }

    // End half-done merges/rebases the failed publish may have left behind.
    await _runGit(
      <String>['merge', '--abort'],
      repoDir: repoDir,
      allowFailure: true,
    );
    await _runGit(
      <String>['rebase', '--abort'],
      repoDir: repoDir,
      allowFailure: true,
    );

    // Back to the original (feature) branch.
    final branchNow = await _runGit(<String>[
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ], repoDir: repoDir);
    if (branchNow != s.branch) {
      await _runGit(<String>['checkout', s.branch], repoDir: repoDir);
    }

    // Detect irreversible effects of the failed run. Read the state *after*
    // checking out the feature branch so the manifest-dirty check reflects it.
    final statusForDecision = await _runGit(<String>[
      'status',
      '--porcelain',
    ], repoDir: repoDir);
    String? versionNow;
    try {
      versionNow = await _getVersion.get(directory: repoDir);
    } catch (_) {
      versionNow = null;
    }
    final remoteMainNow = s.mainBranch == null
        ? null
        : await _remoteBranchHead(repoDir, s.mainBranch!);
    // Detached snapshots store the commit hash in `branch`; there is no
    // feature branch name to query then.
    final remoteFeatureNow = s.branch == s.head
        ? null
        : await _remoteBranchHead(repoDir, s.branch);

    // A version bump only counts as irreversible when it was *committed*
    // (gg_one commits the bump before touching the registry). An uncommitted
    // half-written bump left by a failed commit still shows in the working
    // tree — that is recoverable, so restore fully.
    final versionBumped =
        versionNow != s.version && !_manifestDirty(statusForDecision);
    // Only conclude the remote moved when we actually read a differing hash.
    // A failed/unreachable `git ls-remote` (often the very cause of the
    // rollback) returns null and must not masquerade as "already released".
    final remoteMainMoved =
        remoteMainNow != null && remoteMainNow != s.remoteMainHead;
    // The feature-branch commit already reached the remote; resetting local
    // behind it would desync the two and make the next run rebase onto it.
    final featurePushed =
        remoteFeatureNow != null && remoteFeatureNow != s.remoteFeatureHead;

    if (versionBumped || remoteMainMoved || featurePushed) {
      final progress = versionBumped
          ? await _releaseProgress(
              repoDir: repoDir,
              version: versionNow,
              mainBranch: s.mainBranch,
              remoteMainMoved: remoteMainMoved,
            )
          : null;
      final String reason;
      if (progress != null) {
        reason = progress;
      } else if (remoteMainMoved) {
        reason = 'origin/${s.mainBranch} already received the release';
      } else if (versionBumped) {
        reason =
            'version ${versionNow ?? '?'} is already prepared and may '
            'already be published to the registry';
      } else {
        reason = 'the feature branch was already pushed to origin';
      }
      ggLog(
        cWarn(
          '$repoName: back on ${s.branch}, but all commits were kept '
          'because $reason. '
          '"${_commandFor(ticketDir, option: '--continue')}" resumes the '
          '$_action.',
        ),
      );
      return;
    }

    // Nothing irreversible happened — restore the full snapshot.
    await _runGit(<String>['reset', '--hard', s.head], repoDir: repoDir);

    // gg_one's .gg/publish_state.json is gitignored and survives the reset —
    // but its step markers describe commits that were just rolled back, so
    // they must not seed a later resume. Drop it; the keep-commits path above
    // keeps it because there the steps stay real. The answers survive: they
    // are what the user chose, not what the rolled-back run did.
    final repoStateFile = gg.publishStateFile(repoDir);
    if (repoStateFile.existsSync()) {
      repoStateFile.deleteSync();
    }

    final mainBranch = s.mainBranch;
    final mainHead = s.mainHead;
    if (mainBranch != null && mainBranch != s.branch && mainHead != null) {
      final mainHeadNow = await _localBranchHead(repoDir, mainBranch);
      if (mainHeadNow != null && mainHeadNow != mainHead) {
        await _runGit(<String>[
          'branch',
          '-f',
          mainBranch,
          mainHead,
        ], repoDir: repoDir);
      }
    }

    // Remove tags the failed run created.
    final tagsNow = (await _runGit(
      <String>['tag', '--list'],
      repoDir: repoDir,
    )).split('\n').map((t) => t.trim()).where((t) => t.isNotEmpty);
    for (final tag in tagsNow) {
      if (!s.tags.contains(tag)) {
        await _runGit(<String>['tag', '-d', tag], repoDir: repoDir);
      }
    }

    if (s.stash != null) {
      await _runGit(<String>[
        'stash',
        'apply',
        '--index',
        s.stash!,
      ], repoDir: repoDir);
    }

    taskLog(cDetail('✓ Restored the state before the publish in $repoName'));
    ggLog(
      cWarn(
        '$repoName: pushes to origin are not rolled back; the next run '
        'integrates them.',
      ),
    );
  }

  // ...........................................................................
  /// Waits until the registries show every package of [states], all of them
  /// at the same time. Packages already confirmed are not asked again.
  ///
  /// Every wait runs to its end, also when another one fails; then the
  /// first failure is thrown.
  Future<void> _waitForPublishedPackages({
    required Iterable<_PublishedPackageState> states,
    required Set<String> confirmedPubDevVersions,
    required GgLog ggLog,
  }) async {
    await Future.wait([
      for (final state in states)
        _waitForPublishedPackage(
          state: state,
          confirmedPubDevVersions: confirmedPubDevVersions,
          ggLog: ggLog,
        ),
    ]);
  }

  // ...........................................................................
  /// Waits until the registry of [state] shows its version, and notes that
  /// in [confirmedPubDevVersions] so the version is asked for only once.
  Future<void> _waitForPublishedPackage({
    required _PublishedPackageState state,
    required Set<String> confirmedPubDevVersions,
    required GgLog ggLog,
  }) async {
    final cacheKey = '${state.packageName}@${state.version}';
    if (!state.waitsForPubDev || confirmedPubDevVersions.contains(cacheKey)) {
      return;
    }

    // The checkers announce the wait themselves (incl. the registry's
    // status page url), report progress while polling and fail with a
    // bounded timeout instead of hanging.
    await (state.target == gg_lang.PublishTarget.npm
        ? _npmChecker.waitUntilVersionAvailable(
            packageName: state.packageName,
            version: state.version,
            ggLog: ggLog,
            workingDirectory: state.repoDirPath,
          )
        : _pubDevChecker.waitUntilVersionAvailable(
            packageName: state.packageName,
            version: state.version,
            ggLog: ggLog,
          ));

    confirmedPubDevVersions.add(cacheKey);
  }

  // ...........................................................................
  /// The repos of [subs] each repo depends on directly, dev dependencies
  /// included: a repo resolves those as well when it is published.
  ///
  /// Read from the manifests, under every name a repo is known by, and from
  /// the edges the nodes carry. Either source alone is enough.
  static Map<Node, Set<Node>> _directDependencies(List<Node> subs) {
    final byName = <String, Node>{
      for (final node in subs)
        for (final name in {node.name, ...node.aliases}) name: node,
    };

    return {
      for (final node in subs)
        node: {
          for (final manifest in node.manifests)
            for (final name in [
              ...manifest.dependencies,
              ...manifest.devDependencies,
            ])
              ?byName[name],
          ...node.dependencies.values,
        }..remove(node),
    };
  }

  // ...........................................................................
  /// Logs how long each repo this run published took, and the whole run:
  /// what a release spends its time on, so the next speed-up is measured
  /// instead of guessed. A repo shows its preparation — references, checks,
  /// push —, its release by gg_one — version, merge, build, upload, tag —
  /// and the restore of its workspace afterwards.
  void _logTimes({
    required Map<String, _RepoTimes> times,
    required DateTime runStarted,
    required GgLog ggLog,
  }) {
    if (times.isEmpty) {
      return;
    }
    final width = times.keys.fold(
      0,
      (w, name) => name.length > w ? name.length : w,
    );
    ggLog(cH1('\nTime per repo'));
    for (final MapEntry(key: name, value: t) in times.entries) {
      final end = t.restored ?? t.released ?? t.prepared ?? _now();
      final phases = [
        if (t.prepared != null)
          'prepare ${_duration(t.prepared!.difference(t.started))}',
        if (t.prepared != null && t.released != null)
          'release ${_duration(t.released!.difference(t.prepared!))}',
        if (t.released != null && t.restored != null)
          'restore ${_duration(t.restored!.difference(t.released!))}',
      ];
      ggLog(
        cDetail(
          '  ${name.padRight(width)}  ${_duration(end.difference(t.started))}'
          '${phases.isEmpty ? '' : '  (${phases.join(', ')})'}',
        ),
      );
    }
    ggLog(cDetail('  Whole run: ${_duration(_now().difference(runStarted))}'));
  }

  /// [duration] as minutes and seconds, »12m 05s«.
  static String _duration(Duration duration) {
    final seconds = duration.inSeconds;
    return '${seconds ~/ 60}m ${(seconds % 60).toString().padLeft(2, '0')}s';
  }

  // ...........................................................................
  /// The repos [repo] depends on, directly or through other repos, following
  /// the [direct] dependencies of each repo.
  static Set<Node> _allDependencies(Node repo, Map<Node, Set<Node>> direct) {
    final result = <Node>{};
    final open = <Node>[repo];
    while (open.isNotEmpty) {
      for (final node in direct[open.removeLast()] ?? const <Node>{}) {
        if (result.add(node)) {
          open.add(node);
        }
      }
    }
    return result;
  }

  /// Refreshes dependencies for [repoDir] based on the detected project
  /// type. Runs `dart pub get` for Dart/Flutter packages and the install
  /// command of the package manager for TypeScript packages
  /// (npm/yarn/pnpm). Both resolve the constraints as they are and upgrade
  /// nothing: a dependency moves only where its constraint was changed.
  Future<void> _refreshDependencies({
    required Directory repoDir,
    required String repoName,
    required GgLog ggLog,
  }) async {
    // Bridge repos refresh via their TypeScript package manager
    // (checkProjectType: bridge → TS).
    final projectType = gg.checkProjectType(repoDir);

    final String executable;
    final List<String> args;
    switch (projectType) {
      case gg.ProjectType.dart:
      case gg.ProjectType.flutter:
        executable = 'dart';
        args = <String>['pub', 'get'];
      case gg.ProjectType.typescript:
        final pm = gg.detectTypeScriptPackageManager(repoDir);
        executable = pm.executable;
        args = <String>['install'];
      case gg.ProjectType.none:
        // Repos without a manifest have no dependencies to refresh.
        return;
    }

    // pnpm 11 blockExoticSubdeps must be off (env-var-only) for git chains.
    final Map<String, String>? envOverride =
        projectType == gg.ProjectType.typescript
        ? <String, String>{
            ...ggPlatform.environment,
            'PNPM_CONFIG_BLOCK_EXOTIC_SUBDEPS': 'false',
          }
        : null;

    Future<void> runStep(
      String exe,
      List<String> stepArgs,
      Map<String, String>? env,
    ) async {
      final result = await _processRunner(
        exe,
        stepArgs,
        workingDirectory: repoDir.path,
        environment: env,
      );
      final cmd = '$exe ${stepArgs.join(' ')}';
      if (result.exitCode == 0) {
        ggLog(cDetail('✓ Executed $cmd in $repoName.'));
      } else {
        throw Exception(
          cError('Failed to execute $cmd in $repoName: ${result.stderr}'),
        );
      }
    }

    await runStep(executable, args, envOverride);

    // A cross-language bridge also carries a Dart manifest. checkProjectType
    // reports it as TypeScript, so the switch above only refreshed the
    // TypeScript package manager — refresh the Dart side too, so the rewritten
    // references are reflected in pubspec.lock as well. (The pnpm env override
    // is irrelevant to `dart pub get`.)
    if (gg.isBridgeProject(repoDir)) {
      await runStep('dart', <String>['pub', 'get'], null);
    }
  }

  // Adds command line arguments
  void _addArgs() {
    argParser.addOption(
      'message',
      abbr: 'm',
      help: 'Default merge message of an interactive config',
    );
    argParser.addOption(
      'config',
      help: 'Path to a .gg-publish.json to publish with',
    );
    argParser.addFlag(
      'delete-remote-branch',
      help: 'Delete the remote feature branches (default)',
      defaultsTo: true,
      negatable: true,
    );
    argParser.addFlag(
      gg.panaOption,
      help: 'Run »dart run pana« as part of »can publish«.',
      defaultsTo: true,
      negatable: true,
    );
    argParser.addFlag(
      'pr',
      help: 'Merge via auto-merge pull request (default)',
      defaultsTo: true,
      negatable: true,
    );
    argParser.addFlag(
      'continue',
      help: 'Resume a failed publish where it stopped',
      defaultsTo: false,
      negatable: false,
    );
    argParser.addFlag(
      'publish-unchanged',
      help: 'Publish every repo, even an unchanged one',
      defaultsTo: false,
      negatable: false,
    );
    argParser.addFlag(
      'merge-only',
      help: 'Merge the ticket without releasing it',
      defaultsTo: false,
      negatable: false,
    );
    argParser.addFlag(
      'force',
      help: 'With --merge-only: merge despite local refs',
      defaultsTo: false,
      negatable: false,
    );
    argParser.addFlag(
      'restart',
      help: 'Discard the saved config and configure again',
      defaultsTo: false,
      negatable: true,
    );
    argParser.addFlag(
      'verbose',
      abbr: 'v',
      help: 'Show detailed log output.',
      defaultsTo: false,
      negatable: true,
    );
  }
}

/// When a repo published by a run went through which phase.
class _RepoTimes {
  _RepoTimes(this.started);

  /// When its publish started.
  final DateTime started;

  /// When its references, checks and push were done and gg_one took over.
  DateTime? prepared;

  /// When gg_one released it.
  DateTime? released;

  /// When its workspace was restored.
  DateTime? restored;
}

/// What repos that are published at the same time do one at a time.
class _PublishLocks {
  /// For the steps that rewrite the references of a repo or resolve its
  /// dependencies. They read and write the repos next to it and the package
  /// cache, which two of them at once would do to each other's files.
  final gg.TaskSlots workspace = gg.TaskSlots(1);

  /// For whatever uses the terminal on its own: a question to the user, an
  /// upload that asks for a one-time password.
  final gg.TaskSlots terminal = gg.TaskSlots(1);

  /// For the checks of a repo — its tests, its analysis: as many at once as
  /// the machine takes heavy tasks. More repos than that may be under way,
  /// most of them waiting for a remote. The test runs that go side by side
  /// share the machine; a repo checked on its own gets all of it.
  final gg.TaskSlots checks = gg.TaskSlots.heavy();

  /// Runs an upload when the terminal is free — what gg_one's publish takes
  /// as [uploadExclusivelyOption].
  Future<void> uploadExclusively(Future<void> Function() upload) =>
      terminal.use(upload);

  /// Runs a check when a check slot is free — what gg_one's publish takes as
  /// [runChecksOption].
  Future<void> checkInTurn(Future<void> Function() check) => checks.use(check);
}

/// Stores publish state for already processed repositories.
class _PublishedPackageState {
  /// Creates a new published package state.
  const _PublishedPackageState({
    required this.packageName,
    required this.version,
    required this.waitsForPubDev,
    required this.target,
    required this.repoDirPath,
  });

  /// The public package name.
  final String packageName;

  /// The published version.
  final String version;

  /// Whether the next packages must wait for registry visibility.
  final bool waitsForPubDev;

  /// The registry this entry belongs to. A hybrid contributes one entry per
  /// registry, so a Dart dependent waits on pub.dev while an npm dependent
  /// waits on npm.
  final gg_lang.PublishTarget target;

  /// The repo directory — npm lookups run there so the project-level
  /// `.npmrc` (scoped/private registries) is honored.
  final String repoDirPath;
}

/// Mock for [DoPublishCommand]
class MockDoPublishCommand extends MockDirCommand<void>
    implements DoPublishCommand {}
