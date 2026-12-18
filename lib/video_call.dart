import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'mailbox.dart';

const _partSize = 1900;
const _maxParts = 12;
const _iceGatheringLimit = Duration(seconds: 10);
const callVolumes = [50, 75, 100, 125, 150, 175, 200];
typedef IceServerProvider = Future<List<Map<String, dynamic>>> Function();

Future<List<Map<String, dynamic>>> defaultIceServerProvider() async => fallbackIceServers;

typedef BackgroundBlurPreference = ({bool enabled, int level});
const defaultBackgroundBlur = (enabled: false, level: 2);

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

/// Orders waiting candidates relay first, then server-reflexive, then host; stable otherwise.
void prioritizeCallIce(List<Map<String, dynamic>> pending) {
  int rank(Map<String, dynamic> candidate) {
    final line = '${candidate['candidate']}';
    if (line.contains(' typ relay')) return 0;
    if (line.contains(' typ srflx') || line.contains(' typ prflx')) return 1;
    return 2;
  }
  final ordered = [
    for (final entry in pending.indexed) (rank(entry.$2), entry.$1, entry.$2),
  ]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
  pending
    ..clear()
    ..addAll(ordered.map((entry) => entry.$3));
}

List<Map<String, dynamic>> takeCallIceBatch(List<Map<String, dynamic>> pending, {
  required int maxCandidates,
}) {
  final batch = <Map<String, dynamic>>[];
  var bytes = 0;
  while (pending.isNotEmpty && batch.length < maxCandidates) {
    final candidate = pending.first;
    final size = utf8.encode(jsonEncode(candidate)).length + 1;
    // Encrypted signaling payloads are capped at 4096 base64url characters.
    // Leave room for the call ID, kind, JSON fields, and encryption overhead.
    if (batch.isNotEmpty && bytes + size > 2700) break;
    bytes += size;
    batch.add(pending.removeAt(0));
  }
  return batch;
}

class RemoteIceCandidates {
  final _pending = <RTCIceCandidate>[];
  bool _ready = false;

  Future<void> setDescription(RTCPeerConnection connection, RTCSessionDescription description, {
    required bool Function() isClosed,
  }) async {
    await connection.setRemoteDescription(description);
    while (!isClosed() && _pending.isNotEmpty) {
      final candidate = _pending.removeAt(0);
      try {
        await connection.addCandidate(candidate);
      } catch (_) {
        // Continue checking the other candidates if a single path was rejected.
      }
    }
    _ready = !isClosed();
  }

  Future<void> add(RTCPeerConnection? connection, Map<String, dynamic> data) async {
    final value = data['candidate'];
    final mid = data['mid'];
    final index = data['index'];
    if (value is! String || value.isEmpty || value.length > 1024 ||
        (mid != null && mid is! String) || index is! int || index < 0) return;
    final candidate = RTCIceCandidate(value, mid as String?, index);
    if (!_ready) {
      if (_pending.length < 64) _pending.add(candidate);
      return;
    }
    await connection!.addCandidate(candidate);
  }
}

/// Sets [description] and returns the local SDP with its ICE candidates.
///
/// With [settle], the SDP is returned as soon as a server-reflexive candidate
/// is known, or after [settle] once any candidate is, instead of waiting for
/// gathering to finish: one unreachable STUN server would otherwise hold it
/// for the whole limit.
Future<String> gatherLocalDescription(
  RTCPeerConnection connection,
  RTCSessionDescription description, {
  required bool Function() isClosed,
  required bool requireRelay,
  Duration? settle,
}) async {
  final enough = Completer<void>();
  void done() {
    if (!enough.isCompleted) enough.complete();
  }
  var candidates = 0;
  Timer? reflexive;
  Timer? settled;
  connection.onIceGatheringState = (state) {
    if (state == RTCIceGatheringState.RTCIceGatheringStateComplete) done();
  };
  if (settle != null) {
    connection.onIceCandidate = (candidate) {
      final line = candidate.candidate ?? '';
      if (line.isEmpty) return;
      candidates++;
      // Let host candidates of the other interfaces arrive with it.
      if (line.contains(' typ srflx')) reflexive ??= Timer(const Duration(milliseconds: 150), done);
      if (settled == null && !enough.isCompleted) {
        settled = Timer(settle, () {
          if (candidates > 0) done();
        });
      }
    };
  }
  await connection.setLocalDescription(description);
  try {
    await enough.future.timeout(
      requireRelay ? const Duration(seconds: 15) : _iceGatheringLimit,
      onTimeout: () {},
    );
  } finally {
    reflexive?.cancel();
    settled?.cancel();
    if (settle != null) connection.onIceCandidate = null;
  }
  if (isClosed()) throw StateError('Connection already ended');
  final sdp = (await connection.getLocalDescription())?.sdp;
  if (sdp == null || !sdp.contains('a=candidate:')) {
    throw StateError('No ICE candidate available');
  }
  return sdp;
}

