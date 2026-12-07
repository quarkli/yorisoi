import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'mailbox.dart';

const _partSize = 1900;
const _maxParts = 12;

Iterable<Map<String, dynamic>> splitCallDescription(String description) sync* {
  final encoded = encodeBytes(utf8.encode(description));
  final count = (encoded.length + _partSize - 1) ~/ _partSize;
  if (count == 0 || count > _maxParts) {
    throw const FormatException('通話連線資料長度無效。');
  }
  for (var index = 0; index < count; index++) {
    final start = index * _partSize;
    final end = index == count - 1 ? encoded.length : start + _partSize;
    yield {'index': index, 'count': count, 'part': encoded.substring(start, end)};
  }
}

class CallDescriptionParts {
  final _buffer = StringBuffer();
  int? _count;
  int _next = 0;

  String? add(Map<String, dynamic> message) {
    final index = message['index'];
    final count = message['count'];
    final part = message['part'];
    if (index != _next || count is! int || count < 1 || count > _maxParts ||
        (_count != null && count != _count) || _next >= count ||
        part is! String || part.isEmpty || part.length > _partSize) {
      throw const FormatException('通話連線資料不完整。');
    }
    _count = count;
    _buffer.write(part);
    _next++;
    return _next == count ? utf8.decode(decodeBytes(_buffer.toString())) : null;
  }
}

class VideoCall {
  VideoCall({required this.onChanged, required this.onFailure});

  final VoidCallback onChanged;
  final VoidCallback onFailure;
  final descriptionParts = CallDescriptionParts();
  RTCVideoRenderer? localVideo;
  RTCVideoRenderer? remoteVideo;
  RTCPeerConnection? _connection;
  MediaStream? _localStream;
  Completer<void>? _gathered;
  bool _closed = false;
  bool connected = false;
  bool muted = false;
  bool cameraOff = false;

  Future<void> prepare() async {
    final local = await _renderer();
    localVideo = local;
    final remote = await _renderer();
    remoteVideo = remote;
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': true,
      'video': {'facingMode': 'user', 'width': 640, 'height': 480, 'frameRate': 24},
    });
    if (_closed) {
      await _disposeStream(stream);
      _checkOpen();
    }
    _localStream = stream;
    local.srcObject = stream;
    onChanged();
    final connection = await createPeerConnection({
      'sdpSemantics': 'unified-plan',
      'iceServers': [{'urls': 'stun:stun.l.google.com:19302'}],
    });
    if (_closed) {
      await connection.close();
      await connection.dispose();
      _checkOpen();
    }
    _connection = connection;
    connection.onTrack = (event) {
      if (_closed || event.streams.isEmpty) return;
      remote.srcObject = event.streams.first;
      onChanged();
    };
    connection.onConnectionState = (state) {
      if (_closed) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        onFailure();
      } else {
        connected = state == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
        onChanged();
      }
    };
    for (final track in stream.getTracks()) {
      _checkOpen();
      await connection.addTrack(track, stream);
    }
    _checkOpen();
  }

  Future<RTCVideoRenderer> _renderer() async {
    final renderer = RTCVideoRenderer();
    try {
      await renderer.initialize();
      _checkOpen();
      return renderer;
    } catch (_) {
      await renderer.dispose();
      rethrow;
    }
  }

  Future<String> offer() async {
    final connection = _connection!;
    return _localDescription(connection, await connection.createOffer());
  }

  Future<String> answer(String description) async {
    final connection = _connection!;
    await connection.setRemoteDescription(RTCSessionDescription(description, 'offer'));
    _checkOpen();
    return _localDescription(connection, await connection.createAnswer());
  }

  Future<void> acceptAnswer(String description) =>
      _connection!.setRemoteDescription(RTCSessionDescription(description, 'answer'));

  Future<String> _localDescription(RTCPeerConnection connection, RTCSessionDescription description) async {
    _checkOpen();
    final gathered = Completer<void>();
    _gathered = gathered;
    connection.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete && !gathered.isCompleted) {
        gathered.complete();
      }
    };
    await connection.setLocalDescription(description);
    await gathered.future.timeout(const Duration(seconds: 8), onTimeout: () {});
    _checkOpen();
    final local = await connection.getLocalDescription();
    final sdp = local?.sdp;
    if (sdp == null || !sdp.contains('a=candidate:')) {
      throw StateError('No ICE candidate available');
    }
    return sdp;
  }

  void toggleMicrophone() {
    muted = !muted;
    for (final track in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
    onChanged();
  }

  void toggleCamera() {
    cameraOff = !cameraOff;
    for (final track in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !cameraOff;
    }
    onChanged();
  }

  void _checkOpen() {
    if (_closed) throw StateError('Call closed');
  }

  Future<void> _disposeStream(MediaStream stream) async {
    for (final track in stream.getTracks()) {
      await track.stop();
    }
    await stream.dispose();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final gathered = _gathered;
    if (gathered != null && !gathered.isCompleted) gathered.complete();
    final stream = _localStream;
    final connection = _connection;
    final local = localVideo;
    final remote = remoteVideo;
    await Future.wait([
      if (stream != null) _disposeStream(stream),
      if (local != null) local.dispose(),
      if (remote != null) remote.dispose(),
      if (connection != null) _disposeConnection(connection),
    ]);
  }

  Future<void> _disposeConnection(RTCPeerConnection connection) async {
    await connection.close();
    await connection.dispose();
  }
}

class VideoCallPanel extends StatelessWidget {
  const VideoCallPanel({required this.call, required this.hangUp, super.key});

  final VideoCall call;
  final VoidCallback hangUp;

  @override
  Widget build(BuildContext context) {
    final local = call.localVideo;
    final remote = call.remoteVideo;
    return Column(
      children: [
        Expanded(
          child: ColoredBox(
            color: Colors.black,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (remote != null) RTCVideoView(remote),
                if (!call.connected)
                  const Center(child: Text('正在連接視訊…', style: TextStyle(color: Colors.white))),
                if (local != null && !call.cameraOff)
                  Positioned(
                    bottom: 16,
                    right: 16,
                    width: 120,
                    height: 160,
                    child: RTCVideoView(local, mirror: true),
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(
            alignment: WrapAlignment.center,
            spacing: 12,
            runSpacing: 8,
            children: [
              if (local?.srcObject != null) ...[
                OutlinedButton(
                  onPressed: call.toggleMicrophone,
                  child: Text(call.muted ? '開啟麥克風' : '靜音'),
                ),
                OutlinedButton(
                  onPressed: call.toggleCamera,
                  child: Text(call.cameraOff ? '開啟攝影機' : '關閉攝影機'),
                ),
              ],
              FilledButton.icon(
                onPressed: hangUp,
                icon: const Icon(Icons.call_end),
                label: const Text('掛斷'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
