import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

enum VoiceAssistantMode { question, help }

class VoiceAssistantPage extends StatefulWidget {
  const VoiceAssistantPage({super.key, required this.mode, required this.onExit});

  final VoiceAssistantMode mode;
  final VoidCallback onExit;

  @override
  State<VoiceAssistantPage> createState() => _VoiceAssistantPageState();
}

class _VoiceAssistantPageState extends State<VoiceAssistantPage> {
  static const _channel = MethodChannel('yorisoi/local_voice');
  bool _listening = false;
  String _heard = '';
  String _reply = '';

  Future<void> _listen() async {
    if (_listening) return;
    setState(() {
      _listening = true;
      _heard = '';
      _reply = '';
    });
    try {
      final heard = await _channel.invokeMethod<String>('listen');
      if (!mounted) return;
      final phrase = heard?.trim() ?? '';
      final reply = phrase.isEmpty
          ? '我沒有聽清楚，可以再說一次。'
          : '我聽到你說：$phrase。這是語音試用。';
      setState(() {
        _heard = phrase;
        _reply = reply;
      });
      await _channel.invokeMethod<void>('speak', reply);
    } on PlatformException catch (error) {
      if (mounted) setState(() => _reply = switch (error.code) {
        'permission' => '請允許麥克風權限後再試。',
        'unavailable' => '這台裝置目前無法在本機辨識語音。',
        _ => '這次未能辨識語音，請再試一次。',
      });
    } finally {
      if (mounted) setState(() => _listening = false);
    }
  }

  @override
  void dispose() {
    unawaited(_channel.invokeMethod<void>('stop').catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.mode == VoiceAssistantMode.help ? '需要幫忙' : '我有問題';
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(title, style: Theme.of(context).textTheme.headlineMedium),
            const SizedBox(height: 16),
            Text(_listening ? '請慢慢說，我正在聽。' : '語音初測：點一下麥克風，試著說一句話。'),
            if (_heard.isNotEmpty) SelectableText(_heard),
            if (_reply.isNotEmpty) Text(_reply),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _listening ? null : _listen,
              icon: const Icon(Icons.mic),
              label: const Text('開始說話'),
            ),
            TextButton(onPressed: widget.onExit, child: const Text('返回首頁')),
          ],
        ),
      ),
    );
  }
}
