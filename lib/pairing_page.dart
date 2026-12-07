import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'mailbox.dart';

class PairingPage extends StatefulWidget {
  const PairingPage({required this.role, super.key});
  final String role;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> {
  final _storage = const FlutterSecureStorage();
  final _seen = <String, int>{};
  Device? _device;
  Peer? _peer;
  LiveRelay? _relay;
  Timer? _callTimer;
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
            if (!ready && _callId != null) _finish('連線中斷，來電測試已停止。');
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
    _callTimer?.cancel();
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

  void _finish(String status) {
    _callTimer?.cancel();
    _callId = null;
    _messageId = null;
    _countdown = 0;
    _status = status;
  }

  Future<String> _call(Peer peer) async {
    final callId = newToken(16);
    _callId = callId;
    try {
      _messageId = await _relay!.send(peer, 'call', callId);
      if (!mounted || _callId != callId) return '來電測試已停止。';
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
    if (widget.role == 'family' && callId == _callId) {
      if (message['kind'] == 'accepted') {
        setState(() => _finish('陪伴端已自動接受測試來電。'));
      } else if (message['kind'] == 'declined') {
        setState(() => _finish('陪伴端已拒絕測試來電。'));
      }
    } else if (widget.role == 'companion' && message['kind'] == 'call' && _callId == null) {
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      setState(() {
        _callId = callId;
        _countdown = 5;
        _status = '家人端正在呼叫。';
      });
      unawaited(SystemSound.play(SystemSoundType.alert));
      _callTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted || _callId != callId) {
          timer.cancel();
        } else if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
          setState(() => _finish('App 已離開前景，測試來電停止。'));
        } else if (_countdown <= 1) {
          unawaited(_reply(peer, true));
        } else {
          setState(() => _countdown--);
        }
      });
    }
  }

  Future<void> _reply(Peer peer, bool accepted) async {
    final callId = _callId;
    if (callId == null) return;
    setState(() => _finish('正在回覆家人端…'));
    try {
      await _relay!.send(peer, accepted ? 'accepted' : 'declined', callId);
      if (mounted && _callId == null) setState(() {
        _status = accepted ? '已自動接受測試來電。' : '已拒絕測試來電。';
      });
    } catch (_) {
      if (mounted && _callId == null) setState(() => _status = '無法送出回覆。');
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
    return Scaffold(
      appBar: AppBar(title: Text('$role · 配對測試')),
      body: SafeArea(
        child: _loading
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
                          child: const Text('發起測試來電'),
                        )
                      else if (_countdown > 0) ...[
                        Text('$_countdown 秒後自動接受',
                          style: Theme.of(context).textTheme.headlineMedium),
                        OutlinedButton(onPressed: () => _reply(peer, false), child: const Text('拒絕')),
                      ] else
                        const Text('保持此畫面開啟，等待家人端來電。'),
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
