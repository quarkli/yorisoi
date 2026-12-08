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
}

class AppPasswordPage extends StatefulWidget {
  const AppPasswordPage({
    super.key,
    required this.password,
    required this.create,
    required this.onVerified,
    this.onBiometric,
  });

  final SettingsPassword password;
  final bool create;
  final VoidCallback onVerified;
  final Future<bool> Function()? onBiometric;

  @override
  State<AppPasswordPage> createState() => _AppPasswordPageState();
}

class _AppPasswordPageState extends State<AppPasswordPage> {
  final _input = TextEditingController();
  final _confirmation = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  Future<void> _submit({bool biometric = false}) async {
    if (_busy) return;
    final value = _input.text;
    if (!biometric && widget.create) {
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
      if (biometric) {
        verified = await widget.onBiometric?.call() == true;
      } else if (widget.create) {
        await widget.password.create(value);
        verified = true;
      } else if (value.isNotEmpty && value.runes.length <= SettingsPassword.maxLength) {
        verified = await widget.password.verify(value);
      }
    } catch (_) {
      if (mounted) _error = '無法完成驗證，請再試一次。';
    }
    if (!mounted) return;
    _input.clear();
    _confirmation.clear();
    setState(() {
      _busy = false;
      if (!verified) _error ??= biometric ? '可重試生物識別或輸入密碼。' : '密碼不正確，請稍後再試。';
    });
    if (verified) widget.onVerified();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.create ? '設定應用保護密碼' : '解鎖我在')),
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: AutofillGroup(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _input,
                    obscureText: true,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: widget.create ? TextInputAction.next : TextInputAction.done,
                    onSubmitted: widget.create ? null : (_) => _submit(),
                    decoration: const InputDecoration(labelText: '應用保護密碼'),
                  ),
                  if (widget.create)
                    TextField(
                      controller: _confirmation,
                      obscureText: true,
                      enabled: !_busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      onSubmitted: (_) => _submit(),
                      decoration: const InputDecoration(labelText: '再次輸入密碼'),
                    ),
                  if (_error != null) Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: _busy ? null : _submit,
                    child: Text(widget.create ? '儲存密碼' : '驗證'),
                  ),
                  if (widget.onBiometric != null)
                    OutlinedButton.icon(
                      onPressed: _busy ? null : () => _submit(biometric: true),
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
