import 'dart:async';

import 'package:flutter/services.dart';

import 'companion_diagnostics.dart';

/// Voiceprint stage 1: measures who is speaking on the device and logs only
/// similarity scores. It never changes what the assistant does.
class VoicePrint {
  VoicePrint._();
  static const _channel = MethodChannel('yorisoi/voiceprint');
  static bool _running = false;

  static Future<void> start(String voice) async {
    try {
      final status = await _channel.invokeMethod<String>('start', {'voice': voice});
      _running = status == 'ready';
      if (status != null) CompanionDiagnostics.instance.recordStage('voiceprint_$status');
    } on MissingPluginException {
      _running = false;
    } on PlatformException {
      _running = false;
    }
  }

  static void mark(String event, Object? item) {
    if (!_running || item is! String) return;
    unawaited(_channel.invokeMethod<void>('mark', {'event': event, 'item': item})
        .catchError((Object _) {}));
  }

  /// [label] is what the turn turned out to be: `turn` for an ordinary turn, or
  /// a held turn's verdict (echo, ignore, interrupt, repeat).
  static void label(Object? item, String label) {
    if (!_running || item is! String) return;
    unawaited(() async {
      try {
        final scores = await _channel.invokeMapMethod<String, Object?>(
            'label', {'item': item, 'label': label});
        if (scores != null) {
          CompanionDiagnostics.instance.recordVoiceprint({'label': label, ...scores});
        }
      } catch (_) {
        // Measurements must never disturb the conversation.
      }
    }());
  }

  static Future<void> stop() async {
    if (!_running) return;
    _running = false;
    try {
      final stats = await _channel.invokeMapMethod<String, Object?>('stop');
      if (stats?['capture'] == 0) CompanionDiagnostics.instance.recordStage('voiceprint_no_capture');
      if (stats?['render'] == 0) CompanionDiagnostics.instance.recordStage('voiceprint_no_render');
    } catch (_) {
      // Already stopped.
    }
  }
}