class VideoCall {
  VideoCall({
    required this.onChanged,
    required this.onFailure,
    this.onPrepared,
    this.onRemoteFirstFrame,
    this.onReleaseStage,
    this.onReleaseDetail,
    this.backgroundPreference = defaultBackgroundBlur,
    IceServerProvider? iceServers,
  }) : iceServers = iceServers ?? defaultIceServerProvider;

  final VoidCallback onChanged;
  final VoidCallback onFailure;
  final VoidCallback? onPrepared;
  final VoidCallback? onRemoteFirstFrame;
  final void Function(String)? onReleaseStage;
  final void Function(String)? onReleaseDetail;
  final IceServerProvider iceServers;
  final descriptionParts = CallDescriptionParts();
  RTCVideoRenderer? localVideo;
  RTCVideoRenderer? remoteVideo;
  RTCPeerConnection? _connection;
  MediaStream? _localStream;
  MediaStreamTrack? _remoteAudio;
  String? _blurTrackId;
  Future<void>? _preparing;
  Future<void>? _closing;
  Timer? _disconnectGrace;
  bool _closed = false;
  bool connected = false;
  bool muted = false;
  bool cameraOff = false;
  int playbackVolume = 100;
  BackgroundBlurPreference backgroundPreference;
  bool backgroundRestoreFailed = false;
  bool _requireRelayCandidate = false;
  bool trickleIce = false;
  void Function(Map<String, dynamic>)? onLocalIce;
  final _remoteIce = RemoteIceCandidates();
  static const _backgroundChannel = MethodChannel('yorisoi/call_background');

  Future<void> prepare() async {
    _checkOpen();
    await (_preparing ??= _prepare());
  }

