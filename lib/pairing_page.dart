import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'mailbox.dart';
import 'video_call.dart';

class PairingPage extends StatefulWidget {
  const PairingPage({required this.role, super.key});
  final String role;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> with WidgetsBindingObserver {
  final _storage = const FlutterSecureStorage();
  final _seen = <String, int>{};
  Device? _device;
  Peer? _peer;
  LiveRelay? _relay;
  Timer? _callTimer;
  VideoCall? _video;
  Timer? _connectionTimer;
  Timer? _volumeTimer;
  String? _volumeRequest;
  int _companionVolume = 100;
  Timer? _pairingTimer;
  PairingSignal? _incoming;
  ({String id, String target, String? key})? _outgoing;
  String? _pairingMessageId;
  String? _pairingReplyMessageId;
  String? _callId;
  String? _messageId;
  int _countdown = 0;
  bool _online = false;
  bool _loading = true;
  bool _busy = false;
  bool _showQr = false;
  bool _storageError = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    try {
      final stored = await _storage.read(key: 'device.v2');
      final peer = await _storage.read(key: 'peer.v2');
      final device = stored == null
          ? await Device.generate(widget.role)
          : Device.fromJson(jsonDecode(stored) as Map<String, dynamic>);
      if (stored == null) {
        await _storage.write(key: 'device.v2', value: jsonEncode(device.toJson()));
      }
      if (!mounted) return;
      _device = device;
      _peer = peer == null ? null : Peer.fromJson(jsonDecode(peer) as Map<String, dynamic>);
      if (device.address.role == widget.role) {
        _relay = LiveRelay(device, (ready) {
          if (!mounted) return;
          setState(() {
            _online = ready;
            if (!ready && _callId != null) _finish('連線中斷，通話已結束。');
          });
        }, _onFrame);
        unawaited(_relay!.connect());
      }
    } catch (_) {
      _storageError = true;
      _status = '無法讀取裝置設定。';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _callTimer?.cancel();
    _connectionTimer?.cancel();
    _volumeTimer?.cancel();
    final video = _video;
    if (video != null) unawaited(_disposeVideo(video));
    _pairingTimer?.cancel();
    _relay?.close();
    super.dispose();
  }

  Future<void> _run(Future<String?> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final status = await action();
      if (mounted && status != null) _status = status;
    } on FormatException catch (error) {
      if (mounted) _status = error.message;
    } catch (_) {
      if (mounted) _status = '操作未完成。請確認網路或裝置設定後再試。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && _callId != null) {
      _endCall('App 已離開前景，通話已結束。');
    }
  }

  Future<void> _disposeVideo(VideoCall video) async {
    try {
      await video.close();
    } catch (error) {
      debugPrint('Unable to release a video call resource: ${error.runtimeType}');
    }
  }

  void _finish(String status) {
    _callTimer?.cancel();
    _connectionTimer?.cancel();
    _volumeTimer?.cancel();
    _volumeRequest = null;
    _companionVolume = 100;
    final video = _video;
    _video = null;
    if (video != null) unawaited(_disposeVideo(video));
    _callId = null;
    _messageId = null;
    _countdown = 0;
    _status = status;
  }

  Future<String> _call(Peer peer) async {
    final callId = newToken(16);
    _callId = callId;
    try {
      _messageId = await _relay!.send(peer, 'video-invite', callId);
      if (!mounted || _callId != callId) return '通話已結束。';
      _callTimer = Timer(const Duration(seconds: 20), () {
        if (mounted) setState(() => _finish('對方未接通。'));
      });
      return '正在呼叫配對裝置…';
    } catch (_) {
      _finish('無法送出來電，請確認連線。');
      return _status;
    }
  }

