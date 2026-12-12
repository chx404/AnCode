/// Loopback client for the headless daemon. Pure Dart: no Flutter imports.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';

final class OrcaApiException implements Exception {
  const OrcaApiException(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() => 'OrcaApiException($status): $message';
}

final class OrcaClient {
  OrcaClient({required this.port, required this.token, HttpClient? http}) : _http = http ?? HttpClient() {
    if (port < 1 || port > 65535) throw ArgumentError.value(port, 'port');
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(token)) throw ArgumentError.value(token, 'token');
  }

  static const _maxBody = 8 * 1024 * 1024;
  static const _timeout = Duration(seconds: 30);

  final int port;
  final String token;
  final HttpClient _http;

  void close() => _http.close(force: true);

  Future<Object?> _call(String method, String path, [Object? body]) async {
    if (!path.startsWith('/')) throw ArgumentError.value(path, 'path');
    final split = path.indexOf('?');
    final uri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: port,
      path: '/v1${split < 0 ? path : path.substring(0, split)}',
      query: split < 0 ? null : path.substring(split + 1),
    );
    final request = await _http.openUrl(method, uri).timeout(_timeout);
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(body)));
    }
    final response = await request.close().timeout(_timeout);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(_timeout)) {
      bytes.add(chunk);
      if (bytes.length > _maxBody) throw const OrcaApiException(413, 'response too large');
    }
    final text = utf8.decode(bytes.takeBytes(), allowMalformed: true);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return text.isEmpty ? null : jsonDecode(text);
    }
    String message = 'request failed';
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map && decoded['error'] is String) message = decoded['error'] as String;
    } on FormatException {
      // Keep the generic message for non-JSON error pages.
    }
    throw OrcaApiException(response.statusCode, message);
  }

  Map<String, Object?> _map(Object? value) => value is Map ? Map<String, Object?>.from(value) : const {};

  Future<void> health() async {
    final body = _map(await _call('GET', '/health'));
    if (body['version'] != 1) throw const OrcaApiException(500, 'unsupported daemon version');
  }

  Future<List<String>> adapters() async {
    final body = _map(await _call('GET', '/adapters'));
    return [
      for (final entry in (body['adapters'] as List? ?? const []))
        if (entry is Map) entry['id'] as String? ?? '',
    ]..removeWhere((id) => id.isEmpty);
  }

  Future<List<OrcaTask>> tasks() async {
    final body = await _call('GET', '/tasks');
    return [if (body is List) for (final item in body) OrcaTask.fromJson(_map(item))];
  }

  Future<void> createTask({required String id, required String repo, required String base, bool allowDirty = false}) async {
    await _call('POST', '/tasks', {'id': id, 'repo': repo, 'base': base, if (allowDirty) 'allowDirty': true});
  }

  Future<void> deleteTask(String id) => _call('DELETE', '/tasks/$id');

  Future<TaskDiff> diff(String task) async => TaskDiff.fromJson(_map(await _call('GET', '/tasks/$task/diff')));

  /// Creates a line comment; the daemon re-checks the revision so a stale tap fails loudly.
  Future<int> comment(String task, {required String revision, required int file, required int hunk, required int line, required String text}) async {
    final body = _map(await _call('POST', '/tasks/$task/review', {
      'revision': revision, 'file': file, 'hunk': hunk, 'line': line, 'text': text,
    }));
    final seq = body['seq'];
    if (seq is! int) throw const OrcaApiException(500, 'comment was not stored');
    return seq;
  }

  Future<List<Map<String, Object?>>> events(String task, {int after = 0}) async {
    final body = await _call('GET', '/tasks/$task/events?after=$after');
    return [if (body is List) for (final event in body) _map(event)];
  }

  Future<String> reviewPrompt(String task, List<int> seqs) async {
    final body = _map(await _call('POST', '/tasks/$task/review-prompt', {'seqs': seqs}));
    return body['prompt'] as String? ?? '';
  }

  Future<AgentSession> startSession(String task, {required String adapter, required String mode}) async {
    final body = _map(await _call('POST', '/tasks/$task/sessions', {'adapter': adapter, 'mode': mode}));
    return AgentSession.fromJson(_map(body['session']));
  }

  Future<AgentSession> admit(String session) async => AgentSession.fromJson(_map(await _call('POST', '/sessions/$session/admit')));
  Future<AgentSession> started(String session) async => AgentSession.fromJson(_map(await _call('POST', '/sessions/$session/started')));
  Future<AgentSession> finished(String session, int? exitCode) async =>
      AgentSession.fromJson(_map(await _call('POST', '/sessions/$session/finished', {'exitCode': exitCode})));
  Future<AgentSession> interrupt(String session) async => AgentSession.fromJson(_map(await _call('POST', '/sessions/$session/interrupt')));
  Future<AgentSession> cancel(String session) async => AgentSession.fromJson(_map(await _call('DELETE', '/sessions/$session')));

  Future<List<AgentSession>> sessions(String task) async {
    final body = _map(await _call('GET', '/tasks/$task/sessions'));
    return [for (final item in (body['sessions'] as List? ?? const [])) AgentSession.fromJson(_map(item))];
  }
}
