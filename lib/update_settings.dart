import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class UpdateSettings extends StatefulWidget {
  const UpdateSettings({super.key, this.installBlocked = false});

  final bool installBlocked;

  static const _channel = MethodChannel('yorisoi/update');

  static Future<void> setCallActive(bool active) async {
    try {
      await _channel.invokeMethod<void>('callActive', {'value': active});
    } catch (_) {
      // Devices outside the Android update workflow do not expose this channel.
    }
  }

  /// Whether the page shows the home, whatever covers it: the slideshow may start then.
  static Future<void> setSlideshowHome(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('slideshowHome', enabled);
    } on MissingPluginException {
      // Only an attached Android activity hosts the launcher.
    } on PlatformException {
      // An activity may detach while the page is reporting its state.
    }
  }

  static Future<void> setCompanionHome(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('companionHome', enabled);
    } on MissingPluginException {
      // Only an attached Android activity hosts the launcher.
    } on PlatformException {
      // An activity may detach while the page is reporting its state.
    }
  }

  @override
  State<UpdateSettings> createState() => _UpdateSettingsState();
}

class _UpdateSettingsState extends State<UpdateSettings> {
  Timer? _poll;
  Map<String, dynamic>? _status;
  bool _busy = false;
  bool _reading = false;
  bool _available = true;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _poll = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_refresh()));
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_reading || !_available) return;
    _reading = true;
    try {
      final status = await UpdateSettings._channel.invokeMapMethod<String, dynamic>('status')
          .timeout(const Duration(seconds: 8));
      if (mounted && status != null) setState(() => _status = status);
    } on MissingPluginException {
      if (mounted) setState(() => _available = false);
    } catch (_) {
      // Retry on the next poll.
    } finally {
      _reading = false;
    }
  }

  Future<void> _command(String name, [Map<String, dynamic>? data]) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await UpdateSettings._channel.invokeMethod<dynamic>(name, data);
      if (!mounted) return;
      if (name == 'confirm' && result != true) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('目前無法開啟安裝確認，請稍後再試。')),
        );
      } else if (name == 'check') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已排程檢查更新。')),
        );
      }
      await _refresh();
    } on PlatformException catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.code == 'call_active'
            ? '請先結束通話或遠端協助，再安裝更新。'
            : '無法執行更新操作。請稍後再試。')),
      );
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('無法執行更新操作。請稍後再試。')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_available || _status == null) return const SizedBox.shrink();
    final state = _status!;
    final automatic = state['automatic'] == true;
    final canInstall = state['canInstall'] == true;
    final installBlocked = widget.installBlocked || state['callActive'] == true;
    final stage = state['stage'];
    final version = state['version'];
    final progress = state['progress'];
    final lastChecked = state['lastChecked'];
    final lastCheckTime = lastChecked is int && lastChecked > 0
        ? DateTime.fromMillisecondsSinceEpoch(lastChecked)
        : null;
    final message = switch (stage) {
      'checking' => '正在檢查更新…',
      'current' => '目前已是最新版。',
      'downloading' => progress is int && progress >= 0
          ? '下載 $version：$progress%'
          : '等待下載 $version…',
      'ready' when state['installRequested'] == true && canInstall =>
          '已下載並驗證 $version，回到主畫面後會自動安裝。',
      'ready' => automatic && canInstall && !installBlocked
          ? '已下載並驗證 $version，將於 App 退到背景，或預設陪伴首頁閒置時安裝。'
          : '已下載並驗證 $version。',
      'installing' => '已送交 Android 安裝。',
      'confirm' => 'Android 正等待確認安裝。',
      'rejected' => 'APK 驗證失敗。請重新下載。',
      'error' => '暫時無法取得更新。請稍後再試。',
      _ => null,
    };
    final busyStage = stage == 'checking' || stage == 'downloading' ||
        stage == 'installing' || stage == 'confirm';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('應用程式更新', style: Theme.of(context).textTheme.titleMedium),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('自動更新'),
          subtitle: const Text('透過 Wi-Fi 下載，背景或預設陪伴首頁閒置時安裝。'),
          value: automatic,
          onChanged: _busy ? null : (value) => _command('automatic', {'enabled': value}),
        ),
        if (message != null) Semantics(liveRegion: true, child: Text(message)),
        if (installBlocked)
          const Text('請先結束通話或遠端協助，再安裝更新。'),
        if (lastCheckTime != null)
          Text('上次成功檢查 ${MaterialLocalizations.of(context).formatShortDate(lastCheckTime)} '
              '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(lastCheckTime))}'),
        if (!canInstall && (automatic || stage == 'ready'))
          OutlinedButton(
            onPressed: _busy || installBlocked ? null : () => _command('permission'),
            child: const Text('允許安裝更新'),
          ),
        if (stage == 'ready' && canInstall)
          FilledButton(
            onPressed: _busy || installBlocked ? null : () => _command('install'),
            child: const Text('安裝已下載的更新'),
          )
        else if (stage == 'confirm')
          FilledButton(
            onPressed: _busy || installBlocked ? null : () => _command('confirm'),
            child: const Text('確認安裝'),
          ),
        if (stage != 'confirm')
          OutlinedButton(
            onPressed: _busy || busyStage ? null : () => _command('check'),
            child: const Text('檢查更新'),
          ),
      ],
    );
  }
}