  Future<void> _onFrame(Map<String, dynamic> frame) async {
    if (!mounted) return;
    final messageId = frame['messageId'];
    if (frame['type'] == 'delivery') {
      if (messageId == _messageId && frame['sent'] == false) {
        setState(() => _finish('對方目前未連線。'));
      }
      if (messageId == _pairingMessageId && frame['sent'] == false) {
        setState(() => _clearPairing('陪伴端目前未連線。請開啟陪伴端 App 後再試。'));
      }
      if (messageId == _pairingReplyMessageId) {
        _pairingReplyMessageId = null;
        if (frame['sent'] == false) {
          setState(() => _status = '家人端未收到回覆。請讓家人端重新送出請求。');
        }
      }
      return;
    }
    final expiry = frame['expiresAt'];
    if (messageId is! String || expiry is! int) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _seen.removeWhere((_, expiry) => expiry <= now);
    if (_seen.containsKey(messageId) || expiry > now + 60000) return;
    final pairing = await _relay!.openPairing(frame);
    if (!mounted) return;
    if (pairing != null) {
      _seen[messageId] = expiry;
      await _onPairing(pairing);
      return;
    }
    final peer = _peer;
    if (peer == null) return;
    final message = await _relay!.open(peer, frame);
    if (!mounted || message == null || _peer != peer) return;
    final callId = message['callId'];
    if (callId is! String) return;
    _seen[messageId] = expiry;
    final kind = message['kind'];
    final family = widget.role == 'family';
    if (!family && kind == 'video-invite' && _callId == null) {
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      setState(() {
        _callId = callId;
        _countdown = 5;
        _status = '家人端正在發起視訊通話。';
      });
      unawaited(SystemSound.play(SystemSoundType.alert));
      _callTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted || _callId != callId) {
          timer.cancel();
        } else if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
          _endCall('App 已離開前景，來電已取消。');
        } else if (_countdown <= 1) {
          unawaited(_reply(peer, true));
        } else {
          setState(() => _countdown--);
        }
      });
      return;
    }
    if (callId != _callId) return;
    if (kind == 'video-end' || (family && kind == 'video-reject')) {
      setState(() => _finish(kind == 'video-end' ? '對方已結束通話。' : '陪伴端已拒絕來電。'));
      return;
    }
    if (family && kind == 'video-accept' && _video == null) {
      final video = _openVideo();
      unawaited(_createOffer(peer, callId, video));
      return;
    }
    final video = _video;
    if (video == null) return;
    if (kind == 'video-volume' && !family) {
      await _applyVolume(peer, callId, video, message);
      return;
    }
    if (kind == 'video-volume-result' && family) {
      _receiveVolumeResult(message);
      return;
    }
    if (family ? kind != 'video-answer' : kind != 'video-offer') return;
    try {
      final sdp = video.descriptionParts.add(message);
      if (sdp != null) unawaited(_receiveDescription(peer, callId, video, sdp));
    } catch (_) {
      _endCall('通話連線資料不完整。請再試一次。');
    }
  }

  VideoCall _openVideo() {
    _callTimer?.cancel();
    final video = VideoCall(
      onChanged: () {
        if (!mounted) return;
        if (_video?.connected == true) _connectionTimer?.cancel();
        setState(() {});
      },
      onFailure: () => _endCall('無法建立媒體連線。請確認兩端的網路後再試。'),
    );
    setState(() {
      _video = video;
      _countdown = 0;
    });
    _connectionTimer = Timer(const Duration(seconds: 65), () {
      if (_video == video) _endCall('連線逾時。請確認兩端的權限與網路後再試。');
    });
    return video;
  }

  Future<void> _reply(Peer peer, bool accepted) async {
    final callId = _callId;
    if (callId == null || _countdown == 0) return;
    if (accepted) {
      _openVideo();
    } else {
      setState(() => _finish('已拒絕來電。'));
    }
    try {
      await _relay!.send(peer, accepted ? 'video-accept' : 'video-reject', callId);
    } catch (_) {
      if (mounted && (accepted ? _callId == callId : _callId == null)) {
        setState(() => _finish('無法送出來電回覆。'));
      }
    }
  }

  Future<void> _createOffer(Peer peer, String callId, VideoCall video) async {
    try {
      await video.prepare();
      await _sendDescription(peer, callId, 'video-offer', await video.offer());
    } catch (_) {
      if (_video == video) _endCall('無法開啟攝影機或建立通話。請確認權限與網路。');
    }
  }

  Future<void> _receiveDescription(Peer peer, String callId, VideoCall video, String sdp) async {
    try {
      if (widget.role == 'family') {
        await video.acceptAnswer(sdp);
      } else {
        await video.prepare();
        await _sendDescription(peer, callId, 'video-answer', await video.answer(sdp));
      }
    } catch (_) {
      if (_video == video) _endCall('無法開啟攝影機或建立通話。請確認權限與網路。');
    }
  }

  Future<void> _sendDescription(Peer peer, String callId, String kind, String sdp) async {
    for (final part in splitCallDescription(sdp)) {
      if (!mounted || _callId != callId) return;
      await _relay!.send(peer, kind, callId, data: part);
    }
  }

  Future<void> _chooseCompanionVolume(VideoCall video) async {
    var selected = _companionVolume;
    final percent = await showDialog<int>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('陪伴端播放音量'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('$selected%'),
              Slider(
                value: selected.toDouble(),
                min: callVolumes.first.toDouble(),
                max: callVolumes.last.toDouble(),
                divisions: callVolumes.length - 1,
                label: '$selected%',
                onChanged: (value) => setDialogState(() => selected = value.round()),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, selected),
              child: const Text('套用'),
            ),
          ],
        ),
      ),
    );
    final callId = _callId;
    final peer = _peer;
    if (!mounted || _video != video || !video.connected || _volumeRequest != null ||
        percent == null || callId == null || peer == null) return;
    final request = newToken(16);
    setState(() => _volumeRequest = request);
    _volumeTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _volumeRequest == request) _volumeFailed();
    });
    try {
      await _relay!.send(peer, 'video-volume', callId, data: {
        'volumeRequest': request, 'percent': percent,
      });
    } catch (_) {
      if (mounted && _volumeRequest == request) _volumeFailed();
    }
  }

  Future<void> _applyVolume(Peer peer, String callId, VideoCall video, Map<String, dynamic> message) async {
    final request = message['volumeRequest'];
    final percent = message['percent'];
    if (request is! String || request.length != 22 || percent is! int ||
        !callVolumes.contains(percent)) return;
    var applied = false;
    try {
      applied = await video.setPlaybackVolume(percent);
    } catch (_) {
      // Report that playback gain could not be changed.
    }
    if (!mounted || _video != video) return;
    try {
      await _relay!.send(peer, 'video-volume-result', callId, data: {
        'volumeRequest': request, 'applied': applied, 'percent': video.playbackVolume,
      });
    } catch (_) {
      // The family side will time out without a response.
    }
  }

  void _receiveVolumeResult(Map<String, dynamic> message) {
    final percent = message['percent'];
    if (_volumeRequest == null || message['volumeRequest'] != _volumeRequest ||
        percent is! int || !callVolumes.contains(percent)) return;
    if (message['applied'] != true) {
      _volumeFailed();
      return;
    }
    _volumeTimer?.cancel();
    setState(() {
      _volumeRequest = null;
      _companionVolume = percent;
    });
  }

  void _volumeFailed() {
    _volumeTimer?.cancel();
    setState(() => _volumeRequest = null);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('陪伴端未確認音量調整。請確認兩端版本後再試。')),
    );
  }

  void _endCall(String status) {
    final callId = _callId;
    final peer = _peer;
    final relay = _relay;
    if (!mounted || callId == null) return;
    setState(() => _finish(status));
    if (peer != null && relay != null) unawaited(_notifyCallEnded(relay, peer, callId));
  }

  Future<void> _notifyCallEnded(LiveRelay relay, Peer peer, String callId) async {
    try {
      await relay.send(peer, 'video-end', callId);
    } catch (_) {
      // Capture and playback are already closed locally.
    }
  }

  Future<String?> _scan(Device device) async {
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _ScannerPage()),
    );
    if (!mounted || raw == null) return null;
    if (raw.length > 2048) throw const FormatException('配對資料格式錯誤。');
    final json = jsonDecode(raw);
    if (json is! Map<String, dynamic> || json['v'] != 2) {
      throw const FormatException('請掃描同版本 App 的配對碼。');
    }
    final peer = Peer.fromJson(json);
    if (peer.id == device.address.id || peer.role == device.address.role) {
      throw const FormatException('請掃描另一種角色的裝置。');
    }
    return _requestPairing(peer.id, expectedKey: peer.publicKey);
  }

  Future<String?> _enterId() async {
    String input = '';
    final target = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('輸入陪伴端裝置 ID'),
        content: TextField(
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (value) => input = value,
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, input), child: const Text('送出請求')),
        ],
      ),
    );
    if (target == null || !mounted) return null;
    return _requestPairing(target.trim());
  }

  Future<String?> _requestPairing(String target, {String? expectedKey}) async {
    if (!isDeviceId(target) || target == _device!.address.id) {
      throw const FormatException('請輸入有效的陪伴端裝置 ID。');
    }
    final id = newToken(16);
    setState(() {
      _outgoing = (id: id, target: target, key: expectedKey);
      _status = '等待陪伴端接受或拒絕配對…';
    });
    _pairingTimer = Timer(pairingRequestLifetime, () {
      if (mounted && _outgoing?.id == id) {
        setState(() => _clearPairing('配對請求已逾時，請再試一次。'));
      }
    });
    try {
      final messageId = await _relay!.sendPairing(target, PairingAction.request, id);
      if (_outgoing?.id == id) _pairingMessageId = messageId;
    } catch (_) {
      if (mounted && _outgoing?.id == id) {
        setState(() => _clearPairing('無法送出配對請求，請確認連線。'));
      }
    }
    return null;
  }

  Future<void> _onPairing(PairingSignal signal) async {
    if (signal.action == PairingAction.request) {
      if (_incoming != null || _callId != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final remaining = signal.expiry - DateTime.now().millisecondsSinceEpoch;
      if (remaining <= 0) return;
      setState(() => _incoming = signal);
      _pairingTimer = Timer(Duration(milliseconds: remaining), () {
        if (mounted && _incoming == signal) {
          setState(() => _clearPairing('配對請求已逾時。'));
        }
      });
      return;
    }
    final request = _outgoing;
    if (request == null || signal.requestId != request.id || signal.peer.id != request.target ||
        (request.key != null && request.key != signal.peer.publicKey)) return;
    _pairingTimer?.cancel();
    try {
      if (signal.action == PairingAction.accept) await _savePeer(signal.peer);
      if (mounted) setState(() => _clearPairing(signal.action == PairingAction.accept
          ? '配對完成。'
          : '陪伴端已拒絕配對。'));
    } catch (_) {
      if (mounted) setState(() => _clearPairing('無法儲存配對，請再試一次。'));
    }
  }

  Future<String?> _answerPairing(PairingSignal request, PairingAction action) async {
    if (_incoming != request || request.expiry <= DateTime.now().millisecondsSinceEpoch) {
      return '配對請求已逾時。';
    }
    _pairingTimer?.cancel();
    try {
      if (action == PairingAction.accept) await _savePeer(request.peer);
      _pairingReplyMessageId =
          await _relay!.sendPairing(request.peer.id, action, request.requestId);
      return action == PairingAction.accept ? '已接受配對。' : '已拒絕配對。';
    } finally {
      if (mounted) setState(() => _clearPairing(''));
    }
  }

  Future<void> _savePeer(Peer peer) async {
    await _device!.keyFor(peer);
    await _storage.write(key: 'peer.v2', value: jsonEncode(peer.toJson()));
    if (mounted) setState(() => _peer = peer);
  }

  void _clearPairing(String status) {
    _pairingTimer?.cancel();
    _incoming = null;
    _outgoing = null;
    _pairingMessageId = null;
    _status = status;
  }

  @override
  Widget build(BuildContext context) {
    final device = _device;
    final peer = _peer;
    final role = widget.role == 'family' ? '家人端' : '陪伴端';
    final family = widget.role == 'family';
    final incoming = _incoming;
    final canRequest = _online && !_busy && _callId == null && _outgoing == null;
    final video = _video;
    return PopScope(
      canPop: _callId == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _endCall('通話已結束。');
      },
      child: Scaffold(
        appBar: AppBar(title: Text(video == null ? role : '視訊通話')),
        body: SafeArea(
          child: video != null
              ? VideoCallPanel(
                  call: video,
                  hangUp: () => _endCall('通話已結束。'),
                  audioControl: family
                      ? OutlinedButton(
                          onPressed: !video.connected || _volumeRequest != null
                              ? null : () => _chooseCompanionVolume(video),
                          child: Text('陪伴音量 $_companionVolume%'),
                        )
                      : Text('播放音量 ${video.playbackVolume}%'),
                )
              : _loading
              ? const Center(child: CircularProgressIndicator())
              : ListView(
                  padding: const EdgeInsets.all(24),
                  children: [
                    if (_storageError)
                      const Text('請重新開啟應用後再試。')
                    else if (device == null)
                      const Text('未能建立裝置身分。')
                    else if (device.address.role != widget.role)
                      const Text('這台裝置已設定成另一種角色。請返回並選擇原本的角色。')
                    else ...[
                      Text(_online ? '即時轉送已連線' : '正在等待即時轉送連線…'),
                      const SizedBox(height: 12),
                      const Text('本機裝置 ID'),
                      SelectableText(device.address.id),
                      const SizedBox(height: 16),
                      if (family) ...[
                        FilledButton(
                          onPressed: canRequest ? () => _run(() => _scan(device)) : null,
                          child: const Text('掃描陪伴端配對碼'),
                        ),
                        OutlinedButton(
                          onPressed: canRequest ? () => _run(_enterId) : null,
                          child: const Text('輸入陪伴端 ID'),
                        ),
                      ] else ...[
                        OutlinedButton(
                          onPressed: _busy ? null : () => setState(() => _showQr = !_showQr),
                          child: Text(_showQr ? '隱藏本機配對碼' : '顯示本機配對碼'),
                        ),
                        if (_showQr)
                          Center(child: QrImageView(data: device.pairingCode, size: 260, backgroundColor: Colors.white)),
                        if (incoming != null) ...[
                          const SizedBox(height: 16),
                          const Text('家人端配對請求'),
                          SelectableText(incoming.peer.id),
                          if (peer != null && peer.id != incoming.peer.id)
                            const Text('接受後會更換目前已配對的家人端。'),
                          FilledButton(
                            onPressed: !_online || _busy || _callId != null ? null : () => _run(() => _answerPairing(incoming, PairingAction.accept)),
                            child: const Text('接受'),
                          ),
                          OutlinedButton(
                            onPressed: !_online || _busy ? null : () => _run(() => _answerPairing(incoming, PairingAction.reject)),
                            child: const Text('拒絕'),
                          ),
                        ],
                      ],
                      if (peer != null) ...[
                        const SizedBox(height: 16),
                        const Text('已配對裝置 ID'),
                        SelectableText(peer.id),
                        const SizedBox(height: 16),
                        if (widget.role == 'family')
                          FilledButton(
                            onPressed: !canRequest ? null : () => _run(() => _call(peer)),
                            child: const Text('發起視訊通話'),
                          )
                        else if (_countdown > 0) ...[
                          Text('$_countdown 秒後自動接受',
                            style: Theme.of(context).textTheme.headlineMedium),
                          OutlinedButton(onPressed: () => _reply(peer, false), child: const Text('拒絕')),
                        ] else
                          const Text('保持此畫面開啟，等待家人端來電。'),
                        if (family && _callId != null)
                          OutlinedButton(
                            onPressed: () => _endCall('已取消來電。'),
                            child: const Text('取消呼叫'),
                          ),
                      ],
                    ],
                    if (_busy) const LinearProgressIndicator(),
                    if (_status.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Semantics(liveRegion: true, child: Text(_status)),
                    ],
                  ],
                ),
        ),
      ),
    );
  }
}

class _ScannerPage extends StatefulWidget {
  const _ScannerPage();

  @override
  State<_ScannerPage> createState() => _ScannerPageState();
}

class _ScannerPageState extends State<_ScannerPage> {
  bool _found = false;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('掃描對方配對碼')),
    body: MobileScanner(onDetect: (capture) {
      if (_found || !mounted) return;
      for (final barcode in capture.barcodes) {
        final value = barcode.rawValue;
        if (value == null || value.isEmpty) continue;
        _found = true;
        Navigator.pop(context, value);
        break;
      }
    }),
  );
}