  Future<void> _prepare() async {
    final serversFuture = iceServers();
    if (Platform.isAndroid) {
      await WebRTC.initialize(options: {'androidUseHardwareAudioProcessing': false});
      _checkOpen();
    }
    final local = await _renderer();
    localVideo = local;
    final remote = await _renderer();
    remoteVideo = remote;
    remote.onFirstFrameRendered = () {
      if (!_closed) onRemoteFirstFrame?.call();
    };
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': Platform.isAndroid ? {
        'optional': [
          {'googNoiseSuppression': true},
          {'googEchoCancellation': true},
          {'echoCancellation': true},
          {'googEchoCancellation2': true},
          {'googDAEchoCancellation': true},
          {'googAutoGainControl': true},
        ],
      } : {'noiseSuppression': true, 'echoCancellation': true, 'autoGainControl': true},
      'video': {'facingMode': 'user', 'width': 640, 'height': 480, 'frameRate': 24},
    });
    if (_closed) {
      await _disposeStream(stream);
      _checkOpen();
    }
    _localStream = stream;
    if (backgroundPreference.enabled && Platform.isAndroid) {
      try {
        await _applyBackgroundBlur(backgroundPreference.level);
      } catch (_) {
        _checkOpen();
        backgroundRestoreFailed = true;
        cameraOff = true;
        for (final track in stream.getVideoTracks()) {
          track.enabled = false;
        }
      }
      _checkOpen();
    }
    local.srcObject = stream;
    onChanged();
    final servers = await serversFuture;
    _requireRelayCandidate = servers.any((server) {
      final urls = server['urls'];
      return urls is String
          ? urls.startsWith('turn:') || urls.startsWith('turns:')
          : urls is List && urls.whereType<String>().any(
              (url) => url.startsWith('turn:') || url.startsWith('turns:'),
            );
    });
    final connection = await createPeerConnection({
      'sdpSemantics': 'unified-plan',
      'iceServers': servers,
    });
    if (_closed) {
      await connection.close();
      await connection.dispose();
      _checkOpen();
    }
    _connection = connection;
    connection.onTrack = (event) {
      if (_closed) return;
      if (event.track.kind == 'audio') _remoteAudio = event.track;
      if (event.streams.isNotEmpty) remote.srcObject = event.streams.first;
      onChanged();
    };
    connection.onConnectionState = (state) {
      if (_closed) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        _disconnectGrace ??= Timer(const Duration(seconds: 8), () {
          if (!_closed) onFailure();
        });
        return;
      }
      _disconnectGrace?.cancel();
      _disconnectGrace = null;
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
    onPrepared?.call();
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
    await _setRemoteDescription(description, 'offer');
    _checkOpen();
    return _localDescription(connection, await connection.createAnswer());
  }

  Future<void> acceptAnswer(String description) =>
      _setRemoteDescription(description, 'answer');

  Future<void> _setRemoteDescription(String description, String type) =>
      _remoteIce.setDescription(_connection!, RTCSessionDescription(description, type),
        isClosed: () => _closed);

  Future<void> addRemoteIce(Map<String, dynamic> data) async {
    if (!_closed) await _remoteIce.add(_connection, data);
  }

  Future<String> _localDescription(RTCPeerConnection connection, RTCSessionDescription description) async {
    _checkOpen();
    if (trickleIce) {
      connection.onIceCandidate = (candidate) {
        final value = candidate.candidate;
        if (!_closed && value != null && value.isNotEmpty) {
          onLocalIce?.call({
            'candidate': value,
            'mid': candidate.sdpMid,
            'index': candidate.sdpMLineIndex,
          });
        }
      };
      await connection.setLocalDescription(description);
      _checkOpen();
      return description.sdp!;
    }
    return gatherLocalDescription(
      connection, description,
      isClosed: () => _closed,
      requireRelay: _requireRelayCandidate,
    );
  }

  /// The candidate types of the pair WebRTC selected, e.g. "srflx-relay", for timing reports.
  Future<String?> selectedPath() async {
    final connection = _connection;
    if (connection == null || _closed) return null;
    try {
      return selectedCandidatePath(await connection.getStats());
    } catch (_) {
      return null;
    }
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

  Future<bool> setPlaybackVolume(int percent) async {
    final track = _remoteAudio;
    if (_closed || !connected || track == null || !callVolumes.contains(percent)) return false;
    await Helper.setVolume(percent / 100, track);
    if (_closed) return false;
    playbackVolume = percent;
    onChanged();
    return true;
  }

  Future<bool> setBackgroundBlur(BackgroundBlurPreference preference) async {
    if (_closed) return false;
    await _applyBackgroundBlur(preference.enabled ? preference.level : 0);
    if (_closed) return false;
    backgroundPreference = preference;
    backgroundRestoreFailed = false;
    onChanged();
    return true;
  }

  Future<void> _applyBackgroundBlur(int level) async {
    final tracks = _localStream?.getVideoTracks();
    if (_closed || !Platform.isAndroid || tracks == null || tracks.isEmpty) {
      throw StateError('Camera track is unavailable');
    }
    final id = tracks.first.id;
    if (id == null || id.isEmpty) throw StateError('Camera track is unavailable');
    _blurTrackId = id;
    await _backgroundChannel.invokeMethod<void>('setBlur', {'trackId': id, 'level': level});
    if (_closed) return;
    if (level == 0) _blurTrackId = null;
  }

  void _checkOpen() {
    if (_closed) throw StateError('Call closed');
  }

  Future<void> _disposeStream(MediaStream stream) async {
    for (final track in stream.getTracks()) {
      await _releaseStep(track.stop);
    }
    onReleaseDetail?.call('call_releasing_stream');
    await _releaseStep(stream.dispose);
  }

  Future<void> close({Future<void>? afterViewDetached}) {
    if (_closing case final pending?) return pending;
    _closed = true;
    connected = false;
    _disconnectGrace?.cancel();
    return _closing = _release(afterViewDetached);
  }

  Future<void> _release(Future<void>? afterViewDetached) async {
    _reportReleaseStage('call_teardown_started');
    final stalled = Timer(const Duration(seconds: 5), () => _reportReleaseStage('call_teardown_slow'));
    try {
      await afterViewDetached;
      try {
        await _preparing;
      } catch (_) {
        // A cancelled setup can still have initialized renderers.
      }
      await _releaseMedia();
    } finally {
      stalled.cancel();
    }
  }

  Future<void> _releaseMedia() async {
    final stream = _localStream;
    final connection = _connection;
    final local = localVideo;
    final remote = remoteVideo;
    final blurTrack = _blurTrackId;
    _localStream = null;
    _connection = null;
    localVideo = null;
    remoteVideo = null;
    _remoteAudio = null;
    _blurTrackId = null;
    // Detach the sinks before closing the peer and waiting for the camera.
    onReleaseDetail?.call('call_releasing_renderers');
    if (local != null) await _releaseStep(local.dispose);
    if (remote != null) await _releaseStep(remote.dispose);
    if (blurTrack != null) {
      await _releaseStep(() => _backgroundChannel.invokeMethod<void>('setBlur', {'trackId': blurTrack, 'level': 0}));
    }
    if (connection != null) {
      onReleaseDetail?.call('call_releasing_peer');
      await _releaseStep(connection.close);
    }
    if (stream != null) {
      _reportReleaseStage('call_camera_releasing');
      await _disposeStream(stream);
      _reportReleaseStage('call_camera_released');
    }
    if (connection != null) await _releaseStep(connection.dispose);
    _reportReleaseStage('call_teardown_finished');
  }

  Future<void> _releaseStep(Future<void> Function() release) async {
    try {
      await release();
    } catch (error) {
      _reportReleaseStage('call_teardown_failed');
      debugPrint('Unable to release a call resource: ${error.runtimeType}');
    }
  }

  void _reportReleaseStage(String stage) {
    onReleaseStage?.call(stage);
    onReleaseDetail?.call(stage);
  }
}

