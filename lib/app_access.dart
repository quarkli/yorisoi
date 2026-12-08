import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'care_settings.dart';

enum FamilyAccess { manager, member }

abstract final class AppBiometrics {
  // Retain the setting selected on prior versions.
  static const enabledKey = 'family.settings.fingerprint.v1';
  static const channel = MethodChannel('yorisoi/family');

  static Future<bool> available() async {
    try {
      return await channel.invokeMethod<bool>('biometricsAvailable') == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> authenticate() async {
    try {
      return await channel.invokeMethod<String>('authenticateApp') == 'unlocked';
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> waitForFocus(bool Function() active) async {
    // Android can deliver a biometric result before Flutter regains focus.
    for (var attempt = 0; active() && attempt < 20; attempt++) {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == null || lifecycle == AppLifecycleState.resumed) return true;
      if (lifecycle != AppLifecycleState.inactive) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return false;
  }
}

class AppPasswordPage extends StatefulWidget {
  const AppPasswordPage({
    super.key,
    required this.password,
    required this.create,
    required this.onVerified,
    this.onBiometric,
    this.change = false,
  }) : assert(!create || !change);

  final SettingsPassword password;
  final bool create;
  final bool change;
  final VoidCallback onVerified;
  final Future<bool> Function()? onBiometric;

  @override
  State<AppPasswordPage> createState() => _AppPasswordPageState();
}

class _AppPasswordPageState extends State<AppPasswordPage> with WidgetsBindingObserver {
  final _currentPassword = TextEditingController();
  final _input = TextEditingController();
  final _confirmation = TextEditingController();
  bool _busy = false;
  bool _showPassword = false;
  bool _attemptedBiometric = false;
  bool get _useBiometrics => !widget.create && !widget.change && widget.onBiometric != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoPrompt());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoPrompt());
    } else if ((state == AppLifecycleState.hidden || state == AppLifecycleState.paused) &&
        _useBiometrics && !_busy && _showPassword) {
      _input.clear();
      setState(() {
        _showPassword = false;
        _attemptedBiometric = false;
        _error = null;
      });
    }
  }

  void _autoPrompt() {
    if (!mounted || !_useBiometrics || _attemptedBiometric) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    unawaited(_tryBiometric());
  }

  Future<void> _tryBiometric() async {
    if (_busy || !_useBiometrics) return;
    setState(() {
      _attemptedBiometric = true;
      _showPassword = false;
      _busy = true;
      _error = null;
    });
    _input.clear();
    final verified = await widget.onBiometric!();
    final focused = await AppBiometrics.waitForFocus(() => mounted);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _showPassword = !verified || !focused;
    });
    if (verified && focused) widget.onVerified();
  }
  String? _error;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _currentPassword.dispose();
    _input.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final value = _input.text;
    if (widget.change && (_currentPassword.text.isEmpty ||
        _currentPassword.text.runes.length > SettingsPassword.maxLength)) {
      setState(() => _error = '請輸入目前的密碼。');
      return;
    }
    if (widget.create || widget.change) {
      if (!SettingsPassword.validForCreation(value)) {
        setState(() => _error = '請輸入 ${SettingsPassword.minLength}–${SettingsPassword.maxLength} 個字元。');
        return;
      }
      if (_confirmation.text != value) {
        setState(() => _error = '兩次輸入的密碼不同。');
        return;
      }
    }
    setState(() { _busy = true; _error = null; });
    var verified = false;
    try {
      if (widget.create) {
        await widget.password.create(value);
        verified = true;
      } else if (widget.change) {
        verified = await widget.password.change(_currentPassword.text, value);
      } else if (value.isNotEmpty && value.runes.length <= SettingsPassword.maxLength) {
        verified = await widget.password.verify(value);
      }
    } catch (_) {
      if (mounted) _error = '無法完成驗證，請再試一次。';
    }
    if (!mounted) return;
    _currentPassword.clear();
    _input.clear();
    _confirmation.clear();
    setState(() {
      _busy = false;
      if (!verified) {
        _error ??= widget.change ? '目前的密碼不正確，請稍後再試。' : '密碼不正確，請稍後再試。';
      }
    });
    if (verified) widget.onVerified();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.change ? '變更密碼' : widget.create ? '設定應用保護密碼' : '解鎖我在')),
    body: SafeArea(
      child: Center(
        child: _useBiometrics && !_showPassword
            ? const CircularProgressIndicator(semanticsLabel: '等待生物識別')
            : SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: AutofillGroup(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.change)
                    TextField(
                      controller: _currentPassword,
                      obscureText: true,
                      enabled: !_busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(labelText: '目前密碼'),
                    ),
                  TextField(
                    controller: _input,
                    obscureText: true,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: widget.create || widget.change ? TextInputAction.next : TextInputAction.done,
                    onSubmitted: widget.create || widget.change ? null : (_) => _submit(),
                    decoration: InputDecoration(labelText: widget.change ? '新密碼' : '應用保護密碼'),
                  ),
                  if (widget.create || widget.change)
                    TextField(
                      controller: _confirmation,
                      obscureText: true,
                      enabled: !_busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      onSubmitted: (_) => _submit(),
                      decoration: InputDecoration(labelText: widget.change ? '再次輸入新密碼' : '再次輸入密碼'),
                    ),
                  if (_error != null) Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: _busy ? null : _submit,
                    child: Text(widget.create || widget.change ? '儲存密碼' : '驗證'),
                  ),
                  if (_useBiometrics)
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _tryBiometric,
                      icon: const Icon(Icons.fingerprint),
                      label: const Text('使用生物識別'),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
