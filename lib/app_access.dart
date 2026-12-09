import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'care_settings.dart';
import 'pin_input.dart';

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
  final _pinFocus = FocusNode();
  final _confirmationFocus = FocusNode();
  bool _legacy = false;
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
    _pinFocus.dispose();
    _confirmationFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final value = _input.text;
    if (widget.change && (_currentPassword.text.isEmpty ||
        _currentPassword.text.runes.length > SettingsPassword.maxLength)) {
      _confirmation.clear();
      setState(() => _error = '請輸入目前的 PIN 或舊密碼。');
      return;
    }
    if (widget.create || widget.change) {
      if (!SettingsPassword.validForCreation(value)) {
        _confirmation.clear();
        _pinFocus.requestFocus();
        setState(() => _error = '請輸入六位數的新 PIN。');
        return;
      }
      if (_confirmation.text != value) {
        _confirmation.clear();
        setState(() => _error = '兩次輸入的 PIN 不同。');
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
        _error ??= widget.change ? '目前的 PIN 或舊密碼不正確，請稍後再試。' : 'PIN 或舊密碼不正確，請稍後再試。';
      }
    });
    if (verified) widget.onVerified();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.change ? '變更 PIN' : widget.create ? '設定應用保護 PIN' : '解鎖我在')),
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
                  if (widget.change) ...[
                    PinInput(
                      key: ValueKey(('current', _legacy)),
                      controller: _currentPassword,
                      label: _legacy ? '目前的舊密碼' : '目前 PIN',
                      autofocus: true,
                      readOnly: _busy,
                      legacy: _legacy,
                      onComplete: (_) => _pinFocus.requestFocus(),
                    ),
                    const SizedBox(height: 16),
                  ],
                  PinInput(
                    key: ValueKey(('primary', _legacy && !widget.change)),
                    controller: _input,
                    focusNode: _pinFocus,
                    label: widget.change ? '新 PIN' : _legacy ? '舊密碼' : '六位數 PIN',
                    autofocus: !widget.change,
                    readOnly: _busy,
                    legacy: _legacy && !widget.change,
                    onComplete: widget.create || widget.change
                        ? (_) => _confirmationFocus.requestFocus()
                        : (_) => unawaited(_submit()),
                  ),
                  if (widget.create || widget.change) ...[
                    const SizedBox(height: 16),
                    PinInput(
                      controller: _confirmation,
                      focusNode: _confirmationFocus,
                      label: widget.change ? '再次輸入新 PIN' : '再次輸入 PIN',
                      readOnly: _busy,
                      onComplete: (_) => unawaited(_submit()),
                    ),
                  ],
                  if (_error != null) Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                  const SizedBox(height: 16),
                  if (_legacy && !widget.change)
                    FilledButton(
                      onPressed: _busy ? null : _submit,
                      child: const Text('驗證舊密碼'),
                    ),
                  if (!widget.create)
                    TextButton(
                      onPressed: _busy ? null : () {
                        (widget.change ? _currentPassword : _input).clear();
                        setState(() { _legacy = !_legacy; _error = null; });
                      },
                      child: Text(_legacy ? '使用 PIN' : '使用舊密碼'),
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