Future<BackgroundBlurPreference?> showBackgroundBlurSettings(
  BuildContext context,
  BackgroundBlurPreference preference,
) {
  var enabled = preference.enabled;
  var level = preference.level;
  return showDialog<BackgroundBlurPreference>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: const Text('自己的背景霧化'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('開啟背景霧化'),
              value: enabled,
              onChanged: (value) => update(() => enabled = value),
            ),
            Slider(
              value: level.toDouble(),
              min: 1,
              max: 3,
              divisions: 2,
              label: ['輕度', '中度', '強烈'][level - 1],
              onChanged: enabled ? (value) => update(() => level = value.round()) : null,
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, (enabled: enabled, level: level)),
            child: const Text('套用'),
          ),
        ],
      ),
    ),
  );
}

class VideoCallPanel extends StatefulWidget {
  const VideoCallPanel({
    required this.call,
    required this.hangUp,
    this.audioControl,
    this.pictureInPicture = false,
    this.onBackgroundBlurChanged,
    super.key,
  });

  final VideoCall call;
  final VoidCallback hangUp;
  final Widget? audioControl;
  final bool pictureInPicture;
  final Future<void> Function(BackgroundBlurPreference)? onBackgroundBlurChanged;

  @override
  State<VideoCallPanel> createState() => _VideoCallPanelState();
}

void keepCallScreenAwake(bool enable) {
  _screenAwakeUpdate = _screenAwakeUpdate.then((_) async {
    try {
      await WakelockPlus.toggle(enable: enable);
    } catch (error) {
      debugPrint('Unable to update screen wake lock: ${error.runtimeType}');
    }
  });
}

Future<void> _screenAwakeUpdate = Future<void>.value();

class _VideoCallPanelState extends State<VideoCallPanel> {
  bool _settingBlur = false;

  @override
  void initState() {
    super.initState();
    keepCallScreenAwake(true);
  }

  @override
  void dispose() {
    keepCallScreenAwake(false);
    super.dispose();
  }

