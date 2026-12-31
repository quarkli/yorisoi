import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'assist_websocket.dart';
import 'mailbox.dart' show Device, Peer;
import 'video_call.dart';

class RemoteAssist {
  RemoteAssist({
    required this.id,
    required this.family,
    required this.onChanged,
    required this.onFailure,
    IceServerProvider? iceServers,
    ({Device device, Peer peer})? relay,
    this.setupClock,
    this.onFirstFrameDelivered,
    AssistWebSocket? warmed,
  }) : iceServers = iceServers ?? defaultIceServerProvider {
    if (relay != null) {
      final link = warmed != null && !warmed.closed && warmed.call == id
          ? warmed
          : AssistWebSocket(relay.device, relay.peer, id, family: family);
      _webSocket = link;
      _bindLater = () => link.bind(
        onReady: _opened,
        onMessage: (bytes, binary) => _receive(binary
            ? RTCDataChannelMessage.fromBinary(bytes)
            : RTCDataChannelMessage(utf8.decode(bytes))),
        onLost: onFailure,
      );
    }
  }

  void Function()? _bindLater;

  static const platform = MethodChannel('yorisoi/remote-assist');
  static const _chunkSize = 12000;
  static const _maxImage = 320000;
  final String id;
  final bool family;
  final VoidCallback onChanged;
  final VoidCallback onFailure;
  final IceServerProvider iceServers;
  final Stopwatch? setupClock;
  final VoidCallback? onFirstFrameDelivered;
  final parts = CallDescriptionParts();
  AssistWebSocket? _webSocket;
  RTCPeerConnection? _connection;
  RTCDataChannel? _channel;
  Timer? _frames;
  final _incoming = BytesBuilder(copy: false);
  int _expected = 0;
  int _incomingFrame = 0;
  bool _incomingFullDisplay = false;
  int? _awaitingAck;
  bool _firstFrameDelivered = false;
  DateTime? _frameSentAt;
  bool _closed = false;
  bool _capturing = false;
  bool connected = false;
  bool fullDisplay = false;
  bool _requireRelayCandidate = false;
  bool trickleIce = false;
  void Function(Map<String, dynamic>)? onLocalIce;
  final _remoteIce = RemoteIceCandidates();
  int frame = 0;
  Uint8List? image;
  Duration? firstImageTime;
  bool get overRelay => _webSocket != null;

