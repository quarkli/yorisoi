import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'companion_portal.dart';
import 'mailbox.dart';

class CompanionDiagnostics {
  CompanionDiagnostics._();
  static final instance = CompanionDiagnostics._();
  static const _storage = FlutterSecureStorage();
  static const _queueKey = 'companion.diagnostics.queue.v1';
  static const _versionKey = 'companion.diagnostics.version.v1';
  static const _exitKey = 'companion.diagnostics.lastExit.v1';
  static const _journalKey = 'companion.diagnostics.nativeSequence.v1';
  static const _anrKey = 'companion.diagnostics.lastAnrTrace.v1';
  static const _ioTimeout = Duration(seconds: 5);
  static const _exitKinds = {
    'process_crash', 'process_anr', 'process_low_memory', 'process_signaled',
  };

  final _events = <Map<String, Object?>>[];
  final _lastRecord = <String, int>{};
  Future<void> _work = Future.value();
  Timer? _timer;
  Timer? _deferredFlush;
  LiveRelay? _relay;
  bool _enabled = false;
  bool _loaded = false;
  bool _flushing = false;
  String _version = 'unknown';

  void start() {
    if (_enabled) return;
    _enabled = true;
    _enqueue(() async {
      if (_loaded) return;
      _loaded = true;
      try {
        final stored = await _read(_queueKey);
        if (stored != null) {
          _events.addAll((jsonDecode(stored) as List).whereType<Map<String, dynamic>>().take(100));
        }
      } catch (_) {
        // A damaged diagnostic queue must not block startup.
      }
      try {
        final info = await PackageInfo.fromPlatform().timeout(_ioTimeout);
        _version = '${info.version}+${info.buildNumber}';
        final previous = await _read(_versionKey);
        _append(previous == null ? 'app_started' : 'app_restarted');
        if (previous != null && previous != _version) _append('app_updated');
        await _write(_versionKey, _version);
      } catch (_) {
        _append('app_started');
      }
      await _save();
    });
    _timer = Timer.periodic(const Duration(minutes: 1), (_) => flush(_relay));
  }

  void stop() {
    _enabled = false;
    _timer?.cancel();
    _timer = null;
    _deferredFlush?.cancel();
    _deferredFlush = null;
    _relay = null;
  }

  void recordStage(String stage) => record('stage', stage: stage);

  void record(String kind, {String? voiceCode, String? stage}) {
    if (!_enabled) return;
    final time = DateTime.now().millisecondsSinceEpoch;
    final key = stage ?? voiceCode ?? kind;
    if (time - (_lastRecord[key] ?? 0) < 60000) return;
    _lastRecord[key] = time;
    _enqueue(() async {
      _append(kind, time: time, voiceCode: voiceCode, stage: stage);
      await _save();
    });
    _scheduleFlush();
  }

  /// One voice turn's speaker similarity scores (numbers only; no audio, no voiceprint).
  void recordVoiceprint(Map<String, Object?> scores) {
    if (!_enabled) return;
    final time = DateTime.now().millisecondsSinceEpoch;
    _enqueue(() async {
      final kept = _events.where((event) => event['kind'] == 'voiceprint').toList();
      if (kept.length >= 40) _events.remove(kept.first);
      _append('voiceprint', time: time, voiceprint: scores);
      await _save();
    });
    _scheduleFlush();
  }

  void _scheduleFlush() {
    if (!_enabled || _relay == null || _deferredFlush?.isActive == true) return;
    _deferredFlush = Timer(const Duration(seconds: 20), () => flush(_relay));
  }

  void flush(LiveRelay? relay) {
    if (!_enabled || relay == null) return;
    _relay = relay;
    if (_flushing) return;
    _flushing = true;
    unawaited(_flush(relay).whenComplete(() => _flushing = false));
  }

