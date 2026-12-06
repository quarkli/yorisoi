import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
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
  final _origin = TextEditingController(text: 'http://127.0.0.1:8080');
  final _setup = TextEditingController();
  final _seen = <String>{};
  Device? _device;
  Peer? _peer;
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
      final stored = await _storage.read(key: 'device.v1');
      final peer = await _storage.read(key: 'peer.v1');
      _device = stored == null ? null : Device.fromJson(jsonDecode(stored) as Map<String, dynamic>);
      _peer = _device == null || peer == null ? null : Peer.fromJson(jsonDecode(peer) as Map<String, dynamic>);
    } catch (_) {
      _storageError = true;
      _status = '無法讀取裝置設定。';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _origin.dispose();
    _setup.dispose();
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
    } on HttpException catch (error) {
      if (mounted) _status = error.message;
    } catch (_) {
      if (mounted) _status = '操作未完成。請確認網路或裝置設定後再試。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String> _register() async {
    final token = _setup.text.trim();
    if (token.isEmpty) throw const FormatException('請輸入設定憑證。');
    final device = await Mailbox(mailboxOrigin(_origin.text)).provision(widget.role, token);
    await _storage.write(key: 'device.v1', value: jsonEncode(device.toJson()));
    if (mounted) {
      _device = device;
      _setup.clear();
    }
    return '裝置已註冊。請用兩台手機互相掃描配對碼。';
  }

  Future<String?> _scan(Device device) async {
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _ScannerPage()),
    );
    if (!mounted || raw == null) return null;
    if (raw.length > 2048) throw const FormatException('配對資料格式錯誤。');
    final json = jsonDecode(raw);
    if (json is! Map<String, dynamic> || json['v'] != 1 ||
        json['origin'] != device.origin.toString()) {
      throw const FormatException('兩台裝置必須使用同一個信箱網址。');
    }
    final peer = Peer.fromJson(json);
    if (peer.id == device.address.id || peer.role == device.address.role) {
      throw const FormatException('請掃描另一種角色的裝置。');
    }
    await device.keyFor(peer);
    if (!mounted) return null;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('確認配對'),
        content: SelectableText('確認這是你手上的另一台裝置。\n${peer.id}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('確認')),
        ],
      ),
    );
    if (accepted != true || !mounted) return null;
    await _storage.write(key: 'peer.v1', value: jsonEncode(peer.toJson()));
    if (mounted) {
      _peer = peer;
      _seen.clear();
      _showQr = false;
    }
    return '已儲存配對。請確認另一端也完成掃描。';
  }

  @override
  Widget build(BuildContext context) {
    final device = _device;
    final peer = _peer;
    final role = widget.role == 'family' ? '家人端' : '陪伴端';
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
                  else if (device == null) ...[
                    TextField(controller: _origin, autocorrect: false, keyboardType: TextInputType.url,
                        decoration: const InputDecoration(labelText: '信箱伺服器網址')),
                    TextField(controller: _setup, obscureText: true, enableSuggestions: false,
                        autocorrect: false, decoration: const InputDecoration(labelText: '設定憑證')),
                    const SizedBox(height: 20),
                    FilledButton(onPressed: _busy ? null : () => _run(_register),
                        child: const Text('註冊這台裝置')),
                  ] else if (device.address.role != widget.role)
                    const Text('這台裝置已設定成另一種角色。請返回並選擇原本的角色。')
                  else ...[
                    const Text('本機裝置 ID'),
                    SelectableText(device.address.id),
                    const SizedBox(height: 16),
                    OutlinedButton(
                      onPressed: _busy ? null : () => setState(() => _showQr = !_showQr),
                      child: Text(_showQr ? '隱藏本機配對碼' : '顯示本機配對碼'),
                    ),
                    if (_showQr)
                      Center(child: QrImageView(data: device.pairingCode, size: 260, backgroundColor: Colors.white)),
                    FilledButton(onPressed: _busy ? null : () => _run(() => _scan(device)),
                        child: Text(peer == null ? '掃描對方配對碼' : '重新配對')),
                    if (peer != null) ...[
                      const SizedBox(height: 16),
                      const Text('已配對裝置 ID'),
                      SelectableText(peer.id),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: _busy ? null : () => _run(() async {
                          await Mailbox(device.origin).sendTest(device, peer);
                          return '測試訊息已送至信箱。';
                        }),
                        child: const Text('傳送測試訊息'),
                      ),
                      OutlinedButton(
                        onPressed: _busy ? null : () => _run(() async {
                          final count = await Mailbox(device.origin).receiveTests(device, peer, _seen);
                          return count == 0 ? '沒有新的配對測試訊息。' : '已驗證並收到 $count 則測試訊息。';
                        }),
                        child: const Text('查看測試訊息'),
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
