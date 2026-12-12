/// Host-side verification for the pure-Dart client core.
///
/// Run from the repository root with:
///   dart run test/dart/client_test.dart
/// It starts the real Node daemon, so the HTTP contract is exercised end to end
/// without Flutter or a device.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../lib/core/api.dart';
import '../../lib/core/models.dart';

int _checks = 0;

void check(bool condition, String label) {
  _checks++;
  if (!condition) throw StateError('failed: $label');
}

Future<void> checkThrows(Future<void> Function() action, String label, [int? status]) async {
  try {
    await action();
  } on OrcaApiException catch (error) {
    check(status == null || error.status == status, '$label (status ${error.status})');
    return;
  }
  throw StateError('expected OrcaApiException: $label');
}

Future<(Process, int, String)> startDaemon(Directory work) async {
  final process = await Process.start('node', ['daemon/main.ts'], environment: {
    'ORCA_HOME': '${work.path}/data',
    'PATH': Platform.environment['PATH'] ?? '/usr/local/bin:/usr/bin:/bin',
  });
  final line = await process.stdout.transform(utf8.decoder).transform(const LineSplitter()).first.timeout(const Duration(seconds: 20));
  process.stderr.drain<void>();
  final record = jsonDecode(line) as Map<String, Object?>;
  check(record['version'] == 1, 'bootstrap version');
  return (process, record['port'] as int, record['token'] as String);
}

Future<void> git(String cwd, List<String> args) async {
  final result = await Process.run('git', args, workingDirectory: cwd);
  if (result.exitCode != 0) throw StateError('git ${args.first} failed: ${result.stderr}');
}

Future<Directory> makeRepo(Directory work) async {
  final repo = Directory('${work.path}/repo')..createSync();
  await git(repo.path, ['init', '-b', 'main']);
  await git(repo.path, ['config', 'user.email', 'dart@example.invalid']);
  await git(repo.path, ['config', 'user.name', 'Dart Test']);
  File('${repo.path}/hello.txt').writeAsStringSync('first\n');
  await git(repo.path, ['add', '.']);
  await git(repo.path, ['commit', '-qm', 'init']);
  return repo;
}

Future<void> main() async {
  final work = Directory.systemTemp.createTempSync('orca-dart-');
  Process? daemon;
  var client = OrcaClient(port: 1, token: '0' * 64);
  try {
    final repo = await makeRepo(work);
    final (started, port, token) = await startDaemon(work);
    daemon = started;
    client = OrcaClient(port: port, token: token);

    await client.health();
    check((await client.adapters()).contains('claude'), 'adapter catalog');
    await client.createTask(id: 'dart-task', repo: repo.path, base: 'main');
    final tasks = await client.tasks();
    check(tasks.single.id == 'dart-task', 'task listing');
    check(tasks.single.branch == 'orca/dart-task', 'worktree branch');

    await checkThrows(() async {
      final bad = OrcaClient(port: port, token: 'f' * 64);
      try {
        await bad.health();
      } finally {
        bad.close();
      }
    }, 'rejects a wrong token', 401);

    final session = await client.startSession('dart-task', adapter: 'claude', mode: 'auto-edit');
    check(session.state == SessionState.queued && session.adapter == 'claude', 'session queued');
    await checkThrows(() => client.startSession('dart-task', adapter: 'codex', mode: 'yolo'), 'unsupported mode', 400);
    check((await client.admit(session.id)).state == SessionState.starting, 'admit');
    check((await client.started(session.id)).state == SessionState.running, 'started');
    check((await client.finished(session.id, 0)).state == SessionState.exited, 'finished');

    final session2 = await client.startSession('dart-task', adapter: 'gemini', mode: 'manual');
    await client.admit(session2.id);
    await client.started(session2.id);
    check((await client.interrupt(session2.id)).state == SessionState.interrupted, 'interrupt');
    final session3 = await client.startSession('dart-task', adapter: 'codex', mode: 'manual');
    check((await client.cancel(session3.id)).state == SessionState.cancelled, 'cancel');
    check((await client.sessions('dart-task')).length == 3, 'session history');

    File('${work.path}/data/worktrees/dart-task/hello.txt').writeAsStringSync('second\n');
    final diff = await client.diff('dart-task');
    check(diff.files.single.header.contains('hello.txt'), 'diff file header');
    final hunk = diff.files.single.hunks.single;
    check(hunk.lines.first.isReviewable, 'reviewable line');
    final seq = await client.comment('dart-task',
        revision: diff.revision, file: 0, hunk: 0, line: hunk.lines.length - 1, text: 'Rename this file');
    final prompt = await client.reviewPrompt('dart-task', [seq]);
    check(prompt.contains('Rename this file'), 'review prompt carries the comment');
    await checkThrows(
        () => client.comment('dart-task', revision: 'stale', file: 0, hunk: 0, line: 1, text: 'x'), 'stale revision', 409);

    final events = await client.events('dart-task');
    check(events.any((event) => event['type'] == 'review.comment'), 'events carry the comment');
    final timeline = buildChatTimeline(events);
    check(timeline.any((item) => item is ChatSystemNote && item.text.contains('Review:')), 'chat timeline folds review notes');
    check(timeline.any((item) => item is ChatSystemNote && item.text == 'Agent finished'), 'chat timeline folds session end');

    await checkThrows(() => client.diff('missing-task'), 'unknown task', 404);
    await checkThrows(() => client.reviewPrompt('dart-task', []), 'empty review selection', 400);

    print('Dart client checks passed: $_checks');
  } finally {
    client.close();
    daemon?.kill(ProcessSignal.sigterm);
    await daemon?.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
    work.deleteSync(recursive: true);
  }
}
