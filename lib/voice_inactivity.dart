import 'dart:async';

class VoiceInactivity {
  VoiceInactivity({
    required this.onWarning,
    required this.onExit,
    this.idle = const Duration(minutes: 1),
    this.grace = const Duration(seconds: 10),
  });

  final void Function() onWarning;
  final void Function() onExit;
  final Duration idle;
  final Duration grace;
  Timer? _timer;
  bool warning = false;

  void listen() {
    if (warning || _timer?.isActive == true) return;
    _timer = Timer(idle, () {
      warning = true;
      _timer = Timer(grace, onExit);
      onWarning();
    });
  }

  void warningStarted() {
    if (!warning) return;
    _timer?.cancel();
    // Fall back to closing if the service never reports playback completion.
    _timer = Timer(const Duration(seconds: 20) + grace, onExit);
  }

  void warningFinished() {
    if (!warning) return;
    _timer?.cancel();
    _timer = Timer(grace, onExit);
  }

  void activity() {
    warning = false;
    _timer?.cancel();
    _timer = null;
  }
}
