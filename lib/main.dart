// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

void main() => runApp(const OrcaApp());

class OrcaApp extends StatelessWidget {
  const OrcaApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Orca Mobile',
    theme: ThemeData(colorSchemeSeed: Colors.teal),
    home: const EngineHome(),
  );
}

class EngineHome extends StatefulWidget {
  const EngineHome({super.key});

  @override
  State<EngineHome> createState() => _EngineHomeState();
}

class _EngineHomeState extends State<EngineHome> {
  static const _engine = MethodChannel('dev.orcamobile.app/engine/v1');
  String _phase = 'idle';
  String? _error;
  bool _reading = false;
  bool _command = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_reading || !mounted) return;
    _reading = true;
    try {
      final state = await _engine.invokeMapMethod<String, Object?>('status');
      if (!mounted) return;
      final phase = state?['phase'] as String? ?? 'idle';
      setState(() {
        _phase = phase;
        _error = state?['error'] as String?;
      });
    } on PlatformException catch (e) {
      if (mounted) setState(() => _error = e.code);
    } on MissingPluginException {
      if (mounted) setState(() => _error = 'android_engine_unavailable');
    } finally {
      _reading = false;
    }
  }

  Future<void> _operate(String action) async {
    setState(() => _command = true);
    try {
      await _engine.invokeMethod<void>(action);
      await _refresh();
    } on PlatformException catch (e) {
      if (mounted) setState(() => _error = e.code);
    } on MissingPluginException {
      if (mounted) setState(() => _error = 'android_engine_unavailable');
    } finally {
      if (mounted) setState(() => _command = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = _phase == 'ready' || _phase == 'starting';
    return Scaffold(
      appBar: AppBar(title: const Text('Orca Mobile')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: ListView(
              padding: const EdgeInsets.all(24),
              shrinkWrap: true,
              children: [
                Text('本地引擎：${switch (_phase) {
                  'starting' => '正在准备',
                  'ready' => '就绪',
                  'interrupted' => '已中断',
                  'failed' => '启动失败',
                  _ => '未启动',
                }}', style: Theme.of(context).textTheme.titleLarge),
                if (_phase == 'starting') const LinearProgressIndicator(),
                if (_error != null) SelectableText(_error!),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: _command ? null : () => _operate(active ? 'stop' : 'start'),
                  child: Text(active ? '停止引擎' : '启动引擎'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
