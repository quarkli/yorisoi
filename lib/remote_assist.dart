import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'video_call.dart';

class RemoteAssist {
  RemoteAssist({
    required this.id,
    required this.family,
    required this.onChanged,
    required this.onFailure,
  });

  static const platform = MethodChannel('yorisoi/remote-assist');
  static const _chunkSize = 12000;
  static const _maxImage = 320000;
  final String id;
  final bool family;
  final VoidCallback onChanged;
  final VoidCallback onFailure;
  final parts = CallDescriptionParts();
  RTCPeerConnection? _connection;
  RTCDataChannel? _channel;
  Completer<void>? _gathered;
  Timer? _frames;
  final _incoming = BytesBuilder(copy: false);
  int _expected = 0;
  int _incomingFrame = 0;
  int? _awaitingAck;
  DateTime? _frameSentAt;
  bool _closed = false;
  bool _capturing = false;
  bool connected = false;
  int frame = 0;
  Uint8List? image;

  Future<void> prepare() async {
    final connection = await createPeerConnection({
      'sdpSemantics': 'unified-plan',
      'iceServers': [{'urls': 'stun:stun.l.google.com:19302'}],
    });
    if (_closed) {
      await connection.close();
      await connection.dispose();
      throw StateError('Remote assistance already ended');
    }
    _connection = connection;
    connection.onConnectionState = (state) {
      if (!_closed && (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected)) onFailure();
    };
    if (family) {
      _attach(await connection.createDataChannel('yorisoi-assist', RTCDataChannelInit()..ordered = true));
    } else {
      connection.onDataChannel = _attach;
    }
  }

  void _attach(RTCDataChannel channel) {
    if (_closed || channel.label != 'yorisoi-assist' || _channel != null) {
      unawaited(channel.close());
      return;
    }
    _channel = channel;
    channel.onDataChannelState = (state) {
      if (_closed) return;
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        connected = true;
        onChanged();
        if (!family) {
          _frames ??= Timer.periodic(const Duration(milliseconds: 1100), (_) => unawaited(_sendFrame()));
          unawaited(_sendFrame());
        }
      } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
        onFailure();
      }
    };
    channel.onMessage = _receive;
    if (channel.state == RTCDataChannelState.RTCDataChannelOpen) {
      channel.onDataChannelState?.call(RTCDataChannelState.RTCDataChannelOpen);
    }
  }

  Future<String> offer() async => _local(await _connection!.createOffer());

  Future<String> answer(String sdp) async {
    final connection = _connection!;
    await connection.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
    return _local(await connection.createAnswer());
  }

  Future<void> acceptAnswer(String sdp) =>
      _connection!.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));

  Future<String> _local(RTCSessionDescription description) async {
    final connection = _connection!;
    final done = Completer<void>();
    _gathered = done;
    connection.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) {
        done.complete();
      }
    };
    await connection.setLocalDescription(description);
    await done.future.timeout(const Duration(seconds: 8), onTimeout: () {});
    if (_closed) throw StateError('Remote assistance already ended');
    final local = (await connection.getLocalDescription())?.sdp;
    if (local == null || !local.contains('a=candidate:')) throw StateError('No ICE candidate');
    return local;
  }

  Future<void> _sendFrame() async {
    if (_capturing || _closed || !connected) return;
    if (_awaitingAck != null) {
      if (DateTime.now().difference(_frameSentAt!) > const Duration(seconds: 8)) onFailure();
      return;
    }
    _capturing = true;
    try {
      final shot = await platform.invokeMapMethod<Object?, Object?>('capture', id)
          .timeout(const Duration(seconds: 5));
      if (_closed || !connected) return;
      final channel = _channel!;
      if (shot == null) {
        await channel.send(RTCDataChannelMessage('{"hidden":true}'));
        return;
      }
      final bytes = shot['image'];
      final token = shot['frame'];
      if (bytes is! Uint8List || bytes.isEmpty || bytes.length > _maxImage || token is! int) return;
      _awaitingAck = token;
      _frameSentAt = DateTime.now();
      await channel.send(RTCDataChannelMessage(jsonEncode({'frame': token, 'length': bytes.length})));
      for (var i = 0; i < bytes.length && !_closed; i += _chunkSize) {
        final end = i + _chunkSize < bytes.length ? i + _chunkSize : bytes.length;
        await channel.send(RTCDataChannelMessage.fromBinary(Uint8List.sublistView(bytes, i, end)));
      }
    } catch (_) {
      if (!_closed) onFailure();
    } finally {
      _capturing = false;
    }
  }

  void _receive(RTCDataChannelMessage message) {
    if (_closed || !connected) return;
    if (message.isBinary) {
      if (!family || _expected == 0 || _incoming.length + message.binary.length > _expected) return;
      _incoming.add(message.binary);
      if (_incoming.length == _expected) {
        image = _incoming.takeBytes();
        frame = _incomingFrame;
        _expected = 0;
        unawaited(_sendCommand({'ack': frame}));
        onChanged();
      }
      return;
    }
    if (message.text.length > 400) return;
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(message.text);
      if (decoded is! Map<String, dynamic>) return;
      data = decoded;
    } on FormatException {
      return;
    }
    if (family) {
      if (data['hidden'] == true) {
        image = null;
        onChanged();
      }
      _incoming.clear();
      _expected = 0;
      final length = data['length'];
      final token = data['frame'];
      if (length is int && length > 0 && length <= _maxImage && token is int) {
        _expected = length;
        _incomingFrame = token;
      }
    } else if (_awaitingAck != null && data['ack'] == _awaitingAck) {
      _awaitingAck = null;
    } else if (data['frame'] is int) {
      unawaited(platform.invokeMethod<bool>('input', {...data, 'session': id})
          .catchError((Object _) => false));
    }
  }

  Future<void> _sendCommand(Map<String, Object> command) async {
    if (_closed || !family || !connected) return;
    try {
      await _channel?.send(RTCDataChannelMessage(jsonEncode(command)));
    } catch (_) {
      if (!_closed) onFailure();
    }
  }

  Future<void> sendGesture(int token, Offset start, Offset end) async {
    if (image == null) return;
    await _sendCommand({
      'frame': token, 'x': start.dx, 'y': start.dy, 'endX': end.dx, 'endY': end.dy,
      'swipe': (start - end).distance > .035,
    });
  }

  Future<void> goBack() async {
    if (image != null) await _sendCommand({'frame': frame, 'back': true});
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _frames?.cancel();
    final gathered = _gathered;
    if (gathered != null && !gathered.isCompleted) gathered.complete();
    if (!family) {
      try {
        await platform.invokeMethod<void>('end', id);
      } on PlatformException {
        // The Android service may already have stopped the session.
      } on MissingPluginException {
        // Nothing remains to stop.
      }
    }
    await _channel?.close();
    final connection = _connection;
    if (connection != null) {
      await connection.close();
      await connection.dispose();
    }
  }
}

