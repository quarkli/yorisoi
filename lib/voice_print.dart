import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'companion_diagnostics.dart';

/// Voiceprint stage 1: measures who is speaking on the device and logs only
/// similarity scores. It never changes what the assistant does.
class VoicePrint {
  VoicePrint._();
  static const _channel = MethodChannel('yorisoi/voiceprint');
  static bool _running = false;
  static bool _model = false;
  static bool _share = false;
  static int _people = 0;

  /// Whether the assistant is told who is speaking: allowed in settings, with
  /// someone enrolled and the model ready.
  static bool get sharesSpeakers => hasModel && _share && _people > 0;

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
      _share = started?['share'] == true;
      _people = started?['people'] as int? ?? 0;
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

  // ---- Enrollment on this tablet (settings → 聲紋管理).

  static Future<VoicePrintPeople?> people({bool prepare = false}) async {
    try {
      final map = await _channel.invokeMapMethod<String, Object?>(prepare ? 'prepare' : 'people');
      return map == null ? null : VoicePrintPeople.fromMap(map);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> recordStart() async {
    try {
      return await _channel.invokeMethod<bool>('recordStart') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Ends one sentence: whether it was long and clear enough to count.
  static Future<({bool ok, int speechMs, int count})?> recordStop() async {
    try {
      final map = await _channel.invokeMapMethod<String, Object?>('recordStop');
      if (map == null) return null;
      return (ok: map['ok'] == true, speechMs: map['speechMs'] as int? ?? 0, count: map['count'] as int? ?? 0);
    } catch (_) {
      return null;
    }
  }

  /// Saves the readings: a new person, or with [id] more training for someone enrolled.
  static Future<bool> enrollSave(String name, String role, {String? id}) async {
    try {
      final saved = await _channel.invokeMethod<bool>(
          'enrollSave', {'name': name, 'role': role, if (id != null) 'id': id}) ?? false;
      if (saved) CompanionDiagnostics.instance.recordStage('voiceprint_enrolled');
      return saved;
    } catch (_) {
      return false;
    }
  }

  static Future<void> enrollCancel() async {
    try {
      await _channel.invokeMethod<void>('enrollCancel');
    } catch (_) {}
  }

  static Future<void> remove(String id) async {
    try {
      await _channel.invokeMethod<void>('remove', {'id': id});
      CompanionDiagnostics.instance.recordStage('voiceprint_removed');
    } catch (_) {}
  }

  /// The closest enrolled person to the turn [item] (`id`, `name`, `role`,
  /// `similarity`, `margin`, `speechMs`); null if it cannot be told in time.
  static Future<Map<String, Object?>?> identify(String item, {
    Duration timeout = const Duration(milliseconds: 400),
  }) async {
    if (!sharesSpeakers) return null;
    try {
      return await _channel.invokeMapMethod<String, Object?>('identify', {'item': item})
          .timeout(timeout, onTimeout: () => null);
    } catch (_) {
      return null;
    }
  }

  /// Whether to tell the voice assistant who is speaking.
  static Future<void> share(bool on) async {
    try {
      await _channel.invokeMethod<void>('share', {'on': on});
    } catch (_) {}
  }

  static Future<void> calibrate(bool on) async {
    try {
      await _channel.invokeMethod<void>('calibrate', {'on': on});
    } catch (_) {}
  }
}

class VoicePrintPerson {
  const VoicePrintPerson({
    required this.id, required this.name, required this.role, required this.adapted, this.trained = const [],
  });
  final String id;
  final String name;

  /// `elder` (the person this tablet is for) or `family`.
  final String role;

  /// Modes with a voiceprint for this person (`docked`, `handheld`), read aloud
  /// or learned in conversation.
  final List<String> adapted;

  /// Modes read aloud in enrollment.
  final List<String> trained;

  /// How a mode stands for this person: 已訓練, 自動適應 or 尚無.
  String modeState(String mode) =>
      trained.contains(mode) ? '已訓練' : adapted.contains(mode) ? '自動適應' : '尚無';
}

class VoicePrintPeople {
  const VoicePrintPeople({
    required this.model, required this.calibrate, required this.people, this.docked = false,
    this.share = true,
  });

  factory VoicePrintPeople.fromMap(Map<String, Object?> map) => VoicePrintPeople(
        model: map['model'] as String? ?? 'unsupported',
        calibrate: map['calibrate'] != false,
        share: map['share'] != false,
        docked: map['docked'] == true,
        people: [
          for (final item in (map['people'] as List? ?? const []).whereType<Map>())
            VoicePrintPerson(
              id: item['id'] as String,
              name: item['name'] as String,
              role: item['role'] as String,
              adapted: [...(item['adapted'] as List? ?? const []).whereType<String>()],
              trained: [...(item['trained'] as List? ?? const []).whereType<String>()],
            ),
        ],
      );

  /// `ready`, `downloading`, `missing` or `unsupported`.
  final String model;
  final bool calibrate;
  final List<VoicePrintPerson> people;

  /// Whether the voice assistant is told who is speaking.
  final bool share;

  /// Whether the tablet is on its dock now (what a reading would train).
  final bool docked;
}

/// Voices this long that match nobody, enrolled or heard earlier in the
/// conversation, are someone not enrolled. Enrolled people's short or distant
/// turns scored as low as 20-35, so shorter or closer ones stay unsure.
const unknownSpeech = 2500;
const unknownMatch = 30;
const unknownSession = 50;

/// Who said a turn, from [VoicePrint.identify]'s answer: `key` is the person's
/// id or `unknown`, `text` the note for the assistant. Null when unsure, such
/// as a short turn: the assistant keeps assuming the last speaker.
({String key, String text})? speakerNote(Map<String, Object?>? answer) {
  if (answer == null) return null;
  final similarity = answer['similarity'] as int?;
  final session = answer['session'] as int?;
  final speech = answer['speechMs'] as int? ?? 0;
  final name = answer['name'];
  // The device matched it to an enrolled person, or to someone identified
  // earlier in this conversation.
  if (answer['matched'] == true && name is String && answer['id'] is String) {
    final who = answer['role'] == 'elder'
        ? '長輩本人（登錄名稱 ${jsonEncode(name)}）'
        : '家人 ${jsonEncode(name)}';
    return (key: answer['id'] as String, text: '（系統訊息，不是使用者說的話）聲紋辨識：現在說話的是$who。');
  }
  if (similarity != null && similarity < unknownMatch && speech >= unknownSpeech &&
      (session == null || session < unknownSession)) {
    return (key: 'unknown', text: '（系統訊息，不是使用者說的話）聲紋辨識：現在說話的是未登錄的聲音，身分不明。');
  }
  return null;
}
