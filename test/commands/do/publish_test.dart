// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:gg_git/gg_git.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:gg_console_colors/gg_console_colors.dart';
// ignore: lines_longer_than_80_chars
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_localize_refs/gg_localize_refs.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_multi_do_publish/src/backend/ensure_in_registry.dart';
import 'package:gg_multi_do_publish/src/backend/npm_registry_checker.dart';
import 'package:gg_multi_do_publish/src/backend/pub_dev_checker.dart';
import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_do_publish/src/commands/can/publish.dart';
import 'package:gg_multi_commit/gg_multi_commit.dart';
import 'package:gg_multi_do_publish/src/commands/do/publish.dart';
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_one_do_publish/gg_one_do_publish.dart'
    show MockNpmPrepublish, NpmPrepublish, testsPassedOption;
import 'package:gg_process/gg_process.dart';
import 'package:gg_publish/gg_publish.dart'
    show PublishedVersion, VersionIncrement;
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:pub_semver/pub_semver.dart';
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:test/test.dart';

/// Runs [body] as if the user had started gg in [folder].
Future<T> inFolder<T>(Directory folder, Future<T> Function() body) =>
    IOOverrides.runZoned(body, getCurrentDirectory: () => folder);

/// Mock for gg DoPublish
class MockGgDoPublish extends Mock implements gg.DoPublish {}

/// Mock for gg DoCommit
class MockGgSystemCommit extends Mock implements gg.GgSystemCommit {}

/// Mock for gg Analyze
class MockGgAnalyze extends Mock implements gg.Analyze {}

/// Mock for gg DoPush
class MockGgDoPush extends Mock implements gg.DoPush {}

/// Mock for SortedProcessingList
class MockSortedProcessingList extends Mock implements SortedProcessingList {}

/// Mock for CanPublishCommand
class MockCanPublishCommand extends Mock implements CanPublishCommand {}

/// Mock for DoPushCommand
class MockDoPushCommand extends Mock implements DoPushCommand {}

/// Mock for DoConfigurePublishCommand
class MockPublishedVersion extends Mock implements PublishedVersion {}

/// The per-repo publish questions, as far as these tests care about them.
abstract class RepoConfigurator {
  /// Asks the version increment and merge message of one repository.
  Future<RepoPublishPlan> configureRepo({
    required Directory repoDir,
    required String seedMessage,
    bool mergeOnly,
  });
}

class MockConfigurePublishCommand extends Mock implements RepoConfigurator {}

/// A real [PublishPlanner] — skip decisions, prediction, config merging — that
/// routes only the interactive questions to a mock.
class StubPlanner extends PublishPlanner {
  /// Constructor
  StubPlanner(
    this._configurator, {
    required super.ggLog,
    super.publishSkipCheck,
    super.publishedVersion,
    super.readManifestVersion,
    super.hasTerminal,
  }) : super(
         editText: ({
           required prompt,
           required text,
           required fileName,
         }) async => null,
       );

  final RepoConfigurator _configurator;

  @override
  Future<RepoPublishPlan> configureRepo({
    required Directory repoDir,
    required String seedMessage,
    gg.RepoPublishConfig? existing,
    bool mergeOnly = false,
  }) => _configurator.configureRepo(
    repoDir: repoDir,
    seedMessage: seedMessage,
    mergeOnly: mergeOnly,
  );
}

/// Mock for UnlocalizeRefs
class MockUnlocalizeRefs extends Mock implements ChangeRefsToPubDev {}

/// Mock for ChangeRefsToLocal (the post-publish re-localization)
class MockLocalizeRefs extends Mock implements ChangeRefsToLocal {}

/// Mock for TicketState
class MockTicketState extends Mock implements TicketState {}

/// Mock for the cleanup-offer prompt
class MockInteractAdapter extends Mock implements gg.InteractAdapter {}

/// Mock for RestorePublishTo
class MockRestorePublishTo extends Mock implements RestorePublishTo {}

/// Mocks for version/ref helpers
class MockGetVersion extends Mock implements GetVersion {}

class MockSetRefVersion extends Mock implements SetRefVersion {}

class MockGetRefVersion extends Mock implements GetRefVersion {}

class MockPubDevChecker extends Mock implements PubDevChecker {}

/// Mock for [NpmRegistryChecker].
class MockNpmRegistryChecker extends Mock implements NpmRegistryChecker {}

class FakeDirectory extends Fake implements Directory {}

class FakeNode extends Fake implements Node {}

class MockDirectory extends Mock implements Directory {}