  Future<void> _flush(LiveRelay relay) async {
    _enqueue(() => _collectAndroid(relay.diagnosticStagesAvailable));
    await _work;
    if (!_enabled || _relay != relay || _events.isEmpty) return;
    final pending = _events.where((event) => event['kind'] != 'stage' || relay.diagnosticStagesAvailable);
    final batch = pending.take(20).toList();
    if (batch.isEmpty || !await relay.sendDiagnostics(batch)) return;
    final more = pending.length > batch.length;
    final ids = batch.map((event) => event['id']).toSet();
    _enqueue(() async {
      _events.removeWhere((event) => ids.contains(event['id']));
      await _save();
    });
    if (more) _scheduleFlush();
  }

  Future<void> _collectAndroid(bool stagesAvailable) async {
    final cursors = await Future.wait([
      _read(_exitKey), _read(_journalKey), _read(_anrKey),
    ]);
    final lastExit = int.tryParse(cursors[0] ?? '') ?? 0;
    final lastNative = int.tryParse(cursors[1] ?? '') ?? 0;
    final lastAnr = int.tryParse(cursors[2] ?? '') ?? 0;
    final snapshot = await CompanionPortal.channel.invokeMapMethod<String, dynamic>(
      'diagnosticSnapshot', {if (stagesAvailable) 'afterAnr': lastAnr},
    ).timeout(_ioTimeout);
    if (snapshot == null) return;
    final installedSince = snapshot['installedSince'] as int? ?? 0;
    String? versionAt(int time) => time < installedSince ? 'unknown' : null;
    var latestExit = lastExit;
    var latestNative = lastNative;
    var latestAnr = lastAnr;
    for (final entry in (snapshot['exits'] as List? ?? const []).whereType<Map>().toList().reversed) {
      final kind = entry['kind'];
      final time = entry['time'];
      if (kind is! String || !_exitKinds.contains(kind) || time is! int || time <= lastExit) continue;
      _append(kind, time: time, version: versionAt(time));
      if (time > latestExit) latestExit = time;
    }
    if (stagesAvailable) {
      for (final entry in (snapshot['events'] as List? ?? const []).whereType<Map>()) {
        final sequence = entry['sequence'];
        final stage = entry['stage'];
        final time = entry['time'];
        if (sequence is! int || sequence <= lastNative || stage is! String || time is! int || time <= 0) continue;
        _append('stage', stage: stage, time: time, version: versionAt(time));
        if (sequence > latestNative) latestNative = sequence;
      }
      final anr = snapshot['anr'];
      if (anr is Map && anr['time'] is int && (anr['time'] as int) > lastAnr && anr['stage'] is String) {
        latestAnr = anr['time'] as int;
        _append('stage', stage: anr['stage'] as String, time: latestAnr, version: versionAt(latestAnr));
      }
    }
    if (latestExit == lastExit && latestNative == lastNative && latestAnr == lastAnr) return;
    await _save();
    if (latestExit > lastExit) await _write(_exitKey, '$latestExit');
    if (latestNative > lastNative) await _write(_journalKey, '$latestNative');
    if (latestAnr > lastAnr) await _write(_anrKey, '$latestAnr');
  }

  void _append(String kind,
      {int? time, String? voiceCode, String? stage, String? version, Map<String, Object?>? voiceprint}) {
    _events.add({
      'id': newToken(16),
      'kind': kind,
      'time': time ?? DateTime.now().millisecondsSinceEpoch,
      'version': version ?? _version,
      if (voiceCode != null) 'voiceCode': voiceCode,
      if (stage != null) 'stage': stage,
      if (voiceprint != null) 'voiceprint': voiceprint,
    });
    if (_events.length > 100) _events.removeRange(0, _events.length - 100);
  }

  void _enqueue(Future<void> Function() work) {
    _work = _work.then((_) => work()).catchError((Object _) {});
  }

  Future<String?> _read(String key) => _storage.read(key: key).timeout(_ioTimeout);

  Future<void> _write(String key, String value) =>
      _storage.write(key: key, value: value).timeout(_ioTimeout);

  Future<void> _save() => _write(_queueKey, jsonEncode(_events));
}
