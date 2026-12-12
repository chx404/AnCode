/// Host verification for the workspace controller against a real daemon.
/// Run with: scripts/test-dart.sh
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../lib/core/api.dart';
import '../../lib/core/engine_binding.dart';
import '../../lib/core/models.dart';
import '../../lib/core/workspace.dart';

int _checks = 0;

void check(bool condition, String label) {
  _checks++;
  if (!condition) throw StateError('failed: $label');
}

Future<(Process, int, String)> startDaemon(Directory work) async {
  final process = await Process.start('node', ['daemon/main.ts'], environment: {
    'ORCA_HOME': '${work.path}/data',
    'ORCA_MAX_AGENTS': '1',
    'PATH': Platform.environment['PATH'] ?? '/usr/local/bin:/usr/bin:/bin',
  });
  final line = await process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .firstWhere((line) => line.startsWith('{"version":1,'))
      .timeout(const Duration(seconds: 20));
  process.stderr.drain<void>();
  final record = jsonDecode(line) as Map<String, Object?>;
  return (process, record['port'] as int, record['token'] as String);
}

Future<void> git(String cwd, List<String> args) async {
  final result = await Process.run('git', args, workingDirectory: cwd);
  if (result.exitCode != 0) throw StateError('git ${args.first} failed: ${result.stderr}');
}

Future<void> main() async {
  final work = Directory.systemTemp.createTempSync('orca-workspace-');
  Process? daemon;
  var client = OrcaClient(port: 1, token: '0' * 64);
  try {
    final repo = Directory('${work.path}/repo')..createSync();
    await git(repo.path, ['init', '-b', 'main']);
    await git(repo.path, ['config', 'user.email', 'ws@example.invalid']);
    await git(repo.path, ['config', 'user.name', 'WS']);
    File('${repo.path}/app.txt').writeAsStringSync('alpha\n');
    await git(repo.path, ['add', '.']);
    await git(repo.path, ['commit', '-qm', 'init']);

    final (started, port, token) = await startDaemon(work);
    daemon = started;
    client = OrcaClient(port: port, token: token);
    final controller = WorkspaceController(client);
    var changes = 0;
    controller.onChanged = () => changes++;

    await controller.refresh();
    check(controller.state.phase == WorkspacePhase.ready, 'idle workspace is ready');
    check(controller.state.tasks.isEmpty, 'no tasks yet');
    await client.createTask(id: 'ws-task', repo: repo.path, base: 'main');
    await controller.refresh();
    check(controller.state.tasks.single.id == 'ws-task', 'tasks listed');
    check(controller.state.error == null, 'no error after refresh');

    await controller.select('ws-task');
    check(controller.state.selected == 'ws-task' && controller.state.diff != null, 'task loaded');
    check(changes >= 3, 'listener fired for each transition');

    File('${work.path}/data/worktrees/ws-task/app.txt').writeAsStringSync('alpha\nbeta\n');
    await controller.refreshDiff();
    final diff = controller.state.diff!;
    check(diff.files.single.additions == 1, 'diff sees the new line');
    final addIndex = diff.files.single.hunks.single.lines.indexWhere((line) => line.kind == DiffLineKind.add);
    final seq = await controller.comment(file: 0, hunk: 0, line: addIndex, text: 'Guard the beta path');
    check(controller.state.comments.keys.single == seq, 'comment tracked');
    // Context lines stay commentable (reviewers often anchor on them); only
    // "\ No newline" notes are rejected, which is checked on the model itself.
    check(const DiffLine(DiffLineKind.note, null, null, r'\ No newline').isReviewable == false,
        'note lines are not reviewable');
    final contextSeq = await controller.comment(file: 0, hunk: 0, line: 0, text: 'context note');
    check(controller.state.comments[contextSeq]?.text == 'context note', 'context line comment stored');

    final prompt = await controller.sendReview();
    check(prompt.contains('Guard the beta path') && prompt.contains('context note'), 'review prompt built');
    check(controller.state.comments.isEmpty, 'comments cleared after send');
    check(contextSeq > seq, 'comment ids increase');

    await controller.startSession(adapter: 'claude', mode: 'manual');
    check(controller.state.session!.state == SessionState.queued, 'session queued');
    var secondRejected = false;
    try {
      await controller.startSession(adapter: 'claude', mode: 'manual');
    } on StateError {
      secondRejected = true;
    }
    check(secondRejected, 'second session rejected locally while one is pending');

    await controller.admitSelected();
    check(controller.state.session!.state == SessionState.starting, 'admitted');
    await controller.markStarted();
    check(controller.state.session!.state == SessionState.running, 'running');
    await controller.interrupt();
    check(controller.state.session!.state == SessionState.interrupted, 'interrupted');
    var finishRejected = false;
    try {
      await controller.finish(0);
    } on StateError {
      finishRejected = true;
    }
    check(finishRejected, 'cannot finish an interrupted session');

    await controller.startSession(adapter: 'codex', mode: 'manual');
    await controller.cancelQueued();
    check(controller.state.session!.state == SessionState.cancelled, 'queued session cancelled');

    var missing = false;
    try {
      await controller.select('ghost');
    } on ArgumentError {
      missing = true;
    }
    check(missing, 'unknown task rejected locally');

    final dead = OrcaClient(port: port, token: 'f' * 64);
    final observing = WorkspaceController(dead);
    var unauthorized = false;
    try {
      await observing.refresh();
    } catch (_) {
      unauthorized = observing.state.error == 'unauthorized';
    }
    dead.close();
    check(unauthorized, '401 maps to unauthorized');

    check(failureKey(const OrcaApiException(429, 'x')) == 'busy', '429 maps to busy');
    check(failureKey(const OrcaApiException(503, 'x')) == 'daemon_error', '5xx maps to daemon_error');
    check(failureKey(const SocketException('down')) == 'network_error', 'socket maps to network_error');

    final endpoint = EngineEndpoint.fromChannel({'phase': 'ready', 'port': port, 'token': token});
    check(endpoint.port == port, 'endpoint parses the channel payload');
    final bound = endpoint.connect();
    await bound.health();
    bound.close();
    for (final bad in <Map<String, Object?>>[
      {'phase': 'starting'},
      {'phase': 'ready', 'port': 0, 'token': token},
      {'phase': 'ready', 'port': port, 'token': 'not-a-token'},
      {'phase': 'ready', 'port': 'x', 'token': token},
    ]) {
      var thrown = '';
      try {
        EngineEndpoint.fromChannel(bad);
      } on EngineNotReady catch (error) {
        thrown = error.code;
      }
      check(thrown.startsWith('engine_') || thrown == 'invalid_endpoint', 'rejects $bad');
    }
    print('Workspace controller checks passed: $_checks');
  } finally {
    client.close();
    daemon?.kill(ProcessSignal.sigterm);
    await daemon?.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
    work.deleteSync(recursive: true);
  }
}