  Future<void> _chooseBackground() async {
    if (_settingBlur) return;
    final call = widget.call;
    final selected = await showBackgroundBlurSettings(context, call.backgroundPreference);
    if (!mounted || widget.call != call || selected == null) return;
    setState(() => _settingBlur = true);
    var saved = false;
    try {
      await widget.onBackgroundBlurChanged?.call(selected);
      saved = true;
      await call.setBackgroundBlur(selected);
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(saved ? '已儲存偏好，但這次通話無法套用背景霧化。' : '無法儲存背景霧化設定。')),
      );
    } finally {
      if (mounted) setState(() => _settingBlur = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    final local = call.localVideo;
    final remote = call.remoteVideo;
    if (widget.pictureInPicture) {
      return ColoredBox(
        color: Colors.black,
        child: remote == null
            ? const SizedBox.expand()
            : RTCVideoView(remote, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain),
      );
    }
    final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
    final hangUp = FilledButton.icon(
      onPressed: widget.hangUp,
      icon: const Icon(Icons.call_end),
      label: const Text('掛斷'),
    );
    final controls = Padding(
      padding: const EdgeInsets.all(12),
      child: Wrap(
        direction: landscape ? Axis.vertical : Axis.horizontal,
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 8,
        children: [
          if (local?.srcObject != null) ...[
            OutlinedButton(
              onPressed: call.toggleMicrophone,
              child: Text(call.muted ? '開啟麥克風' : '靜音'),
            ),
            OutlinedButton(
              onPressed: call.backgroundRestoreFailed ? null : call.toggleCamera,
              child: Text(call.cameraOff ? '開啟攝影機' : '關閉攝影機'),
            ),
            if (widget.onBackgroundBlurChanged != null && Platform.isAndroid)
              OutlinedButton(
                onPressed: _settingBlur ? null : _chooseBackground,
                child: Text(call.backgroundPreference.enabled && !call.backgroundRestoreFailed
                    ? '霧化 ${call.backgroundPreference.level}' : '背景霧化'),
              ),
          ],
          if (widget.audioControl != null) widget.audioControl!,
          if (!landscape) hangUp,
        ],
      ),
    );
    return Flex(
      direction: landscape ? Axis.horizontal : Axis.vertical,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ColoredBox(
            color: Colors.black,
            child: LayoutBuilder(
              builder: (context, bounds) => Stack(
                fit: StackFit.expand,
                children: [
                  if (remote != null)
                    RTCVideoView(
                      remote,
                      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                    ),
                  if (!call.connected)
                    const Center(child: CircularProgressIndicator(color: Colors.white, semanticsLabel: '正在連接視訊')),
                  if (call.backgroundRestoreFailed)
                    const Align(
                      alignment: Alignment.topCenter,
                      child: Material(
                        child: Padding(
                          padding: EdgeInsets.all(8),
                          child: Text('無法套用已儲存的霧化。請先調整背景霧化設定，再開啟攝影機。'),
                        ),
                      ),
                    ),
                  if (local != null && local.srcObject != null && !call.cameraOff)
                    Positioned(
                      bottom: 12,
                      right: 12,
                      child: ValueListenableBuilder<RTCVideoValue>(
                        valueListenable: local,
                        builder: (context, frame, _) {
                          final frameRatio = frame.aspectRatio;
                          final ratio = frameRatio.isFinite && frameRatio > 0
                              ? frameRatio
                              : 1.0;
                          final maxWidth = math.min(bounds.maxWidth * .31, 192.0);
                          final maxHeight = math.min(bounds.maxHeight * .34, 192.0);
                          final width = math.min(maxWidth, maxHeight * ratio);
                          return SizedBox(
                            width: width,
                            height: width / ratio,
                            child: RTCVideoView(local, mirror: true),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (landscape)
          SizedBox(
            width: 140,
            child: Column(
              children: [
                Expanded(child: Center(child: SingleChildScrollView(child: controls))),
                Padding(padding: const EdgeInsets.only(bottom: 12), child: hangUp),
              ],
            ),
          )
        else
          controls,
      ],
    );
  }
}

/// The local and remote candidate types of the selected pair in a stats report.
String? selectedCandidatePath(List<StatsReport> reports) {
  final byId = {for (final report in reports) report.id: report};
  String? pairId;
  for (final report in reports) {
    final selected = report.values['selectedCandidatePairId'];
    if (report.type == 'transport' && selected is String) pairId = selected;
  }
  var pair = pairId == null ? null : byId[pairId];
  pair ??= reports.where((report) => report.type == 'candidate-pair' &&
      report.values['state'] == 'succeeded' &&
      (report.values['nominated'] == true || report.values['selected'] == true)).firstOrNull;
  if (pair == null) return null;
  String? type(Object? id) {
    final value = byId[id]?.values['candidateType'];
    return value is String && const {'host', 'srflx', 'prflx', 'relay'}.contains(value) ? value : null;
  }
  final local = type(pair.values['localCandidateId']);
  final remote = type(pair.values['remoteCandidateId']);
  return local == null || remote == null ? null : '$local-$remote';
}
