/// Pure-Dart view state for the Flutter shell. No Flutter imports so the same
/// controller runs under `dart test` and in the app.
library;

import 'api.dart';
import 'models.dart';

enum WorkspacePhase { idle, loading, ready, failed }

final class PendingComment {
  const PendingComment(this.file, this.hunk, this.line, this.text, this.revision);

  final int file;
  final int hunk;
  final int line;
  final String text;
  final String revision;
}

final class WorkspaceState {
  const WorkspaceState({
    this.phase = WorkspacePhase.idle,
    this.tasks = const [],
    this.selected,
    this.diff,
    this.session,
    this.comments = const {},
    this.chat = const [],
    this.message,
    this.error,
  });

  final WorkspacePhase phase;
  final List<OrcaTask> tasks;
  final String? selected;
  final TaskDiff? diff;
  final AgentSession? session;
  final Map<int, PendingComment> comments;
  final List<ChatItem> chat;
  final String? message;
  final String? error;

  WorkspaceState copyWith({
    WorkspacePhase? phase,
    List<OrcaTask>? tasks,
    String? selected,
    TaskDiff? diff,
    AgentSession? session,
    Map<int, PendingComment>? comments,
    List<ChatItem>? chat,
    String? message,
    String? error,
    bool clearError = false,
  }) => WorkspaceState(
        phase: phase ?? this.phase,
        tasks: tasks ?? this.tasks,
        selected: selected ?? this.selected,
        diff: diff ?? this.diff,
        session: session ?? this.session,
        comments: comments ?? this.comments,
        chat: chat ?? this.chat,
        message: message ?? this.message,
        error: clearError ? null : (error ?? this.error),
      );
}

/// Maps transport failures to stable keys the UI renders; never leaks daemon text.
String failureKey(Object error) {
  if (error is OrcaApiException) {
    return switch (error.status) {
      400 => 'invalid_request',
      401 => 'unauthorized',
      403 => 'forbidden',
      404 => 'not_found',
      409 => 'conflict',
      413 => 'too_large',
      429 => 'busy',
      >= 500 => 'daemon_error',
      _ => 'request_failed',
    };
  }
  if (error is ArgumentError) return 'invalid_local_state';
  return 'network_error';
}

final class WorkspaceController {
  WorkspaceController(this._client);

  final OrcaClient _client;
  WorkspaceState _state = const WorkspaceState();
  void Function()? onChanged;

  WorkspaceState get state => _state;

  void _set(WorkspaceState next) {
    _state = next;
    onChanged?.call();
  }

  Future<T> _guard<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (error) {
      _set(_state.copyWith(error: failureKey(error), phase: _state.phase == WorkspacePhase.loading ? WorkspacePhase.failed : _state.phase));
      rethrow;
    }
  }

  Future<void> refresh() => _guard(() async {
        _set(_state.copyWith(phase: WorkspacePhase.loading, clearError: true));
        final tasks = await _client.tasks();
        final keep = _state.selected != null && tasks.any((task) => task.id == _state.selected) ? _state.selected : null;
        _set(_state.copyWith(
          phase: WorkspacePhase.ready,
          tasks: tasks,
          selected: keep,
          clearError: true,
        ));
        if (keep != null) await _loadTask(keep);
      });

  Future<void> select(String taskId) => _guard(() async {
        if (!_state.tasks.any((task) => task.id == taskId)) {
          throw ArgumentError.value(taskId, 'taskId', 'unknown task');
        }
        await _loadTask(taskId);
      });

  Future<void> _loadTask(String taskId) async {
    final diff = await _client.diff(taskId);
    final sessions = await _client.sessions(taskId);
    final chat = buildChatTimeline(await _client.events(taskId));
    _set(_state.copyWith(
      selected: taskId,
      diff: diff,
      session: sessions.isEmpty ? null : sessions.last,
      comments: const {},
      chat: chat,
      clearError: true,
    ));
  }

  Future<void> refreshDiff() => _guard(() async {
        final task = _requireTask();
        final diff = await _client.diff(task);
        // Comments anchored to an older revision stay visible but must be re-sent.
        _set(_state.copyWith(diff: diff));
      });

  /// Adds a comment on a rendered diff line. Returns the stored event id.
  Future<int> comment({required int file, required int hunk, required int line, required String text}) =>
      _guard(() async {
        final task = _requireTask();
        final diff = _state.diff;
        if (diff == null) throw StateError('diff not loaded');
        final target = diff.files[file].hunks[hunk].lines[line];
        if (!target.isReviewable) throw ArgumentError.value(line, 'line', 'line has no review anchor');
        final seq = await _client.comment(task,
            revision: diff.revision, file: file, hunk: hunk, line: line, text: text);
        final comments = Map<int, PendingComment>.from(_state.comments)
          ..[seq] = PendingComment(file, hunk, line, text, diff.revision);
        _set(_state.copyWith(comments: comments, clearError: true));
        return seq;
      });

  /// Sends the selected comments to the agent as one follow-up prompt.
  Future<String> sendReview() => _guard(() async {
        final task = _requireTask();
        final seqs = _state.comments.keys.toList()..sort();
        if (seqs.isEmpty) throw StateError('no comments selected');
        final prompt = await _client.reviewPrompt(task, seqs);
        _set(_state.copyWith(comments: const {}, message: 'review_sent', clearError: true));
        return prompt;
      });

  Future<void> startSession({required String adapter, required String mode}) => _guard(() async {
        final task = _requireTask();
        final current = _state.session;
        if (current != null && (current.isActive || current.state == SessionState.queued)) {
          throw StateError('a session is already pending or running');
        }
        final session = await _client.startSession(task, adapter: adapter, mode: mode);
        _set(_state.copyWith(session: session, message: 'session_queued', clearError: true));
      });

  Future<void> admitSelected() => _guard(() async {
        final session = _requireQueued();
        _set(_state.copyWith(session: await _client.admit(session.id)));
      });

  Future<void> markStarted() => _guard(() async {
        final session = _state.session;
        if (session == null) throw StateError('no session');
        _set(_state.copyWith(session: await _client.started(session.id)));
      });

  Future<void> finish(int? exitCode) => _guard(() async {
        final session = _state.session;
        if (session == null || !session.isActive) throw StateError('no active session');
        final finished = await _client.finished(session.id, exitCode);
        final chat = buildChatTimeline(await _client.events(_requireTask()));
        _set(_state.copyWith(session: finished, chat: chat));
      });

  Future<void> interrupt() => _guard(() async {
        final session = _requireActive();
        _set(_state.copyWith(session: await _client.interrupt(session.id), message: 'session_interrupted'));
      });

  Future<void> cancelQueued() => _guard(() async {
        final session = _state.session;
        if (session == null || session.state != SessionState.queued) throw StateError('session is not queued');
        _set(_state.copyWith(session: await _client.cancel(session.id), message: 'session_cancelled'));
      });

  AgentSession _requireQueued() {
    final session = _state.session;
    if (session == null || session.state != SessionState.queued) throw StateError('session is not queued');
    return session;
  }

  AgentSession _requireActive() {
    final session = _state.session;
    if (session == null || !session.isActive) throw StateError('no active session');
    return session;
  }

  String _requireTask() {
    final task = _state.selected;
    if (task == null) throw StateError('no task selected');
    return task;
  }
}
