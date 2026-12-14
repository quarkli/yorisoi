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

class AppFingerprintFooter extends StatelessWidget {
  const AppFingerprintFooter({super.key, required this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    maintainBottomViewPadding: true,
    child: Padding(
      // Raised clear of the screen edge so it is easy to reach and see.
      padding: const EdgeInsets.only(top: 8, bottom: 56),
      child: Center(
        heightFactor: 1,
        child: IconButton(
          tooltip: '使用指紋驗證',
          icon: const Icon(Icons.fingerprint),
          iconSize: 64,
          color: Theme.of(context).colorScheme.primary,
          style: IconButton.styleFrom(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            padding: const EdgeInsets.all(12),
          ),
          onPressed: onPressed,
        ),
      ),
    ),
  );
}

class AppPasswordPage extends StatefulWidget {
  const AppPasswordPage({
    super.key,
    required this.password,
    required this.create,
    required this.onVerified,
    this.onBiometric,
    this.change = false,
  }) : _settingsUnlock = false,
       assert(!create || !change);

  const AppPasswordPage.forSettings({
    super.key,
    required this.password,
    this.onBiometric,
  }) : create = false, change = false, onVerified = null, _settingsUnlock = true;

  final SettingsPassword password;
  final bool create;
  final bool change;
  final VoidCallback? onVerified;
  final bool _settingsUnlock;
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
  bool _busy = false;
  bool _showPassword = false;
  bool _attemptedBiometric = false;
  bool _promptingBiometric = false;
  bool _settingsFinished = false;
  Timer? _settingsIdle;
  bool get _useBiometrics => !widget.create && !widget.change && widget.onBiometric != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!_useBiometrics) _resetSettingsIdle();
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoPrompt());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (widget._settingsUnlock && state != AppLifecycleState.resumed) {
      if (state != AppLifecycleState.inactive || !_promptingBiometric) _finishSettings();
      return;
    }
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

  void _resetSettingsIdle() {
    if (!widget._settingsUnlock || _settingsFinished || _promptingBiometric) return;
    _settingsIdle?.cancel();
    _settingsIdle = Timer(const Duration(seconds: 5), _finishSettings);
  }

  void _finishSettings([bool? result]) {
    if (!mounted || _settingsFinished) return;
    final route = ModalRoute.of<bool>(context);
    final navigator = route?.navigator;
    if (route == null || !route.isActive || navigator == null) return;
    _settingsFinished = true;
    _settingsIdle?.cancel();
    if (route.isCurrent) {
      navigator.pop(result);
    } else {
      navigator.removeRoute(route);
    }
  }

  void _verified() {
    if (widget._settingsUnlock) {
      _finishSettings(true);
    } else {
      widget.onVerified?.call();
    }
  }

  void _autoPrompt() {
    if (!mounted || _settingsFinished || !_useBiometrics || _attemptedBiometric) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    unawaited(_tryBiometric());
  }

  Future<void> _tryBiometric() async {
    if (_busy || _settingsFinished || !_useBiometrics) return;
    _settingsIdle?.cancel();
    _pinFocus.unfocus();
    setState(() {
      _attemptedBiometric = true;
      _promptingBiometric = true;
      _showPassword = false;
      _busy = true;
      _error = null;
    });
    _input.clear();
    var verified = false;
    try {
      verified = await widget.onBiometric!();
    } catch (_) {
      // The PIN remains available if the platform prompt fails.
    }
    final focused = await AppBiometrics.waitForFocus(() => mounted && !_settingsFinished);
    if (!mounted || _settingsFinished) return;
    setState(() {
      _busy = false;
      _promptingBiometric = false;
      _showPassword = !verified || !focused;
    });
    if (verified && focused) {
      _verified();
    } else if (widget._settingsUnlock && !focused) {
      _finishSettings();
    } else {
      _resetSettingsIdle();
    }
  }
  String? _error;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _settingsIdle?.cancel();
    _currentPassword.dispose();
    _input.dispose();
    _confirmation.dispose();
    _pinFocus.dispose();
    _confirmationFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || _settingsFinished) return;
    _resetSettingsIdle();
    final value = _input.text;
    if (widget.change && !SettingsPassword.validForCreation(_currentPassword.text)) {
      _confirmation.clear();
      setState(() => _error = '請輸入目前的 PIN。');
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
      final wait = widget.create ? Duration.zero : await widget.password.retryDelay();
      if (wait > Duration.zero) {
        // A cooldown after a mistake is not a wrong PIN: say how long to wait.
        _error = pinRetryMessage(wait);
      } else if (widget.create) {
        await widget.password.create(value);
        verified = true;
      } else if (widget.change) {
        verified = await widget.password.change(_currentPassword.text, value);
      } else if (SettingsPassword.validForCreation(value)) {
        verified = await widget.password.verify(value);
        if (widget._settingsUnlock && !verified) {
          _finishSettings(false);
          return;
        }
      }
    } catch (_) {
      if (mounted) _error = '無法完成驗證，請再試一次。';
    }
    if (!mounted || _settingsFinished) return;
    _currentPassword.clear();
    _input.clear();
    _confirmation.clear();
    setState(() {
      _busy = false;
      if (!verified) {
        _error ??= widget.change ? '目前的 PIN不正確，請稍後再試。' : 'PIN 不正確，請稍後再試。';
      }
    });
    if (verified) _verified();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _resetSettingsIdle(),
    child: _buildPage(),
  );

  Widget _buildPage() => Scaffold(
    appBar: AppBar(title: Text(
      widget._settingsUnlock ? '解鎖設定' :
          widget.change ? '變更 PIN' : widget.create ? '設定應用保護 PIN' : '解鎖我在',
    )),
    bottomNavigationBar: _useBiometrics && _showPassword
        ? AppFingerprintFooter(onPressed: _busy ? null : _tryBiometric)
        : null,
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
                      controller: _currentPassword,
                      label: '目前 PIN',
                      autofocus: true,
                      readOnly: _busy,
                      onComplete: (_) => _pinFocus.requestFocus(),
                    ),
                    const SizedBox(height: 16),
                  ],
                  PinInput(
                    controller: _input,
                    focusNode: _pinFocus,
                    label: widget.change ? '新 PIN' : '六位數 PIN',
                    autofocus: !widget.change,
                    readOnly: _busy,
                    onChanged: (_) => _resetSettingsIdle(),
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
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
