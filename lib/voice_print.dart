import 'dart:async';

import 'package:flutter/services.dart';

import 'companion_diagnostics.dart';

/// Voiceprint stage 1: measures who is speaking on the device and logs only
/// similarity scores. It never changes what the assistant does.
class VoicePrint {
  VoicePrint._();
  static const _channel = MethodChannel('yorisoi/voiceprint');
  static bool _running = false;
  static bool _model = false;

  /// Whether speaker embeddings are available (not just speech detection).
  static bool get hasModel => _running && _model;

  /// Whether the device can detect speech itself while the assistant talks.
  static bool get canListen => _running;

  /// Called with `true` when local speech detection hears someone start, and
  /// `false` (with the loudest level in dBFS) when they stop.
  static void Function(bool speaking, int? db)? onSpeech;

  static Future<void> start(String voice) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'speech' || call.arguments is! Map) return;
      final arguments = call.arguments as Map;
      onSpeech?.call(arguments['state'] == 'start', arguments['db'] as int?);
    });
    try {
      final started = await _channel.invokeMapMethod<String, Object?>('start', {'voice': voice});
      _running = started?['listen'] == true;
      _model = started?['status'] == 'ready';
      if (started?['status'] case final String status) {
        CompanionDiagnostics.instance.recordStage('voiceprint_$status');
      }
    } on MissingPluginException {
      _running = false;
    } on PlatformException {
      _running = false;
    }
  }

  /// Turns local speech detection on (during playback) or off.
  static void listen(bool on) {
    if (!_running) return;
    unawaited(_channel.invokeMethod<void>('listen', {'on': on}).catchError((Object _) {}));
  }

  static void mark(String event, Object? item) {
    if (!_running || item is! String) return;
    unawaited(_channel.invokeMethod<void>('mark', {'event': event, 'item': item})
        .catchError((Object _) {}));
  }

  /// How much the voice [item] heard so far sounds like this session's earlier
  /// speakers (`user`) and like the assistant (`render`), in percent; null when
  /// too little speech was heard or there is no model.
  static Future<Map<String, Object?>?> probe(String item) async {
    if (!hasModel) return null;
    try {
      return await _channel.invokeMapMethod<String, Object?>('probe', {'item': item});
    } catch (_) {
      return null;
    }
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