void main() {
  late Directory tempDir;
  late Directory ticketsDir;
  late Directory ticketDir;
  late MockEnsureInRegistry mockEnsureInRegistry;
  final messages = <String>[];
  // The same messages with their color codes intact, for tests that assert
  // how a message is highlighted.
  final coloredMessages = <String>[];

  setUpAll(() {
    registerFallbackValue(FakeDirectory());
    registerFallbackValue(<Node>[]);
  });

  // Collects log messages while removing color codes.
  void ggLog(String msg) {
    coloredMessages.add(msg);
    messages.add(rmControls(msg));
  }

  setUp(() {
    messages.clear();
    coloredMessages.clear();
    // One repo after the other, on every machine: these tests are about
    // what happens to a repo, and many of them look at the order of the
    // calls. The tests about repos side by side say so themselves.
    GgPlatformDelegate.current = _Parallel('1');
    mockEnsureInRegistry = MockEnsureInRegistry();
    when(
      () => mockEnsureInRegistry.ensure(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async {});
    tempDir = Directory.systemTemp.createTempSync('do_publish_ticket_test_');
    ticketsDir = Directory(path.join(tempDir.path, 'tickets'))..createSync();
    ticketDir = Directory(path.join(ticketsDir.path, 'TICKPB'))..createSync();
    Directory(path.join(ticketDir.path, 'A')).createSync();
    Directory(path.join(ticketDir.path, 'B')).createSync();
    File(path.join(ticketDir.path, 'A', 'pubspec.yaml'))
        .writeAsStringSync('name: A\n');
    // B is a Flutter package to cover the Flutter switch in refresh.
    File(path.join(ticketDir.path, 'B', 'pubspec.yaml'))
        .writeAsStringSync('name: B\nflutter:\n');
    // A ready-made runtime publish config so the tests exercise `do publish`
    // non-interactively — it reuses .gg/gg-publish.json when present instead
    // of invoking the interactive `do configure-publish`.
    Directory(path.join(ticketDir.path, '.gg')).createSync();
    File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
        .writeAsStringSync('''
{
  "version_increment": "patch",
  "merge_message": "test merge"
}
''');
  });

  tearDown(() {
    GgPlatformDelegate.current = null;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('DoPublishCommand (ticket-wide)', () {
    test('fails outside any ticket folder', () async {
      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          // No injected collaborators: this run fails before any repo work,
          // so the default-constructed ones (incl. EnsureInRegistry) stay
          // unused — and the default construction is covered.
          makePublishCommand(ggLog: ggLog),
        );
      await expectLater(
        () async => await runner.run(['publish', '--input', tempDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            'Exception: Not inside a ticket folder',
          ),
        ),
      );
    });

    test('names a ticket folder passed with -i that does not exist', () async {
      // The workspace root, run from with the name of a ticket never created.
      Directory(path.join(tempDir.path, '.ocean')).createSync();
      final missing = path.join(tempDir.path, 'missing_ticket');
      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(makePublishCommand(ggLog: ggLog));
      await expectLater(
        () async => await runner.run(['publish', '-i', missing]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            'Exception: The folder $missing does not exist',
          ),
        ),
      );
      expect(
        messages,
        containsAll(<String>[
          'Please check the ticket name passed with -i.',
          'To create the ticket, run '
              'gg do create ticket missing_ticket -m "<message>"',
        ]),
      );
    });

    test('logs when there are no repositories', () async {
      final emptyTicket = Directory(path.join(ticketsDir.path, 'EMPTY'))
        ..createSync();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockConfigure = MockConfigurePublishCommand();

      // The empty ticket has no repo, so nothing is ever asked.

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => <Node>[]);

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            didReviewCommand: mockDidReviewCommand,
            canPublishCommand: mockCanPublishCommand,
            sortedProcessingList: mockSortedProcessingList,
            doConfigurePublishCommand: mockConfigure,
          ),
        );
      await runner.run(['publish', '--input', emptyTicket.path]);
      expect(messages, contains('⚠️ No repos in this ticket'));
    });

    test('checks did review before gg_multi can publish', () async {
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockSortedProcessingList = MockSortedProcessingList();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      // One repo, so the review gate is reached (an empty ticket returns
      // before it). The can-publish stub aborts the run right after the
      // ordered calls under test.
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );
      when(
        () => mockCanPublishCommand.checkTicket(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
          pana: any(named: 'pana'),
          includeCanPublish: any(named: 'includeCanPublish'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenThrow(Exception('stop after can publish'));

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            didReviewCommand: mockDidReviewCommand,
            canPublishCommand: mockCanPublishCommand,
            sortedProcessingList: mockSortedProcessingList,
          ),
        );

      await expectLater(
        () => runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Cannot publish.'),
          ),
        ),
      );

      verifyInOrder([
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
        () => mockCanPublishCommand.checkTicket(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
          pana: any(named: 'pana'),
          includeCanPublish: any(named: 'includeCanPublish'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ]);

      // The ticket wide call defers the per-repo gate; `exec` — which would
      // run the full check up front — is not used at all any more.
      verifyNever(
        () => mockCanPublishCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      );
    });

    test('aborts when the current state was not reviewed', () async {
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockConfigure = MockConfigurePublishCommand();

      // No config exists — the run would have to configure interactively.
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json')).deleteSync();

      // The gate delegates to `gg did review`, whose chain reports the most
      // fundamental missing step — e.g. a missing commit — with its own
      // suggestion.
      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenThrow(Exception('Please run gg do commit.'));

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            didReviewCommand: mockDidReviewCommand,
            canPublishCommand: mockCanPublishCommand,
            doConfigurePublishCommand: mockConfigure,
          ),
        );

      await expectLater(
        () async => await runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Please run gg do commit.'),
          ),
        ),
      );

      // The gate fires before the configuration is resolved: the interactive
      // version increment / merge message questions are never asked for a
      // state the publish refuses.
      verifyNever(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      );
      verifyNever(
        () => mockCanPublishCommand.checkTicket(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
          pana: any(named: 'pana'),
          includeCanPublish: any(named: 'includeCanPublish'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      );
    });

    test('surfaces a merge conflict of the ticket checks unwrapped', () async {
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockCanPublishCommand = MockCanPublishCommand();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      // The push inside `can publish`'s ticket checks merges main into the
      // feature branches — a conflict there must reach the user unwrapped.
      when(
        () => mockCanPublishCommand.checkTicket(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
          pana: any(named: 'pana'),
          includeCanPublish: any(named: 'includeCanPublish'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenThrow(
        MergeConflictException(
          'Merging origin/main into A produced conflicts:\n'
          ' - A/pubspec.yaml\n'
          'Please resolve the conflicts. Then execute: '
          "gg do commit -m 'Merge main' --no-log",
        ),
      );

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            didReviewCommand: mockDidReviewCommand,
            canPublishCommand: mockCanPublishCommand,
          ),
        );

      await expectLater(
        () async => await runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<MergeConflictException>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains("gg do commit -m 'Merge main' --no-log"),
              isNot(contains('Cannot publish.')),
            ),
          ),
        ),
      );
    });

    test('publishes all repos, restores their workspace state and keeps '
        'the ticket', () async {
      // The VS Code workspace file of the ticket must survive the run.
      File(path.join(ticketDir.path, 'TICKPB.code-workspace'))
          .writeAsStringSync('{"folders": []}');
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockLocalizeRefs = MockLocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockLocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: Directory(path.join(ticketDir.path, 'B')),
            manifest: DartPackageManifest(
              pubspec: Pubspec(
                'B',
                dependencies: <String, Dependency>{
                  'A': HostedDependency(
                    version: VersionConstraint.parse('^1.0.0'),
                  ),
                },
              ),
            ),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );

      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');

      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);

      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer((invocation) async {
        final packageName = invocation.namedArguments[#packageName] as String;
        return PackagePublishInfo(
          packageName: packageName,
          waitsForPubDev: true,
        );
      });

      when(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            localizeRefs: mockLocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );
      await runner.run(['publish', '--input', ticketDir.path, '--verbose']);

      expect(messages, contains('\nAll repos published\n'));
      expect(messages.any((m) => m.contains('A:')), isTrue);
      expect(messages.any((m) => m.contains('B:')), isTrue);

      // A productive run keeps the ticket: nothing moves to the trash and
      // the folder — VS Code workspace included — stays where it is.
      expect(
        Directory(path.join(tempDir.path, '.trash', 'TICKPB')).existsSync(),
        isFalse,
      );
      expect(ticketDir.existsSync(), isTrue);
      expect(Directory(path.join(ticketDir.path, 'A')).existsSync(), isTrue);
      expect(Directory(path.join(ticketDir.path, 'B')).existsSync(), isTrue);
      expect(
        File(path.join(ticketDir.path, 'TICKPB.code-workspace')).existsSync(),
        isTrue,
      );

      // The remote feature branches survive — work can simply continue.
      verifyNever(
        () => mockProcessRunner('git', [
          'push',
          'origin',
          '--delete',
          'TICKPB',
        ], workingDirectory: any(named: 'workingDirectory')),
      );

      // Every published repo went back to its feature branch, merged the
      // released main state, re-localized its references, recorded
      // didPublish and committed the restore as gg bookkeeping.
      verify(
        () => mockProcessRunner('git', [
          'checkout',
          'TICKPB',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).called(2);
      verify(
        () => mockProcessRunner('git', [
          'merge',
          '-m',
          '#gg: merge the published main back into TICKPB',
          'main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).called(2);
      verify(
        () => mockLocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).called(2);

      // The unlocalization rewrites the manifests of every repo whose
      // sibling versions moved, and `gg can publish` — which runs right
      // after, per repo — answers »is everything committed?« from the
      // recorded hash. Without recording it here the gate reports a
      // spurious »Not committed yet« and the release stops mid-run.
      verify(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: '#gg: changed references to pub.dev',
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: gg.GgState.doCommitKey,
        ),
      ).called(2);
      verify(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: '#gg: restored local workspace references',
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          // Re-localizing rewrites the manifests, so the recorded
          // »everything is committed« hash has to be taken anew.
          stateKey: gg.GgState.doCommitKey,
        ),
      ).called(2);

      // The user is told how to go on — the closing command in blue.
      expect(messages.join('\n'), contains('The ticket stays in place'));
      expect(coloredMessages, contains(cCmd('  gg do rm ticket TICKPB')));
    });

    test('waits for the registry and settles 10s only after a repo that a '
        'later repo depends on', () async {
      // B depends on A. A registry takes minutes to show a fresh upload,
      // and can report a version as visible while it is still propagating.
      // Both waits are only worth their time before a repo that resolves
      // against the upload: after A. Nothing follows B, so its version is
      // waited for at the end of the run, together with all others.
      final waitOptions = <String, Object?>{};
      final events = <String>[];
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockLocalizeRefs = MockLocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();
      final delayedDurations = <Duration>[];

      when(
        () => mockLocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: Directory(path.join(ticketDir.path, 'B')),
            manifest: DartPackageManifest(
              pubspec: Pubspec(
                'B',
                dependencies: <String, Dependency>{
                  'A': HostedDependency(
                    version: VersionConstraint.parse('^1.0.0'),
                  ),
                },
              ),
            ),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );

      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((invocation) async {
        final dir = invocation.namedArguments[#directory] as Directory;
        final options =
            invocation.namedArguments[#options] as Map<String, dynamic>;
        final repo = path.basename(dir.path);
        waitOptions[repo] = options[gg.waitUntilPublishedOption];
        events.add('publish $repo');
      });

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');

      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);

      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer((invocation) async {
        final packageName = invocation.namedArguments[#packageName] as String;
        return PackagePublishInfo(
          packageName: packageName,
          waitsForPubDev: true,
        );
      });

      when(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) async {
        events.add('wait for ${invocation.namedArguments[#packageName]}');
      });

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            localizeRefs: mockLocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
            delay: (duration) async {
              delayedDurations.add(duration);
              events.add('settle');
            },
          ),
        );
      await runner.run(['publish', '--input', ticketDir.path, '--verbose']);

      // gg_one's publish waits for the registry for A, not for B.
      expect(waitOptions, {'A': true, 'B': false});

      // The margin follows A only.
      expect(delayedDurations, [const Duration(seconds: 10)]);

      // A is confirmed before B resolves against it; B's version is waited
      // for once everything is released. No version is asked for twice.
      expect(events, [
        'publish A',
        'settle',
        'wait for A',
        'publish B',
        'wait for B',
      ]);
    });

    test('waits on npm for a published TypeScript dependency', () async {
      // Make repo A a TypeScript project; B (Dart) depends on A.
      File(path.join(ticketDir.path, 'A', 'pubspec.yaml')).deleteSync();
      File(path.join(ticketDir.path, 'A', 'package.json'))
          .writeAsStringSync('{"name": "A", "version": "1.0.0"}');
      File(path.join(ticketDir.path, 'A', 'tsconfig.json'))
          .writeAsStringSync('{}');

      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      when(
        () => mockProcessRunner(
          'npm',
          ['install'],
          workingDirectory: any(named: 'workingDirectory'),
          environment: any(named: 'environment'),
        ),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();
      final mockNpmChecker = MockNpmRegistryChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: Directory(path.join(ticketDir.path, 'B')),
            manifest: DartPackageManifest(
              pubspec: Pubspec(
                'B',
                dependencies: <String, Dependency>{
                  'A': HostedDependency(
                    version: VersionConstraint.parse('^1.0.0'),
                  ),
                },
              ),
            ),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});

      // The Dart repo B reports via pub.dev; the TypeScript repo A via npm.
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer(
        (i) async => PackagePublishInfo(
          packageName: i.namedArguments[#packageName] as String,
          waitsForPubDev: false,
        ),
      );
      when(
        () => mockNpmChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      ).thenAnswer(
        (i) async => PackagePublishInfo(
          packageName: i.namedArguments[#packageName] as String,
          waitsForPubDev: true,
        ),
      );
      when(
        () => mockNpmChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      ).thenAnswer((_) async {});

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
            npmChecker: mockNpmChecker,
          ),
        );
      await runner.run(['publish', '--input', ticketDir.path, '--verbose']);

      // A's publish info is queried on npm (with A's repo dir so npm honors
      // its .npmrc), and B waits for A on npm.
      verify(
        () => mockNpmChecker.getPackagePublishInfo(
          packageName: 'A',
          workingDirectory: any(named: 'workingDirectory', that: isNotNull),
        ),
      ).called(1);
      verify(
        () => mockNpmChecker.waitUntilVersionAvailable(
          packageName: 'A',
          version: '1.0.0',
          ggLog: any(named: 'ggLog'),
          workingDirectory: any(named: 'workingDirectory', that: isNotNull),
        ),
      ).called(1);
    });

    test(
      'passes a per-repo merge message + increment to gg do publish',
      () async {
        // A per-repo override in the runtime config drives the merge
        // message and version increment gg_one receives (no
        // interactive editor anymore).
        File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
            .writeAsStringSync('''
{
  "repos": {
    "A": { "version_increment": "minor", "merge_message": "per-repo msg" }
  }
}
''');

        final mockGgDoPublish = MockGgDoPublish();
        final mockSystemCommit = MockGgSystemCommit();
        final mockGgDoPush = MockGgDoPush();
        final mockUnlocalizeRefs = MockUnlocalizeRefs();
        final mockSortedProcessingList = MockSortedProcessingList();
        final mockProcessRunner = MockProcessRunner();
        _stubPubGet(mockProcessRunner);
        _stubRepoSnapshot(mockProcessRunner);
        final mockCanPublishCommand = MockCanPublishCommand();
        final mockDidReviewCommand = MockDidReviewCommand();
        final mockGetVersion = MockGetVersion();
        final mockSetRefVersion = MockSetRefVersion();
        final mockGetRefVersion = MockGetRefVersion();
        final mockPubDevChecker = MockPubDevChecker();

        when(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});

        stubCanPublish(mockCanPublishCommand);

        when(
          () => mockSortedProcessingList.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer(
          (_) async => [
            Node(
              name: 'A',
              directory: Directory(path.join(ticketDir.path, 'A')),
              manifest: DartPackageManifest(pubspec: Pubspec('A')),
            ),
          ],
        );

        when(
          () => mockUnlocalizeRefs.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockSystemCommit.commit(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            paths: any(named: 'paths'),
            includeUntracked: any(named: 'includeUntracked'),
            ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
            userCommitMessage: any(named: 'userCommitMessage'),
            stateKey: any(named: 'stateKey'),
          ),
        ).thenAnswer(
          (_) async => const gg.GgSystemCommitResult(
            userCommitCreated: false,
            systemCommitCreated: true,
            ggOwnedPaths: ['pubspec.yaml'],
            foreignPaths: [],
          ),
        );
        when(
          () => mockGgDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async {});
        when(() => mockGetVersion.get(directory: any(named: 'directory')))
            .thenAnswer((_) async => '1.0.0');
        when(
          () => mockGetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
          ),
        ).thenAnswer((_) async => null);
        when(
          () => mockSetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
            version: any(named: 'version'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockPubDevChecker.getPackagePublishInfo(
            packageName: any(named: 'packageName'),
          ),
        ).thenAnswer(
          (_) async =>
              const PackagePublishInfo(packageName: 'A', waitsForPubDev: false),
        );

        final runner = CommandRunner<void>('test', 'do publish ticket')
          ..addCommand(
            makePublishCommand(
              ggLog: ggLog,
              ensureInRegistry: mockEnsureInRegistry,
              ggDoPublish: mockGgDoPublish,
              systemCommit: mockSystemCommit,
              ggDoPush: mockGgDoPush,
              unlocalizeRefs: mockUnlocalizeRefs,
              sortedProcessingList: mockSortedProcessingList,
              processRunner: mockProcessRunner.call,
              canPublishCommand: mockCanPublishCommand,
              didReviewCommand: mockDidReviewCommand,
              getVersionCommand: mockGetVersion,
              setRefVersionCommand: mockSetRefVersion,
              getRefVersionCommand: mockGetRefVersion,
              pubDevChecker: mockPubDevChecker,
            ),
          );

        await runner.run(['publish', '--input', ticketDir.path]);

        verify(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: 'per-repo msg',
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: 'minor',
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).called(1);
      },
    );

    test('forwards the release channel to gg do publish', () async {
      // Top-level channel: rc applies to repos without an override; a per-repo
      // channel override wins for that repo.
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
          .writeAsStringSync('''
{
  "version_increment": "minor",
  "merge_message": "msg",
  "channel": "rc",
  "repos": {
    "B": { "channel": "stable" }
  }
}
''');

      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: Directory(path.join(ticketDir.path, 'B')),
            manifest: DartPackageManifest(pubspec: Pubspec('B')),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer(
        (_) async =>
            const PackagePublishInfo(packageName: 'A', waitsForPubDev: false),
      );

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      await runner.run(['publish', '--input', ticketDir.path]);

      // A inherits the top-level rc channel …
      verify(
        () => mockGgDoPublish.exec(
          directory: any(
            named: 'directory',
            that: predicate<Directory>((dir) => dir.path.endsWith('A')),
          ),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: 'rc',
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);

      // … while B's per-repo override forces stable.
      verify(
        () => mockGgDoPublish.exec(
          directory: any(
            named: 'directory',
            that: predicate<Directory>((dir) => dir.path.endsWith('B')),
          ),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: 'stable',
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
    });

    /// Publishes A with the top-level answers of a legacy gg-publish.json:
    /// a major release. [reposMissing] fails the check of the repos
    /// between, which a planned breaking release runs.
    Future<({MockGgDoPublish doPublish, MockCanPublishCommand canPublish})>
    publishMajorA({
      bool reposMissing = false,
      bool reviewed = true,
      int failingTicketChecks = 0,
      TicketLocalizer? ticketLocalizer,
      DoReviewCommand? doReviewCommand,
      AddReposBetween? addReposBetween,
    }) async {
      // No per-repo override: forRepo falls back to the top-level defaults.
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
          .writeAsStringSync('''
{
  "version_increment": "major",
  "merge_message": "top-level msg"
}
''');

      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => reviewed ? null : throw Exception('Not reviewed yet.'),
      );

      stubCanPublish(mockCanPublishCommand);
      // The first checks fail — the push merged in an edge that put a repo
      // between the ticket repos.
      var ticketChecks = 0;
      when(
        () => mockCanPublishCommand.checkTicket(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
          pana: any(named: 'pana'),
          includeCanPublish: any(named: 'includeCanPublish'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenAnswer(
        (_) async => ++ticketChecks <= failingTicketChecks
            ? throw Exception('The ticket lacks M.')
            : null,
      );
      if (reposMissing) {
        when(
          () => mockCanPublishCommand.checkReposInTicket(
            ticketDir: any(named: 'ticketDir'),
            ggLog: any(named: 'ggLog'),
            breaking: any(named: 'breaking'),
          ),
        ).thenThrow(Exception('The ticket lacks M.'));
      }

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer(
        (_) async =>
            const PackagePublishInfo(packageName: 'A', waitsForPubDev: false),
      );

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
            ticketLocalizer: ticketLocalizer,
            doReviewCommand: doReviewCommand,
            addReposBetween: addReposBetween,
          ),
        );

      await runner.run(['publish', '--input', ticketDir.path]);
      return (doPublish: mockGgDoPublish, canPublish: mockCanPublishCommand);
    }

    test('falls back to the top-level merge message + increment', () async {
      final (doPublish: mockGgDoPublish, canPublish: mockCanPublishCommand) =
          await publishMajorA();

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'top-level msg',
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: 'major',
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
      // The major release asks for the repos between once more.
      verify(
        () => mockCanPublishCommand.checkReposInTicket(
          ticketDir: any(named: 'ticketDir'),
          ggLog: any(named: 'ggLog'),
          // The releases the plan says break, not the recorded ones.
          breaking: {'A'},
        ),
      ).called(1);
    });

    test('publishes nothing when a breaking release lacks the repos '
        'between', () async {
      await expectLater(
        publishMajorA(reposMissing: true),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls('$e'),
            'message',
            contains('Cannot publish.'),
          ),
        ),
      );
      expect(messages, contains(contains('The ticket lacks M.')));
      expect(messages, contains(contains('Please fix the issues above.')));
    });

    group('adding the repos between', () {
      late List<Set<String>?> asked;
      late MockDoReviewCommand review;

      /// What the ticket commands are handed; the mocked localizer below
      /// decides what is added, so it is never called.
      Future<List<String>> neverAdds({
        required Directory ticketDir,
        required Set<String> releases,
        required GgLog ggLog,
      }) => fail('The localizer adds the repos.');

      setUp(() {
        registerFallbackValue(neverAdds);
        asked = <Set<String>?>[];
        review = MockDoReviewCommand();
        when(
          () => review.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            verbose: any(named: 'verbose'),
          ),
        ).thenAnswer((_) async {});
      });

      /// [publishMajorA] with a localizer whose n-th search (0-based) for the
      /// repos between adds [answer]; the releases each search was asked
      /// about are recorded in [asked].
      Future<({MockGgDoPublish doPublish, MockCanPublishCommand canPublish})>
      publishAdding(
        List<String> Function(int n) answer, {
        bool reviewed = true,
        int failingTicketChecks = 0,
      }) {
        final localizer = MockTicketLocalizer();
        when(
          () => localizer.addMissingBetween(
            ticketDir: any(named: 'ticketDir'),
            addReposBetween: any(named: 'addReposBetween'),
            ggLog: any(named: 'ggLog'),
            breaking: any(named: 'breaking'),
          ),
        ).thenAnswer((invocation) async {
          asked.add(invocation.namedArguments[#breaking] as Set<String>?);
          return answer(asked.length - 1);
        });
        return publishMajorA(
          reviewed: reviewed,
          failingTicketChecks: failingTicketChecks,
          ticketLocalizer: localizer,
          doReviewCommand: review,
          addReposBetween: neverAdds,
        );
      }

      /// Expects the ticket to be reviewed [times] by the publish.
      void expectReviews(int times) {
        Future<void> reviewed() => review.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
        );
        times == 0 ? verifyNever(reviewed) : verify(reviewed).called(times);
      }

      /// Expects A to be published once — by the run that started over.
      void expectPublishedOnce(MockGgDoPublish doPublish) => verify(
        () => doPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);

      test('adds the repos a recorded breaking release lacks, reviews '
          'again and starts over', () async {
        final (doPublish: doPublish, canPublish: _) = await publishAdding(
          (n) => n == 0 ? ['M'] : const [],
        );

        // The first run adds M before any check; the run starting over
        // finds nothing missing, neither before the checks nor in the plan.
        expect(asked, [
          null,
          null,
          {'A'},
        ]);
        expect(
          messages,
          contains(
            '⚠️ Added M to the ticket — reviewing again with it before the '
            'publish.',
          ),
        );
        expectReviews(1);
        expectPublishedOnce(doPublish);
      });

      test('adds the repos the breaking release of the plan lacks, reviews '
          'again and starts over', () async {
        final (doPublish: doPublish, canPublish: canPublish) =
            // The second search is the plan's: A breaks.
            await publishAdding((n) => n == 1 ? ['M'] : const []);

        expect(asked, [
          null,
          {'A'},
          null,
          {'A'},
        ]);
        expectReviews(1);
        // The gate runs only in the run that started over.
        verify(
          () => canPublish.checkReposInTicket(
            ticketDir: any(named: 'ticketDir'),
            ggLog: any(named: 'ggLog'),
            breaking: {'A'},
          ),
        ).called(1);
        expectPublishedOnce(doPublish);
      });

      test('adds nothing before the review gate passes', () async {
        await expectLater(
          publishAdding((_) => ['M'], reviewed: false),
          throwsA(isA<Exception>()),
        );

        expect(asked, isEmpty);
        expectReviews(0);
      });

      test('adds the repos the push of the checks put between, reviews '
          'again and starts over', () async {
        // Only the merge of the checks brings the edge.
        await publishAdding(
          (n) => n == 1 ? ['M'] : const [],
          failingTicketChecks: 1,
        );

        expect(asked, [
          null,
          null,
          null,
          {'A'},
        ]);
        expectReviews(1);
      });

      test('stops when the checks fail and nothing is missing', () async {
        await expectLater(
          publishAdding((_) => const [], failingTicketChecks: 1),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls('$e'),
              'message',
              contains('Cannot publish.'),
            ),
          ),
        );
        expect(messages, contains(contains('The ticket lacks M.')));
      });
    });

    test('does not wait for dependency with publish_to none', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      final aDir = Directory(path.join(ticketDir.path, 'A'));
      final bDir = Directory(path.join(ticketDir.path, 'B'));

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: aDir,
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: bDir,
            manifest: DartPackageManifest(
              pubspec: Pubspec(
                'B',
                dependencies: <String, Dependency>{
                  'A': HostedDependency(
                    version: VersionConstraint.parse('^1.0.0'),
                  ),
                },
              ),
            ),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockPubDevChecker.getPackagePublishInfo(packageName: 'A'),
      ).thenAnswer(
        (_) async =>
            const PackagePublishInfo(packageName: 'A', waitsForPubDev: false),
      );
      when(
        () => mockPubDevChecker.getPackagePublishInfo(packageName: 'B'),
      ).thenAnswer(
        (_) async =>
            const PackagePublishInfo(packageName: 'B', waitsForPubDev: true),
      );
      when(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      await runner.run(['publish', '--input', ticketDir.path]);

      // A reaches no registry: nothing waits for it, B neither, which
      // depends on it.
      verifyNever(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: 'A',
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      );

      // B is released last. Its version is waited for once, when the run
      // is through with the repos.
      verify(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: 'B',
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).called(1);
    });

    test('aborts if can publish fails', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockCanPublishCommand.checkTicket(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
          pana: any(named: 'pana'),
          includeCanPublish: any(named: 'includeCanPublish'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenThrow(Exception('can publish failed'));

      // The repo list is resolved before the review gate now.
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );
      await expectLater(
        () async => await runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Cannot publish.'),
          ),
        ),
      );
    });

    test(
      'aborts on gg do publish failure for specific repo and keeps folder',
      () async {
        final mockGgDoPublish = MockGgDoPublish();
        final mockSystemCommit = MockGgSystemCommit();
        final mockGgDoPush = MockGgDoPush();
        final mockUnlocalizeRefs = MockUnlocalizeRefs();
        final mockSortedProcessingList = MockSortedProcessingList();
        final mockProcessRunner = MockProcessRunner();
        _stubPubGet(mockProcessRunner);
        _stubRepoSnapshot(mockProcessRunner);
        final mockCanPublishCommand = MockCanPublishCommand();
        final mockDidReviewCommand = MockDidReviewCommand();
        final mockGetVersion = MockGetVersion();
        final mockSetRefVersion = MockSetRefVersion();
        final mockGetRefVersion = MockGetRefVersion();
        final mockPubDevChecker = MockPubDevChecker();

        when(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});

        stubCanPublish(mockCanPublishCommand);

        when(
          () => mockSortedProcessingList.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer(
          (_) async => [
            Node(
              name: 'A',
              directory: Directory(path.join(ticketDir.path, 'A')),
              manifest: DartPackageManifest(pubspec: Pubspec('A')),
            ),
            Node(
              name: 'B',
              directory: Directory(path.join(ticketDir.path, 'B')),
              manifest: DartPackageManifest(pubspec: Pubspec('B')),
            ),
          ],
        );

        when(
          () => mockUnlocalizeRefs.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});

        when(
          () => mockSystemCommit.commit(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            paths: any(named: 'paths'),
            includeUntracked: any(named: 'includeUntracked'),
            ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
            userCommitMessage: any(named: 'userCommitMessage'),
            stateKey: any(named: 'stateKey'),
          ),
        ).thenAnswer(
          (_) async => const gg.GgSystemCommitResult(
            userCommitCreated: false,
            systemCommitCreated: true,
            ggOwnedPaths: ['pubspec.yaml'],
            foreignPaths: [],
          ),
        );

        when(
          () => mockGgDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        ).thenAnswer((_) async {});

        when(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((invocation) {
          final repoDir = invocation.namedArguments[#directory] as Directory;
          if (path.basename(repoDir.path) == 'B') {
            throw Exception('Publish failed for B');
          }
          return Future.value();
        });

        when(() => mockGetVersion.get(directory: any(named: 'directory')))
            .thenAnswer((_) async => '1.0.0');
        when(
          () => mockGetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
          ),
        ).thenAnswer((_) async => null);
        when(
          () => mockSetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
            version: any(named: 'version'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockPubDevChecker.getPackagePublishInfo(
            packageName: any(named: 'packageName'),
          ),
        ).thenAnswer((invocation) async {
          final packageName = invocation.namedArguments[#packageName] as String;
          return PackagePublishInfo(
            packageName: packageName,
            waitsForPubDev: true,
          );
        });
        when(
          () => mockPubDevChecker.waitUntilVersionAvailable(
            packageName: any(named: 'packageName'),
            version: any(named: 'version'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});

        final runner = CommandRunner<void>('test', 'do publish ticket')
          ..addCommand(
            makePublishCommand(
              ggLog: ggLog,
              ensureInRegistry: mockEnsureInRegistry,
              ggDoPublish: mockGgDoPublish,
              systemCommit: mockSystemCommit,
              ggDoPush: mockGgDoPush,
              unlocalizeRefs: mockUnlocalizeRefs,
              sortedProcessingList: mockSortedProcessingList,
              processRunner: mockProcessRunner.call,
              canPublishCommand: mockCanPublishCommand,
              didReviewCommand: mockDidReviewCommand,
              getVersionCommand: mockGetVersion,
              setRefVersionCommand: mockSetRefVersion,
              getRefVersionCommand: mockGetRefVersion,
              pubDevChecker: mockPubDevChecker,
            ),
          );
        await expectLater(
          () => inFolder(
            ticketDir,
            () => runner.run(['publish', '--input', ticketDir.path]),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls(e.toString()),
              'message',
              contains('Exception: Publish failed for B'),
            ),
          ),
        );

        // The reason is printed where »failed« is written into the config,
        // i.e. before the rollback output that would otherwise bury it.
        final reasonIndex = messages.indexWhere(
          (m) => m.contains('✗ Publishing B failed'),
        );
        expect(reasonIndex, isNonNegative);
        expect(messages[reasonIndex], contains('Publish failed for B'));
        // »Exception: « is stripped — the reason itself is the message.
        expect(messages[reasonIndex], isNot(contains('Exception:')));

        final hintIndex = messages.indexWhere(
          (m) => m.contains('gg do publish --continue'),
        );
        expect(hintIndex, reasonIndex + 1);
        expect(
          messages[hintIndex],
          contains('Fix the problem and resume with:'),
        );

        final restoreIndex = messages.indexWhere(
          (m) => m.contains('Restoring B after the failed publish'),
        );
        expect(restoreIndex, isNonNegative);
        expect(reasonIndex, lessThan(restoreIndex));

        // The »✗ … failed« line is a detail, the reason below it red, the
        // hint yellow with the command in blue.
        expect(coloredMessages[reasonIndex], startsWith('\x1B[90m'));
        expect(coloredMessages[reasonIndex], contains('\x1B[31m'));
        expect(coloredMessages[hintIndex], startsWith('\x1B[33m'));
        expect(
          coloredMessages[hintIndex],
          contains('\x1B[34mgg do publish --continue\x1B'),
        );

        // Repos must still exist in the ticket after a failed publish.
        expect(Directory(path.join(ticketDir.path, 'A')).existsSync(), isTrue);
        expect(Directory(path.join(ticketDir.path, 'B')).existsSync(), isTrue);
      },
    );

    test('aborts on unlocalize refs failure for specific repos', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: Directory(path.join(ticketDir.path, 'B')),
            manifest: DartPackageManifest(pubspec: Pubspec('B')),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) {
        final repoDir = invocation.namedArguments[#directory] as Directory;
        if (path.basename(repoDir.path) == 'B') {
          throw Exception('Unlocalize failed for B');
        }
        return Future.value();
      });

      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );

      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer((invocation) async {
        final packageName = invocation.namedArguments[#packageName] as String;
        return PackagePublishInfo(
          packageName: packageName,
          waitsForPubDev: true,
        );
      });
      when(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );
      await expectLater(
        () async => await runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains(
              'Failed to unlocalize refs for B: '
              'Exception: Unlocalize failed for B',
            ),
          ),
        ),
      );
    });

    test('aborts when GetVersion throws', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenThrow(Exception('version read failed'));

      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer((invocation) async {
        final packageName = invocation.namedArguments[#packageName] as String;
        return PackagePublishInfo(
          packageName: packageName,
          waitsForPubDev: true,
        );
      });

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      await expectLater(
        () async => await runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains(
              'Failed to get version of A: Exception: '
              'version read failed',
            ),
          ),
        ),
      );
    });

    test(
      'updates dependency ref versions when a known ref is used later',
      () async {
        final mockGgDoPublish = MockGgDoPublish();
        final mockSystemCommit = MockGgSystemCommit();
        final mockGgDoPush = MockGgDoPush();
        final mockUnlocalizeRefs = MockUnlocalizeRefs();
        final mockSortedProcessingList = MockSortedProcessingList();
        final mockProcessRunner = MockProcessRunner();
        _stubPubGet(mockProcessRunner);
        _stubRepoSnapshot(mockProcessRunner);
        final mockCanPublishCommand = MockCanPublishCommand();
        final mockDidReviewCommand = MockDidReviewCommand();
        final mockGetVersion = MockGetVersion();
        final mockSetRefVersion = MockSetRefVersion();
        final mockGetRefVersion = MockGetRefVersion();
        final mockPubDevChecker = MockPubDevChecker();

        when(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});

        stubCanPublish(mockCanPublishCommand);

        final aDir = Directory(path.join(ticketDir.path, 'A'));
        final bDir = Directory(path.join(ticketDir.path, 'B'));
        when(
          () => mockSortedProcessingList.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer(
          (_) async => [
            Node(
              name: 'A',
              directory: aDir,
              manifest: DartPackageManifest(pubspec: Pubspec('A')),
            ),
            Node(
              name: 'B',
              directory: bDir,
              manifest: DartPackageManifest(pubspec: Pubspec('B')),
            ),
          ],
        );

        when(
          () => mockUnlocalizeRefs.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});

        when(() => mockGetVersion.get(directory: aDir))
            .thenAnswer((_) async => '1.2.3');
        when(() => mockGetVersion.get(directory: bDir))
            .thenAnswer((_) async => '0.0.1');

        // General stub first; later (bDir, 'A') stub wins (mocktail).
        when(
          () => mockGetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
          ),
        ).thenAnswer((_) async => null);

        when(() => mockGetRefVersion.get(directory: bDir, ref: 'A'))
            .thenAnswer((_) async => '^any');

        when(
          () => mockSetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
            version: any(named: 'version'),
          ),
        ).thenAnswer((_) async {});

        when(
          () => mockSystemCommit.commit(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            paths: any(named: 'paths'),
            includeUntracked: any(named: 'includeUntracked'),
            ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
            userCommitMessage: any(named: 'userCommitMessage'),
            stateKey: any(named: 'stateKey'),
          ),
        ).thenAnswer(
          (_) async => const gg.GgSystemCommitResult(
            userCommitCreated: false,
            systemCommitCreated: true,
            ggOwnedPaths: ['pubspec.yaml'],
            foreignPaths: [],
          ),
        );
        when(
          () => mockGgDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockPubDevChecker.getPackagePublishInfo(
            packageName: any(named: 'packageName'),
          ),
        ).thenAnswer((invocation) async {
          final packageName = invocation.namedArguments[#packageName] as String;
          return PackagePublishInfo(
            packageName: packageName,
            waitsForPubDev: true,
          );
        });
        when(
          () => mockPubDevChecker.waitUntilVersionAvailable(
            packageName: any(named: 'packageName'),
            version: any(named: 'version'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});

        final runner = CommandRunner<void>('test', 'do publish ticket')
          ..addCommand(
            makePublishCommand(
              ggLog: ggLog,
              ensureInRegistry: mockEnsureInRegistry,
              ggDoPublish: mockGgDoPublish,
              systemCommit: mockSystemCommit,
              ggDoPush: mockGgDoPush,
              unlocalizeRefs: mockUnlocalizeRefs,
              sortedProcessingList: mockSortedProcessingList,
              processRunner: mockProcessRunner.call,
              canPublishCommand: mockCanPublishCommand,
              didReviewCommand: mockDidReviewCommand,
              getVersionCommand: mockGetVersion,
              setRefVersionCommand: mockSetRefVersion,
              getRefVersionCommand: mockGetRefVersion,
              pubDevChecker: mockPubDevChecker,
            ),
          );

        await runner.run(['publish', '--input', ticketDir.path]);

        verify(
          () => mockSetRefVersion.get(
            directory: bDir,
            ref: 'A',
            version: '1.2.3',
          ),
        ).called(1);
      },
    );

    test('aborts when updating dependent ref version fails', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      final aDir = Directory(path.join(ticketDir.path, 'A'));
      final bDir = Directory(path.join(ticketDir.path, 'B'));
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: aDir,
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: bDir,
            manifest: DartPackageManifest(pubspec: Pubspec('B')),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(() => mockGetVersion.get(directory: aDir))
          .thenAnswer((_) async => '2.0.0');
      when(() => mockGetVersion.get(directory: bDir))
          .thenAnswer((_) async => '0.1.0');

      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(() => mockGetRefVersion.get(directory: bDir, ref: 'A'))
          .thenAnswer((_) async => '^any');

      when(
        () =>
            mockSetRefVersion.get(directory: bDir, ref: 'A', version: '2.0.0'),
      ).thenThrow(Exception('update failed'));

      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer((invocation) async {
        final packageName = invocation.namedArguments[#packageName] as String;
        return PackagePublishInfo(
          packageName: packageName,
          waitsForPubDev: true,
        );
      });
      when(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      await expectLater(
        () async => await runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains(
              'Failed to update version of A in B: '
              'Exception: update failed',
            ),
          ),
        ),
      );
    });

    test('invokes RestorePublishTo after unlocalize for each repo', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockRestorePublishTo = MockRestorePublishTo();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );

      final order = <String>[];
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {
        order.add('unlocalize');
      });
      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {
        order.add('restore');
      });
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer((_) async {
        order.add('commit');
        return const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        );
      });
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer(
        (_) async =>
            const PackagePublishInfo(packageName: 'A', waitsForPubDev: false),
      );

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      await runner.run(['publish', '--input', ticketDir.path]);

      // The second commit is the workspace restore after the publish.
      expect(order, ['unlocalize', 'restore', 'commit', 'commit']);
    });

    test('aborts when RestorePublishTo throws', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockRestorePublishTo = MockRestorePublishTo();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenThrow(Exception('restore failed'));

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
          ),
        );

      await expectLater(
        () async => await runner.run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to restore publish_to for A'),
          ),
        ),
      );
    });

    test('aborts when the dart refresh fails on a resume with step progress '
        '— the only path that still runs it', () async {
      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockRestorePublishTo = MockRestorePublishTo();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      // Stub `dart pub get` so it fails with non-zero exit code.
      when(
        () => mockProcessRunner('dart', [
          'pub',
          'get',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 1, '', 'pub get exploded'));

      // Give the run resumable progress: A failed and already carries
      // gg_one step progress, so the analysis is skipped — the Dart refresh
      // of _changeRefsToPubDev runs on every path.
      Directory(path.join(ticketDir.path, '.gg')).createSync(recursive: true);
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
          .writeAsStringSync(
            jsonEncode({
              'version_increment': 'patch',
              'merge_message': 'test merge',
              'repos': {
                'A': {'status': 'failed'},
              },
            }),
          );
      Directory(path.join(ticketDir.path, 'A', '.gg'))
          .createSync(recursive: true);
      File(path.join(ticketDir.path, 'A', '.gg', 'gg-publish.json'))
          .writeAsStringSync(
            jsonEncode({
              'version_increment': 'patch',
              'merge_message': 'test merge',
              'done_steps': ['prepare_version'],
            }),
          );

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
          ),
        );

      await expectLater(
        () async => await runner.run([
          'publish',
          '--input',
          ticketDir.path,
          '--continue',
        ]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to execute dart pub get in A'),
          ),
        ),
      );

      verifyNever(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      );
    });

    test(
      'runs npm install for typescript repos instead of dart pub get',
      () async {
        // Swap pubspec for package.json+tsconfig so A becomes typescript.
        File(path.join(ticketDir.path, 'A', 'pubspec.yaml')).deleteSync();
        File(path.join(ticketDir.path, 'A', 'package.json'))
            .writeAsStringSync(jsonEncode(<String, dynamic>{'name': 'A'}));
        File(path.join(ticketDir.path, 'A', 'tsconfig.json'))
            .writeAsStringSync('{}');

        final mockGgDoPublish = MockGgDoPublish();
        final mockSystemCommit = MockGgSystemCommit();
        final mockGgDoPush = MockGgDoPush();
        final mockUnlocalizeRefs = MockUnlocalizeRefs();
        final mockRestorePublishTo = MockRestorePublishTo();
        final mockSortedProcessingList = MockSortedProcessingList();
        final mockProcessRunner = MockProcessRunner();
        _stubRepoSnapshot(mockProcessRunner);
        final mockCanPublishCommand = MockCanPublishCommand();
        final mockDidReviewCommand = MockDidReviewCommand();
        final mockGetVersion = MockGetVersion();
        final mockGetRefVersion = MockGetRefVersion();
        final mockSetRefVersion = MockSetRefVersion();
        final mockPubDevChecker = MockPubDevChecker();

        final repoADir = Directory(path.join(ticketDir.path, 'A'));

        when(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});
        stubCanPublish(mockCanPublishCommand);
        when(
          () => mockSortedProcessingList.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer(
          (_) async => [
            Node(
              name: 'A',
              directory: repoADir,
              manifest: TypeScriptPackageManifest(
                name: 'A',
                dependencies: const <String>[],
                devDependencies: const <String>[],
                rawJson: const <String, dynamic>{'name': 'A'},
              ),
            ),
          ],
        );
        when(
          () => mockUnlocalizeRefs.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockRestorePublishTo.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockGetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
          ),
        ).thenAnswer((_) async => null);
        when(
          () => mockSetRefVersion.get(
            directory: any(named: 'directory'),
            ref: any(named: 'ref'),
            version: any(named: 'version'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockProcessRunner(
            'npm',
            ['install'],
            workingDirectory: repoADir.path,
            environment: any(named: 'environment'),
          ),
        ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
        when(
          () => mockSystemCommit.commit(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            paths: any(named: 'paths'),
            includeUntracked: any(named: 'includeUntracked'),
            ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
            userCommitMessage: any(named: 'userCommitMessage'),
            stateKey: any(named: 'stateKey'),
          ),
        ).thenAnswer(
          (_) async => const gg.GgSystemCommitResult(
            userCommitCreated: false,
            systemCommitCreated: true,
            ggOwnedPaths: ['pubspec.yaml'],
            foreignPaths: [],
          ),
        );
        when(
          () => mockGgDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async {});
        when(() => mockGetVersion.get(directory: any(named: 'directory')))
            .thenAnswer((_) async => null);

        final runner = CommandRunner<void>('test', 'do publish ticket')
          ..addCommand(
            makePublishCommand(
              ggLog: ggLog,
              ensureInRegistry: mockEnsureInRegistry,
              ggDoPublish: mockGgDoPublish,
              systemCommit: mockSystemCommit,
              ggDoPush: mockGgDoPush,
              unlocalizeRefs: mockUnlocalizeRefs,
              restorePublishTo: mockRestorePublishTo,
              sortedProcessingList: mockSortedProcessingList,
              processRunner: mockProcessRunner.call,
              canPublishCommand: mockCanPublishCommand,
              didReviewCommand: mockDidReviewCommand,
              getVersionCommand: mockGetVersion,
              setRefVersionCommand: mockSetRefVersion,
              getRefVersionCommand: mockGetRefVersion,
              pubDevChecker: mockPubDevChecker,
            ),
          );

        await runner.run(['publish', '--input', ticketDir.path]);

        // Two installs: one while the refs are pointed at the registry, one
        // when the workspace state is restored after the publish. Capture env
        // to assert PNPM_CONFIG_BLOCK_EXOTIC_SUBDEPS=false.
        final captured = verify(
          () => mockProcessRunner(
            'npm',
            ['install'],
            workingDirectory: repoADir.path,
            environment: captureAny(named: 'environment'),
          ),
        ).captured;
        expect(captured.length, 2);
        for (final env in captured.cast<Map<String, String>>()) {
          expect(env['PNPM_CONFIG_BLOCK_EXOTIC_SUBDEPS'], 'false');
        }

        verifyNever(
          () => mockProcessRunner('dart', [
            'pub',
            'get',
          ], workingDirectory: any(named: 'workingDirectory')),
        );
      },
    );

    test('skips the dependency refresh for repos without a manifest', () async {
      // Remove the manifest — A becomes a git-only repo (ProjectType.none).
      File(path.join(ticketDir.path, 'A', 'pubspec.yaml')).deleteSync();

      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockRestorePublishTo = MockRestorePublishTo();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      final repoADir = Directory(path.join(ticketDir.path, 'A'));

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: repoADir,
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => null);

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      await runner.run(['publish', '--input', ticketDir.path]);

      // Neither a Dart nor a TypeScript refresh command was executed.
      verifyNever(
        () => mockProcessRunner('dart', [
          'pub',
          'get',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
      verifyNever(
        () => mockProcessRunner(
          'npm',
          ['install'],
          workingDirectory: any(named: 'workingDirectory'),
          environment: any(named: 'environment'),
        ),
      );
    });

    test('refreshes both sides of a bridge repo — npm install and dart pub '
        'get', () async {
      // Keep pubspec.yaml AND add package.json + tsconfig -> A is a bridge:
      // node_modules refresh via npm, pubspec.lock via »dart pub get«.
      File(path.join(ticketDir.path, 'A', 'package.json'))
          .writeAsStringSync(jsonEncode(<String, dynamic>{'name': 'A'}));
      File(path.join(ticketDir.path, 'A', 'tsconfig.json'))
          .writeAsStringSync('{}');

      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockRestorePublishTo = MockRestorePublishTo();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubRepoSnapshot(mockProcessRunner);
      // The workspace restore resolves the Dart side of the bridge.
      _stubPubGet(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      final repoADir = Directory(path.join(ticketDir.path, 'A'));

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: repoADir,
            manifest: TypeScriptPackageManifest(
              name: 'A',
              dependencies: const <String>[],
              devDependencies: const <String>[],
              rawJson: const <String, dynamic>{'name': 'A'},
            ),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockProcessRunner(
          'npm',
          ['install'],
          workingDirectory: repoADir.path,
          environment: any(named: 'environment'),
        ),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => mockProcessRunner(
          'dart',
          ['pub', 'get'],
          workingDirectory: repoADir.path,
          environment: any(named: 'environment'),
        ),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => null);

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      await runner.run(['publish', '--input', ticketDir.path]);

      // The pre-publish refresh installs the TypeScript side and resolves
      // the Dart side; the workspace restore after the publish does both
      // again.
      final captured = verify(
        () => mockProcessRunner(
          'npm',
          ['install'],
          workingDirectory: repoADir.path,
          environment: captureAny(named: 'environment'),
        ),
      ).captured;
      expect(captured.length, 2);
      for (final env in captured.cast<Map<String, String>>()) {
        expect(env['PNPM_CONFIG_BLOCK_EXOTIC_SUBDEPS'], 'false');
      }

      verify(
        () => mockProcessRunner(
          'dart',
          ['pub', 'get'],
          workingDirectory: repoADir.path,
          environment: any(named: 'environment'),
        ),
      ).called(2);
    });

    test('refreshes BOTH sides of a bridge repo on a resume with step '
        'progress — the path where the analysis is skipped', () async {
      // Keep pubspec.yaml AND add package.json + tsconfig -> A is a bridge:
      // node_modules refresh via npm, pubspec.lock via »dart pub get«.
      File(path.join(ticketDir.path, 'A', 'package.json'))
          .writeAsStringSync(jsonEncode(<String, dynamic>{'name': 'A'}));
      File(path.join(ticketDir.path, 'A', 'tsconfig.json'))
          .writeAsStringSync('{}');

      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockRestorePublishTo = MockRestorePublishTo();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      final repoADir = Directory(path.join(ticketDir.path, 'A'));

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: repoADir,
            manifest: TypeScriptPackageManifest(
              name: 'A',
              dependencies: const <String>[],
              devDependencies: const <String>[],
              rawJson: const <String, dynamic>{'name': 'A'},
            ),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockProcessRunner(
          'npm',
          ['install'],
          workingDirectory: repoADir.path,
          environment: any(named: 'environment'),
        ),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => mockProcessRunner(
          'dart',
          ['pub', 'get'],
          workingDirectory: repoADir.path,
          environment: any(named: 'environment'),
        ),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => null);

      final runner = CommandRunner<void>('test', 'do publish ticket')
        ..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

      // Give the run resumable progress so the upgrade step is skipped
      // and the full refresh (incl. the Dart side) runs instead.
      Directory(path.join(ticketDir.path, '.gg')).createSync(recursive: true);
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
          .writeAsStringSync(
            jsonEncode({
              'version_increment': 'patch',
              'merge_message': 'test merge',
              'repos': {
                'A': {'status': 'failed'},
              },
            }),
          );
      Directory(path.join(ticketDir.path, 'A', '.gg'))
          .createSync(recursive: true);
      File(path.join(ticketDir.path, 'A', '.gg', 'gg-publish.json'))
          .writeAsStringSync(
            jsonEncode({
              'version_increment': 'patch',
              'merge_message': 'test merge',
              'done_steps': ['prepare_version'],
            }),
          );

      await runner.run(['publish', '--input', ticketDir.path, '--continue']);

      // On this path the analysis is skipped, the pre-publish refresh
      // covers BOTH sides all the same: the TypeScript install (with the
      // pnpm env override) AND the Dart pubspec.lock via dart pub get. The
      // second call of each is the workspace restore after the publish.
      final captured = verify(
        () => mockProcessRunner(
          'npm',
          ['install'],
          workingDirectory: repoADir.path,
          environment: captureAny(named: 'environment'),
        ),
      ).captured;
      expect(captured.length, 2);
      for (final env in captured.cast<Map<String, String>>()) {
        expect(env['PNPM_CONFIG_BLOCK_EXOTIC_SUBDEPS'], 'false');
      }

      verify(
        () => mockProcessRunner(
          'dart',
          ['pub', 'get'],
          workingDirectory: repoADir.path,
          environment: any(named: 'environment'),
        ),
      ).called(2);
    });
  });

  group('DoPublishCommand rollback on failure', () {
    late MockGgDoPublish mockGgDoPublish;
    late MockGgSystemCommit mockSystemCommit;
    late MockGgDoPush mockGgDoPush;
    late MockUnlocalizeRefs mockUnlocalizeRefs;
    late MockRestorePublishTo mockRestorePublishTo;
    late MockSortedProcessingList mockSortedProcessingList;
    late MockCanPublishCommand mockCanPublishCommand;
    late MockDidReviewCommand mockDidReviewCommand;
    late MockGetVersion mockGetVersion;
    late MockSetRefVersion mockSetRefVersion;
    late MockGetRefVersion mockGetRefVersion;
    late MockProcessRunner m;
    late String dirA;

    setUpAll(() {
      // The develop tests stub the skip check, whose `get` takes a Node.
      registerFallbackValue(FakeNode());
      registerFallbackValue(<String, String>{});
    });

    /// Creates a runner wired with all mocks of this group.
    ///
    /// The default branch resolves to `main` unless [defaultBranch] says
    /// otherwise; [publishSkipCheck] replaces the real skip check for tests
    /// whose repository is a real git repository.
    CommandRunner<void> buildRunner({
      DefaultBranch? defaultBranch,
      PublishSkipCheck? publishSkipCheck,
    }) => CommandRunner<void>('test', 'do publish ticket')
      ..addCommand(
        makePublishCommand(
          ggLog: ggLog,
          ensureInRegistry: mockEnsureInRegistry,
          systemCommit: mockSystemCommit,
          unlocalizeRefs: mockUnlocalizeRefs,
          restorePublishTo: mockRestorePublishTo,
          ggDoPush: mockGgDoPush,
          ggDoPublish: mockGgDoPublish,
          sortedProcessingList: mockSortedProcessingList,
          processRunner: m.call,
          canPublishCommand: mockCanPublishCommand,
          didReviewCommand: mockDidReviewCommand,
          getVersionCommand: mockGetVersion,
          setRefVersionCommand: mockSetRefVersion,
          getRefVersionCommand: mockGetRefVersion,
          defaultBranch: defaultBranch,
          publishSkipCheck: publishSkipCheck,
        ),
      );

    /// Makes `gg do publish` fail for the single repo A.
    void stubPublishFails() {
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenThrow(Exception('publish failed'));
    }

    /// Stubs `git rev-parse HEAD` so the snapshot sees [before] and every
    /// later call sees [after] — the failed publish moved HEAD.
    void stubHeadMoves(String before, String after) {
      var headCalls = 0;
      when(
        () => m('git', [
          'rev-parse',
          'HEAD',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(0, 0, headCalls++ == 0 ? before : after, ''),
      );
    }

    setUp(() {
      mockGgDoPublish = MockGgDoPublish();
      mockSystemCommit = MockGgSystemCommit();
      mockGgDoPush = MockGgDoPush();
      mockUnlocalizeRefs = MockUnlocalizeRefs();
      mockRestorePublishTo = MockRestorePublishTo();
      mockSortedProcessingList = MockSortedProcessingList();
      mockCanPublishCommand = MockCanPublishCommand();
      mockDidReviewCommand = MockDidReviewCommand();
      mockGetVersion = MockGetVersion();
      mockSetRefVersion = MockSetRefVersion();
      mockGetRefVersion = MockGetRefVersion();
      m = MockProcessRunner();
      dirA = path.join(ticketDir.path, 'A');

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
        ],
      );
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      _stubPubGet(m);

      // Baseline git behaviour: clean repo on the feature branch with an
      // unchanged main. Individual tests override what their scenario needs.
      when(
        () => m('git', [
          'rev-parse',
          '--abbrev-ref',
          'HEAD',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'TICKPB', ''));
      when(
        () => m('git', [
          'rev-parse',
          'HEAD',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'h0', ''));
      when(
        () => m('git', [
          'status',
          '--porcelain',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', [
          'rev-parse',
          '--verify',
          '--quiet',
          'refs/heads/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'm0', ''));
      when(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'r0\trefs/heads/main', ''));
      when(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/TICKPB',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(0, 0, 'rf0\trefs/heads/TICKPB', ''),
      );
      when(
        () => m('git', [
          'tag',
          '--list',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      // A rollback tolerates failing aborts (nothing to abort).
      when(
        () => m('git', [
          'merge',
          '--abort',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 1, '', 'no merge'));
      when(
        () => m('git', [
          'rebase',
          '--abort',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 1, '', 'no rebase'));
    });

    test('restores HEAD, main position and new tags when nothing '
        'irreversible happened', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // main moved locally during the failed run (m0 → m1) ...
      var mainCalls = 0;
      when(
        () => m('git', [
          'rev-parse',
          '--verify',
          '--quiet',
          'refs/heads/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(0, 0, mainCalls++ == 0 ? 'm0' : 'm1', ''),
      );
      // ... and the failed run created a tag.
      var tagCalls = 0;
      when(
        () => m('git', [
          'tag',
          '--list',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(0, 0, tagCalls++ == 0 ? '' : 'v1.1.0', ''),
      );
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', [
          'branch',
          '-f',
          'main',
          'm0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', [
          'tag',
          '-d',
          'v1.1.0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('publish failed'),
          ),
        ),
      );

      verify(() => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA))
          .called(1);
      verify(
        () => m('git', ['branch', '-f', 'main', 'm0'], workingDirectory: dirA),
      ).called(1);
      verify(() => m('git', ['tag', '-d', 'v1.1.0'], workingDirectory: dirA))
          .called(1);
      expect(
        messages.any(
          (msg) => msg.contains('Restored the state before the publish in A'),
        ),
        isTrue,
      );
      expect(
        messages.any(
          (msg) => msg.contains('pushes to origin are not rolled back'),
        ),
        isTrue,
      );
    });

    test('a rejected per-repo gate takes the full restore path', () async {
      // The gate sits after the force-commit and BEFORE the push, so nothing
      // irreversible has happened when it rejects a repo: no version bump,
      // main unmoved, feature branch unpushed. That must full-restore the
      // repo — moving the gate below the push would silently downgrade this
      // to a cleanup restore, which keeps the commits and tells the user to
      // resume a failure that was entirely undoable.
      when(
        () => mockCanPublishCommand.checkRepo(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          pana: any(named: 'pana'),
        ),
      ).thenThrow(Exception('Cannot publish: A (Exception: pana failed)'));

      // HEAD moved because of the `#gg: changed references` commit.
      stubHeadMoves('h0', 'h1');
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Cannot publish: A'),
          ),
        ),
      );

      // The ref commit is thrown away — full restore, not cleanup restore.
      verify(() => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA))
          .called(1);
      expect(
        messages.any(
          (msg) => msg.contains('Restored the state before the publish in A'),
        ),
        isTrue,
      );

      // Nothing was pushed and nothing was published before the rejection.
      verifyNever(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
      verifyNever(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      );
    });

    test('a full restore drops the repo-level publish state', () async {
      // The gitignored state file survives `reset --hard`, but its step
      // markers describe commits the rollback just removed. The answers
      // survive — they are what the user chose, not what the run did.
      final repoRuntime = gg.publishStateFile(Directory(dirA))
        ..createSync(recursive: true);
      repoRuntime.writeAsStringSync('{"doneSteps": ["prepare_version"]}');
      final repoAnswers = gg.repoPublishConfigFile(Directory(dirA));
      await gg.RepoPublishConfig(
        mergeMessage: 'm',
        versionIncrement: VersionIncrement.patch,
      ).save(file: repoAnswers);
      stubPublishFails();
      stubHeadMoves('h0', 'h1');
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(isA<Exception>()),
      );

      expect(repoRuntime.existsSync(), isFalse);
      expect(repoAnswers.existsSync(), isTrue);
    });

    test('keeps all commits when the version was already bumped', () async {
      // The runtime file's steps stay real on the keep-commits path — a
      // later --continue resumes exactly there, so the file must survive.
      final repoRuntime = File(path.join(dirA, '.gg', 'gg-publish.json'))
        ..createSync(recursive: true);
      repoRuntime.writeAsStringSync('''
{
  "version_increment": "patch",
  "merge_message": "m",
  "done_steps": ["prepare_version"]
}
''');
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // The snapshot sees 1.0.0, the restore sees the bumped 1.1.0 — the
      // registry may already carry the release, so nothing is reset.
      var versionCalls = 0;
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => versionCalls++ == 0 ? '1.0.0' : '1.1.0');

      await expectLater(
        () => inFolder(
          ticketDir.parent,
          () => buildRunner().run([
            'publish',
            '--verbose',
            '--input',
            ticketDir.path,
          ]),
        ),
        throwsA(isA<Exception>()),
      );

      expect(repoRuntime.existsSync(), isTrue);

      verifyNever(
        () => m(
          'git',
          any(that: contains('reset')),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
      expect(
        messages.any(
          (msg) =>
              msg.contains('all commits were kept') &&
              msg.contains(
                'version 1.1.0 is prepared, but neither merged into '
                'origin/main nor uploaded yet',
              ) &&
              msg.contains(
                '"gg do publish --continue -i TICKPB" resumes the publish',
              ),
        ),
        isTrue,
      );
    });

    group('names how far the release got', () {
      /// Lets gg_one's publish of repo A fail after it recorded [state] —
      /// the step file a real run leaves behind — with the version bumped
      /// from 1.0.0 to 1.1.0, so the rollback keeps all commits. [pubspec] and
      /// [packageJson] decide which registries A publishes to.
      void stubFailedRelease(
        String state, {
        String pubspec = 'name: A\n',
        String? packageJson,
      }) {
        when(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async {
          gg.publishStateFile(Directory(dirA))
            ..createSync(recursive: true)
            ..writeAsStringSync(state);
          File(path.join(dirA, 'pubspec.yaml')).writeAsStringSync(pubspec);
          if (packageJson != null) {
            File(path.join(dirA, 'package.json'))
                .writeAsStringSync(packageJson);
          }
          throw Exception('publish failed');
        });
        stubHeadMoves('h0', 'h1');
        var versionCalls = 0;
        when(() => mockGetVersion.get(directory: any(named: 'directory')))
            .thenAnswer((_) async => versionCalls++ == 0 ? '1.0.0' : '1.1.0');
      }

      /// Runs the failing publish and returns the rollback warning.
      Future<String> rollbackWarning() async {
        await expectLater(
          () async => buildRunner().run([
            'publish',
            '--verbose',
            '--input',
            ticketDir.path,
          ]),
          throwsA(isA<Exception>()),
        );
        return messages.firstWhere((m) => m.contains('all commits were kept'));
      }

      test('merged but not uploaded to npm', () async {
        // The case that looked like a needless error: the pull request was
        // merged, so »may already be published« read as »all done« — and
        // the version never reached npm.
        stubFailedRelease(
          '{"doneSteps": ["prepare_version", "merge"]}',
          pubspec: 'name: A\npublish_to: none\n',
          packageJson: '{"name": "@org/a", "version": "1.1.0"}',
        );

        final warning = await rollbackWarning();

        expect(
          warning,
          contains(
            'version 1.1.0 is merged into origin/main, but NOT uploaded to '
            'npm yet',
          ),
        );
        expect(warning, isNot(contains('may already be published')));
      });

      test('a hybrid on pub.dev but not yet on npm', () async {
        stubFailedRelease(
          '{"doneSteps": ["prepare_version", "merge", '
          '"publish_registry_pub_dev"]}',
          packageJson: '{"name": "@org/a", "version": "1.1.0"}',
        );

        expect(
          await rollbackWarning(),
          contains(
            'version 1.1.0 is merged into origin/main, is on pub.dev, but NOT '
            'uploaded to npm yet',
          ),
        );
      });

      test('uploaded everywhere, only the tag is missing', () async {
        stubFailedRelease(
          '{"doneSteps": ["prepare_version", "merge", '
          '"publish_registry_pub_dev"]}',
        );

        expect(
          await rollbackWarning(),
          contains(
            'version 1.1.0 is merged into origin/main and on pub.dev — only '
            'the version tag is missing',
          ),
        );
      });

      test('a git-only package that is merged', () async {
        stubFailedRelease(
          '{"doneSteps": ["prepare_version", "merge"]}',
          pubspec: 'name: A\npublish_to: none\n',
        );

        expect(
          await rollbackWarning(),
          contains(
            'version 1.1.0 is merged into origin/main — only the version tag '
            'is missing',
          ),
        );
      });

      test('trusts a moved origin/main over a missing merge marker', () async {
        // The provider merged the pull request just before the run died.
        stubFailedRelease('{"doneSteps": ["prepare_version"]}');
        var remoteCalls = 0;
        when(
          () => m('git', [
            'ls-remote',
            'origin',
            'refs/heads/main',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async => ProcessResult(
            0,
            0,
            remoteCalls++ == 0 ? 'r0\trefs/heads/main' : 'r9\trefs/heads/main',
            '',
          ),
        );

        expect(
          await rollbackWarning(),
          contains('origin/main already received the release'),
        );
      });

      for (final (name, state) in [
        (
          'an older gg wrote a single registry marker',
          '{"doneSteps": '
              '["prepare_version", "merge", "publish_registry"]}',
        ),
        ('the step file is unreadable', '{'),
      ]) {
        test('stays vague when $name', () async {
          stubFailedRelease(state);

          expect(
            await rollbackWarning(),
            contains(
              'version 1.1.0 is already prepared and may already be '
              'published to the registry',
            ),
          );
        });
      }
    });

    test('checks out the feature branch and keeps commits when origin/main '
        'already moved', () async {
      stubPublishFails();

      // The failed run left the repo on main ...
      var branchCalls = 0;
      when(
        () => m('git', [
          'rev-parse',
          '--abbrev-ref',
          'HEAD',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async =>
            ProcessResult(0, 0, branchCalls++ == 0 ? 'TICKPB' : 'main', ''),
      );
      // ... and origin/main already received the release push (r0 → r9).
      var remoteCalls = 0;
      when(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(
          0,
          0,
          remoteCalls++ == 0 ? 'r0\trefs/heads/main' : 'r9\trefs/heads/main',
          '',
        ),
      );
      when(() => m('git', ['checkout', 'TICKPB'], workingDirectory: dirA))
          .thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(isA<Exception>()),
      );

      verify(() => m('git', ['checkout', 'TICKPB'], workingDirectory: dirA))
          .called(1);
      verifyNever(
        () => m(
          'git',
          any(that: contains('reset')),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
      expect(
        messages.any(
          (msg) => msg.contains('origin/main already received the release'),
        ),
        isTrue,
      );
    });

    test(
      'aborts before changing anything when saving the state fails',
      () async {
        when(
          () => m('git', [
            'rev-parse',
            '--abbrev-ref',
            'HEAD',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 1, '', 'not a repo'));

        await expectLater(
          () async => buildRunner().run([
            'publish',
            '--verbose',
            '--input',
            ticketDir.path,
          ]),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls(e.toString()),
              'message',
              contains('Failed to save the state of A before publishing'),
            ),
          ),
        );

        verifyNever(
          () => mockUnlocalizeRefs.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        );
      },
    );

    test('logs a manual-recovery hint when the restore itself fails', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');
      // A dirty repo → the manual-recovery hint must also surface the stash
      // hash, otherwise following it would wipe the uncommitted changes.
      when(
        () => m('git', [
          'status',
          '--porcelain',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, ' M lib/a.dart', ''));
      when(
        () => m('git', [
          'stash',
          'push',
          '--include-untracked',
          '--message',
          'gg-multi snapshot',
        ], workingDirectory: dirA),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(() => m('git', ['rev-parse', 'stash@{0}'], workingDirectory: dirA))
          .thenAnswer((_) async => ProcessResult(0, 0, 'stashsha', ''));
      when(
        () => m('git', [
          'stash',
          'apply',
          '--index',
          'stash@{0}',
        ], workingDirectory: dirA),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', ['stash', 'drop', 'stash@{0}'], workingDirectory: dirA),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 1, '', 'reset boom'));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        // The publish failure stays the primary error.
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('publish failed'),
          ),
        ),
      );

      expect(
        messages.any(
          (msg) =>
              msg.contains('restore it manually') &&
              msg.contains('git reset --hard h0') &&
              msg.contains('git stash apply --index stashsha'),
        ),
        isTrue,
      );
    });

    test('works with a master default branch and tolerates unreachable '
        'remotes', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // The repository's default branch is master → the snapshot asks for
      // master, never for main.
      when(
        () => m('git', [
          'rev-parse',
          '--verify',
          '--quiet',
          'refs/heads/master',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'm0', ''));
      // The remote is unreachable at snapshot time and has no master branch
      // at restore time → both resolve to "unknown" and compare equal.
      var remoteCalls = 0;
      when(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/master',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => remoteCalls++ == 0
            ? ProcessResult(0, 128, '', 'no connection')
            : ProcessResult(0, 0, '', ''),
      );
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async =>
            buildRunner(defaultBranch: stubDefaultBranch('master'))
                .run(['publish', '--verbose', '--input', ticketDir.path]),
        throwsA(isA<Exception>()),
      );

      // Full restore ran; master did not move (m0 both times) → no branch -f.
      verify(() => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA))
          .called(1);
      verifyNever(
        () => m(
          'git',
          any(that: contains('branch')),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
      verifyNever(
        () => m(
          'git',
          any(that: contains('refs/heads/main')),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
    });

    test('works without a default branch and an unreadable version', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // The repository declares no default branch at all (an empty name);
      // the version is unreadable — both are tolerated and the full restore
      // still runs.
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenThrow(Exception('no version'));
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async =>
            buildRunner(defaultBranch: stubDefaultBranch(''))
                .run(['publish', '--verbose', '--input', ticketDir.path]),
        throwsA(isA<Exception>()),
      );

      verify(() => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA))
          .called(1);
      // No default branch → no local branch head is read and nothing but the
      // feature branch is queried on the remote.
      verifyNever(
        () => m(
          'git',
          any(that: contains('--verify')),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
      verifyNever(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
      verifyNever(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/master',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
    });

    test(
      'rolls back a develop default branch declared by origin/HEAD',
      () async {
        // A real repository whose origin declares develop — there is no main
        // and no master. The real DefaultBranch has to find develop, and the
        // rollback has to compare and reset *that* branch.
        await initDevelopRepo(Directory(dirA));
        stubPublishFails();
        stubHeadMoves('h0', 'h1');

        // develop moved locally during the failed run (d0 → d1) ...
        var developCalls = 0;
        when(
          () => m('git', [
            'rev-parse',
            '--verify',
            '--quiet',
            'refs/heads/develop',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async =>
              ProcessResult(0, 0, developCalls++ == 0 ? 'd0' : 'd1', ''),
        );
        // ... while origin/develop stayed where it was.
        when(
          () => m('git', [
            'ls-remote',
            'origin',
            'refs/heads/develop',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async => ProcessResult(0, 0, 'r0\trefs/heads/develop', ''),
        );
        when(
          () => m('git', [
            'reset',
            '--hard',
            'h0',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
        when(
          () => m('git', [
            'branch',
            '-f',
            'develop',
            'd0',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

        final skipCheck = MockPublishSkipCheck();
        when(
          () => skipCheck.get(
            repo: any(named: 'repo'),
            refVersions: any(named: 'refVersions'),
          ),
        ).thenAnswer(
          (_) async =>
              const PublishSkipDecision(skip: false, reason: 'changed'),
        );

        await expectLater(
          () async => buildRunner(
            defaultBranch: DefaultBranch(ggLog: ggLog),
            publishSkipCheck: skipCheck,
          ).run(['publish', '--verbose', '--input', ticketDir.path]),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls(e.toString()),
              'message',
              contains('publish failed'),
            ),
          ),
        );

        // The snapshot found develop, the remote comparison used develop and
        // the rollback put develop back — main was never mentioned.
        verify(
          () => m('git', [
            'ls-remote',
            'origin',
            'refs/heads/develop',
          ], workingDirectory: dirA),
        ).called(2);
        verify(
          () => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA),
        ).called(1);
        verify(
          () => m('git', [
            'branch',
            '-f',
            'develop',
            'd0',
          ], workingDirectory: dirA),
        ).called(1);
        verifyNever(
          () => m(
            'git',
            any(that: anyElement(contains('main'))),
            workingDirectory: any(named: 'workingDirectory'),
          ),
        );
      },
    );

    test('reports origin/develop as already released when it moved', () async {
      // Same repository, but this time origin/develop received the release
      // before the failure: the rollback keeps every commit and names the
      // branch it saw move.
      await initDevelopRepo(Directory(dirA));
      stubPublishFails();
      stubHeadMoves('h0', 'h1');
      when(
        () => m('git', [
          'rev-parse',
          '--verify',
          '--quiet',
          'refs/heads/develop',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'd0', ''));
      var remoteCalls = 0;
      when(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/develop',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(
          0,
          0,
          remoteCalls++ == 0
              ? 'r0\trefs/heads/develop'
              : 'r9\trefs/heads/develop',
          '',
        ),
      );

      final skipCheck = MockPublishSkipCheck();
      when(
        () => skipCheck.get(
          repo: any(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      ).thenAnswer(
        (_) async => const PublishSkipDecision(skip: false, reason: 'changed'),
      );

      await expectLater(
        () async => buildRunner(
          defaultBranch: DefaultBranch(ggLog: ggLog),
          publishSkipCheck: skipCheck,
        ).run(['publish', '--verbose', '--input', ticketDir.path]),
        throwsA(isA<Exception>()),
      );

      verifyNever(
        () => m(
          'git',
          any(that: contains('reset')),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
      expect(
        messages.any(
          (msg) => msg.contains('origin/develop already received the release'),
        ),
        isTrue,
      );
    });

    test('restores stashed uncommitted changes of a dirty repo', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // The repo carries uncommitted changes → the snapshot stashes them
      // (push-with-untracked, record the hash, re-apply, drop).
      when(
        () => m('git', [
          'status',
          '--porcelain',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, ' M lib/a.dart', ''));
      when(
        () => m('git', [
          'stash',
          'push',
          '--include-untracked',
          '--message',
          'gg-multi snapshot',
        ], workingDirectory: dirA),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(() => m('git', ['rev-parse', 'stash@{0}'], workingDirectory: dirA))
          .thenAnswer((_) async => ProcessResult(0, 0, 'stashsha', ''));
      when(
        () => m('git', [
          'stash',
          'apply',
          '--index',
          'stash@{0}',
        ], workingDirectory: dirA),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', ['stash', 'drop', 'stash@{0}'], workingDirectory: dirA),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => m('git', [
          'stash',
          'apply',
          '--index',
          'stashsha',
        ], workingDirectory: dirA),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(isA<Exception>()),
      );

      verify(
        () => m('git', [
          'stash',
          'apply',
          '--index',
          'stashsha',
        ], workingDirectory: dirA),
      ).called(1);
    });

    test('fully restores an uncommitted half-written version bump', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // gg_one wrote the new version into pubspec.yaml but its commit failed,
      // so the bump is uncommitted (shows in `git status`). That is
      // recoverable — nothing reached the registry — so restore fully.
      var versionCalls = 0;
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => versionCalls++ == 0 ? '1.0.0' : '1.1.0');
      // Clean at snapshot time, dirty (the half-bump) at restore time.
      var statusCalls = 0;
      when(
        () => m('git', [
          'status',
          '--porcelain',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async {
        final out = statusCalls++ == 0 ? '' : ' M pubspec.yaml';
        return ProcessResult(0, 0, out, '');
      });
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(isA<Exception>()),
      );

      // The half-bump did not count as irreversible → full restore.
      verify(() => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA))
          .called(1);
      expect(
        messages.any((msg) => msg.contains('all commits were kept')),
        isFalse,
      );
    });

    test(
      'keeps all commits when the feature branch was already pushed',
      () async {
        stubPublishFails();
        stubHeadMoves('h0', 'h1');

        // origin/<feature> advanced (rf0 → rf9): the failed run pushed the
        // feature commit, so resetting local below it would desync the two.
        var featureCalls = 0;
        when(
          () => m('git', [
            'ls-remote',
            'origin',
            'refs/heads/TICKPB',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async => ProcessResult(
            0,
            0,
            featureCalls++ == 0
                ? 'rf0\trefs/heads/TICKPB'
                : 'rf9\trefs/heads/TICKPB',
            '',
          ),
        );

        await expectLater(
          () async => buildRunner().run([
            'publish',
            '--verbose',
            '--input',
            ticketDir.path,
          ]),
          throwsA(isA<Exception>()),
        );

        verifyNever(
          () => m(
            'git',
            any(that: contains('reset')),
            workingDirectory: any(named: 'workingDirectory'),
          ),
        );
        expect(
          messages.any(
            (msg) =>
                msg.contains(
                  'the feature branch was already pushed to origin',
                ) &&
                msg.contains('resumes the publish'),
          ),
          isTrue,
        );
      },
    );

    test('does not treat an unreachable remote as a moved main', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // The snapshot read a concrete origin/main hash, but at restore time
      // `git ls-remote` fails (e.g. the network outage that broke the
      // publish). A null result must NOT masquerade as "already released".
      var remoteCalls = 0;
      when(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => remoteCalls++ == 0
            ? ProcessResult(0, 0, 'r0\trefs/heads/main', '')
            : ProcessResult(0, 1, '', 'no connection'),
      );
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(isA<Exception>()),
      );

      // Full restore ran; the failed ls-remote did not force cleanup mode.
      verify(() => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA))
          .called(1);
      expect(
        messages.any((msg) => msg.contains('already received the release')),
        isFalse,
      );
    });

    test('retries a remote lookup the remote dropped', () async {
      stubPublishFails();
      stubHeadMoves('h0', 'h1');

      // The snapshot reads origin/main, then the connection drops once at
      // restore time and the retry reads the same hash again.
      var remoteCalls = 0;
      when(
        () => m('git', [
          'ls-remote',
          'origin',
          'refs/heads/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => remoteCalls++ == 1
            ? ProcessResult(
                0,
                128,
                '',
                'Connection to github.com closed by remote host.',
              )
            : ProcessResult(0, 0, 'r0\trefs/heads/main', ''),
      );
      when(
        () => m('git', [
          'reset',
          '--hard',
          'h0',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async => buildRunner().run([
          'publish',
          '--verbose',
          '--input',
          ticketDir.path,
        ]),
        throwsA(isA<Exception>()),
      );

      // The lookup was repeated and main had not moved: full restore.
      expect(remoteCalls, 3);
      verify(() => m('git', ['reset', '--hard', 'h0'], workingDirectory: dirA))
          .called(1);
      expect(
        messages.any(
          (msg) => msg.contains(
            'git ls-remote origin refs/heads/main failed with a transient',
          ),
        ),
        isTrue,
      );
    });
  });

  group('DoPublishCommand configure + resume', () {
    late MockGgDoPublish mockGgDoPublish;
    late MockGgSystemCommit mockSystemCommit;
    late MockGgDoPush mockGgDoPush;
    late MockUnlocalizeRefs mockUnlocalizeRefs;
    late MockSortedProcessingList mockSortedProcessingList;
    late MockProcessRunner mockProcessRunner;
    late MockCanPublishCommand mockCanPublishCommand;
    late MockDidReviewCommand mockDidReviewCommand;
    late MockGetVersion mockGetVersion;
    late MockSetRefVersion mockSetRefVersion;
    late MockGetRefVersion mockGetRefVersion;
    late MockPubDevChecker mockPubDevChecker;
    late MockConfigurePublishCommand mockConfigure;
    late File runtimeFile;

    Node repoNode(String name) => Node(
      name: name,
      directory: Directory(path.join(ticketDir.path, name)),
      manifest: DartPackageManifest(pubspec: Pubspec(name)),
    );

    setUp(() {
      mockGgDoPublish = MockGgDoPublish();
      mockSystemCommit = MockGgSystemCommit();
      mockGgDoPush = MockGgDoPush();
      mockUnlocalizeRefs = MockUnlocalizeRefs();
      mockSortedProcessingList = MockSortedProcessingList();
      mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      mockCanPublishCommand = MockCanPublishCommand();
      mockDidReviewCommand = MockDidReviewCommand();
      mockGetVersion = MockGetVersion();
      mockSetRefVersion = MockSetRefVersion();
      mockGetRefVersion = MockGetRefVersion();
      mockPubDevChecker = MockPubDevChecker();
      mockConfigure = MockConfigurePublishCommand();
      runtimeFile = File(path.join(ticketDir.path, '.gg', 'gg-publish.json'));

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => [repoNode('A')]);
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer(
        (_) async =>
            const PackagePublishInfo(packageName: 'A', waitsForPubDev: false),
      );
    });

    CommandRunner<void> buildRunner({gg.HasTerminal? hasTerminal}) {
      // With a terminal the run also asks what happens to the ticket — these
      // tests are about the configuration, so the offer is declined.
      gg.InteractAdapter? adapter;
      if (hasTerminal != null) {
        final mock = MockInteractAdapter();
        when(
          () => mock.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async => 1);
        adapter = mock;
      }
      return CommandRunner<void>('test', 'do publish ticket')..addCommand(
        makePublishCommand(
          ggLog: ggLog,
          interactAdapter: adapter,
          ensureInRegistry: mockEnsureInRegistry,
          ggDoPublish: mockGgDoPublish,
          systemCommit: mockSystemCommit,
          ggDoPush: mockGgDoPush,
          unlocalizeRefs: mockUnlocalizeRefs,
          sortedProcessingList: mockSortedProcessingList,
          processRunner: mockProcessRunner.call,
          canPublishCommand: mockCanPublishCommand,
          didReviewCommand: mockDidReviewCommand,
          getVersionCommand: mockGetVersion,
          setRefVersionCommand: mockSetRefVersion,
          getRefVersionCommand: mockGetRefVersion,
          pubDevChecker: mockPubDevChecker,
          doConfigurePublishCommand: mockConfigure,
          hasTerminal: hasTerminal,
        ),
      );
    }

    test(
      'a registry-visibility lookup failure does not abort the publish',
      () async {
        // getPackagePublishInfo is a network read; a transient failure there
        // must not abort a run whose repo already published irreversibly.
        when(
          () => mockPubDevChecker.getPackagePublishInfo(
            packageName: any(named: 'packageName'),
          ),
        ).thenThrow(Exception('pub.dev unreachable'));

        await buildRunner().run(['publish', '--input', ticketDir.path]);

        expect(
          messages.any(
            (m) => m.contains('Could not check registry visibility'),
          ),
          isTrue,
        );
        // The repo still published, and the run completed.
        verify(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).called(1);
      },
    );

    test('--continue without a saved run throws a clear error', () async {
      runtimeFile.deleteSync();
      await expectLater(
        () => inFolder(
          ticketDir.parent,
          () => buildRunner().run([
            'publish',
            '--input',
            ticketDir.path,
            '--continue',
          ]),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains('Nothing to continue'),
              contains('"gg do publish -i TICKPB" first.'),
            ),
          ),
        ),
      );
    });

    test('--continue resumes a run that failed before any repo', () async {
      // The regression this guards: a publish that died in the review gate,
      // the push or the ticket-wide checks records no progress at all. The
      // answers `gg do review` left behind are enough — resuming is then
      // simply a normal run, and refusing it would be a dead end.
      await gg.RepoPublishConfig(
        versionIncrement: VersionIncrement.patch,
        mergeMessage: 'test merge',
      ).save(file: gg.repoPublishConfigFile(repoNode('A').directory));
      runtimeFile.deleteSync();

      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--continue',
      ]);

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'test merge',
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: 'patch',
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          // The run itself resumes — it just has nothing done to skip.
          resume: true,
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
    });

    test(
      '--continue skips already-published repos and resumes the rest',
      () async {
        when(
          () => mockSortedProcessingList.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async => [repoNode('A'), repoNode('B')]);
        runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "published"
    },
    "B": {
      "version_increment": "patch", "merge_message": "m",
      "status": "pending"
    }
  }
}
''');

        await buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--continue',
        ]);

        // A was already published — it is skipped, only B is published.
        expect(messages, contains('\nA already published — skipping.'));
        verify(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).called(1);
        // Review + can-publish are skipped when resuming.
        verifyNever(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        );
      },
    );

    test('--restart ignores the saved config and reconfigures', () async {
      when(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenAnswer(
        (_) async => RepoPublishPlan(
          config: gg.RepoPublishConfig(
            versionIncrement: VersionIncrement.patch,
            mergeMessage: 'reconfigured',
          ),
          baseline: Version(1, 0, 0),
        ),
      );

      await buildRunner(hasTerminal: () => true)
          .run(['publish', '--input', ticketDir.path, '--restart']);

      // Asked per repo now — and only for the repos that really publish.
      verify(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).called(1);
    });

    test('-m is forwarded to configure as the default merge message', () async {
      // No config present → the interactive configure path runs, and -m is
      // handed to it as the default merge message.
      runtimeFile.deleteSync();
      when(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenAnswer(
        (_) async => RepoPublishPlan(
          config: gg.RepoPublishConfig(
            versionIncrement: VersionIncrement.patch,
            mergeMessage: 'Release msg',
          ),
          baseline: Version(1, 0, 0),
        ),
      );

      await buildRunner(hasTerminal: () => true)
          .run(['publish', '--input', ticketDir.path, '-m', 'Release msg']);

      // -m becomes the seed of every per-repo prompt.
      verify(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: 'Release msg',
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).called(1);
    });

    test('reads the legacy <ticket>/.gg-publish.json when present', () async {
      runtimeFile.deleteSync();
      File(path.join(ticketDir.path, '.gg-publish.json')).writeAsStringSync('''
{
  "version_increment": "minor",
  "merge_message": "legacy msg"
}
''');

      await buildRunner().run(['publish', '--input', ticketDir.path]);

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'legacy msg',
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: 'minor',
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
      verifyNever(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      );
    });

    test('--continue rejects a co-passed --config', () async {
      await expectLater(
        () => buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--continue',
          '--config',
          'x.json',
        ]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('cannot be combined'),
          ),
        ),
      );
    });

    test('--continue rejects --restart', () async {
      await expectLater(
        () => buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--continue',
          '--restart',
        ]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('cannot be combined'),
          ),
        ),
      );
    });

    test(
      'a plain re-run refuses a runtime file that still holds progress',
      () async {
        runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "failed"
    }
  }
}
''');
        await expectLater(
          () => buildRunner().run(['publish', '--input', ticketDir.path]),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls(e.toString()),
              'message',
              contains('Unfinished publish in'),
            ),
          ),
        );
      },
    );

    test(
      '--continue after a review failure (nothing published) re-reviews',
      () async {
        runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "failed"
    }
  }
}
''');

        await buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--continue',
        ]);

        // No repo was published yet, so the review gate must still run.
        verify(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).called(1);
      },
    );

    test(
      'a fresh run passes resume: false and gitignores the runtime file',
      () async {
        await buildRunner().run(['publish', '--input', ticketDir.path]);

        // gg_one must not silently resume on a fresh gg_multi run.
        verify(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: false,
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).called(1);
        // The repo-level runtime file was gitignored before the pre-publish
        // commit, so gg_one's progress never shows up as an untracked file.
        final gitignore = File(path.join(ticketDir.path, 'A', '.gitignore'));
        expect(gitignore.existsSync(), isTrue);
        expect(gitignore.readAsStringSync(), contains('.gg/gg-publish.json'));
      },
    );

    test('--continue forwards resume: true to gg_one', () async {
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => [repoNode('A'), repoNode('B')]);
      runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "published"
    },
    "B": {
      "version_increment": "patch", "merge_message": "m",
      "status": "failed"
    }
  }
}
''');

      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--continue',
      ]);

      // Repo B is re-published in resume mode, so gg_one picks up at the
      // first step its own .gg/gg-publish.json marks as open.
      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: true,
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
    });

    test('--no-pr is forwarded to gg_one', () async {
      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--no-pr',
      ]);

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: false,
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
    });

    test(
      'an absent --pr flag forwards null so persisted configs win',
      () async {
        await buildRunner().run(['publish', '--input', ticketDir.path]);

        verify(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: null,
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).called(1);
      },
    );

    test(
      '--continue skips review when a failed repo has step progress',
      () async {
        // First-repo failure AFTER irreversible steps: ticket file holds only
        // 'failed', but the repo-level file proves the partial publish —
        // re-reviewing the partially merged ticket would block the resume.
        runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "failed"
    }
  }
}
''');
        final repoRuntime = File(
          path.join(ticketDir.path, 'A', '.gg', 'gg-publish.json'),
        )..createSync(recursive: true);
        repoRuntime.writeAsStringSync('''
{
  "version_increment": "patch",
  "merge_message": "m",
  "done_steps": ["prepare_version", "publish_registry", "merge"]
}
''');

        await buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--continue',
        ]);

        verifyNever(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        );
      },
    );

    test('an unreadable repo progress file does not skip the review', () async {
      runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "failed"
    }
  }
}
''');
      final repoRuntime = File(
        path.join(ticketDir.path, 'A', '.gg', 'gg-publish.json'),
      )..createSync(recursive: true);
      repoRuntime.writeAsStringSync('{not valid json');

      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--continue',
      ]);

      // An unreadable file cannot prove progress — the review gate still
      // runs.
      verify(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).called(1);
    });

    test('--config refuses a runtime file that still holds progress', () async {
      runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "published"
    }
  }
}
''');

      await expectLater(
        () => inFolder(
          ticketDir.parent,
          () => buildRunner().run([
            'publish',
            '--input',
            ticketDir.path,
            '--config',
            'x.json',
          ]),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains('Unfinished publish in'),
              contains('gg do publish --continue -i TICKPB'),
              contains('gg do publish --restart -i TICKPB'),
            ),
          ),
        ),
      );
      // The progress markers survive untouched.
      expect(runtimeFile.readAsStringSync(), contains('"published"'));
    });

    test(
      '--config passes the guard when the runtime file has no progress',
      () async {
        // The setUp runtime file is config-only — --config may replace it.
        final configFile = File(path.join(ticketDir.path, 'plain.json'));
        configFile.writeAsStringSync(
          '{"version_increment":"major","merge_message":"plain msg"}',
        );

        await buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--config',
          'plain.json',
        ]);

        verify(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: 'plain msg',
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: 'major',
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ).called(1);
      },
    );

    test('an incomplete configuration is reported per repo', () async {
      // Nobody can be asked and the recorded answers do not cover the run —
      // the repo names itself and points at the command that fixes it.
      runtimeFile.writeAsStringSync('{"merge_message":"m"}');
      when(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenAnswer(
        (_) async => RepoPublishPlan(
          config: gg.RepoPublishConfig(mergeMessage: 'm'),
          baseline: Version(1, 0, 0),
        ),
      );

      await expectLater(
        () => inFolder(
          ticketDir.parent,
          () =>
              buildRunner(hasTerminal: () => true)
                  .run(['publish', '--input', ticketDir.path]),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains('The publish configuration of A is incomplete'),
              contains('Run gg do configure-publish -i TICKPB and try again.'),
            ),
          ),
        ),
      );
    });

    test('--config with --restart discards progress and proceeds', () async {
      runtimeFile.writeAsStringSync('''
{
  "repos": {
    "A": {
      "version_increment": "patch", "merge_message": "m",
      "status": "failed"
    }
  }
}
''');
      final configFile = File(path.join(ticketDir.path, 'fresh.json'));
      configFile.writeAsStringSync(
        '{"version_increment":"minor","merge_message":"fresh msg"}',
      );

      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--config',
        'fresh.json',
        '--restart',
      ]);

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'fresh msg',
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: 'minor',
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
    });

    test('--restart removes the repo-level runtime files', () async {
      final repoRuntime = File(
        path.join(ticketDir.path, 'A', '.gg', 'gg-publish.json'),
      )..createSync(recursive: true);
      repoRuntime.writeAsStringSync('''
{
  "version_increment": "patch",
  "merge_message": "m",
  "done_steps": ["prepare_version"]
}
''');
      when(
        () => mockConfigure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenAnswer(
        (_) async => RepoPublishPlan(
          config: gg.RepoPublishConfig(
            versionIncrement: VersionIncrement.patch,
            mergeMessage: 'reconfigured',
          ),
          baseline: Version(1, 0, 0),
        ),
      );

      await buildRunner(hasTerminal: () => true)
          .run(['publish', '--input', ticketDir.path, '--restart']);

      // Stale gg_one step progress must not seed the reconfigured run.
      expect(repoRuntime.existsSync(), isFalse);
    });
  });

  group('DoPublishCommand skip unchanged repos', () {
    late MockGgDoPublish mockGgDoPublish;
    late MockGgSystemCommit mockSystemCommit;
    late MockGgDoPush mockGgDoPush;
    late MockUnlocalizeRefs mockUnlocalizeRefs;
    late MockSortedProcessingList mockSortedProcessingList;
    late MockProcessRunner mockProcessRunner;
    late MockCanPublishCommand mockCanPublishCommand;
    late MockDidReviewCommand mockDidReviewCommand;
    late MockGetVersion mockGetVersion;
    late MockSetRefVersion mockSetRefVersion;
    late MockGetRefVersion mockGetRefVersion;
    late MockPubDevChecker mockPubDevChecker;
    late MockPublishSkipCheck mockSkipCheck;

    setUpAll(() {
      registerFallbackValue(FakeNode());
      registerFallbackValue(<String, String>{});
    });

    setUp(() {
      mockGgDoPublish = MockGgDoPublish();
      mockSystemCommit = MockGgSystemCommit();
      mockGgDoPush = MockGgDoPush();
      mockUnlocalizeRefs = MockUnlocalizeRefs();
      mockSortedProcessingList = MockSortedProcessingList();
      mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      mockCanPublishCommand = MockCanPublishCommand();
      mockDidReviewCommand = MockDidReviewCommand();
      mockGetVersion = MockGetVersion();
      mockSetRefVersion = MockSetRefVersion();
      mockGetRefVersion = MockGetRefVersion();
      mockPubDevChecker = MockPubDevChecker();
      mockSkipCheck = MockPublishSkipCheck();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          Node(
            name: 'A',
            directory: Directory(path.join(ticketDir.path, 'A')),
            manifest: DartPackageManifest(pubspec: Pubspec('A')),
          ),
          Node(
            name: 'B',
            directory: Directory(path.join(ticketDir.path, 'B')),
            manifest: DartPackageManifest(pubspec: Pubspec('B')),
          ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );

      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');

      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer(
        (invocation) async =>
            invocation.namedArguments[#ref] == 'A' ? '^0.9.0' : null,
      );

      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer((invocation) async {
        final packageName = invocation.namedArguments[#packageName] as String;
        return PackagePublishInfo(
          packageName: packageName,
          waitsForPubDev: true,
        );
      });

      when(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
    });

    /// Builds the command under test with all mocks wired up.
    CommandRunner<void> buildRunner({
      gg.InteractAdapter? interactAdapter,
      gg.HasTerminal? hasTerminal,
      TicketState? ticketState,
      RepoConfigurator? doConfigurePublishCommand,
      PublishedVersion? publishedVersion,
      DefaultBranch? defaultBranch,
      ReadSettings? readSettings,
    }) => CommandRunner<void>('test', 'do publish ticket')
      ..addCommand(
        makePublishCommand(
          ggLog: ggLog,
          doConfigurePublishCommand: doConfigurePublishCommand,
          publishedVersion: publishedVersion,
          defaultBranch: defaultBranch,
          readSettings: readSettings,
          ensureInRegistry: mockEnsureInRegistry,
          ggDoPublish: mockGgDoPublish,
          systemCommit: mockSystemCommit,
          ggDoPush: mockGgDoPush,
          unlocalizeRefs: mockUnlocalizeRefs,
          sortedProcessingList: mockSortedProcessingList,
          processRunner: mockProcessRunner.call,
          canPublishCommand: mockCanPublishCommand,
          didReviewCommand: mockDidReviewCommand,
          getVersionCommand: mockGetVersion,
          setRefVersionCommand: mockSetRefVersion,
          getRefVersionCommand: mockGetRefVersion,
          pubDevChecker: mockPubDevChecker,
          publishSkipCheck: mockSkipCheck,
          interactAdapter: interactAdapter,
          hasTerminal: hasTerminal,
          ticketState: ticketState,
        ),
      );

    /// Stubs the skip check: [skipped] repos skip, all others publish.
    void stubSkipCheck(Set<String> skipped) {
      when(
        () => mockSkipCheck.get(
          repo: any(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      ).thenAnswer((invocation) async {
        final repo = invocation.namedArguments[#repo] as Node;
        return skipped.contains(repo.name)
            ? const PublishSkipDecision(skip: true, reason: 'Nothing changed.')
            : const PublishSkipDecision(
                skip: false,
                reason: 'the repo contains the manual commit »Fix bug«',
              );
      });
    }

    test(
      'predicts the incremented version a dependent resolves against',
      () async {
        // A publishes with the increment the config supplies, so nobody is
        // asked and no baseline travels along — the prediction has to fetch
        // the published version itself. B must then see A's *next* version,
        // not its current one.
        File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
            .writeAsStringSync(
              jsonEncode({
                'version_increment': 'minor',
                'merge_message': 'test merge',
              }),
            );
        stubSkipCheck(<String>{});

        final publishedVersion = MockPublishedVersion();
        when(
          () => publishedVersion.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).thenAnswer((_) async => Version(1, 2, 3));

        await buildRunner(publishedVersion: publishedVersion)
            .run(['publish', '--input', ticketDir.path]);

        // 1.2.3 + minor = 1.3.0 — the version B is judged against.
        final captured = verify(
          () => mockSkipCheck.get(
            repo: any(named: 'repo'),
            refVersions: captureAny(named: 'refVersions'),
          ),
        ).captured;
        expect(captured.last, containsPair('A', '1.3.0'));
      },
    );

    test('fails with an actionable message when nobody can be asked', () async {
      // A repo needs a release, the config answers nothing for it and stdin
      // is no terminal — a headless run must say what to do instead of
      // hanging on a prompt nobody can answer.
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
          .writeAsStringSync(jsonEncode({'repos': <String, dynamic>{}}));
      stubSkipCheck({'A'});

      await expectLater(
        buildRunner().run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains('B needs a publish'),
              contains('gg do configure-publish'),
              contains('--config'),
            ),
          ),
        ),
      );
    });

    test('asks only for the repos the configuration does not cover', () async {
      // The config answers A but says nothing about B — and A is skipped
      // anyway, so exactly one question is asked, for B.
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
          .writeAsStringSync(
            jsonEncode({
              'repos': {
                'A': {'version_increment': 'patch', 'merge_message': 'a msg'},
              },
            }),
          );
      stubSkipCheck({'A'});

      final configure = MockConfigurePublishCommand();
      when(
        () => configure.configureRepo(
          repoDir: any(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      ).thenAnswer(
        (_) async => RepoPublishPlan(
          config: gg.RepoPublishConfig(
            versionIncrement: VersionIncrement.minor,
            mergeMessage: 'asked for B',
          ),
          baseline: Version(2, 0, 0),
        ),
      );

      final adapter = MockInteractAdapter();
      when(
        () => adapter.choose(
          message: any(named: 'message'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async => 1);

      await buildRunner(
        doConfigurePublishCommand: configure,
        interactAdapter: adapter,
        hasTerminal: () => true,
      ).run(['publish', '--input', ticketDir.path]);

      final asked = verify(
        () => configure.configureRepo(
          repoDir: captureAny(named: 'repoDir'),
          seedMessage: any(named: 'seedMessage'),
          mergeOnly: any(named: 'mergeOnly'),
        ),
      )..called(1);
      expect(path.basename((asked.captured.single as Directory).path), 'B');

      // The answer reaches the publish.
      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'asked for B',
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(1);
    });

    test(
      'reports that nothing was published when every repo is unchanged',
      () async {
        // A ticket carrying nothing but gg's own bookkeeping releases
        // nothing — claiming »All repos published« would be a lie the user
        // acts on.
        stubSkipCheck({'A', 'B'});

        await buildRunner().run(['publish', '--input', ticketDir.path]);

        final log = messages.join('\n');
        expect(
          log,
          contains('Nothing to publish — every repo is already published'),
        );
        expect(log, isNot(contains('All repos published')));
      },
    );

    test('skips an unchanged repo and still propagates its version', () async {
      stubSkipCheck({'A'});

      await buildRunner().run(['publish', '--input', ticketDir.path]);

      // A is reported as skipped, in the repo line and in the summary.

      expect(messages[0], 'Publishing ...');

      expect(messages[1].split('\n'), ['', 'A', '✓ Nothing changed.']);

      expect(messages[2].split('\n'), ['', 'B']);

      // Only B was published.
      final publishedDirs = verify(
        () => mockGgDoPublish.exec(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).captured.cast<Directory>();
      expect(publishedDirs, hasLength(1));
      expect(path.basename(publishedDirs.single.path), 'B');

      // The version of the skipped repo A still reached dependent B.
      verify(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: 'A',
          version: '1.0.0',
        ),
      ).called(1);

      // The full run succeeded, so the resume anchor is gone again.
      expect(
        File(path.join(ticketDir.path, '.gg', 'gg-publish.json')).existsSync(),
        isFalse,
      );
    });

    test('keeps the localized refs of a skipped repo', () async {
      // A skipped repo stays workable: its references keep pointing at the
      // sibling checkouts, because the ticket stays in place. Only the
      // published repo is unlocalized for its release.
      //
      // Nothing records a »published« marker any more — »gg did publish«
      // reads the tags, so it cannot claim »released« for a repo whose work
      // is still sitting unreleased on the default branch.
      stubSkipCheck({'A'});

      await buildRunner().run(['publish', '--input', ticketDir.path]);

      final unlocalized = verify(
        () => mockUnlocalizeRefs.get(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).captured.cast<Directory>().map((d) => path.basename(d.path));
      expect(unlocalized, isNot(contains('A')));
      expect(unlocalized, contains('B'));
    });

    test(
      'saves and restores pubspec_overrides.yaml around a publish',
      () async {
        stubSkipCheck({'A'});
        const overrides = 'dependency_overrides:\n  A:\n    path: ../A\n';
        File(path.join(ticketDir.path, 'B', 'pubspec_overrides.yaml'))
            .writeAsStringSync(overrides);

        await buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--verbose',
        ]);

        final log = messages.join('\n');
        expect(
          log,
          contains(
            '✓ B: saved pubspec_overrides.yaml to '
            '.gg/pubspec_overrides_backup.yaml.',
          ),
        );
        expect(log, contains('✓ B: restored pubspec_overrides.yaml.'));

        // The overrides file is back and the backup is consumed.
        expect(
          File(path.join(ticketDir.path, 'B', 'pubspec_overrides.yaml'))
              .readAsStringSync(),
          overrides,
        );
        expect(
          File(
            path.join(
              ticketDir.path,
              'B',
              '.gg',
              'pubspec_overrides_backup.yaml',
            ),
          ).existsSync(),
          isFalse,
        );
      },
    );

    test('warns when the workspace state could not be restored', () async {
      stubSkipCheck(<String>{});
      when(
        () => mockProcessRunner('git', [
          'checkout',
          'TICKPB',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 1, '', 'checkout broken'));

      await inFolder(
        ticketDir.parent,
        () => buildRunner().run(['publish', '--input', ticketDir.path]),
      );

      // The publish itself succeeded — the restore failure is a warning,
      // and the run still completes.
      final log = messages.join('\n');
      expect(log, contains('workspace state could not be restored'));
      expect(
        log,
        contains('run gg do localize -i TICKPB to localize the references'),
      );
      expect(log, contains('All repos published'));
    });

    test('aborts the merge and warns when the sync-back conflicts', () async {
      stubSkipCheck(<String>{});
      when(
        () => mockProcessRunner('git', [
          'merge',
          '-m',
          '#gg: merge the published main back into TICKPB',
          'main',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 1, '', 'conflict'));
      when(
        () => mockProcessRunner('git', [
          'merge',
          '--abort',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await buildRunner().run(['publish', '--input', ticketDir.path]);

      final log = messages.join('\n');
      expect(log, contains('Could not merge main back into TICKPB'));
      // The rest of the restore still ran.
      expect(log, contains('back on TICKPB — local references restored'));
    });

    test(
      'merges a develop default branch back into the feature branch',
      () async {
        // A is a real repository whose origin declares develop as its default
        // branch — no main, no master. The real DefaultBranch resolves it, so
        // the post-publish restore merges develop back, not main.
        await initDevelopRepo(Directory(path.join(ticketDir.path, 'A')));
        stubSkipCheck({'B'});
        when(
          () => mockProcessRunner('git', [
            'rev-parse',
            '--verify',
            '--quiet',
            'refs/heads/develop',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, 'd0', ''));
        when(
          () => mockProcessRunner('git', [
            'ls-remote',
            'origin',
            'refs/heads/develop',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async => ProcessResult(0, 0, 'r0\trefs/heads/develop', ''),
        );
        when(
          () => mockProcessRunner('git', [
            'merge',
            '-m',
            '#gg: merge the published develop back into TICKPB',
            'develop',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

        await buildRunner(defaultBranch: DefaultBranch(ggLog: ggLog))
            .run(['publish', '--input', ticketDir.path, '--verbose']);

        final log = messages.join('\n');
        expect(log, contains('All repos published'));
        verify(
          () => mockProcessRunner('git', [
            'merge',
            '-m',
            '#gg: merge the published develop back into TICKPB',
            'develop',
          ], workingDirectory: path.join(ticketDir.path, 'A')),
        ).called(1);
        verifyNever(
          () => mockProcessRunner(
            'git',
            any(that: anyElement(contains('main'))),
            workingDirectory: any(named: 'workingDirectory'),
          ),
        );
      },
    );

    test('warns when the didReview state cannot be refreshed', () async {
      stubSkipCheck({'A', 'B'});
      final ticketState = MockTicketState();
      when(
        () => ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: any(named: 'key'),
          ignoreUnstaged: any(named: 'ignoreUnstaged'),
        ),
      ).thenThrow(Exception('no git'));

      await buildRunner(ticketState: ticketState)
          .run(['publish', '--input', ticketDir.path]);

      expect(
        messages.join('\n'),
        contains('Could not refresh the didReview state'),
      );
    });

    test('re-blesses didReview at the end of a successful run', () async {
      stubSkipCheck({'A', 'B'});
      final ticketState = MockTicketState();
      when(
        () => ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: any(named: 'key'),
          ignoreUnstaged: any(named: 'ignoreUnstaged'),
        ),
      ).thenAnswer((_) async {});

      await buildRunner(ticketState: ticketState)
          .run(['publish', '--input', ticketDir.path]);

      verify(
        () => ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: 'didReview',
        ),
      ).called(1);
    });

    group('the end-of-run cleanup offer', () {
      // Colors on, so the comparisons see every escape sequence — with
      // NO_COLOR a color function returns the plain text.
      setUp(() => ggColorsEnabled = true);
      tearDown(() => ggColorsEnabled = null);

      test('offers the cleanup and trashes the ticket on accept', () async {
        // A skips, B publishes — a run that releases something is the only
        // one that reaches the cleanup offer. A run in which nothing happened
        // is never asked whether the ticket may go to the trash.
        stubSkipCheck({'A'});
        File(path.join(ticketDir.path, 'TICKPB.code-workspace'))
            .writeAsStringSync('{"folders": []}');
        when(
          () => mockProcessRunner('git', [
            'push',
            'origin',
            '--delete',
            'TICKPB',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

        final adapter = MockInteractAdapter();
        when(
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async => 0);

        await buildRunner(
          interactAdapter: adapter,
          hasTerminal: () => true,
        ).run(['publish', '--input', ticketDir.path]);

        // The offer names both ways out. It brings no colors of its own —
        // the prompt theme colors it — only the command is bold.
        final captured = verify(
          () => adapter.choose(
            message: captureAny(named: 'message'),
            options: captureAny(named: 'options'),
          ),
        ).captured;
        expect(
          captured.first,
          '\nWhat should happen to the ticket when ready?',
        );
        final options = captured.last as List<String>;
        expect(options, hasLength(2));
        expect(options.first, 'Move to .trash and delete the remote branches');
        expect(
          options.last,
          'Remove it manually with \x1B[1m»gg do rm ticket TICKPB«\x1B[0m',
        );

        // Everything moved to the trash, the remote branches are gone and
        // the way to the workspace root is printed in blue.
        final trashDir = Directory(path.join(tempDir.path, '.trash', 'TICKPB'));
        expect(Directory(path.join(trashDir.path, 'A')).existsSync(), isTrue);
        expect(Directory(path.join(trashDir.path, 'B')).existsSync(), isTrue);
        expect(
          File(path.join(trashDir.path, 'TICKPB.code-workspace')).existsSync(),
          isTrue,
        );
        // The ticket's own files travelled along — the folder moved as one.
        expect(
          File(path.join(trashDir.path, '.gg', 'gg-publish.json')).existsSync(),
          isFalse,
          reason: 'the runtime file is deleted on success, before the move',
        );
        expect(ticketDir.existsSync(), isFalse);
        verify(
          () => mockProcessRunner('git', [
            'push',
            'origin',
            '--delete',
            'TICKPB',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).called(2);
        expect(
          messages.join('\n'),
          contains('Change to the workspace root with:'),
        );
        expect(coloredMessages, contains(cCmd('  cd ${tempDir.path}')));
      });

      test('skips the offer and trashes the ticket when '
          'do.publish.askTicketCleanup is false', () async {
        // The built-in default of `~/.gg_rc`: nobody is asked, the answer
        // is always »Move to .trash and delete the remote branches«.
        stubSkipCheck({'A'});
        File(path.join(ticketDir.path, 'TICKPB.code-workspace'))
            .writeAsStringSync('{"folders": []}');
        when(
          () => mockProcessRunner('git', [
            'push',
            'origin',
            '--delete',
            'TICKPB',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

        final adapter = MockInteractAdapter();

        await buildRunner(
          interactAdapter: adapter,
          hasTerminal: () => true,
          readSettings: ({required GgLog ggLog}) => const GgRc(
            values: {
              'do': {
                'publish': {'askTicketCleanup': false},
              },
            },
          ),
        ).run(['publish', '--input', ticketDir.path]);

        verifyNever(
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        );
        final trashDir = Directory(path.join(tempDir.path, '.trash', 'TICKPB'));
        expect(Directory(path.join(trashDir.path, 'A')).existsSync(), isTrue);
        expect(ticketDir.existsSync(), isFalse);
      });

      test('also appears after a run that actually published', () async {
        // Nothing skips — both repos go through the full publish.
        stubSkipCheck(<String>{});
        File(path.join(ticketDir.path, 'ticket.json'))
            .writeAsStringSync('{"issue_id":"TICKPB"}');
        when(
          () => mockProcessRunner('git', [
            'push',
            'origin',
            '--delete',
            'TICKPB',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

        final adapter = MockInteractAdapter();
        when(
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async => 0);

        await buildRunner(
          interactAdapter: adapter,
          hasTerminal: () => true,
        ).run(['publish', '--input', ticketDir.path]);

        // The question is asked up front, before the first repo is
        // published — no prompt sits between the irreversible steps.
        verifyInOrder([
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        ]);

        // Accepting moves the whole ticket — repos and metadata alike.
        final trashDir = Directory(path.join(tempDir.path, '.trash', 'TICKPB'));

        expect(Directory(path.join(trashDir.path, 'A')).existsSync(), isTrue);
        expect(Directory(path.join(trashDir.path, 'B')).existsSync(), isTrue);
        expect(
          File(path.join(trashDir.path, 'ticket.json')).readAsStringSync(),
          '{"issue_id":"TICKPB"}',
        );
        expect(ticketDir.existsSync(), isFalse);
      });

      test('keeps a productive run workable when the user declines', () async {
        stubSkipCheck(<String>{});
        final adapter = MockInteractAdapter();
        when(
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async => 1);

        await buildRunner(
          interactAdapter: adapter,
          hasTerminal: () => true,
        ).run(['publish', '--input', ticketDir.path]);

        expect(ticketDir.existsSync(), isTrue);
        expect(Directory(path.join(ticketDir.path, 'A')).existsSync(), isTrue);
        expect(messages.join('\n'), contains('The ticket stays in place'));
        expect(coloredMessages, contains(cCmd('  gg do rm ticket TICKPB')));
      });

      test('keeps the ticket when the user declines', () async {
        stubSkipCheck({'A', 'B'});
        final adapter = MockInteractAdapter();
        when(
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async => 1);

        await buildRunner(
          interactAdapter: adapter,
          hasTerminal: () => true,
        ).run(['publish', '--input', ticketDir.path]);

        expect(ticketDir.existsSync(), isTrue);
        expect(
          Directory(path.join(tempDir.path, '.trash', 'TICKPB')).existsSync(),
          isFalse,
        );
        expect(coloredMessages, contains(cCmd('  gg do rm ticket TICKPB')));
      });

      test('keeps the ticket without asking without a terminal', () async {
        stubSkipCheck({'A', 'B'});
        final adapter = MockInteractAdapter();

        await buildRunner(
          interactAdapter: adapter,
          hasTerminal: () => false,
        ).run(['publish', '--input', ticketDir.path]);

        verifyNever(
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        );
        expect(ticketDir.existsSync(), isTrue);
      });

      test('does not ask again when the answer is already recorded', () async {
        // A run that failed after the question left `delete_ticket` behind.
        // The resume must act on it instead of asking a second time.
        stubSkipCheck({'A'});
        File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
            .writeAsStringSync('''
{
  "version_increment": "patch",
  "merge_message": "test merge",
  "delete_ticket": false
}
''');

        final adapter = MockInteractAdapter();

        await buildRunner(
          interactAdapter: adapter,
          hasTerminal: () => true,
        ).run(['publish', '--input', ticketDir.path]);

        verifyNever(
          () => adapter.choose(
            message: any(named: 'message'),
            options: any(named: 'options'),
          ),
        );
        expect(ticketDir.existsSync(), isTrue);
      });

      test(
        '--no-delete-remote-branch keeps the branches when trashing',
        () async {
          // B publishes — only a productive run reaches the cleanup offer.
          stubSkipCheck({'A'});
          final adapter = MockInteractAdapter();
          when(
            () => adapter.choose(
              message: any(named: 'message'),
              options: any(named: 'options'),
            ),
          ).thenAnswer((_) async => 0);

          await buildRunner(
            interactAdapter: adapter,
            hasTerminal: () => true,
          ).run([
            'publish',
            '--input',
            ticketDir.path,
            '--no-delete-remote-branch',
          ]);

          // Trashed, but no branch deletion was attempted.
          expect(ticketDir.existsSync(), isFalse);
          verifyNever(
            () => mockProcessRunner('git', [
              'push',
              'origin',
              '--delete',
              'TICKPB',
            ], workingDirectory: any(named: 'workingDirectory')),
          );
        },
      );
    });

    test('--publish-unchanged publishes every repo unchecked', () async {
      stubSkipCheck({'A', 'B'});

      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--publish-unchanged',
      ]);

      verifyNever(
        () => mockSkipCheck.get(
          repo: any(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      );

      final publishedDirs = verify(
        () => mockGgDoPublish.exec(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).captured.cast<Directory>();
      expect(publishedDirs.map((d) => path.basename(d.path)), ['A', 'B']);
    });

    test('a later failure persists the skipped marker', () async {
      stubSkipCheck({'A'});

      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenThrow(Exception('registry down'));

      await expectLater(
        () => buildRunner().run(['publish', '--input', ticketDir.path]),
        throwsA(isA<Exception>()),
      );

      // Each repo's own state survives the failure and holds its marker.
      String? statusOf(String repo) =>
          gg.PublishState.tryLoad(Directory(path.join(ticketDir.path, repo)))
              ?.status;
      expect(statusOf('A'), 'skipped');
      expect(statusOf('B'), 'failed');
    });

    test('--continue re-evaluates a previously skipped repo', () async {
      // A previous run skipped A and published B, then the user added a
      // manual commit to A. The resume must publish A instead of trusting
      // the stale marker.
      File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
          .writeAsStringSync('''
{
  "version_increment": "patch",
  "merge_message": "test merge",
  "repos": {
    "A": { "status": "skipped" },
    "B": { "status": "published" }
  }
}
''');
      stubSkipCheck(const {});

      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--continue',
      ]);

      // The skip check ran exactly once — for A; B was short-circuited by
      // its published marker.
      final checkedRepos = verify(
        () => mockSkipCheck.get(
          repo: captureAny(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      ).captured.cast<Node>();
      expect(checkedRepos.map((n) => n.name), ['A']);

      final publishedDirs = verify(
        () => mockGgDoPublish.exec(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).captured.cast<Directory>();
      expect(publishedDirs.map((d) => path.basename(d.path)), ['A']);

      expect(messages, contains('\nB already published — skipping.'));
    });
  });

  group('DoPublishCommand in merge mode', () {
    late MockGgDoPublish mockGgDoPublish;
    late MockGgSystemCommit mockSystemCommit;
    late MockGgDoPush mockGgDoPush;
    late MockUnlocalizeRefs mockUnlocalizeRefs;
    late MockRestorePublishTo mockRestorePublishTo;
    late MockSortedProcessingList mockSortedProcessingList;
    late MockProcessRunner mockProcessRunner;
    late MockCanPublishCommand mockCanPublishCommand;
    late MockDidReviewCommand mockDidReviewCommand;
    late MockGetVersion mockGetVersion;
    late MockSetRefVersion mockSetRefVersion;
    late MockGetRefVersion mockGetRefVersion;
    late MockPubDevChecker mockPubDevChecker;

    setUp(() {
      mockGgDoPublish = MockGgDoPublish();
      mockSystemCommit = MockGgSystemCommit();
      mockGgDoPush = MockGgDoPush();
      mockUnlocalizeRefs = MockUnlocalizeRefs();
      mockRestorePublishTo = MockRestorePublishTo();
      mockSortedProcessingList = MockSortedProcessingList();
      mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      // The ticket is trashed after a merge too, remote branches included.
      when(
        () => mockProcessRunner('git', [
          'push',
          'origin',
          '--delete',
          'TICKPB',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      mockCanPublishCommand = MockCanPublishCommand();
      mockDidReviewCommand = MockDidReviewCommand();
      mockGetVersion = MockGetVersion();
      mockSetRefVersion = MockSetRefVersion();
      mockGetRefVersion = MockGetRefVersion();
      mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          for (final name in ['A', 'B'])
            Node(
              name: name,
              directory: Directory(path.join(ticketDir.path, name)),
              manifest: DartPackageManifest(pubspec: Pubspec(name)),
            ),
        ],
      );

      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );

      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {});

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');

      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);

      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
    });

    /// Builds the publish command in merge mode with all mocks wired up.
    CommandRunner<void> buildRunner({
      Future<void> Function(Duration duration)? delay,
    }) => CommandRunner<void>('test', 'do merge ticket')
      ..addCommand(
        makePublishCommand(
          ggLog: ggLog,
          ensureInRegistry: mockEnsureInRegistry,
          mergeOnly: true,
          ggDoPublish: mockGgDoPublish,
          systemCommit: mockSystemCommit,
          ggDoPush: mockGgDoPush,
          unlocalizeRefs: mockUnlocalizeRefs,
          restorePublishTo: mockRestorePublishTo,
          sortedProcessingList: mockSortedProcessingList,
          processRunner: mockProcessRunner.call,
          canPublishCommand: mockCanPublishCommand,
          didReviewCommand: mockDidReviewCommand,
          getVersionCommand: mockGetVersion,
          setRefVersionCommand: mockSetRefVersion,
          getRefVersionCommand: mockGetRefVersion,
          pubDevChecker: mockPubDevChecker,
          delay: delay,
        ),
      );

    /// Writes a `pubspec_overrides.yaml` with [content] into repo [name].
    void writeOverrides(String name, String content) {
      File(path.join(ticketDir.path, name, 'pubspec_overrides.yaml'))
          .writeAsStringSync(content);
    }

    /// Builds a plain publish command — merge mode comes from --merge-only.
    CommandRunner<void> buildFlagRunner() =>
        CommandRunner<void>('test', 'do publish ticket')..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
          ),
        );

    test('--merge-only turns a plain publish into a merge', () async {
      // Replaces the former »gg do merge« command: the flag alone must put
      // the very same flow into merge mode.
      await buildFlagRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--merge-only',
        '-v',
      ]);

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: true,
          force: false,
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(2);

      expect(messages, contains('\nAll repos merged\n'));
    });

    test('tells the ticket checks that no npm login is needed', () async {
      // A merge-only run uploads nothing, so a missing npm login must not
      // block it.
      await buildFlagRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--merge-only',
      ]);

      verify(
        () => mockCanPublishCommand.checkTicket(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
          pana: any(named: 'pana'),
          includeCanPublish: any(named: 'includeCanPublish'),
          mergeOnly: true,
        ),
      ).called(1);
    });

    test('merges every repo without publishing or tagging', () async {
      await buildRunner().run(['publish', '--input', ticketDir.path, '-v']);

      // gg_one is asked for a merge-only run.
      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: true,
          force: false,
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(2);

      // Nothing reaches a registry, so nothing is waited for either.
      verifyNever(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      );

      expect(messages, contains('✓ Saved state of A'));

      // A merge keeps the ticket exactly like a publish does — the repos
      // stay in place and workable.
      expect(
        Directory(path.join(tempDir.path, '.trash', 'TICKPB')).existsSync(),
        isFalse,
      );
      expect(ticketDir.existsSync(), isTrue);
      expect(messages.join('\n'), contains('All repos merged'));
      expect(messages.join('\n'), contains('The ticket stays in place'));
    });

    test(
      'does not settle after a merge-only run — nothing was published',
      () async {
        final delayedDurations = <Duration>[];

        await buildRunner(
          delay: (duration) async {
            delayedDurations.add(duration);
          },
        ).run(['publish', '--input', ticketDir.path, '-v']);

        expect(delayedDurations, isEmpty);
      },
    );

    test('refuses while a repo redirects refs to a working copy', () async {
      writeOverrides('B', 'dependency_overrides:\n  A:\n    path: ../A\n');

      await expectLater(
        () => inFolder(
          ticketDir.parent,
          () => buildRunner().run(['publish', '--input', ticketDir.path]),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains('These projects depend on other local projects: B'),
              contains('Just merging is not possible'),
              // Both escape hatches are named.
              contains('Either run gg do publish -i TICKPB'),
              contains('--force'),
            ),
          ),
        ),
      );

      // The guard runs before the review gate — nothing was touched.
      verifyNever(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      );
    });

    test(
      'refuses refs the ticket checks localized after the main merge',
      () async {
        // do push merges main in, which can add an edge it then localizes.
        when(
          () => mockCanPublishCommand.checkTicket(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            verbose: any(named: 'verbose'),
            pana: any(named: 'pana'),
            includeCanPublish: any(named: 'includeCanPublish'),
            mergeOnly: any(named: 'mergeOnly'),
          ),
        ).thenAnswer((_) async {
          writeOverrides('B', 'dependency_overrides:\n  A:\n    path: ../A\n');
        });

        await expectLater(
          () => buildRunner().run(['publish', '--input', ticketDir.path]),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls(e.toString()),
              'message',
              contains('These projects depend on other local projects: B'),
            ),
          ),
        );

        // Nothing was merged to main.
        verifyNever(
          () => mockGgDoPublish.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
            verbose: any(named: 'verbose'),
            versionIncrement: any(named: 'versionIncrement'),
            channel: any(named: 'channel'),
            askBeforePublishing: any(named: 'askBeforePublishing'),
            resume: any(named: 'resume'),
            pr: any(named: 'pr'),
            mergeOnly: any(named: 'mergeOnly'),
            force: any(named: 'force'),
            upgrade: any(named: 'upgrade'),
            options: any(named: 'options'),
          ),
        );
      },
    );

    test('--force merges despite localized refs', () async {
      writeOverrides('B', 'dependency_overrides:\n  A:\n    path: ../A\n');

      await buildRunner().run([
        'publish',
        '--input',
        ticketDir.path,
        '--force',
      ]);

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: true,
          force: true,
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).called(2);
    });

    test('tolerates an overrides file without effective refs', () async {
      writeOverrides('B', 'dependency_overrides:\n');

      await buildRunner().run(['publish', '--input', ticketDir.path]);

      verify(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).called(1);
    });

    test('refuses while a TypeScript repo redirects refs through '
        'pnpm-workspace.yaml', () async {
      // gg_localize_refs redirects pnpm-managed TypeScript deps through the
      // overrides of pnpm-workspace.yaml — a link: entry is a working-copy
      // redirection exactly like a Dart path: override.
      File(path.join(ticketDir.path, 'B', 'pnpm-workspace.yaml'))
          .writeAsStringSync('overrides:\n  A: link:../A\n');

      await expectLater(
        () => buildRunner().run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('These projects depend on other local projects: B'),
          ),
        ),
      );
    });

    test(
      'tolerates a pnpm-workspace.yaml holding only git overrides',
      () async {
        File(path.join(ticketDir.path, 'B', 'pnpm-workspace.yaml'))
            .writeAsStringSync(
              'overrides:\n  A: git+ssh://git@github.com/u/a.git#feat\n',
            );

        await buildRunner().run(['publish', '--input', ticketDir.path]);

        verify(
          () => mockDidReviewCommand.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).called(1);
      },
    );

    test(
      'gates every repo and reports a rejection with merge wording',
      () async {
        when(
          () => mockCanPublishCommand.checkRepo(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            pana: any(named: 'pana'),
          ),
        ).thenAnswer((invocation) {
          final dir = invocation.namedArguments[#directory] as Directory;
          if (path.basename(dir.path) == 'B') {
            throw Exception('Cannot publish: B (Exception: pana failed)');
          }
          return Future.value();
        });

        await expectLater(
          () => buildRunner().run(['publish', '--input', ticketDir.path]),
          throwsA(isA<Exception>()),
        );

        // The gate applies to a merge too — it is the same flow.
        verify(
          () => mockCanPublishCommand.checkRepo(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            pana: any(named: 'pana'),
          ),
        ).called(2);

        // ... and the failure is worded for the mode.
        expect(messages.any((m) => m.contains('✗ Merging B failed')), isTrue);
        expect(
          messages.any(
            (m) => m.contains('gg do publish --merge-only --continue'),
          ),
          isTrue,
        );
        expect(messages.any((m) => m.contains('✗ Publishing B')), isFalse);
        expect(
          messages.any((m) => m.contains('✗ Publishing B failed')),
          isFalse,
        );
      },
    );

    test('names »gg do publish --merge-only« in the resume hints', () async {
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenThrow(Exception('merge failed'));

      await expectLater(
        () => inFolder(
          ticketDir.parent,
          () => buildRunner().run(['publish', '--input', ticketDir.path]),
        ),
        throwsA(isA<Exception>()),
      );

      expect(
        messages.any(
          (m) =>
              m.contains('gg do publish --merge-only --continue -i TICKPB') &&
              m.contains('gg do publish --merge-only --restart -i TICKPB'),
        ),
        isTrue,
      );
    });
  });

  // ...........................................................................
  group('DoPublishCommand per repo publish gate', () {
    late MockGgDoPublish mockGgDoPublish;
    late MockGgSystemCommit mockSystemCommit;
    late MockGgDoPush mockGgDoPush;
    late MockUnlocalizeRefs mockUnlocalizeRefs;
    late MockRestorePublishTo mockRestorePublishTo;
    late MockSortedProcessingList mockSortedProcessingList;
    late MockProcessRunner mockProcessRunner;
    late MockCanPublishCommand mockCanPublishCommand;
    late MockDidReviewCommand mockDidReviewCommand;
    late MockGetVersion mockGetVersion;
    late MockSetRefVersion mockSetRefVersion;
    late MockGetRefVersion mockGetRefVersion;
    late MockPubDevChecker mockPubDevChecker;
    late MockGgAnalyze mockGgAnalyze;

    /// Every call the ordering assertions care about, in the order it
    /// happened, as `<step>:<repo>`.
    late List<String> calls;

    String repoOf(Invocation invocation) => path.basename(
      (invocation.namedArguments[#directory] as Directory).path,
    );

    setUp(() {
      calls = [];
      mockGgDoPublish = MockGgDoPublish();
      mockSystemCommit = MockGgSystemCommit();
      mockGgDoPush = MockGgDoPush();
      mockUnlocalizeRefs = MockUnlocalizeRefs();
      mockRestorePublishTo = MockRestorePublishTo();
      mockSortedProcessingList = MockSortedProcessingList();
      mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      when(
        () => mockProcessRunner('git', [
          'push',
          'origin',
          '--delete',
          'TICKPB',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      mockCanPublishCommand = MockCanPublishCommand();
      mockDidReviewCommand = MockDidReviewCommand();
      mockGetVersion = MockGetVersion();
      mockSetRefVersion = MockSetRefVersion();
      mockGetRefVersion = MockGetRefVersion();
      mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      stubCanPublish(mockCanPublishCommand);

      when(
        () => mockRestorePublishTo.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});

      // B depends on A, so A is published first.
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (_) async => [
          for (final name in ['A', 'B'])
            Node(
              name: name,
              directory: Directory(path.join(ticketDir.path, name)),
              manifest: DartPackageManifest(pubspec: Pubspec(name)),
            ),
        ],
      );

      // Record the order of the steps around the gate.
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((i) async => calls.add('unlocalize:${repoOf(i)}'));

      mockGgAnalyze = MockGgAnalyze();
      when(
        () => mockGgAnalyze.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((i) async => calls.add('analyze:${repoOf(i)}'));

      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer((i) async {
        calls.add('commit:${repoOf(i)}');
        return const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        );
      });

      when(
        () => mockCanPublishCommand.checkRepo(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          pana: any(named: 'pana'),
        ),
      ).thenAnswer((i) async => calls.add('gate:${repoOf(i)}'));

      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((i) async => calls.add('push:${repoOf(i)}'));

      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((i) async => calls.add('publish:${repoOf(i)}'));

      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');

      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);

      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});

      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer(
        (invocation) async => PackagePublishInfo(
          packageName: invocation.namedArguments[#packageName] as String,
          waitsForPubDev: false,
        ),
      );
    });

    CommandRunner<void> buildRunner() =>
        CommandRunner<void>('test', 'do publish ticket')..addCommand(
          makePublishCommand(
            ggLog: ggLog,
            ensureInRegistry: mockEnsureInRegistry,
            ggDoPublish: mockGgDoPublish,
            systemCommit: mockSystemCommit,
            ggDoPush: mockGgDoPush,
            unlocalizeRefs: mockUnlocalizeRefs,
            restorePublishTo: mockRestorePublishTo,
            sortedProcessingList: mockSortedProcessingList,
            processRunner: mockProcessRunner.call,
            canPublishCommand: mockCanPublishCommand,
            didReviewCommand: mockDidReviewCommand,
            getVersionCommand: mockGetVersion,
            setRefVersionCommand: mockSetRefVersion,
            getRefVersionCommand: mockGetRefVersion,
            pubDevChecker: mockPubDevChecker,
            ggAnalyze: mockGgAnalyze,
          ),
        );

    test(
      'defers the check to the repos instead of running it up front',
      () async {
        await buildRunner().run(['publish', '--input', ticketDir.path]);

        verify(
          () => mockCanPublishCommand.checkTicket(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            verbose: any(named: 'verbose'),
            pana: any(named: 'pana'),
            includeCanPublish: false,
            mergeOnly: any(named: 'mergeOnly'),
          ),
        ).called(1);
        verify(
          () => mockCanPublishCommand.checkRepo(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            pana: any(named: 'pana'),
          ),
        ).called(2);
      },
    );

    group('--no-pana', () {
      /// The pana values the two halves of the gate were called with.
      List<bool?> panaOfGate() => [
        ...verify(
          () => mockCanPublishCommand.checkTicket(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            verbose: any(named: 'verbose'),
            pana: captureAny(named: 'pana'),
            includeCanPublish: any(named: 'includeCanPublish'),
            mergeOnly: any(named: 'mergeOnly'),
          ),
        ).captured.cast<bool?>(),
        ...verify(
          () => mockCanPublishCommand.checkRepo(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            pana: captureAny(named: 'pana'),
          ),
        ).captured.cast<bool?>(),
      ];

      /// The options gg_one's »do publish« was called with per repo.
      List<Map<String, dynamic>> panaOfGgDoPublish() => verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: captureAny(named: 'options'),
        ),
      ).captured.cast<Map<String, dynamic>>();

      test('turns pana off everywhere it is checked', () async {
        await buildRunner().run([
          'publish',
          '--no-pana',
          '--input',
          ticketDir.path,
        ]);

        // checkTicket once, checkRepo per repo.
        expect(panaOfGate(), [false, false, false]);
        expect(panaOfGgDoPublish().map((options) => options[gg.panaOption]), [
          false,
          false,
        ]);
      });

      test('runs pana by default', () async {
        await buildRunner().run(['publish', '--input', ticketDir.path]);

        expect(panaOfGate(), [true, true, true]);
        expect(panaOfGgDoPublish().map((options) => options[gg.panaOption]), [
          true,
          true,
        ]);
      });

      test('takes the value from the exec options', () async {
        await makePublishCommand(
          ggLog: ggLog,
          ensureInRegistry: mockEnsureInRegistry,
          ggDoPublish: mockGgDoPublish,
          systemCommit: mockSystemCommit,
          ggDoPush: mockGgDoPush,
          unlocalizeRefs: mockUnlocalizeRefs,
          restorePublishTo: mockRestorePublishTo,
          sortedProcessingList: mockSortedProcessingList,
          processRunner: mockProcessRunner.call,
          canPublishCommand: mockCanPublishCommand,
          didReviewCommand: mockDidReviewCommand,
          getVersionCommand: mockGetVersion,
          setRefVersionCommand: mockSetRefVersion,
          getRefVersionCommand: mockGetRefVersion,
          pubDevChecker: mockPubDevChecker,
          ggAnalyze: mockGgAnalyze,
        ).exec(
          directory: ticketDir,
          ggLog: ggLog,
          options: const <String, dynamic>{gg.panaOption: false},
        );

        expect(panaOfGate(), [false, false, false]);
      });
    });

    group('for hybrids and registry-less repos', () {
      /// A hybrid refreshes its dependencies through the node package
      /// manager, which the surrounding fixture does not stub.
      void stubNodeRefresh() {
        for (final pm in <String>['pnpm', 'npm', 'yarn']) {
          when(
            () => mockProcessRunner(
              pm,
              any(),
              workingDirectory: any(named: 'workingDirectory'),
              environment: any(named: 'environment'),
            ),
          ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
        }
      }

      /// Turns repo A into a hybrid whose npm side is at
      /// [packageJsonVersion].
      void makeAHybrid({
        required String pubspecVersion,
        required String packageJsonVersion,
      }) {
        File(path.join(ticketDir.path, 'A', 'pubspec.yaml'))
            .writeAsStringSync('name: A\nversion: $pubspecVersion\n');
        File(path.join(ticketDir.path, 'A', 'package.json')).writeAsStringSync(
          '{"name": "@org/a", "version": "$packageJsonVersion"}',
        );
        stubNodeRefresh();
      }

      /// The dependency names the run looked up while propagating versions.
      List<String> lookedUpRefs() => verify(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: captureAny(named: 'ref'),
        ),
      ).captured.cast<String>();

      test('turns pana off for a repo whose manifests drifted', () async {
        // gg_one reconciles them and then skips pana, because the reconciled
        // version has no CHANGELOG.md section. The gate runs before that, so
        // it has to reach the same conclusion itself.
        makeAHybrid(pubspecVersion: '1.0.2', packageJsonVersion: '1.0.1');

        await buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--verbose',
        ]);

        expect(
          messages.join('\n'),
          contains('A: the manifests disagree on the version'),
        );
        // A is drifted, B is not.
        final panaPerRepo = verify(
          () => mockCanPublishCommand.checkRepo(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            pana: captureAny(named: 'pana'),
          ),
        ).captured.cast<bool?>();
        expect(panaPerRepo, [false, true]);
      });

      test('registers both names of a hybrid as reference versions', () async {
        // A Dart dependent resolves »A«, an npm dependent »@org/a« — both
        // constraints have to be updated.
        makeAHybrid(pubspecVersion: '1.0.1', packageJsonVersion: '1.0.1');

        await buildRunner().run(['publish', '--input', ticketDir.path]);

        // verify() consumes the recorded calls, so capture them once.
        final refs = lookedUpRefs();
        expect(refs, contains('A'));
        expect(refs, contains('@org/a'));
      });

      test('still records a name for a repo without a registry', () async {
        // »publish_to: none« leaves no registry, but the version still has to
        // reach the dependents' constraints.
        File(path.join(ticketDir.path, 'A', 'pubspec.yaml'))
            .writeAsStringSync('name: A\nversion: 1.0.1\npublish_to: none\n');

        await buildRunner().run(['publish', '--input', ticketDir.path]);

        expect(lookedUpRefs(), contains('A'));
      });

      test('falls back to the directory name without a manifest', () async {
        File(path.join(ticketDir.path, 'A', 'pubspec.yaml')).deleteSync();

        await buildRunner().run(['publish', '--input', ticketDir.path]);

        expect(lookedUpRefs(), contains('A'));
      });

      test(
        'waits for no registry a private package does not publish to',
        () async {
          // pub.dev may well hold a package of the same name — not this one.
          File(path.join(ticketDir.path, 'A', 'pubspec.yaml'))
              .writeAsStringSync('name: A\nversion: 1.0.1\npublish_to: none\n');

          await buildRunner().run(['publish', '--input', ticketDir.path]);

          verifyNever(
            () => mockPubDevChecker.getPackagePublishInfo(packageName: 'A'),
          );
          verify(
            () => mockPubDevChecker.getPackagePublishInfo(packageName: 'B'),
          ).called(1);
        },
      );

      group('a git repo without a manifest', () {
        late Directory aDir;

        bool isA(Directory dir) => path.basename(dir.path) == 'A';

        setUp(() {
          // A becomes a Helm chart: a git repo without pubspec.yaml.
          aDir = Directory(path.join(ticketDir.path, 'A'));
          File(path.join(aDir.path, 'pubspec.yaml')).deleteSync();
          Directory(path.join(aDir.path, '.git')).createSync();
          when(
            () => mockSortedProcessingList.get(
              directory: any(named: 'directory'),
              ggLog: any(named: 'ggLog'),
            ),
          ).thenAnswer(
            (_) async => [
              Node(
                name: 'A',
                directory: aDir,
                manifest: GitOnlyPackageManifest.example(name: 'A'),
              ),
              Node(
                name: 'B',
                directory: Directory(path.join(ticketDir.path, 'B')),
                manifest: DartPackageManifest(pubspec: Pubspec('B')),
              ),
            ],
          );
          // Its version is no manifest's: asking for one fails.
          when(
            () => mockGetVersion.get(
              directory: any(named: 'directory', that: predicate(isA)),
            ),
          ).thenThrow(Exception('No pubspec.yaml in A'));
        });

        test('is published by gg_one, its refs left alone', () async {
          await buildRunner().run([
            'publish',
            '--verbose',
            '--input',
            ticketDir.path,
          ]);

          expect(calls, containsAll(['publish:A', 'publish:B']));
          expect(calls, isNot(contains('unlocalize:A')));
          verifyNever(
            () => mockRestorePublishTo.exec(
              directory: any(named: 'directory', that: predicate(isA)),
              ggLog: any(named: 'ggLog'),
            ),
          );
          expect(messages.join('\n'), isNot(contains('Failed to get version')));
          expect(
            messages,
            contains(
              '✓ A: back on TICKPB — local references '
              'restored.',
            ),
          );
        });

        test('reaches no dependent and no registry', () async {
          await buildRunner().run(['publish', '--input', ticketDir.path]);

          verifyNever(
            () => mockGetRefVersion.get(
              directory: any(named: 'directory'),
              ref: 'A',
            ),
          );
          verifyNever(
            () => mockPubDevChecker.getPackagePublishInfo(packageName: 'A'),
          );
          verifyNever(
            () => mockPubDevChecker.waitUntilVersionAvailable(
              packageName: 'A',
              version: any(named: 'version'),
              ggLog: any(named: 'ggLog'),
            ),
          );
        });

        test('names its bookkeeping commits after what changed', () async {
          await buildRunner().run(['publish', '--input', ticketDir.path]);

          final messagesOfA = verify(
            () => mockSystemCommit.commit(
              directory: any(named: 'directory', that: predicate(isA)),
              ggLog: any(named: 'ggLog'),
              message: captureAny(named: 'message'),
              paths: any(named: 'paths'),
              includeUntracked: any(named: 'includeUntracked'),
              ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
              userCommitMessage: any(named: 'userCommitMessage'),
              stateKey: any(named: 'stateKey'),
            ),
          ).captured;
          expect(messagesOfA, [
            '#gg: updated gg files',
            '#gg: updated gg files',
          ]);
        });
      });
    });

    test('checks a repo after its refs point at pub.dev and after its '
        'dependencies were published', () async {
      await buildRunner().run(['publish', '--input', ticketDir.path]);

      // Within a repo: after the refs point at the registry and the
      // dependencies are resolved, the repo is analyzed before the
      // bookkeeping commit sweeps everything up; the gate sits between the
      // force-commit and the push.
      expect(
        calls,
        containsAllInOrder([
          'unlocalize:B',
          'analyze:B',
          'commit:B',
          'gate:B',
          'push:B',
          'publish:B',
        ]),
      );

      // Across repos: A is on the registry before B is even asked. This is
      // the whole point — pana can only resolve B's constraint on A once A
      // is published.
      expect(calls.indexOf('publish:A'), lessThan(calls.indexOf('gate:B')));
    });

    test('passes a logging ggLog to the gate', () async {
      // The gate is what makes the run fail, so its detail must be visible
      // without --verbose.
      when(
        () => mockCanPublishCommand.checkRepo(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          pana: any(named: 'pana'),
        ),
      ).thenAnswer((invocation) async {
        final log = invocation.namedArguments[#ggLog] as void Function(String);
        log('gate detail');
      });

      await buildRunner().run(['publish', '--input', ticketDir.path]);

      expect(messages, contains('gate detail'));
    });

    test('marks only the rejected repo failed and leaves the earlier one '
        'published', () async {
      when(
        () => mockCanPublishCommand.checkRepo(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          pana: any(named: 'pana'),
        ),
      ).thenAnswer((i) async {
        calls.add('gate:${repoOf(i)}');
        if (repoOf(i) == 'B') {
          throw Exception('Cannot publish: B (Exception: pana failed)');
        }
      });

      await expectLater(
        () => buildRunner().run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Cannot publish: B'),
          ),
        ),
      );

      // A got all the way through; B never reached anything irreversible.
      expect(calls, contains('publish:A'));
      expect(calls, isNot(contains('push:B')));
      expect(calls, isNot(contains('publish:B')));
      verifyNever(
        () => mockEnsureInRegistry.ensure(
          directory: Directory(path.join(ticketDir.path, 'B')),
          ggLog: any(named: 'ggLog'),
        ),
      );

      // Each repo records its own outcome, so --continue resumes at B.
      String? statusOf(String repo) =>
          gg.PublishState.tryLoad(Directory(path.join(ticketDir.path, repo)))
              ?.status;
      expect(statusOf('A'), 'published');
      expect(statusOf('B'), 'failed');

      // The reason is reported where the failure is recorded.
      expect(messages.any((m) => m.contains('✗ Publishing B failed')), isTrue);
      expect(messages.any((m) => m.contains('Cannot publish: B')), isTrue);
      expect(
        messages.any((m) => m.contains('gg do publish --continue')),
        isTrue,
      );
    });

    test('a failing dependency resolution fails the repo like a rejected '
        'gate', () async {
      when(
        () => mockProcessRunner(
          'dart',
          ['pub', 'get'],
          workingDirectory: path.join(ticketDir.path, 'B'),
          environment: any(named: 'environment'),
        ),
      ).thenAnswer((_) async => ProcessResult(0, 1, '', 'version solving'));

      await expectLater(
        () => buildRunner().run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to execute dart pub get in B'),
          ),
        ),
      );

      // A got all the way through; B never reached anything irreversible.
      expect(calls, contains('publish:A'));
      expect(calls, isNot(contains('analyze:B')));
      expect(calls, isNot(contains('gate:B')));
      expect(calls, isNot(contains('push:B')));
      expect(calls, isNot(contains('publish:B')));
    });

    test('resolves the dependencies and upgrades none', () async {
      await buildRunner().run(['publish', '--input', ticketDir.path]);

      // Before the publish and in the workspace restore after it, per repo.
      for (final repo in ['A', 'B']) {
        verify(
          () => mockProcessRunner(
            'dart',
            ['pub', 'get'],
            workingDirectory: path.join(ticketDir.path, repo),
            environment: any(named: 'environment'),
          ),
        ).called(2);
      }
      verifyNever(
        () => mockProcessRunner(
          'dart',
          any(that: contains('upgrade')),
          workingDirectory: any(named: 'workingDirectory'),
          environment: any(named: 'environment'),
        ),
      );
    });

    test('tells gg_one not to upgrade', () async {
      // A publish resolves, it does not upgrade — gg_one's own publish must
      // not upgrade either.
      await buildRunner().run(['publish', '--input', ticketDir.path]);

      verify(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: false,
          options: any(named: 'options'),
        ),
      ).called(2);
    });

    test('a failing analysis fails the repo like a rejected gate', () async {
      when(
        () => mockGgAnalyze.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((i) async {
        calls.add('analyze:${repoOf(i)}');
        if (repoOf(i) == 'B') {
          throw Exception('Analyze failed.');
        }
      });

      await expectLater(
        () => buildRunner().run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Analyze failed.'),
          ),
        ),
      );

      expect(calls, contains('publish:A'));
      expect(calls, isNot(contains('gate:B')));
      expect(calls, isNot(contains('push:B')));
      expect(calls, isNot(contains('publish:B')));
    });

    group('on --continue', () {
      /// Marks the run as resumable and gives repo [name] gg_one step
      /// progress, as a repo that failed mid-publish would have.
      void writeProgress({required String repoWithSteps}) {
        File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
            .writeAsStringSync(
              jsonEncode({
                'version_increment': 'patch',
                'merge_message': 'test merge',
                'repos': {
                  'B': {'status': 'failed'},
                },
              }),
            );
        Directory(path.join(ticketDir.path, repoWithSteps, '.gg'))
            .createSync(recursive: true);
        File(path.join(ticketDir.path, repoWithSteps, '.gg', 'gg-publish.json'))
            .writeAsStringSync(
              jsonEncode({
                'version_increment': 'patch',
                'merge_message': 'test merge',
                'done_steps': ['prepare_version'],
              }),
            );
      }

      test(
        'skips the gate for a repo that already made publish progress',
        () async {
          writeProgress(repoWithSteps: 'B');

          await buildRunner().run([
            'publish',
            '--input',
            ticketDir.path,
            '--continue',
          ]);

          // B is past the point where the gate could still say anything
          // useful — its version is bumped already.
          expect(calls, contains('gate:A'));
          expect(calls, isNot(contains('gate:B')));
          expect(calls, contains('publish:B'));

          // The same holds for the analysis: it must not touch a
          // mid-publish state.
          expect(calls, contains('analyze:A'));
          expect(calls, isNot(contains('analyze:B')));

          // The Dart refresh of _changeRefsToPubDev runs for both repos;
          // the workspace restore after each publish adds one more.
          for (final repo in ['A', 'B']) {
            verify(
              () => mockProcessRunner(
                'dart',
                ['pub', 'get'],
                workingDirectory: path.join(ticketDir.path, repo),
                environment: any(named: 'environment'),
              ),
            ).called(2);
          }
        },
      );

      test('re-checks a repo that made no publish progress', () async {
        File(path.join(ticketDir.path, '.gg', 'gg-publish.json'))
            .writeAsStringSync(
              jsonEncode({
                'version_increment': 'patch',
                'merge_message': 'test merge',
                'repos': {
                  'A': {'status': 'published'},
                },
              }),
            );

        await buildRunner().run([
          'publish',
          '--input',
          ticketDir.path,
          '--continue',
        ]);

        // Re-validating on resume is the point: B is checked again.
        expect(calls, contains('gate:B'));
      });
    });

    test('constructs its analysis by default', () {
      // makePublishCommand always injects a mock for it, so the default
      // construction is exercised here.
      expect(DoPublishCommand(ggLog: ggLog), isNotNull);
    });
  });

  // ...........................................................................
  // Repos that do not depend on each other need nothing from one another, so
  // they can be published at the same time: as many as GG_PARALLEL allows.
  // The repos of the ticket form levels — a repo is one level above the
  // repos it depends on — and a level starts when the one before is through.
  group('DoPublishCommand with several repos of a level', () {
    /// What happened, in the order it happened.
    final events = <String>[];

    /// The settle delays the run asked for.
    final delays = <Duration>[];

    /// What gg_one's publish of a repo does in the test at hand. It gets the
    /// options the command handed over.
    late Future<void> Function(String repo, Map<String, dynamic> options)
    onPublish;

    setUp(() {
      events.clear();
      delays.clear();
    });

    /// Lets [count] repos be published at the same time, as `GG_PARALLEL`
    /// does.
    void allowParallel(int count) {
      GgPlatformDelegate.current = _Parallel('$count');
    }

    /// The recorded status of [repo]: the marker a `--continue` reads.
    String? statusOf(String repo) => loadTicketRepoPublishFiles(
      repoDir: Directory(path.join(ticketDir.path, repo)),
      ticketDir: ticketDir,
    ).state.status;

    /// A `gg do publish` over [repos] — name → the repos it depends on, in
    /// dependency order. Everything around gg_one's publish succeeds; that
    /// one does what [onPublish] says.
    CommandRunner<void> publishRunner(
      Map<String, List<String>> repos, {
      MockGgAnalyze? ggAnalyze,
      NpmPrepublish? npmPrepublish,
      ProcessRunner? processRunner,
      PublishSkipCheck? publishSkipCheck,
      GetRefVersion? getRefVersion,
      SetRefVersion? setRefVersion,
    }) {
      final nodes = <Node>[
        for (final MapEntry(key: name, value: dependencies) in repos.entries)
          Node(
            name: name,
            directory: Directory(path.join(ticketDir.path, name)),
            manifest: DartPackageManifest(
              pubspec: Pubspec(
                name,
                dependencies: <String, Dependency>{
                  for (final dependency in dependencies)
                    dependency: HostedDependency(
                      version: VersionConstraint.parse('^1.0.0'),
                    ),
                },
              ),
            ),
          ),
      ];
      for (final node in nodes) {
        final pubspec = File(path.join(node.directory.path, 'pubspec.yaml'));
        if (!pubspec.existsSync()) {
          pubspec
            ..createSync(recursive: true)
            ..writeAsStringSync('name: ${node.name}\n');
        }
      }

      final mockGgDoPublish = MockGgDoPublish();
      final mockSystemCommit = MockGgSystemCommit();
      final mockGgDoPush = MockGgDoPush();
      final mockUnlocalizeRefs = MockUnlocalizeRefs();
      final mockLocalizeRefs = MockLocalizeRefs();
      final mockSortedProcessingList = MockSortedProcessingList();
      final mockProcessRunner = MockProcessRunner();
      _stubPubGet(mockProcessRunner);
      _stubRepoSnapshot(mockProcessRunner);
      final mockCanPublishCommand = MockCanPublishCommand();
      final mockDidReviewCommand = MockDidReviewCommand();
      final mockGetVersion = MockGetVersion();
      final mockSetRefVersion = MockSetRefVersion();
      final mockGetRefVersion = MockGetRefVersion();
      final mockPubDevChecker = MockPubDevChecker();

      when(
        () => mockLocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockDidReviewCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      stubCanPublish(mockCanPublishCommand);
      when(
        () => mockSortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => nodes);
      when(
        () => mockUnlocalizeRefs.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockSystemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenAnswer(
        (_) async => const gg.GgSystemCommitResult(
          userCommitCreated: false,
          systemCommitCreated: true,
          ggOwnedPaths: ['pubspec.yaml'],
          foreignPaths: [],
        ),
      );
      when(
        () => mockGgDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockGgDoPublish.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          deleteFeatureBranch: any(named: 'deleteFeatureBranch'),
          verbose: any(named: 'verbose'),
          versionIncrement: any(named: 'versionIncrement'),
          channel: any(named: 'channel'),
          askBeforePublishing: any(named: 'askBeforePublishing'),
          resume: any(named: 'resume'),
          pr: any(named: 'pr'),
          mergeOnly: any(named: 'mergeOnly'),
          force: any(named: 'force'),
          upgrade: any(named: 'upgrade'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((invocation) {
        final dir = invocation.namedArguments[#directory] as Directory;
        return onPublish(
          path.basename(dir.path),
          invocation.namedArguments[#options] as Map<String, dynamic>,
        );
      });
      when(() => mockGetVersion.get(directory: any(named: 'directory')))
          .thenAnswer((_) async => '1.0.0');
      when(
        () => mockGetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => mockSetRefVersion.get(
          directory: any(named: 'directory'),
          ref: any(named: 'ref'),
          version: any(named: 'version'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => mockPubDevChecker.getPackagePublishInfo(
          packageName: any(named: 'packageName'),
        ),
      ).thenAnswer(
        (invocation) async => PackagePublishInfo(
          packageName: invocation.namedArguments[#packageName] as String,
          waitsForPubDev: true,
        ),
      );
      when(
        () => mockPubDevChecker.waitUntilVersionAvailable(
          packageName: any(named: 'packageName'),
          version: any(named: 'version'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) async {
        events.add('visible ${invocation.namedArguments[#packageName]}');
      });

      return CommandRunner<void>('test', 'do publish ticket')..addCommand(
        makePublishCommand(
          ggLog: ggLog,
          ensureInRegistry: mockEnsureInRegistry,
          ggDoPublish: mockGgDoPublish,
          systemCommit: mockSystemCommit,
          ggDoPush: mockGgDoPush,
          unlocalizeRefs: mockUnlocalizeRefs,
          localizeRefs: mockLocalizeRefs,
          sortedProcessingList: mockSortedProcessingList,
          processRunner: processRunner ?? mockProcessRunner.call,
          publishSkipCheck: publishSkipCheck,
          canPublishCommand: mockCanPublishCommand,
          didReviewCommand: mockDidReviewCommand,
          getVersionCommand: mockGetVersion,
          setRefVersionCommand: setRefVersion ?? mockSetRefVersion,
          getRefVersionCommand: getRefVersion ?? mockGetRefVersion,
          pubDevChecker: mockPubDevChecker,
          ggAnalyze: ggAnalyze,
          npmPrepublish: npmPrepublish,
          delay: (duration) async {
            delays.add(duration);
            events.add('settle');
          },
        ),
      );
    }

    /// A publish of gg_one that takes a moment.
    Future<void> publishSlowly(String repo, Map<String, dynamic> _) async {
      events.add('start $repo');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      events.add('end $repo');
    }

    /// The events that are about gg_one's publish.
    List<String> publishEvents() => events
        .where((e) => e.startsWith('start') || e.startsWith('end'))
        .toList();

    const noWait = Duration(seconds: 10);

    test('publishes several repos of a level at the same time by '
        'default', () async {
      // No GG_PARALLEL: the limit for releases side by side applies. It is
      // a fixed number, whatever the machine.
      GgPlatformDelegate.current = null;
      expect(gg.GgParallelism.publishes, 4);

      final bothStarted = Completer<void>();
      var started = 0;
      onPublish = (repo, _) async {
        events.add('start $repo');
        if (++started == 2) {
          bothStarted.complete();
        }
        await bothStarted.future.timeout(noWait);
        events.add('end $repo');
      };

      await publishRunner({'A': [], 'B': []})
          .run(['publish', '--input', ticketDir.path]);

      expect(publishEvents().take(2), ['start A', 'start B']);
    });

    test('publishes one repo after the other with GG_PARALLEL=1', () async {
      allowParallel(1);
      onPublish = publishSlowly;

      await publishRunner({'A': [], 'B': []})
          .run(['publish', '--input', ticketDir.path]);

      expect(publishEvents(), ['start A', 'end A', 'start B', 'end B']);

      // Nothing depends on either: no margin, and both versions are waited
      // for when everything is released.
      expect(delays, isEmpty);
      expect(events.skip(4), unorderedEquals(['visible A', 'visible B']));
    });

    test('publishes the repos of a level at the same time', () async {
      allowParallel(2);

      // Neither repo gets through its publish before the other one is
      // under way.
      final bothStarted = Completer<void>();
      var started = 0;
      onPublish = (repo, _) async {
        events.add('start $repo');
        if (++started == 2) {
          bothStarted.complete();
        }
        await bothStarted.future.timeout(noWait);
        events.add('end $repo');
      };

      await publishRunner({'A': [], 'B': []})
          .run(['publish', '--input', ticketDir.path]);

      expect(publishEvents().take(2), ['start A', 'start B']);
      expect(publishEvents().skip(2), unorderedEquals(['end A', 'end B']));

      // The output reads repo by repo all the same.
      expect(messages.where((m) => m == '\nA' || m == '\nB'), ['\nA', '\nB']);
      expect(messages, contains('\nAll repos published\n'));
    });

    test('starts a repo when the repos it depends on are through and '
        'visible', () async {
      allowParallel(3);

      // A and B are under way together; C just takes its moment.
      final bothStarted = Completer<void>();
      var started = 0;
      onPublish = (repo, options) async {
        if (repo == 'C') {
          return publishSlowly(repo, options);
        }
        events.add('start $repo');
        if (++started == 2) {
          bothStarted.complete();
        }
        await bothStarted.future.timeout(noWait);
        events.add('end $repo');
      };

      await publishRunner({
        'A': [],
        'B': [],
        'C': ['A', 'B'],
      }).run(['publish', '--input', ticketDir.path]);

      // A and B side by side, C after both.
      expect(publishEvents().take(2), ['start A', 'start B']);
      expect(publishEvents().last, 'end C');
      expect(publishEvents()[4], 'start C');

      // Before C: a margin after each repo C resolves against, then the
      // registries have to show what C resolves against. C itself is waited
      // for at the end.
      final lastEnd = [
        events.indexOf('end A'),
        events.indexOf('end B'),
      ].reduce((a, b) => a > b ? a : b);
      final beforeC = events.sublist(lastEnd + 1, events.indexOf('start C'));
      expect(beforeC.take(1), ['settle']);
      expect(
        beforeC.where((e) => e.startsWith('visible')),
        unorderedEquals(['visible A', 'visible B']),
      );
      expect(delays, [
        const Duration(seconds: 10),
        const Duration(seconds: 10),
      ]);
      expect(events.last, 'visible C');
    });

    test('starts a repo as soon as the repos it needs are through, not '
        'when its whole dependency level is', () async {
      allowParallel(3);

      // A is slow and needed by nobody before the end, B is fast, C needs
      // only B. A ends only once C started.
      final cStarted = Completer<void>();
      onPublish = (repo, options) async {
        events.add('start $repo');
        if (repo == 'A') {
          await cStarted.future.timeout(noWait);
        }
        if (repo == 'C') {
          cStarted.complete();
        }
        events.add('end $repo');
      };

      await publishRunner({
        'A': [],
        'B': [],
        'C': ['B'],
      }).run(['publish', '--input', ticketDir.path]);

      expect(
        publishEvents().indexOf('start C'),
        lessThan(publishEvents().indexOf('end A')),
      );
      // Only B's upload is resolved against during the run.
      expect(delays, [const Duration(seconds: 10)]);
      // The output still reads repo by repo.
      expect(messages.where((m) => m == '\nA' || m == '\nB' || m == '\nC'), [
        '\nA',
        '\nB',
        '\nC',
      ]);
    });

    test('tells gg_one whether the tests passed for what a repo '
        'releases, asked before the references change', () async {
      allowParallel(1);
      final npmPrepublish = MockNpmPrepublish();
      when(() => npmPrepublish.appliesTo(any())).thenAnswer(
        (invocation) =>
            path.basename(
              (invocation.positionalArguments[0] as Directory).path,
            ) !=
            'C',
      );
      when(
        () => npmPrepublish.testsPassed(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer(
        (invocation) async =>
            path.basename(
              (invocation.namedArguments[#directory] as Directory).path,
            ) ==
            'A',
      );
      final testsPassed = <String, Object?>{};
      onPublish = (repo, options) async =>
          testsPassed[repo] = options[testsPassedOption];

      await publishRunner(
        {'A': [], 'B': [], 'C': []},
        npmPrepublish: npmPrepublish,
      ).run(['publish', '--input', ticketDir.path]);

      // A passed, B did not, C publishes no npm package built by gg.
      expect(testsPassed, {'A': true, 'B': false, 'C': false});
      verifyNever(
        () => npmPrepublish.testsPassed(
          directory: any(
            named: 'directory',
            that: predicate<Directory>((d) => path.basename(d.path) == 'C'),
          ),
          ggLog: any(named: 'ggLog'),
        ),
      );
    });

    test('tells how long each repo and the whole run took', () async {
      allowParallel(1);
      onPublish = publishSlowly;

      await publishRunner({
        'A': [],
        'B': ['A'],
      }).run(['publish', '--input', ticketDir.path]);

      final summary = messages.skipWhile((m) => m != '\nTime per repo');
      expect(summary, isNotEmpty);
      expect(
        summary.skip(1).take(2),
        everyElement(
          matches(
            RegExp(
              r'^  [AB]  \d+m \d\ds  \(prepare \d+m \d\ds, '
              r'release \d+m \d\ds, restore \d+m \d\ds\)$',
            ),
          ),
        ),
      );
      expect(
        summary.skip(3).first,
        matches(RegExp(r'^  Whole run: \d+m \d\ds$')),
      );
    });

    test('lets the repos of a level finish when one of them fails, stops '
        'before the next level, and resumes what is not published', () async {
      allowParallel(2);
      const repos = {
        'A': <String>[],
        'B': <String>[],
        'C': ['A'],
      };

      // A fails while B is in the middle of its publish.
      final bStarted = Completer<void>();
      final aFailed = Completer<void>();
      onPublish = (repo, _) async {
        events.add('start $repo');
        if (repo == 'A') {
          await bStarted.future.timeout(noWait);
          aFailed.complete();
          throw Exception('Publish failed for A');
        }
        bStarted.complete();
        await aFailed.future.timeout(noWait);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        events.add('end $repo');
      };

      await expectLater(
        publishRunner(repos).run(['publish', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls('$e'),
            'message',
            contains('Publish failed for A'),
          ),
        ),
      );

      // B was not abandoned half way, C never started.
      expect(publishEvents(), ['start A', 'start B', 'end B']);
      expect(statusOf('A'), 'failed');
      expect(statusOf('B'), 'published');
      expect(statusOf('C'), isNot('published'));
      expect(messages, contains(contains('✗ Publishing A failed')));

      // The resume publishes A and, after it, C. B is done.
      events.clear();
      messages.clear();
      onPublish = publishSlowly;

      await publishRunner(repos)
          .run(['publish', '--input', ticketDir.path, '--continue']);

      expect(publishEvents(), ['start A', 'end A', 'start C', 'end C']);
      expect(messages, contains(contains('B already published')));
      expect(messages, contains('\nAll repos published\n'));
    });

    test('shows the first-publish question at once, also of a repo whose '
        'output is held back', () async {
      allowParallel(2);

      // The gate of a package that was never published asks the user to
      // publish it by hand and waits for the answer.
      final bAsked = Completer<void>();
      when(
        () => mockEnsureInRegistry.ensure(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) async {
        final dir = invocation.namedArguments[#directory] as Directory;
        final log = invocation.namedArguments[#ggLog] as GgLog;
        final repo = path.basename(dir.path);
        log('Please publish $repo by hand');
        if (repo == 'B') {
          bAsked.complete();
        }
      });

      // A is still in the middle of its publish when B asks. B's other
      // output waits for A; the question must not.
      onPublish = (repo, _) async {
        if (repo == 'A') {
          await bAsked.future.timeout(noWait);
          expect(messages, contains('Please publish B by hand'));
          expect(messages, isNot(contains('\nB')));
        }
      };

      await publishRunner({'A': [], 'B': []})
          .run(['publish', '--input', ticketDir.path]);

      expect(messages, contains('\nB'));
    });

    test('checks only as many repos at once as the machine takes heavy '
        'tasks', () async {
      // Eight processors: two heavy tasks at a time — but four releases
      // side by side, because most of a release is waiting for a remote.
      GgPlatformDelegate.current = _Machine(processors: 8);
      expect(gg.GgParallelism.heavy, 2);
      expect(gg.GgParallelism.publishes, 4);

      // The analysis of a repo is heavy. A check stays until a second repo
      // is being checked as well, and then a moment longer: a third one
      // would show up in that time.
      var checking = 0;
      var mostAtOnce = 0;
      final twoChecking = Completer<void>();
      final mockGgAnalyze = MockGgAnalyze();
      when(
        () => mockGgAnalyze.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async {
        checking++;
        if (checking > mostAtOnce) {
          mostAtOnce = checking;
        }
        if (checking == 2 && !twoChecking.isCompleted) {
          twoChecking.complete();
        }
        await twoChecking.future.timeout(noWait);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        checking--;
      });
      onPublish = publishSlowly;

      await publishRunner({
        'A': [],
        'B': [],
        'C': [],
        'D': [],
      }, ggAnalyze: mockGgAnalyze).run(['publish', '--input', ticketDir.path]);

      expect(mostAtOnce, 2);
      expect(publishEvents().where((e) => e.startsWith('end')), hasLength(4));
    });

    test('lets one upload at a time use the terminal', () async {
      allowParallel(2);

      // Both repos reach their upload at the same moment. gg_one hands the
      // upload to the function it got as an option.
      final bothStarted = Completer<void>();
      var started = 0;
      onPublish = (repo, options) async {
        if (++started == 2) {
          bothStarted.complete();
        }
        await bothStarted.future.timeout(noWait);

        final exclusively =
            options[gg.uploadExclusivelyOption] as gg.RunExclusively;
        await exclusively(() async {
          events.add('upload starts $repo');
          await Future<void>.delayed(const Duration(milliseconds: 10));
          events.add('upload ends $repo');
        });
      };

      await publishRunner({'A': [], 'B': []})
          .run(['publish', '--input', ticketDir.path]);

      // No upload starts while another one is under way.
      final uploads = events.where((e) => e.startsWith('upload')).toList();
      expect(uploads, hasLength(4));
      for (var i = 0; i < uploads.length; i += 2) {
        expect(uploads[i], startsWith('upload starts'));
        expect(uploads[i + 1], uploads[i].replaceFirst('starts', 'ends'));
      }
    });

    test('runs the checks before an npm upload side by side', () async {
      allowParallel(2);

      // Both repos run the checks gg_one does before their upload — the
      // tests and the build — through the function they got as an option.
      // Neither has to wait for the other to finish its checks.
      final bothChecking = Completer<void>();
      var checking = 0;
      onPublish = (repo, options) async {
        final inTurn = options[gg.runChecksOption] as gg.RunExclusively;
        await inTurn(() async {
          if (++checking == 2) {
            bothChecking.complete();
          }
          await bothChecking.future.timeout(noWait);
          events.add('checked $repo');
        });
      };

      await publishRunner({'A': [], 'B': []})
          .run(['publish', '--input', ticketDir.path]);

      expect(events.where((e) => e.startsWith('checked')), hasLength(2));
    });

    test('sets a new major version in the example of a repo too, and puts '
        'both manifests back when its publish fails', () async {
      registerFallbackValue(FakeNode());
      registerFallbackValue(<String, String>{});

      // B is a pub workspace: pub resolves B and its example together.
      final repoA = Directory(path.join(ticketDir.path, 'A'));
      final repoB = Directory(path.join(ticketDir.path, 'B'));
      final root = File(path.join(repoB.path, 'pubspec.yaml'));
      final example = File(path.join(repoB.path, 'example', 'pubspec.yaml'))
        ..createSync(recursive: true);
      File(path.join(repoA.path, 'pubspec.yaml'))
          .writeAsStringSync('name: A\nversion: 1.0.0\npublish_to: none\n');
      const rootBefore =
          'name: B\nversion: 1.0.0\nworkspace:\n  - example\n'
          'dependencies:\n  A: ^0.9.0\n';
      const exampleBefore =
          'name: B_example\nresolution: workspace\n'
          'dependencies:\n  A: ^0.9.0\n  B:\n    path: ..\n';
      root.writeAsStringSync(rootBefore);
      example.writeAsStringSync(exampleBefore);

      Future<ProcessResult> git(Directory dir, List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: dir.path,
        );
        expect(result.exitCode, 0, reason: 'git $args: ${result.stderr}');
        return result;
      }

      for (final dir in [repoA, repoB]) {
        final origin = Directory('${dir.path}-origin.git')..createSync();
        await git(origin, ['init', '--bare', '--initial-branch=main']);
        await git(dir, ['init', '--initial-branch=main']);
        await git(dir, ['config', 'user.email', 'test@example.com']);
        await git(dir, ['config', 'user.name', 'Test']);
        await git(dir, ['add', '.']);
        await git(dir, ['commit', '-m', 'Initial commit']);
        await git(dir, ['remote', 'add', 'origin', origin.path]);
        await git(dir, ['push', 'origin', 'main']);
        await git(dir, ['checkout', '-b', 'TICKPB']);
      }

      final skipCheck = MockPublishSkipCheck();
      when(
        () => skipCheck.get(
          repo: any(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      ).thenAnswer(
        (_) async => const PublishSkipDecision(skip: false, reason: 'changed'),
      );

      late String rootPublished;
      late String examplePublished;
      onPublish = (repo, _) async {
        if (repo == 'B') {
          rootPublished = root.readAsStringSync();
          examplePublished = example.readAsStringSync();
          await git(repoB, ['commit', '-am', 'Change references']);
          throw Exception('publish failed');
        }
      };

      await expectLater(
        publishRunner(
          {
            'A': [],
            'B': ['A'],
          },
          // Real git, but no real pub.
          processRunner:
              (
                executable,
                arguments, {
                workingDirectory,
                environment,
                runInShell = false,
              }) async => executable == 'git'
              ? Process.run(
                  executable,
                  arguments,
                  workingDirectory: workingDirectory,
                )
              : ProcessResult(0, 0, '', ''),
          publishSkipCheck: skipCheck,
          getRefVersion: GetRefVersion(ggLog: ggLog),
          setRefVersion: SetRefVersion(ggLog: ggLog),
        ).run(['publish', '--input', ticketDir.path]),
        throwsA(isA<Exception>()),
      );

      expect(rootPublished, contains('version: ^1.0.0\n'));
      expect(examplePublished, contains('version: ^1.0.0\n'));
      expect(examplePublished, contains('  B:\n    path: ..\n'));

      expect(root.readAsStringSync(), rootBefore);
      expect(example.readAsStringSync(), exampleBefore);
    });
  });
}

// .............................................................................
/// A machine on which `GG_PARALLEL` is set to [parallel].
class _Parallel extends GgPlatformDelegate {
  _Parallel(String parallel)
    : environment = {
        ...Platform.environment,
        gg.GgParallelism.environmentVariable: parallel,
      };

  @override
  final Map<String, String> environment;
}

// .............................................................................
/// A machine with [processors] on which `GG_PARALLEL` is not set.
class _Machine extends GgPlatformDelegate {
  _Machine({required this.processors})
    : environment = {...Platform.environment}
        ..remove(gg.GgParallelism.environmentVariable);

  final int processors;

  @override
  final Map<String, String> environment;

  @override
  int get numberOfProcessors => processors;
}

// Mock for ProcessRunner
class MockProcessRunner extends Mock {
  Future<ProcessResult> call(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool? runInShell,
  });
}

/// Stubs both halves of the publish gate on [mock] so they succeed: the
/// ticket wide `checkTicket` `do publish` runs up front, and the per-repo
/// `checkRepo` it runs inside `_publishRepo`. A test that is about one of
/// them overrides just that one afterwards.
void stubCanPublish(MockCanPublishCommand mock) {
  when(
    () => mock.checkTicket(
      directory: any(named: 'directory'),
      ggLog: any(named: 'ggLog'),
      verbose: any(named: 'verbose'),
      pana: any(named: 'pana'),
      includeCanPublish: any(named: 'includeCanPublish'),
      mergeOnly: any(named: 'mergeOnly'),
    ),
  ).thenAnswer((_) async {});

  when(
    () => mock.checkRepo(
      directory: any(named: 'directory'),
      ggLog: any(named: 'ggLog'),
      pana: any(named: 'pana'),
    ),
  ).thenAnswer((_) async {});

  when(
    () => mock.checkReposInTicket(
      ticketDir: any(named: 'ticketDir'),
      ggLog: any(named: 'ggLog'),
      breaking: any(named: 'breaking'),
    ),
  ).thenAnswer((_) async {});
}

/// Stubs `dart pub get` on [runner] so it succeeds for any working
/// directory.
void _stubPubGet(MockProcessRunner runner) {
  when(
    () => runner(
      'dart',
      ['pub', 'get'],
      workingDirectory: any(named: 'workingDirectory'),
      environment: any(named: 'environment'),
    ),
  ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
}

/// Stubs the git calls of the pre-publish snapshot on [runner]: constant
/// branch/HEAD, a clean working tree, an existing `main` with an unchanged
/// remote and no tags. With these values a rollback after a failure sees an
/// unchanged repo and skips it.
void _stubRepoSnapshot(MockProcessRunner runner) {
  when(
    () => runner('git', [
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer((_) async => ProcessResult(0, 0, 'TICKPB', ''));
  when(
    () => runner('git', [
      'rev-parse',
      'HEAD',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer((_) async => ProcessResult(0, 0, 'samehead', ''));
  when(
    () => runner('git', [
      'status',
      '--porcelain',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
  when(
    () => runner('git', [
      'rev-parse',
      '--verify',
      '--quiet',
      'refs/heads/main',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer((_) async => ProcessResult(0, 0, 'mainhead', ''));
  when(
    () => runner('git', [
      'ls-remote',
      'origin',
      'refs/heads/main',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer(
    (_) async => ProcessResult(0, 0, 'remotemain\trefs/heads/main', ''),
  );
  when(
    () => runner('git', [
      'ls-remote',
      'origin',
      'refs/heads/TICKPB',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer(
    (_) async => ProcessResult(0, 0, 'remotefeature\trefs/heads/TICKPB', ''),
  );
  when(
    () => runner('git', [
      'tag',
      '--list',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

  // The post-publish workspace restore: back to the feature branch, then
  // merge the released main state into it.
  when(
    () => runner('git', [
      'checkout',
      'TICKPB',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
  when(
    () => runner('git', [
      'merge',
      '-m',
      '#gg: merge the published main back into TICKPB',
      'main',
    ], workingDirectory: any(named: 'workingDirectory')),
  ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
}

/// Builds a [DoPublishCommand] whose analysis defaults to a pre-stubbed
/// mock — otherwise every test reaching `_publishRepo` would run a real
/// »dart analyze«.
///
/// The post-publish collaborators (re-localization, didPublish, ticket
/// state) default to pre-stubbed mocks as well, and [hasTerminal] defaults
/// to `false`, so runs behave headless: the cleanup offer is skipped and
/// the ticket is kept. Tests about the offer inject an adapter plus
/// `hasTerminal: () => true`.
DoPublishCommand makePublishCommand({
  required GgLog ggLog,
  bool mergeOnly = false,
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
  RepoConfigurator? doConfigurePublishCommand,
  ReadManifestVersion? readManifestVersion,
  gg.EnsurePublishConfigIgnored? ensureIgnored,
  EnsureInRegistry? ensureInRegistry,
  TicketState? ticketState,
  gg.InteractAdapter? interactAdapter,
  gg.HasTerminal? hasTerminal,
  DefaultBranch? defaultBranch,
  Future<void> Function(Duration duration)? delay,
  ReadSettings? readSettings,
  TicketLocalizer? ticketLocalizer,
  DoReviewCommand? doReviewCommand,
  AddReposBetween? addReposBetween,
  NpmPrepublish? npmPrepublish,
}) {
  // The repositories of these tests are plain folders, so the real
  // `DefaultBranch` would find no branch at all. Unless a test brings its
  // own resolver, the default branch is `main` — the value the git stubs
  // of `_stubRepoSnapshot` are written for.
  defaultBranch ??= stubDefaultBranch('main');
  // Unless a test cares about the settle delay itself, it must not actually
  // sleep 10s per published repo — that would make every test using this
  // helper needlessly slow.
  delay ??= (_) async {};
  // The planner asks every question again now — a recorded answer is a
  // pre-selected default, not a reason to skip. These tests drive the flow,
  // not the prompts, so they run headless unless a test says otherwise: the
  // recorded answers are then used as they are.
  hasTerminal ??= () => false;
  // The planner asks every publishing repo now, so an interactive run would
  // open a real prompt in the test process. A test that cares about the
  // questions passes its own configurator (and verifies against it); every
  // other one gets this deterministic stand-in.
  if (doConfigurePublishCommand == null) {
    final mock = MockConfigurePublishCommand();
    when(
      () => mock.configureRepo(
        repoDir: any(named: 'repoDir'),
        seedMessage: any(named: 'seedMessage'),
        mergeOnly: any(named: 'mergeOnly'),
      ),
    ).thenAnswer(
      (_) async => RepoPublishPlan(
        config: gg.RepoPublishConfig(
          versionIncrement: VersionIncrement.patch,
          mergeMessage: 'test merge',
        ),
        baseline: Version(1, 0, 0),
      ),
    );
    doConfigurePublishCommand = mock;
  }
  if (ggAnalyze == null) {
    final mock = MockGgAnalyze();
    when(
      () => mock.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async {});
    ggAnalyze = mock;
  }
  if (localizeRefs == null) {
    final mock = MockLocalizeRefs();
    when(
      () => mock.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async {});
    localizeRefs = mock;
  }
  if (ticketState == null) {
    final mock = MockTicketState();
    when(
      () => mock.writeSuccess(
        ticketDir: any(named: 'ticketDir'),
        subs: any(named: 'subs'),
        key: any(named: 'key'),
        ignoreUnstaged: any(named: 'ignoreUnstaged'),
      ),
    ).thenAnswer((_) async {});
    ticketState = mock;
  }
  // No test asks a registry for real. The planner looks up the version a
  // repo last published to predict the next one; the real lookup goes to
  // pub.dev, or starts `npm view` for a TypeScript package — that one test
  // took 29 of its 30 seconds, and failed whenever the machine was busy.
  // The stand-in fails the way the lookup fails for a package no registry
  // knows — the made-up packages of these tests — and the planner then
  // predicts nothing.
  if (publishedVersion == null) {
    final mock = MockPublishedVersion();
    when(
      () => mock.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenThrow(Exception('Failed to read the registry.'));
    publishedVersion = mock;
  }
  // Tests drive the cleanup offer directly — unlike the real `~/.gg_rc`
  // default, which skips it — so the question keeps being asked unless a
  // test injects its own settings to prove the `askTicketCleanup` config.
  readSettings ??= ({required GgLog ggLog}) => const GgRc(
    values: {
      'do': {
        'publish': {'askTicketCleanup': true},
      },
    },
  );
  return DoPublishCommand(
    ggLog: ggLog,
    mergeOnly: mergeOnly,
    systemCommit: systemCommit,
    ggAnalyze: ggAnalyze,
    unlocalizeRefs: unlocalizeRefs,
    localizeRefs: localizeRefs,
    restorePublishTo: restorePublishTo,
    ggDoPush: ggDoPush,
    ggDoPublish: ggDoPublish,
    sortedProcessingList: sortedProcessingList,
    processRunner: processRunner,
    canPublishCommand: canPublishCommand,
    didReviewCommand: didReviewCommand,
    getVersionCommand: getVersionCommand,
    setRefVersionCommand: setRefVersionCommand,
    getRefVersionCommand: getRefVersionCommand,
    pubDevChecker: pubDevChecker,
    npmChecker: npmChecker,
    publishSkipCheck: publishSkipCheck,
    publishedVersion: publishedVersion,
    publishPlanner: StubPlanner(
      doConfigurePublishCommand,
      ggLog: ggLog,
      publishSkipCheck: publishSkipCheck,
      publishedVersion: publishedVersion,
      readManifestVersion: readManifestVersion,
      hasTerminal: hasTerminal,
    ),
    ensureIgnored: ensureIgnored,
    ensureInRegistry: ensureInRegistry,
    ticketState: ticketState,
    interactAdapter: interactAdapter ?? MockInteractAdapter(),
    hasTerminal: hasTerminal,
    defaultBranch: defaultBranch,
    gitRetry: GitRetry.example,
    delay: delay,
    readSettings: readSettings,
    ticketLocalizer: ticketLocalizer,
    doReviewCommand: doReviewCommand,
    addReposBetween: addReposBetween,
    npmPrepublish: npmPrepublish,
  );
}

/// A [DefaultBranch] stand-in that answers [name] for every repository —
/// an empty name meaning »this repository has no default branch«.
MockDefaultBranch stubDefaultBranch(String name) {
  final mock = MockDefaultBranch();
  when(
    () => mock.get(
      directory: any(named: 'directory'),
      ggLog: any(named: 'ggLog'),
    ),
  ).thenAnswer((_) async => name);
  return mock;
}

/// Turns [repoDir] into a git repository whose origin declares `develop` as
/// its default branch — a bare remote with `HEAD → refs/heads/develop`, no
/// `main` or `master` anywhere — checked out on the ticket branch `TICKPB`.
///
/// `git remote set-head` records the remote's choice as
/// `refs/remotes/origin/HEAD`, which is what the real [DefaultBranch] reads.
Future<void> initDevelopRepo(Directory repoDir) async {
  final originDir = Directory(path.join(repoDir.parent.path, 'A-origin.git'));
  Future<void> git(List<String> args, {Directory? dir}) async {
    final result = await Process.run(
      'git',
      args,
      workingDirectory: (dir ?? repoDir).path,
    );
    if (result.exitCode != 0) {
      throw Exception('git ${args.join(' ')} failed: ${result.stderr}');
    }
  }

  await originDir.create(recursive: true);
  await git(['init', '--bare', '--initial-branch=develop'], dir: originDir);
  await git(['init', '--initial-branch=develop']);
  await git(['config', 'user.email', 'test@example.com']);
  await git(['config', 'user.name', 'Test']);
  await git(['add', '.']);
  await git(['commit', '-m', 'Initial commit']);
  await git(['remote', 'add', 'origin', originDir.path]);
  await git(['push', '--set-upstream', 'origin', 'develop']);
  await git(['remote', 'set-head', 'origin', '--auto']);
  await git(['checkout', '-b', 'TICKPB']);
}
