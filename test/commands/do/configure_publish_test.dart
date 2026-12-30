// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:args/command_runner.dart';
// ignore: lines_longer_than_80_chars
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_multi_do_publish/src/commands/do/configure_publish.dart';
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_publish/gg_publish.dart';
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:pub_semver/pub_semver.dart';
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:test/test.dart';

class MockSortedProcessingList extends Mock implements SortedProcessingList {}

class FakeDirectory extends Fake implements Directory {}

class FakeNode extends Fake implements Node {}

/// Fallback for the `ggLog` argument matcher of [MockPublishedVersion].
void _fallbackGgLog(String msg) {}

/// Deterministic [gg.InteractAdapter] returning queued indices and capturing
/// the option lists it is shown (to assert the version previews).
class _StubAdapter implements gg.InteractAdapter {
  _StubAdapter(this._indices);
  final List<int> _indices;
  int _call = 0;
  final List<List<String>> capturedOptions = [];

  @override
  Future<int> choose({
    required String message,
    required List<String> options,
    int initialIndex = 0,
  }) async {
    capturedOptions.add(options);
    final index = _indices[_call % _indices.length];
    _call++;
    return index;
  }
}

void main() {
  late Directory tempDir;
  late Directory ticketsDir;
  late Directory ticketDir;
  final messages = <String>[];
  final capturedInitials = <String>[];

  setUpAll(() {
    registerFallbackValue(FakeDirectory());
    registerFallbackValue(FakeNode());
    registerFallbackValue(<String, String>{});
    registerFallbackValue(_fallbackGgLog);
  });

  void ggLog(String msg) => messages.add(rmControls(msg));

  setUp(() {
    messages.clear();
    capturedInitials.clear();
    tempDir = Directory.systemTemp.createTempSync('configure_publish_test_');
    ticketsDir = Directory(path.join(tempDir.path, 'tickets'))..createSync();
    ticketDir = Directory(path.join(ticketsDir.path, 'TICKPB'))..createSync();
    Directory(path.join(ticketDir.path, 'A')).createSync();
    Directory(path.join(ticketDir.path, 'B')).createSync();
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Directory repoDir(String name) =>
      Directory(path.join(ticketDir.path, name))..createSync(recursive: true);

  Node node(String name) => Node(
    name: name,
    directory: Directory(path.join(ticketDir.path, name)),
    manifest: DartPackageManifest(pubspec: Pubspec(name)),
  );

  DoConfigurePublishCommand makeCommand({
    required List<Node> repos,
    List<int> increments = const [0],
    String version = '1.0.0',
    bool versionThrows = false,
    _StubAdapter? adapter,
    EditMessage? editMessage,
    PublishSkipCheck? publishSkipCheck,
  }) {
    final sortedList = MockSortedProcessingList();
    when(
      () => sortedList.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async => repos);

    final publishedVersion = MockPublishedVersion();
    if (versionThrows) {
      when(
        () => publishedVersion.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenThrow(Exception('no version'));
    } else {
      when(
        () => publishedVersion.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => Version.parse(version));
    }

    return DoConfigurePublishCommand(
      ggLog: ggLog,
      sortedProcessingList: sortedList,
      publishedVersion: publishedVersion,
      versionSelector: gg.VersionSelector(
        adapter: adapter ?? _StubAdapter(increments),
      ),
      publishSkipCheck: publishSkipCheck,
      editMessage:
          editMessage ??
          (initial) async {
            capturedInitials.add(initial);
            return initial;
          },
      // No editor: the questions are asked one by one, by the stubs above.
      editText: ({required prompt, required text, required fileName}) async =>
          null,
    );
  }

  group('DoConfigurePublishCommand', () {
    test('throws when not inside a ticket folder', () async {
      // The bare constructor also exercises the real default dependencies
      // (SortedProcessingList / PublishedVersion / VersionSelector).
      final command = DoConfigurePublishCommand(ggLog: ggLog);
      await expectLater(
        () => command.configure(directory: tempDir, ggLog: ggLog),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Not inside a ticket folder'),
          ),
        ),
      );
    });

    test(
      'logs and writes an empty config when the ticket has no repos',
      () async {
        final emptyTicket = Directory(path.join(ticketsDir.path, 'EMPTY'))
          ..createSync();
        final command = makeCommand(repos: const []);

        final config = await command.configure(
          directory: emptyTicket,
          ggLog: ggLog,
        );

        expect(messages, contains('⚠️ No repos in this ticket'));
        expect(config, isEmpty);
      },
    );

    test(
      'writes per-repo increment + message using the ticket description',
      () async {
        File(path.join(ticketDir.path, ticketJsonFileName))
            .writeAsStringSync('{"description": "Ticket desc"}');
        final command = makeCommand(
          repos: [node('A'), node('B')],
          increments: [1, 0], // A -> minor, B -> patch
        );

        await command.configure(directory: ticketDir, ggLog: ggLog);

        // Each repo carries its own answers, in its own file.
        final a = gg.RepoPublishConfig.tryLoad(repoDir('A'))!;
        final b = gg.RepoPublishConfig.tryLoad(repoDir('B'))!;
        expect(a.versionIncrement, VersionIncrement.minor);
        expect(a.mergeMessage, 'Ticket desc');
        expect(b.versionIncrement, VersionIncrement.patch);
        expect(b.mergeMessage, 'Ticket desc');
        // Both repos were shown the merge-message editor with the description.
        expect(capturedInitials, ['Ticket desc', 'Ticket desc']);
      },
    );

    test('previews a git repo without a manifest from its git tags', () async {
      // helm has no manifest and no tag yet: its first release is 0.0.1.
      final helm = repoDir('helm');
      File(path.join(helm.path, 'Chart.yaml')).writeAsStringSync('name: h');
      for (final args in [
        ['init', '-q', '-b', 'main'],
        ['config', 'user.email', 'test@example.com'],
        ['config', 'user.name', 'Test'],
        ['add', '.'],
        ['commit', '-q', '-m', 'Initial commit'],
      ]) {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: helm.path,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }
      final publishes = MockPublishSkipCheck();
      when(
        () => publishes.get(
          repo: any(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      ).thenAnswer(
        (_) async => const PublishSkipDecision(skip: false, reason: 'new'),
      );
      final adapter = _StubAdapter([0]);
      final command = DoConfigurePublishCommand(
        ggLog: ggLog,
        // The real list and the real version lookup — no registry.
        publishedVersion: PublishedVersion(ggLog: ggLog),
        versionSelector: gg.VersionSelector(adapter: adapter),
        publishSkipCheck: publishes,
        editMessage: (initial) async => initial,
        editText: ({required prompt, required text, required fileName}) async =>
            null,
      );

      final config = await command.configure(
        directory: ticketDir,
        ggLog: ggLog,
      );

      expect(config.keys, ['helm']);
      expect(config['helm']!.versionIncrement, VersionIncrement.patch);
      expect(adapter.capturedOptions.single.first, contains('0.0.1'));
    });

    test('--merge-only asks for no version increment', () async {
      // A merge creates no release, so the increment prompt must not appear
      // and nothing is stored — the empty increment list would throw if the
      // selector were asked.
      final command = makeCommand(
        repos: [node('A'), node('B')],
        increments: const [],
      );

      final config = await command.configure(
        directory: ticketDir,
        ggLog: ggLog,
        mergeOnly: true,
      );

      expect(config['A']!.versionIncrement, isNull);
      expect(config['B']!.versionIncrement, isNull);
      expect(config['A']!.mergeMessage, 'Publish A');
    });

    test('the CLI offers --merge-only too', () async {
      final command = makeCommand(repos: [node('A')], increments: const []);
      final runner = CommandRunner<void>('test', 'configure publish')
        ..addCommand(command);
      await runner.run([
        'configure-publish',
        '--input',
        ticketDir.path,
        '--merge-only',
      ]);

      final cfg = gg.RepoPublishConfig.tryLoad(repoDir('A'))!;
      expect(cfg.versionIncrement, isNull);
    });

    test(
      'CLI run resolves the directory and writes no delete_ticket',
      () async {
        final command = makeCommand(
          repos: [node('A')],
          increments: [2], // major
        );
        final runner = CommandRunner<void>('test', 'configure publish')
          ..addCommand(command);
        await runner.run(['configure-publish', '--input', ticketDir.path]);

        final cfg = gg.RepoPublishConfig.tryLoad(repoDir('A'))!;
        expect(cfg.versionIncrement, VersionIncrement.major);
        // No ticket.json and an empty edit → generic non-empty fallback
        // message.
        expect(cfg.mergeMessage, 'Publish A');
        // The delete-ticket question is gone: `do publish` always trashes.
        expect(gg.PublishState.tryLoad(ticketDir)?.deleteTicket, isNull);
      },
    );

    test(
      'falls back to the ticket description when the edit is empty',
      () async {
        File(path.join(ticketDir.path, ticketJsonFileName))
            .writeAsStringSync('{"description": "Ticket desc"}');
        final command = makeCommand(
          repos: [node('A')],
          editMessage: (_) async => '   ', // user cleared the message
        );

        await command.configure(directory: ticketDir, ggLog: ggLog);

        final cfg = gg.RepoPublishConfig.tryLoad(repoDir('A'))!;
        expect(cfg.mergeMessage, 'Ticket desc');
      },
    );

    group('version preview baseline', () {
      test('uses the published version when it is readable', () async {
        final adapter = _StubAdapter([0]);
        final command = makeCommand(
          repos: [node('A')],
          version: '2.5.0',
          adapter: adapter,
        );
        await command.configure(directory: ticketDir, ggLog: ggLog);
        expect(adapter.capturedOptions.first.first, contains('2.5.0'));
      });

      test('uses the published version, not the one in the manifest', () async {
        // The feature branch lags behind the registry: main carries the
        // released version, so pubspec.yaml is stale until the next publish.
        // The preview must show what the publish will really bump from.
        File(path.join(ticketDir.path, 'A', 'pubspec.yaml'))
            .writeAsStringSync('name: a\nversion: 7.0.1\n');

        final adapter = _StubAdapter([0]);
        final command = makeCommand(
          repos: [node('A')],
          version: '7.1.2',
          adapter: adapter,
        );
        await command.configure(directory: ticketDir, ggLog: ggLog);
        expect(adapter.capturedOptions.first.first, contains('7.1.2 -> 7.1.3'));
        expect(adapter.capturedOptions.first.first, isNot(contains('7.0.1')));
      });

      test('falls back to 0.0.0 when reading the version throws', () async {
        final adapter = _StubAdapter([0]);
        final command = makeCommand(
          repos: [node('A')],
          versionThrows: true,
          adapter: adapter,
        );
        await command.configure(directory: ticketDir, ggLog: ggLog);
        expect(adapter.capturedOptions.first.first, contains('0.0.0'));
        expect(
          messages.join('\n'),
          contains('Could not determine the published version'),
        );
      });
    });

    group('merge-message default from ticket.json', () {
      test('empty default when no ticket.json file exists', () async {
        final command = makeCommand(repos: [node('A')]);
        await command.configure(directory: ticketDir, ggLog: ggLog);
        expect(capturedInitials, ['']);
      });

      test('empty default when ticket.json is not a JSON object', () async {
        File(path.join(ticketDir.path, ticketJsonFileName))
            .writeAsStringSync('[]');
        final command = makeCommand(repos: [node('A')]);
        await command.configure(directory: ticketDir, ggLog: ggLog);
        expect(capturedInitials, ['']);
      });

      test('empty default when ticket.json is malformed JSON', () async {
        // A hand-edited / truncated ticket.json must not crash
        // configure-publish.
        File(path.join(ticketDir.path, ticketJsonFileName))
            .writeAsStringSync('{"description":');
        final command = makeCommand(repos: [node('A')]);
        await command.configure(directory: ticketDir, ggLog: ggLog);
        expect(capturedInitials, ['']);
      });

      test('empty default when the description is blank', () async {
        File(path.join(ticketDir.path, ticketJsonFileName))
            .writeAsStringSync('{"description": "   "}');
        final command = makeCommand(repos: [node('A')]);
        await command.configure(directory: ticketDir, ggLog: ggLog);
        expect(capturedInitials, ['']);
      });
    });

    test('asks nothing for a repo that needs no release', () async {
      // B only sits between two changed packages: it is not released, so an
      // increment and a merge message for it would answer a question nobody
      // asks.
      final skipCheck = MockPublishSkipCheck();
      when(
        () => skipCheck.get(
          repo: any(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      ).thenAnswer((invocation) async {
        final repo = invocation.namedArguments[#repo] as Node;
        return repo.name == 'B'
            ? const PublishSkipDecision(skip: true, reason: 'Nothing changed.')
            : const PublishSkipDecision(skip: false, reason: 'changed');
      });

      final command = makeCommand(
        repos: [node('A'), node('B')],
        publishSkipCheck: skipCheck,
      );

      final config = await command.configure(
        directory: ticketDir,
        ggLog: ggLog,
        defaultMergeMessage: 'The change',
      );

      // Only A was asked; B gets a file but no answers.
      expect(config['A']!.mergeMessage, 'The change');
      expect(config['B']!.mergeMessage, isNull);
      expect(capturedInitials, ['The change']);
      expect(messages.join('\n'), contains('✓ Nothing changed.'));
    });

    test('refuses to clobber the progress of an unfinished publish', () async {
      final stateFile = gg.publishStateFile(repoDir('A'));
      await gg.PublishState(status: 'published').save(file: stateFile);

      final command = makeCommand(repos: [node('A')]);
      await expectLater(
        () => IOOverrides.runZoned(
          () => command.configure(directory: ticketDir, ggLog: ggLog),
          getCurrentDirectory: () => ticketDir.parent,
        ),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains('Unfinished publish in'),
              contains('gg do publish --continue -i TICKPB'),
            ),
          ),
        ),
      );
      // The progress markers survive untouched.
      expect(stateFile.readAsStringSync(), contains('"published"'));
    });

    test('overwrites a progress-free config file without complaint', () async {
      await gg.RepoPublishConfig(
        versionIncrement: VersionIncrement.patch,
        mergeMessage: 'old',
      ).save(file: gg.repoPublishConfigFile(repoDir('A')));

      final command = makeCommand(repos: [node('A')]);
      final config = await command.configure(
        directory: ticketDir,
        ggLog: ggLog,
        defaultMergeMessage: 'new',
      );

      expect(config['A']!.mergeMessage, 'new');
    });

    group('merge-message default from -m', () {
      test('-m seeds the prompt and is the merge message', () async {
        final command = makeCommand(repos: [node('A')]);
        await command.configure(
          directory: ticketDir,
          ggLog: ggLog,
          defaultMergeMessage: 'CLI msg',
        );
        // No ticket.json; -m pre-fills the prompt and becomes the message.
        expect(capturedInitials, ['CLI msg']);

        final cfg = gg.RepoPublishConfig.tryLoad(repoDir('A'))!;
        expect(cfg.mergeMessage, 'CLI msg');
      });

      test('-m takes precedence over the ticket description', () async {
        File(path.join(ticketDir.path, ticketJsonFileName))
            .writeAsStringSync('{"description": "Ticket desc"}');
        final command = makeCommand(repos: [node('A')]);
        await command.configure(
          directory: ticketDir,
          ggLog: ggLog,
          defaultMergeMessage: '  CLI msg  ',
        );
        // -m wins and is trimmed.
        expect(capturedInitials, ['CLI msg']);
      });

      test('a blank -m falls back to the ticket description', () async {
        File(path.join(ticketDir.path, ticketJsonFileName))
            .writeAsStringSync('{"description": "Ticket desc"}');
        final command = makeCommand(repos: [node('A')]);
        await command.configure(
          directory: ticketDir,
          ggLog: ggLog,
          defaultMergeMessage: '   ',
        );
        expect(capturedInitials, ['Ticket desc']);
      });

      test('CLI --message flows through to the merge message', () async {
        final command = makeCommand(repos: [node('A')], increments: [0]);
        final runner = CommandRunner<void>('test', 'configure publish')
          ..addCommand(command);
        await runner.run([
          'configure-publish',
          '--input',
          ticketDir.path,
          '-m',
          'CLI seed',
        ]);

        final cfg = gg.RepoPublishConfig.tryLoad(repoDir('A'))!;
        expect(cfg.mergeMessage, 'CLI seed');
      });
    });
  });
}