  Future<void> prepare() async {
    if (_webSocket case final relay?) {
      await relay.open();
      if (relay.closed || _closed) throw StateError('Remote assistance relay closed');
      // Bound only now, so a link joined during the countdown starts the session here.
      _bindLater?.call();
      _bindLater = null;
      return;
    }
    final servers = await iceServers();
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
        _opened();
      } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
        onFailure();
      }
    };
    channel.onMessage = _receive;
    if (channel.state == RTCDataChannelState.RTCDataChannelOpen) {
      channel.onDataChannelState?.call(RTCDataChannelState.RTCDataChannelOpen);
    }
  }

  void _opened() {
    if (_closed || connected) return;
    connected = true;
    onChanged();
    if (!family) {
      _frames = Timer.periodic(const Duration(milliseconds: 1100), (_) => unawaited(_sendFrame()));
      unawaited(_sendFrame());
    }
  }

  Future<void> _send(RTCDataChannelMessage message) {
    if (_webSocket case final relay?) {
      return relay.send(message.isBinary ? message.binary : utf8.encode(message.text),
        binary: message.isBinary);
    }
    return _channel!.send(message);
  }

  Future<String> offer() async => _local(await _connection!.createOffer());

  Future<String> answer(String sdp) async {
    final connection = _connection!;
    await _setRemoteDescription(sdp, 'offer');
    if (_closed) throw StateError('Remote assistance already ended');
    return _local(await connection.createAnswer());
  }

  Future<void> acceptAnswer(String sdp) => _setRemoteDescription(sdp, 'answer');

  Future<void> _setRemoteDescription(String sdp, String type) =>
      _remoteIce.setDescription(_connection!, RTCSessionDescription(sdp, type),
        isClosed: () => _closed);

  Future<void> addRemoteIce(Map<String, dynamic> data) async {
    if (!_closed && trickleIce) await _remoteIce.add(_connection, data);
  }

  Future<String> _local(RTCSessionDescription description) async {
    final connection = _connection!;
    if (_closed) throw StateError('Remote assistance already ended');
    if (trickleIce) {
      connection.onIceCandidate = (candidate) {
        final value = candidate.candidate;
        if (!_closed && value != null && value.isNotEmpty && value.length <= 1024) {
          onLocalIce?.call({
            'candidate': value,
            'mid': candidate.sdpMid,
            'index': candidate.sdpMLineIndex,
          });
        }
      };
      await connection.setLocalDescription(description);
      return description.sdp!;
    }
    return gatherLocalDescription(
      connection, description,
      isClosed: () => _closed,
      requireRelay: _requireRelayCandidate,
    );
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
      if (shot == null) {
        await _send(RTCDataChannelMessage('{"hidden":true}'));
        return;
      }
      final bytes = shot['image'];
      final token = shot['frame'];
      if (bytes is! Uint8List || bytes.isEmpty || bytes.length > _maxImage || token is! int) return;
      _awaitingAck = token;
      _frameSentAt = DateTime.now();
      await _send(RTCDataChannelMessage(jsonEncode({'frame': token, 'length': bytes.length, 'fullDisplay': shot['fullDisplay'] == true})));
      for (var i = 0; i < bytes.length && !_closed; i += _chunkSize) {
        final end = i + _chunkSize < bytes.length ? i + _chunkSize : bytes.length;
        await _send(RTCDataChannelMessage.fromBinary(Uint8List.sublistView(bytes, i, end)));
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
        firstImageTime ??= setupClock?.elapsed;
        setupClock?.stop();
        frame = _incomingFrame;
        fullDisplay = _incomingFullDisplay;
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
        _incomingFullDisplay = data['fullDisplay'] == true;
      }
    } else if (_awaitingAck != null && data['ack'] == _awaitingAck) {
      _awaitingAck = null;
      if (!_firstFrameDelivered) {
        _firstFrameDelivered = true;
        onFirstFrameDelivered?.call();
      }
    } else if (data['frame'] is int) {
      unawaited(platform.invokeMethod<bool>('input', {...data, 'session': id})
          .catchError((Object _) => false));
    }
  }

  Future<void> _sendCommand(Map<String, Object> command) async {
    if (_closed || !family || !connected) return;
    try {
      await _send(RTCDataChannelMessage(jsonEncode(command)));
    } catch (_) {
      if (!_closed) onFailure();
    }
  }

  Future<void> sendGesture(int token, Offset start, Offset end, {required bool swipe}) =>
      sendStrokes(token, [
        [AssistTouch(start, 0), if (swipe) AssistTouch(end, 250)],
      ]);

  /// Sends what the fingers did, as they did it: each stroke a finger's path with times
  /// in milliseconds from the first touch, so a long press, drag or pinch reaches the tablet.
  Future<void> sendStrokes(int token, List<List<AssistTouch>> strokes) async {
    if (image == null || strokes.isEmpty || strokes.any((stroke) => stroke.isEmpty)) return;
    final first = strokes.first;
    await _sendCommand({
      'frame': token,
      // What companions before 0.9.53 understand: a tap or a straight swipe.
      'x': first.first.at.dx, 'y': first.first.at.dy, 'endX': first.last.at.dx, 'endY': first.last.at.dy,
      'swipe': (first.last.at - first.first.at).distance > .01,
      'strokes': [
        for (final stroke in strokes.take(2))
          [for (final touch in assistStrokeSamples(stroke)) ...[touch.at.dx, touch.at.dy, touch.ms]],
      ],
    });
  }

  Future<void> goBack() async {
    if (image != null) await _sendCommand({'frame': frame, 'back': true});
  }

  Future<void> openNotifications() async {
    if (fullDisplay && image != null) {
      await _sendCommand({'frame': frame, 'notifications': true});
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _frames?.cancel();
    _webSocket?.close();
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

/// One sample of a finger on the shared screen: where, as a fraction of the screen, and when.
class AssistTouch {
  const AssistTouch(this.at, this.ms);
  final Offset at;
  final int ms;
}

/// At most 40 samples of a stroke, keeping its first and last, with times rising.
List<AssistTouch> assistStrokeSamples(List<AssistTouch> stroke) {
  const limit = 40;
  final kept = stroke.length <= limit
      ? stroke
      : [for (var i = 0; i < limit; i++) stroke[(i * (stroke.length - 1) / (limit - 1)).round()]];
  var last = 0;
  return [
    for (final touch in kept)
      AssistTouch(
        Offset(double.parse(touch.at.dx.toStringAsFixed(4)), double.parse(touch.at.dy.toStringAsFixed(4))),
        last = touch.ms.clamp(last, 10000),
      ),
  ];
}

class RemoteAssistPanel extends StatefulWidget {
  const RemoteAssistPanel({super.key, required this.assist, required this.onEnd});
  final RemoteAssist assist;
  final VoidCallback onEnd;

  @override
  State<RemoteAssistPanel> createState() => _RemoteAssistPanelState();
}

class _RemoteAssistPanelState extends State<RemoteAssistPanel> {
  final _imageKey = GlobalKey();
  final _pointers = <int, Offset>{};
  // Each finger's path on the shared screen since the first touch, and the clock for it.
  final _strokes = <int, List<AssistTouch>>{};
  final _clock = Stopwatch();
  Offset? _gestureStart;
  int? _touchedFrame;
  bool _usingTwoFingers = false;
  // Two fingers pinch and move the tablet's screen instead of zooming this view.
  bool _tabletFingers = false;
  double _zoom = 1;
  double _renderedZoom = 1;
  Offset _pan = Offset.zero;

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

  RenderBox? get _imageBox {
    final render = _imageKey.currentContext?.findRenderObject();
    return render is RenderBox && render.hasSize && !render.size.isEmpty ? render : null;
  }

  Offset? _normalized(Offset global, {bool insideOnly = false}) {
    final box = _imageBox;
    if (box == null) return null;
    final point = box.globalToLocal(global);
    if (insideOnly && !(Offset.zero & box.size).contains(point)) return null;
    return Offset(
      (point.dx / box.size.width).clamp(0.0, 1.0).toDouble(),
      (point.dy / box.size.height).clamp(0.0, 1.0).toDouble(),
    );
  }

  void _pointerDown(PointerDownEvent event) {
    _pointers[event.pointer] = event.localPosition;
    if (_pointers.length == 1) {
      _gestureStart = _normalized(event.position, insideOnly: true) == null ? null : event.position;
      _touchedFrame = widget.assist.frame;
      _usingTwoFingers = false;
      _strokes.clear();
      _clock
        ..reset()
        ..start();
    } else {
      _usingTwoFingers = true;
      if (!_tabletFingers) _gestureStart = null;
    }
    final at = _normalized(event.position, insideOnly: _pointers.length == 1);
    if (at != null && _strokes.length < 2) {
      _strokes[event.pointer] = [AssistTouch(at, _clock.elapsedMilliseconds)];
    }
  }

  void _record(PointerEvent event) {
    final stroke = _strokes[event.pointer];
    final at = _normalized(event.position);
    if (stroke == null || at == null) return;
    final ms = _clock.elapsedMilliseconds;
    // Keep a sample every 16 ms, or sooner when the finger moved well.
    if (ms - stroke.last.ms < 16 && (at - stroke.last.at).distance < .01) return;
    if (stroke.length < 400) stroke.add(AssistTouch(at, ms));
  }

  void _pointerMove(PointerMoveEvent event, Size viewport) {
    final old = _pointers[event.pointer];
    if (old == null) return;
    _pointers[event.pointer] = event.localPosition;
    _record(event);
    if (_pointers.length != 2 || _tabletFingers) return;
    final other = _pointers.entries.firstWhere((entry) => entry.key != event.pointer).value;
    final distance = (old - other).distance;
    if (distance < 1) return;

    final nextZoom = (_zoom * (event.localPosition - other).distance / distance)
        .clamp(1.0, 5.0).toDouble();
    final factor = nextZoom / _zoom;
    final center = viewport.center(Offset.zero);
    final oldMidpoint = (old + other) / 2 - center;
    final midpoint = (event.localPosition + other) / 2 - center;
    final wanted = midpoint - (oldMidpoint - _pan) * factor;

    final box = _imageBox;
    if (box == null) return;
    final topLeft = box.localToGlobal(Offset.zero);
    final bottomRight = box.localToGlobal(box.size.bottomRight(Offset.zero));
    final renderedFactor = nextZoom / _renderedZoom;
    final halfWidth = ((bottomRight.dx - topLeft.dx) * renderedFactor - viewport.width) / 2;
    final halfHeight = ((bottomRight.dy - topLeft.dy) * renderedFactor - viewport.height) / 2;
    final xLimit = halfWidth > 0 ? halfWidth : 0.0;
    final yLimit = halfHeight > 0 ? halfHeight : 0.0;
    setState(() {
      _zoom = nextZoom;
      _pan = Offset(
        wanted.dx.clamp(-xLimit, xLimit).toDouble(),
        wanted.dy.clamp(-yLimit, yLimit).toDouble(),
      );
    });
  }

  void _pointerUp(PointerUpEvent event) {
    _record(event);
    _pointers.remove(event.pointer);
    if (_pointers.isNotEmpty || (_usingTwoFingers && !_tabletFingers)) return;
    final start = _gestureStart;
    final token = _touchedFrame;
    _gestureStart = null;
    final strokes = _strokes.values.toList();
    _strokes.clear();
    if (start == null || token == null || strokes.isEmpty) return;
    final end = _clock.elapsedMilliseconds;
    // A finger held still still counts until it lifts: that makes a long press.
    for (final stroke in strokes) {
      if (stroke.last.ms < end) stroke.add(AssistTouch(stroke.last.at, end));
    }
    unawaited(widget.assist.sendStrokes(token, strokes));
  }

  void _pointerCancel(PointerCancelEvent event) {
    _pointers.remove(event.pointer);
    _strokes.clear();
    _gestureStart = null;
  }

  @override
  Widget build(BuildContext context) {
    final assist = widget.assist;
    final image = assist.image;
    return Column(
      children: [
        Expanded(
          child: !assist.family || image == null
              ? Center(
                  child: assist.connected ? Text(
                    assist.family ? '請在平板開啟「我在」或陪伴首頁已選取的應用' : '家人正在遠端協助',
                    textAlign: TextAlign.center,
                  ) : const CircularProgressIndicator(semanticsLabel: '正在建立遠端協助'),
                )
              : LayoutBuilder(builder: (context, bounds) {
                  _renderedZoom = _zoom;
                  return Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: _pointerDown,
                    onPointerMove: (event) => _pointerMove(event, bounds.biggest),
                    onPointerUp: _pointerUp,
                    onPointerCancel: _pointerCancel,
                    child: ClipRect(
                      child: Transform.translate(
                        offset: _pan,
                        child: Transform.scale(
                          scale: _zoom,
                          child: Center(
                            child: FittedBox(
                              fit: BoxFit.contain,
                              child: Image.memory(image, key: _imageKey, gaplessPlayback: true),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              children: [
                if (assist.family) ...[
                  IconButton.outlined(
                    onPressed: image == null ? null : assist.goBack,
                    icon: const Icon(Icons.arrow_back),
                    tooltip: '返回上一頁',
                  ),
                  if (assist.fullDisplay)
                    IconButton.outlined(
                      onPressed: image == null ? null : assist.openNotifications,
                      icon: const Icon(Icons.notifications_outlined),
                      tooltip: '開啟平板通知欄',
                    ),
                  IconButton(
                    isSelected: _tabletFingers,
                    style: IconButton.styleFrom(side: BorderSide(color: Theme.of(context).colorScheme.outline)),
                    onPressed: image == null ? null : () => setState(() => _tabletFingers = !_tabletFingers),
                    icon: const Icon(Icons.pinch_outlined),
                    selectedIcon: const Icon(Icons.pinch),
                    tooltip: _tabletFingers ? '雙指操作平板中：縮放地圖或照片' : '雙指操作平板（縮放地圖或照片）',
                  ),
                  IconButton.outlined(
                    onPressed: _zoom == 1 ? null : () => setState(() {
                      _zoom = 1;
                      _pan = Offset.zero;
                    }),
                    icon: const Icon(Icons.fit_screen_outlined),
                    tooltip: '縮放重設',
                  ),
                ],
                FilledButton(onPressed: widget.onEnd, child: const Text('停止協助')),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
