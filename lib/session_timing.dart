class SessionTiming {
  SessionTiming(this.id, this.feature, this.transport);

  final String id;
  final String feature;
  String transport;

  /// The network route WebRTC chose, e.g. "srflx-relay" (local, then remote candidate type).
  String? path;
  final Stopwatch _watch = Stopwatch()..start();
  final _stages = <String, int>{};
  bool _finished = false;

  void mark(String stage) {
    if (!_finished) _stages.putIfAbsent(stage, () => _watch.elapsedMilliseconds);
  }

  Map<String, Object>? finish(String outcome) {
    if (_finished) return null;
    _finished = true;
    _watch.stop();
    return {
      'requestId': id, 'feature': feature, 'transport': transport,
      'outcome': outcome, 'elapsedMs': _watch.elapsedMilliseconds,
      'stages': Map<String, int>.of(_stages),
      if (path case final route?) 'path': route,
    };
  }
}
