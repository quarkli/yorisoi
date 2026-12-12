import 'dart:async';

enum _RequestResult { accepted, conflict, rejected }

class RealtimeResponses {
  RealtimeResponses(this._send, {this.timeout = const Duration(seconds: 10)});

  final Future<void> Function(Map<String, Object?>) _send;
  final Duration timeout;
  ({String id, Completer<void> done})? _active;
  ({String id, Completer<_RequestResult> result})? _pending;
  bool _requesting = false;
  bool _closed = false;
  int _sequence = 0;

  Future<bool> request(Map<String, Object?> response, {bool Function()? shouldSend}) async {
    if (_closed || _requesting) return false;
    _requesting = true;
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final active = _active;
        if (active != null) await active.done.future.timeout(timeout);
        if (_closed || shouldSend?.call() == false) return false;
        final id = 'yorisoi-response-${++_sequence}';
        final pending = (id: id, result: Completer<_RequestResult>());
        _pending = pending;
        await _send({
          'type': 'response.create',
          'event_id': id,
          'response': {
            ...response,
            'metadata': {
              if (response['metadata'] case final Map<String, String> metadata) ...metadata,
              'yorisoi_request': id,
            },
          },
        });
        final result = await pending.result.future.timeout(timeout);
        if (result != _RequestResult.conflict) return result == _RequestResult.accepted;
        if (attempt == 0 && _active == null) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }
      return false;
    } on TimeoutException {
      return false;
    } finally {
      _pending = null;
      _requesting = false;
    }
  }

  void created(Object? response) {
    if (_closed || response is! Map || response['id'] is! String) return;
    final id = response['id'] as String;
    if (_active?.id != id) {
      _active?.done.complete();
      _active = (id: id, done: Completer<void>());
    }
    final pending = _pending;
    final metadata = response['metadata'];
    if (pending != null && !pending.result.isCompleted &&
        metadata is Map && metadata['yorisoi_request'] == pending.id) {
      pending.result.complete(_RequestResult.accepted);
    }
  }

  void done(Object? response) {
    final active = _active;
    if (active == null || response is! Map || response['id'] != active.id) return;
    _active = null;
    active.done.complete();
  }

  void reject(Object? eventId, {required bool conflict}) {
    final pending = _pending;
    if (pending == null || pending.id != eventId || pending.result.isCompleted) return;
    pending.result.complete(conflict ? _RequestResult.conflict : _RequestResult.rejected);
  }

  void close() {
    _closed = true;
    _active?.done.complete();
    _active = null;
    final pending = _pending;
    if (pending != null && !pending.result.isCompleted) pending.result.complete(_RequestResult.rejected);
  }
}
