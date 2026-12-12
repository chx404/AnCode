/// Bridges the Android MethodChannel payload to a typed client. Pure Dart so the
/// parsing rules are testable on the host; the Flutter screen only forwards the map.
library;

import 'api.dart';

final class EngineEndpoint {
  const EngineEndpoint(this.port, this.token);

  final int port;
  final String token;

  static EngineEndpoint fromChannel(Map<String, Object?> state) {
    if (state['phase'] != 'ready') {
      throw EngineNotReady('engine_${state['phase'] ?? 'unknown'}');
    }
    final port = state['port'];
    final token = state['token'];
    if (port is! int || port < 1 || port > 65535) throw const EngineNotReady('invalid_endpoint');
    if (token is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(token)) {
      throw const EngineNotReady('invalid_endpoint');
    }
    return EngineEndpoint(port, token);
  }

  OrcaClient connect() => OrcaClient(port: port, token: token);
}

final class EngineNotReady implements Exception {
  const EngineNotReady(this.code);

  final String code;

  @override
  String toString() => 'EngineNotReady($code)';
}
