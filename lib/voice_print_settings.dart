import 'dart:async';

import 'package:flutter/material.dart';

import 'voice_print.dart';

/// Settings → 聲紋管理 on the companion tablet: who the voice assistant can
/// recognise. Voiceprints are made and kept on this tablet only.
class VoicePrintSettingsPage extends StatefulWidget {
  const VoicePrintSettingsPage({super.key, required this.elderName});

  /// How the person this tablet is for is called, to prefill their name.
  final String elderName;

  @override
  State<VoicePrintSettingsPage> createState() => _VoicePrintSettingsPageState();
}

class _VoicePrintSettingsPageState extends State<VoicePrintSettingsPage> {
  VoicePrintPeople? _status;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh(prepare: true));
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh({bool prepare = false}) async {
    final status = await VoicePrint.people(prepare: prepare) ??
        const VoicePrintPeople(model: 'unsupported', calibrate: false, people: []);
    if (!mounted) return;
    setState(() => _status = status);
    _poll?.cancel();
    if (status.model == 'downloading') {
      _poll = Timer(const Duration(seconds: 2), () => unawaited(_refresh()));
    }
  }

  Future<void> _add() async {
    final hasElder = _status?.people.any((person) => person.role == 'elder') ?? false;
    final who = await showDialog<({String name, String role})>(
      context: context,
      builder: (_) => _WhoDialog(elderName: widget.elderName, elderEnrolled: hasElder),
    );
    if (who == null || !mounted) return;
    final saved = await Navigator.of(context).push<bool>(MaterialPageRoute(
      builder: (_) => VoicePrintEnrollPage(name: who.name, role: who.role),
    ));
    if (!mounted) return;
    if (saved == true) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已登錄 ${who.name} 的聲紋')));
    }
    await _refresh();
  }

  Future<void> _remove(VoicePrintPerson person) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('刪除聲紋？'),
        content: Text('刪除後，語音助理不再分辨 ${person.name} 的聲音。之後可以重新登錄。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('刪除')),
        ],
      ),
    );
    if (confirmed != true) return;
    await VoicePrint.remove(person.id);
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    return Scaffold(
      appBar: AppBar(title: const Text('聲紋管理')),
      body: status == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  '登錄家人的聲紋後，語音助理可以分辨是誰在說話。聲紋只保存在這台平板上，'
                  '不會上傳，也不保存錄音；可以隨時刪除。目前只用於記錄與改善辨識，不會改變語音助理的回應。',
                ),
                const SizedBox(height: 16),
                if (status.model == 'unsupported')
                  const ListTile(
                    leading: Icon(Icons.info_outline),
                    title: Text('這台裝置不支援聲紋辨識'),
                  )
                else if (status.model != 'ready')
                  ListTile(
                    leading: const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 3)),
                    title: const Text('正在下載聲紋模型（約 28 MB）'),
                    subtitle: status.model == 'missing'
                        ? const Text('請確認已連上網路。')
                        : const Text('下載完成後就可以登錄。'),
                    trailing: status.model == 'missing'
                        ? TextButton(onPressed: () => _refresh(prepare: true), child: const Text('重試'))
                        : null,
                  ),
                for (final person in status.people)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(person.role == 'elder' ? Icons.elderly : Icons.person_outline),
                    title: Text(person.name),
                    subtitle: Text([
                      person.role == 'elder' ? '長輩本人' : '家人',
                      if (person.adapted.contains('docked')) '已適應接底座',
                      if (person.adapted.contains('handheld')) '已適應手持',
                    ].join('・')),
                    trailing: IconButton(
                      tooltip: '刪除聲紋',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => _remove(person),
                    ),
                  ),
                if (status.people.isEmpty && status.model == 'ready')
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Text('還沒有登錄任何聲紋。建議先登錄長輩本人。'),
                  ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: status.model == 'ready' ? _add : null,
                  icon: const Icon(Icons.record_voice_over_outlined),
                  label: const Text('新增聲紋'),
                ),
                const SizedBox(height: 16),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('自動校正'),
                  subtitle: const Text('對話中確定是誰在說話時，補充他在這台平板上的聲音（接底座、手持），讓辨識越來越準。'),
                  value: status.calibrate,
                  onChanged: (on) async {
                    await VoicePrint.calibrate(on);
                    await _refresh();
                  },
                ),
              ],
            ),
    );
  }
}

class _WhoDialog extends StatefulWidget {
  const _WhoDialog({required this.elderName, required this.elderEnrolled});
  final String elderName;
  final bool elderEnrolled;

