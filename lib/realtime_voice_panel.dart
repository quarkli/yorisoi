import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'mailbox.dart';
import 'video_call.dart' show gatherLocalDescription;
import 'voice_assistant.dart';
import 'voice_orb.dart';

class RealtimeVoicePanel extends StatefulWidget {
  const RealtimeVoicePanel({
    super.key,
    required this.mode,
    required this.relay,
    required this.nickname,
    required this.onExit,
  });

  final VoiceAssistantMode mode;
  final LiveRelay? relay;
  final String nickname;
  final VoidCallback onExit;

  @override
  State<RealtimeVoicePanel> createState() => _RealtimeVoicePanelState();
}

class _RealtimeVoicePanelState extends State<RealtimeVoicePanel> with WidgetsBindingObserver {
  RTCPeerConnection? _peer;
  MediaStream? _microphone;
  RTCDataChannel? _channel;
  Timer? _connectTimer;
  Timer? _greetingTimer;
  Timer? _sessionTimer;
  bool _stopped = false;
  bool _speaking = false;
  bool _connected = false;
  bool _greetingPending = true;
  bool _ending = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_connect());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      _stop();
      widget.onExit();
    }
  }

  Future<void> _connect() async {
    final relay = widget.relay;
    if (relay == null || !relay.realtimeVoiceAvailable) {
      _failed('語音助理暫時無法連線，請聯絡家人。');
      return;
    }
    _connectTimer = Timer(
      const Duration(seconds: 35),
      () => _failed('語音助理連線逾時，請稍後再試。'),
    );
    try {
      final microphone = await navigator.mediaDevices.getUserMedia({
        'audio': {'echoCancellation': true, 'noiseSuppression': true},
        'video': false,
      });
      if (_stopped) {
        await _disposeMicrophone(microphone);
        return;
      }
      _microphone = microphone;
      final peer = await createPeerConnection({
        'sdpSemantics': 'unified-plan',
        'iceServers': fallbackIceServers,
      });
      if (_stopped) {
        await peer.close();
        await peer.dispose();
        return;
      }
      _peer = peer;
      peer.onConnectionState = (state) {
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          _failed('語音助理連線已中斷，請稍後再試。');
        }
      };
      for (final track in microphone.getAudioTracks()) {
        // Start listening when the greeting begins so it can be interrupted.
        track.enabled = false;
        await peer.addTrack(track, microphone);
      }
      if (_stopped) return;
      final channel = await peer.createDataChannel('oai-events', RTCDataChannelInit());
      if (_stopped) {
        await channel.close();
        return;
      }
      _channel = channel;
      channel.onMessage = (message) {
        if (!message.isBinary) _onEvent(message.text);
      };
      String? greeting;
      channel.onDataChannelState = (state) {
        if (state == RTCDataChannelState.RTCDataChannelOpen && mounted && !_stopped && !_connected) {
          _connectTimer?.cancel();
          setState(() => _connected = true);
          _sessionTimer = Timer(const Duration(minutes: 3), () {
            _failed('這次語音已結束。需要時可再開啟。');
          });
          _greetingTimer = Timer(
            const Duration(seconds: 20),
            () => _failed('語音助理未能開口，請稍後再試。'),
          );
          final opening = greeting;
          final start = jsonEncode({
            'type': 'response.create',
            if (opening != null)
              'response': {
                'instructions': '請用台灣中文慢慢說出這段開場白，說完等待對方：${jsonEncode(opening)}',
              },
          });
          unawaited(channel.send(RTCDataChannelMessage(start))
              .catchError((Object _) => _failed('語音助理連線已中斷，請稍後再試。')));
        }
      };
      final offer = await peer.createOffer();
      final sdp = await gatherLocalDescription(
        peer, offer, isClosed: () => _stopped, requireRelay: false,
      );
      if (_stopped) return;
      final answer = await relay.startRealtimeVoice(widget.mode.name, sdp, nickname: widget.nickname);
      if (_stopped) return;
      if (answer == null) {
        _failed('目前無法開始語音助理，請稍後再試。');
        return;
      }
      greeting = answer.greeting;
      await peer.setRemoteDescription(RTCSessionDescription(answer.sdp, 'answer'));
      if (!_stopped) {
        await WakelockPlus.enable();
        if (_stopped) await WakelockPlus.disable();
      }
    } catch (_) {
      _failed(_microphone == null ? '請確認麥克風權限後再試。' : '語音助理暫時無法使用。');
    }
  }

  void _onEvent(String raw) {
    if (!mounted || _stopped) return;
    final Object? payload;
    try {
      payload = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (payload is! Map) return;
    switch (payload['type']) {
      case 'output_audio_buffer.started':
        if (_greetingPending) {
          _greetingTimer?.cancel();
          for (final track in _microphone?.getAudioTracks() ?? <MediaStreamTrack>[]) {
            track.enabled = true;
          }
        }
        setState(() {
          _greetingPending = false;
          _speaking = true;
        });
      case 'input_audio_buffer.speech_started':
        // Realtime cancels and truncates playback for WebRTC interruptions.
        setState(() => _speaking = false);
      case 'output_audio_buffer.stopped':
      case 'output_audio_buffer.cleared':
        setState(() => _speaking = false);
        if (_ending) widget.onExit();
      case 'response.function_call_arguments.done':
        if (payload['name'] == 'end_conversation') {
          if (_speaking) {
            _ending = true;
          } else {
            widget.onExit();
          }
        }
      case 'error':
        _failed('語音助理暫時無法使用，請稍後再試。');
    }
  }

  void _failed(String message) {
    if (!mounted || _stopped) return;
    _stop();
    setState(() => _message = message);
  }

  Future<void> _disposeMicrophone(MediaStream stream) async {
    for (final track in stream.getTracks()) {
      await track.stop();
    }
    await stream.dispose();
  }

  void _stop() {
    if (_stopped) return;
    _stopped = true;
    _connectTimer?.cancel();
    _greetingTimer?.cancel();
    _sessionTimer?.cancel();
    widget.relay?.endRealtimeVoice();
    final microphone = _microphone;
    if (microphone != null) unawaited(_disposeMicrophone(microphone).catchError((Object _) {}));
    unawaited(_closeConnection().catchError((Object _) {}));
    if (_peer != null) unawaited(WakelockPlus.disable().catchError((Object _) {}));
  }

  Future<void> _closeConnection() async {
    try {
      await _channel?.close();
    } catch (_) {
      // The data channel may already have disconnected.
    }
    final peer = _peer;
    if (peer == null) return;
    try {
      await peer.close();
    } finally {
      await peer.dispose();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.mode == VoiceAssistantMode.help ? '需要幫忙' : '我有問題';
    final status = _message ??
        (!_connected ? '正在連線' : _greetingPending ? '助理即將開口。'
            : _speaking ? '我正在回答。' : '請慢慢說，我正在聽。');
    final motion = _message != null
        ? VoiceOrbMotion.idle
        : !_connected || _greetingPending ? VoiceOrbMotion.connecting
        : _speaking ? VoiceOrbMotion.speaking : VoiceOrbMotion.listening;
    return Center(
      child: Card(
        margin: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, style: Theme.of(context).textTheme.headlineMedium),
                const SizedBox(height: 16),
                VoiceOrb(
                  size: 112,
                  motion: motion,
                  warm: widget.mode == VoiceAssistantMode.help,
                ),
                const SizedBox(height: 12),
                Semantics(liveRegion: true, child: Text(status, textAlign: TextAlign.center)),
                const SizedBox(height: 24),
                FilledButton(onPressed: widget.onExit, child: const Text('結束語音')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
