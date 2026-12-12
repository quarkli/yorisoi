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
  static const _exitKinds = {
    'process_crash', 'process_anr', 'process_low_memory', 'process_signaled',
  };

  final _events = <Map<String, Object?>>[];
  final _lastRecord = <String, int>{};
  Future<void> _work = Future.value();
  Timer? _timer;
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
        final stored = await _storage.read(key: _queueKey);
        if (stored != null) {
          _events.addAll((jsonDecode(stored) as List).whereType<Map<String, dynamic>>().take(100));
        }
      } catch (_) {
        // A damaged diagnostic queue must not block startup.
      }
      try {
        final info = await PackageInfo.fromPlatform();
        _version = '${info.version}+${info.buildNumber}';
        final previous = await _storage.read(key: _versionKey);
        _append(previous == null ? 'app_started' : 'app_restarted');
        if (previous != null && previous != _version) _append('app_updated');
        await _storage.write(key: _versionKey, value: _version);
      } catch (_) {
        _append('app_started');
      }
      var latest = 0;
      try {
        final exits = await CompanionPortal.channel.invokeListMethod<Object?>('diagnosticExitHistory');
        final last = int.tryParse(await _storage.read(key: _exitKey) ?? '') ?? 0;
        latest = last;
        for (final entry in (exits ?? const <Object?>[]).reversed) {
          if (entry is! Map) continue;
          final kind = entry['kind'];
          final time = entry['time'];
          if (kind is! String || !_exitKinds.contains(kind) || time is! int || time <= last) continue;
          _append(kind, time: time);
          if (time > latest) latest = time;
        }
      } catch (_) {
        // Exit history is optional on devices without Android support.
      }
      await _save();
      if (latest > 0) await _storage.write(key: _exitKey, value: '$latest');
    });
    _timer = Timer.periodic(const Duration(minutes: 5), (_) => flush(_relay));
  }

  void stop() {
    _enabled = false;
    _timer?.cancel();
    _timer = null;
    _relay = null;
  }

  void record(String kind, {String? voiceCode}) {
    if (!_enabled) return;
    final time = DateTime.now().millisecondsSinceEpoch;
    final key = voiceCode ?? kind;
    if (time - (_lastRecord[key] ?? 0) < 60000) return;
    _lastRecord[key] = time;
    _enqueue(() async {
      _append(kind, time: time, voiceCode: voiceCode);
      await _save();
    });
  }

  void flush(LiveRelay? relay) {
    if (!_enabled || relay == null) return;
    _relay = relay;
    if (_flushing) return;
    _flushing = true;
    unawaited(_flush(relay).whenComplete(() => _flushing = false));
  }

  Future<void> _flush(LiveRelay relay) async {
    await _work;
    if (!_enabled || _relay != relay || _events.isEmpty) return;
    final batch = _events.take(20).toList();
    if (!await relay.sendDiagnostics(batch)) return;
    final ids = batch.map((event) => event['id']).toSet();
    _enqueue(() async {
      _events.removeWhere((event) => ids.contains(event['id']));
      await _save();
    });
  }

  void _append(String kind, {int? time, String? voiceCode}) {
    _events.add({
      'id': newToken(16),
      'kind': kind,
      'time': time ?? DateTime.now().millisecondsSinceEpoch,
      'version': _version,
      if (voiceCode != null) 'voiceCode': voiceCode,
    });
    if (_events.length > 100) _events.removeRange(0, _events.length - 100);
  }

  void _enqueue(Future<void> Function() work) {
    _work = _work.then((_) => work()).catchError((Object _) {});
  }

  Future<void> _save() => _storage.write(key: _queueKey, value: jsonEncode(_events));
}