  @override
  State<_WhoDialog> createState() => _WhoDialogState();
}

class _WhoDialogState extends State<_WhoDialog> {
  late String _role = widget.elderEnrolled ? 'family' : 'elder';
  late final _name = TextEditingController(text: widget.elderEnrolled ? '' : widget.elderName);
  bool _agreed = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final name = _name.text.trim();
    return AlertDialog(
      title: const Text('登錄誰的聲紋？'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'elder', label: Text('長輩本人')),
                ButtonSegment(value: 'family', label: Text('家人')),
              ],
              selected: {_role},
              onSelectionChanged: (value) => setState(() {
                _role = value.first;
                if (_role == 'elder' && _name.text.trim().isEmpty) _name.text = widget.elderName;
              }),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _name,
              decoration: const InputDecoration(labelText: '稱呼', hintText: '例如：老爹、小平'),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _agreed,
              onChanged: (value) => setState(() => _agreed = value == true),
              title: const Text('本人同意在這台平板保存聲紋，用來分辨是誰在跟語音助理說話。'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: name.isEmpty || !_agreed ? null : () => Navigator.pop(context, (name: name, role: _role)),
          child: const Text('開始'),
        ),
      ],
    );
  }
}

/// Reads four short sentences aloud, one at a time.
class VoicePrintEnrollPage extends StatefulWidget {
  const VoicePrintEnrollPage({super.key, required this.name, required this.role});
  final String name;
  final String role;

  @override
  State<VoicePrintEnrollPage> createState() => _VoicePrintEnrollPageState();
}

const enrollmentSentences = [
  '今天天氣很好，我想出去走一走。',
  '請幫我打電話給家裡的人。',
  '早上吃了稀飯和青菜，中午想吃麵。',
  '晚上記得提醒我吃藥，謝謝你。',
];

class _VoicePrintEnrollPageState extends State<VoicePrintEnrollPage> {
  int _index = 0;
  int _accepted = 0;
  bool _recording = false;
  bool _working = false;
  String? _notice;
  Timer? _limit;

  @override
  void dispose() {
    _limit?.cancel();
    if (_recording) unawaited(VoicePrint.recordStop());
    if (_accepted < enrollmentSentences.length) unawaited(VoicePrint.enrollCancel());
    super.dispose();
  }

  Future<void> _start() async {
    setState(() => _notice = null);
    if (!await VoicePrint.recordStart()) {
      if (mounted) setState(() => _notice = '無法使用麥克風，請稍後再試。');
      return;
    }
    if (!mounted) return;
    setState(() => _recording = true);
    // Each sentence takes a few seconds; stop by itself if no one taps.
    _limit = Timer(const Duration(seconds: 9), () => unawaited(_stop()));
  }

  Future<void> _stop() async {
    if (!_recording) return;
    _limit?.cancel();
    setState(() {
      _recording = false;
      _working = true;
    });
    final outcome = await VoicePrint.recordStop();
    if (!mounted) return;
    if (outcome == null || !outcome.ok) {
      setState(() {
        _working = false;
        _notice = '聲音太短或太小，請靠近一點，再念一次。';
      });
      return;
    }
    _accepted++;
    if (_index + 1 < enrollmentSentences.length) {
      setState(() {
        _index++;
        _working = false;
      });
      return;
    }
    final saved = await VoicePrint.enrollSave(widget.name, widget.role);
    if (!mounted) return;
    if (saved) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _working = false;
        _notice = '登錄沒有完成，請重新開始。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text('登錄 ${widget.name} 的聲紋')),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('第 ${_index + 1} / ${enrollmentSentences.length} 句', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(
                widget.role == 'elder' ? '請長輩本人用平常的聲音念出下面這句話：' : '請 ${widget.name} 用平常的聲音念出下面這句話：',
              ),
              const Spacer(),
              Text(
                enrollmentSentences[_index],
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.bold, height: 1.5),
              ),
              const Spacer(),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(_notice!, textAlign: TextAlign.center,
                      style: TextStyle(color: theme.colorScheme.error, fontSize: 18)),
                ),
              SizedBox(
                height: 72,
                child: _working
                    ? const Center(child: CircularProgressIndicator())
                    : FilledButton.icon(
                        onPressed: _recording ? _stop : _start,
                        icon: Icon(_recording ? Icons.stop_rounded : Icons.mic_rounded, size: 32),
                        label: Text(_recording ? '念完了' : '開始念', style: const TextStyle(fontSize: 24)),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
