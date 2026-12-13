import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'device_permissions.dart';
import 'voice_orb.dart';

enum VoiceAssistantMode { question, help }

const _voiceChannel = MethodChannel('yorisoi/local_voice');
const _contactFamily = '語音暫時無法使用，請聯絡家人。';

class VoicePreparationDialog extends StatefulWidget {
  const VoicePreparationDialog({super.key});

  @override
  State<VoicePreparationDialog> createState() => _VoicePreparationDialogState();
}

class _VoicePreparationDialogState extends State<VoicePreparationDialog> {
  String _status = 'checking';
  bool _checking = false;
  bool _testing = false;
  bool _testNeedsDownload = false;
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    unawaited(_check());
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    _refresh?.cancel();
    String status;
    try {
      status = await _voiceChannel.invokeMethod<String>('check') ?? 'unavailable';
    } on PlatformException {
      status = 'unavailable';
    } on MissingPluginException {
      status = 'unavailable';
    }
    if (!mounted) return;
    _checking = false;
    if (status == 'ready') _testNeedsDownload = false;
    if (status == 'test' && _testNeedsDownload) status = 'needs_download';
    setState(() => _status = status);
    if (status == 'downloading') {
      _refresh = Timer(const Duration(seconds: 3), _check);
    }
  }

  Future<void> _download() async {
    _refresh?.cancel();
    setState(() {
      _testNeedsDownload = false;
      _status = 'downloading';
    });
    try {
      await _voiceChannel.invokeMethod<void>('download');
      if (mounted) await _check();
    } on PlatformException catch (error) {
      if (mounted) setState(() => _status = error.code);
    }
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_testing) {
      return Dialog(
        child: VoiceAssistantPanel(
          mode: VoiceAssistantMode.question,
          test: true,
          onNeedsDownload: () => _testNeedsDownload = true,
          onExit: () {
            setState(() => _testing = false);
            unawaited(_check());
          },
        ),
      );
    }
    final message = switch (_status) {
      'checking' => '正在檢查繁體中文（台灣）語音資料。',
      'ready' => '語音已就緒，現在可以從首頁使用。',
      'test' => '請試說一句話，確認裝置聽得到你說話，也能朗讀。',
      'needs_download' => '需要下載繁體中文（台灣）語音資料。請連上網路後下載。',
      'downloading' => '正在等待 Android 下載語音資料。若系統詢問是否下載，請確認。',
      'download_failed' => '語音資料下載未完成。請確認網路連線後重試。',
      'download_unavailable' => '此 Android 版本需在系統語音設定中下載繁體中文（台灣）語音資料。',
      _ => '這台裝置目前無法使用本機語音辨識。',
    };
    return AlertDialog(
      title: const Text('語音準備'),
      content: SingleChildScrollView(child: Text(message)),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('關閉'),
        ),
        if (_status != 'checking' && _status != 'ready')
          TextButton(
            onPressed: _status == 'downloading' ? null : () => unawaited(_check()),
            child: const Text('重新檢查'),
          ),
        if (_status == 'needs_download' || _status == 'download_failed')
          FilledButton(
            onPressed: _download,
            child: const Text('下載語音資料'),
          ),
        if (_status == 'test' || _status == 'ready')
          FilledButton(
            onPressed: () => setState(() => _testing = true),
            child: const Text('開始試說'),
          ),
      ],
    );
  }
}

class VoiceAssistantPanel extends StatefulWidget {
  const VoiceAssistantPanel({
    super.key,
    required this.mode,
    required this.onExit,
    this.test = false,
    this.onNeedsDownload,
  });

  final VoiceAssistantMode mode;
  final VoidCallback onExit;
  final bool test;
  final VoidCallback? onNeedsDownload;

  @override
  State<VoiceAssistantPanel> createState() => _VoiceAssistantPanelState();
}

