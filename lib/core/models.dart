/// Pure-Dart models shared by the Flutter views and the headless tests.
/// Nothing here imports Flutter, so the same code runs under `dart test`.
library;

enum DiffLineKind { add, delete, context, note }

final class DiffLine {
  const DiffLine(this.kind, this.oldLine, this.newLine, this.text);

  final DiffLineKind kind;
  final int? oldLine;
  final int? newLine;
  final String text;

  factory DiffLine.fromJson(Map<String, Object?> json) => DiffLine(
        switch (json['kind']) {
          'add' => DiffLineKind.add,
          'delete' => DiffLineKind.delete,
          'context' => DiffLineKind.context,
          _ => DiffLineKind.note,
        },
        json['old'] as int?,
        json['new'] as int?,
        json['text'] as String? ?? '',
      );

  /// Review anchors must point at a rendered line, not at a "\ No newline" note.
  bool get isReviewable => kind != DiffLineKind.note && (newLine ?? oldLine) != null;
  int get anchor => newLine ?? oldLine ?? 0;
}

final class DiffHunk {
  const DiffHunk(this.header, this.lines);

  final String header;
  final List<DiffLine> lines;

  factory DiffHunk.fromJson(Map<String, Object?> json) => DiffHunk(
        json['header'] as String? ?? '',
        [for (final line in (json['lines'] as List? ?? const [])) DiffLine.fromJson(line as Map<String, Object?>)],
      );
}

final class DiffFile {
  const DiffFile(this.header, this.hunks);

  final String header;
  final List<DiffHunk> hunks;

  factory DiffFile.fromJson(Map<String, Object?> json) => DiffFile(
        json['header'] as String? ?? '',
        [for (final hunk in (json['hunks'] as List? ?? const [])) DiffHunk.fromJson(hunk as Map<String, Object?>)],
      );

  int get additions => hunks.expand((h) => h.lines).where((l) => l.kind == DiffLineKind.add).length;
  int get deletions => hunks.expand((h) => h.lines).where((l) => l.kind == DiffLineKind.delete).length;
}

final class TaskDiff {
  const TaskDiff(this.revision, this.files, this.untracked);

  final String revision;
  final List<DiffFile> files;
  final List<String> untracked;

  factory TaskDiff.fromJson(Map<String, Object?> json) => TaskDiff(
        json['revision'] as String? ?? '',
        [for (final file in (json['files'] as List? ?? const [])) DiffFile.fromJson(file as Map<String, Object?>)],
        [for (final path in (json['untracked'] as List? ?? const [])) path as String],
      );
}

final class OrcaTask {
  const OrcaTask(this.id, this.branch, this.baseBranch);

  final String id;
  final String branch;
  final String baseBranch;

  factory OrcaTask.fromJson(Map<String, Object?> json) => OrcaTask(
        json['id'] as String? ?? '',
        json['branch'] as String? ?? '',
        json['baseBranch'] as String? ?? '',
      );
}

enum SessionState { queued, starting, running, interrupted, exited, failed, cancelled, unknown }

final class AgentSession {
  const AgentSession(this.id, this.adapter, this.mode, this.state, this.exitCode);

  final String id;
  final String adapter;
  final String mode;
  final SessionState state;
  final int? exitCode;

  bool get isActive => state == SessionState.starting || state == SessionState.running;

  factory AgentSession.fromJson(Map<String, Object?> json) => AgentSession(
        json['id'] as String? ?? '',
        json['adapter'] as String? ?? '',
        json['mode'] as String? ?? '',
        SessionState.values.firstWhere((value) => value.name == json['state'], orElse: () => SessionState.unknown),
        json['exitCode'] as int?,
      );
}

/// One entry of the Chat view. Tool traffic collapses so a long agent run stays readable.
sealed class ChatItem {
  const ChatItem();
}

final class ChatMessage extends ChatItem {
  const ChatMessage(this.fromUser, this.text);

  final bool fromUser;
  final String text;
}

final class ChatToolGroup extends ChatItem {
  const ChatToolGroup(this.calls);

  final List<String> calls;
}

final class ChatSystemNote extends ChatItem {
  const ChatSystemNote(this.text);

  final String text;
}

/// Folds an event stream into Chat items. Unknown events are kept as notes
/// instead of being dropped, so a newer daemon never blanks the timeline.
List<ChatItem> buildChatTimeline(List<Map<String, Object?>> events) {
  final items = <ChatItem>[];
  final tools = <String>[];
  void flushTools() {
    if (tools.isEmpty) return;
    items.add(ChatToolGroup(List.unmodifiable(tools)));
    tools.clear();
  }

  for (final event in events) {
    final type = event['type'];
    final data = event['data'] is Map ? Map<String, Object?>.from(event['data'] as Map) : const <String, Object?>{};
    switch (type) {
      case 'agent.message':
        flushTools();
        items.add(ChatMessage(data['fromUser'] == true, data['text'] as String? ?? ''));
      case 'agent.tool':
        tools.add(data['summary'] as String? ?? data['name'] as String? ?? 'tool');
      case 'session.queued':
        flushTools();
        items.add(ChatSystemNote('Queued ${data['adapter'] ?? 'agent'}'));
      case 'session.finished':
        flushTools();
        items.add(ChatSystemNote(data['state'] == 'exited' ? 'Agent finished' : 'Agent stopped (${data['exitCode'] ?? 'no code'})'));
      case 'review.comment':
        flushTools();
        items.add(ChatSystemNote('Review: ${data['text'] ?? ''}'));
      default:
        flushTools();
        items.add(ChatSystemNote(type?.toString() ?? 'event'));
    }
  }
  flushTools();
  return items;
}