class RemoteAssistPanel extends StatefulWidget {
  const RemoteAssistPanel({super.key, required this.assist, required this.onEnd});
  final RemoteAssist assist;
  final VoidCallback onEnd;

  @override
  State<RemoteAssistPanel> createState() => _RemoteAssistPanelState();
}

class _RemoteAssistPanelState extends State<RemoteAssistPanel> {
  Offset? _start;
  int? _touchedFrame;

  @override
  Widget build(BuildContext context) {
    final assist = widget.assist;
    final image = assist.image;
    return Column(
      children: [
        Expanded(
          child: !assist.family || image == null
              ? Center(
                  child: Text(
                    assist.connected
                        ? (assist.family ? '等待平板顯示可協助的畫面' : '家人正在遠端協助')
                        : '正在建立遠端協助…',
                    textAlign: TextAlign.center,
                  ),
                )
              : Center(
                  child: FittedBox(
                    fit: BoxFit.contain,
                    child: Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: (event) {
                        _start = event.localPosition;
                        _touchedFrame = assist.frame;
                      },
                      onPointerCancel: (_) => _start = null,
                      onPointerUp: (event) {
                        final start = _start;
                        final token = _touchedFrame;
                        _start = null;
                        final box = event.localPosition;
                        final target = _imageKey.currentContext?.size;
                        if (start == null || token == null || target == null || target.isEmpty) return;
                        Offset normalize(Offset point) => Offset(
                          (point.dx / target.width).clamp(0.0, 1.0).toDouble(),
                          (point.dy / target.height).clamp(0.0, 1.0).toDouble(),
                        );
                        unawaited(assist.sendGesture(token, normalize(start), normalize(box)));
                      },
                      child: Image.memory(image, key: _imageKey, gaplessPlayback: true),
                    ),
                  ),
                ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              spacing: 12,
              children: [
                if (assist.family)
                  OutlinedButton(onPressed: image == null ? null : assist.goBack, child: const Text('返回上一頁')),
                FilledButton(onPressed: widget.onEnd, child: const Text('停止協助')),
              ],
            ),
          ),
        ),
      ],
    );
  }

  final _imageKey = GlobalKey();
}