class _VoiceAssistantPanelState extends State<VoiceAssistantPanel> {
  bool _working = false;
  bool _listening = true;
  bool _unavailable = false;
  String _heard = '';
  String _reply = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_listen());
    });
  }

  Future<void> _listen() async {
    if (_working) return;
    setState(() {
      _working = true;
      _listening = true;
      _heard = '';
      _reply = '';
    });
    try {
      final granted = await DevicePermissions.guide(context, DevicePermissions.microphone,
        title: '開啟語音助理的麥克風',
        explanation: '允許使用麥克風後，語音助理才能聽見你說的話。',
      );
      if (!mounted) return;
      if (!granted) {
        setState(() => _reply = '請允許麥克風權限後再試。');
        return;
      }
      final heard = await _voiceChannel.invokeMethod<String>(
        'listen',
        {'test': widget.test},
      );
      if (!mounted) return;
      final phrase = heard?.trim() ?? '';
      if (phrase.isEmpty) {
        setState(() => _reply = '我沒有聽清楚，可以再說一次。');
        return;
      }
      final reply = '我聽到你說，$phrase。';
      setState(() {
        _listening = false;
        _heard = phrase;
        _reply = reply;
      });
      await _voiceChannel.invokeMethod<void>(
        'speak',
        {'text': reply, 'test': widget.test},
      );
      if (mounted && widget.test) {
        setState(() => _reply = '試說完成，語音已就緒。');
      }
    } on PlatformException catch (error) {
      if (!mounted) return;
      if (error.code == 'language_unavailable') widget.onNeedsDownload?.call();
      final needsSetup = switch (error.code) {
        'not_ready' || 'permission' || 'unavailable' || 'language_unsupported' ||
        'language_unavailable' || 'speech_output' => true,
        _ => false,
      };
      setState(() {
        _unavailable = !widget.test && needsSetup;
        _reply = _unavailable ? _contactFamily : switch (error.code) {
          'permission' => '請允許麥克風權限後再試。',
          'unavailable' => '無法啟動本機語音辨識服務，請確認系統設定。',
          'language_unsupported' => '這台裝置的本機語音辨識不支援繁體中文（台灣）。',
          'language_unavailable' => '繁體中文（台灣）語音資料尚未就緒。請返回「語音準備」下載。',
          'speech_output' => '無法朗讀。請在 Android 的文字轉語音設定安裝中文離線語音，再試一次。',
          'busy' => '語音辨識服務忙碌中，請稍後再試。',
          _ => '這次未能辨識語音，請再試一次。',
        };
      });
    } on MissingPluginException {
      if (mounted) {
        setState(() {
          _unavailable = true;
          _reply = widget.test ? '這台裝置目前無法使用本機語音辨識。' : _contactFamily;
        });
      }
    } finally {
      if (mounted) setState(() {
        _working = false;
        _listening = false;
      });
    }
  }

  @override
  void dispose() {
    unawaited(_voiceChannel.invokeMethod<void>('stop').catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.test
        ? '試說一句話'
        : widget.mode == VoiceAssistantMode.help ? '需要幫忙' : '我有問題';
    return Center(
      heightFactor: 1,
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
                if (_listening)
                  Text(widget.test ? '請說「你好，我在」。' : '請慢慢說，我正在聽。'),
                if (_heard.isNotEmpty) SelectableText(_heard),
                if (_reply.isNotEmpty) Text(_reply),
                const SizedBox(height: 24),
                if (!_unavailable)
                  FilledButton(
                    onPressed: _working || _listening ? null : () => unawaited(_listen()),
                    style: FilledButton.styleFrom(
                      shape: const CircleBorder(),
                      minimumSize: const Size.square(88),
                    ),
                    child: Semantics(
                      label: _listening ? '正在聆聽' : '再說一次',
                      child: VoiceOrb(
                        size: 58,
                        motion: _listening ? VoiceOrbMotion.listening : VoiceOrbMotion.idle,
                        warm: widget.mode == VoiceAssistantMode.help,
                      ),
                    ),
                  ),
                TextButton(
                  onPressed: widget.onExit,
                  child: Text(widget.test ? '返回語音準備' : '結束語音'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
