import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_access.dart';
import 'care_settings.dart';
import 'pin_input.dart';

enum SettingsUnlockResult { unlocked, incorrect }

class SettingsUnlockDialog extends StatefulWidget {
  const SettingsUnlockDialog({
    super.key,
    required this.password,
    required this.create,
    this.onBiometric,
  });

  final SettingsPassword password;
  final bool create;
  final Future<bool> Function()? onBiometric;

  @override
  State<SettingsUnlockDialog> createState() => _SettingsUnlockDialogState();
}

class _SettingsUnlockDialogState extends State<SettingsUnlockDialog>
    with WidgetsBindingObserver {
  static const _idleLimit = Duration(seconds: 5);
  final _dialogFocus = FocusNode(debugLabel: 'Supervisor password dialog');
  ModalRoute<SettingsUnlockResult>? _route;
  Timer? _idleTimer;
  bool _closing = false;
  bool _working = false;
  bool _promptingBiometric = false;
  final _pinTapGroup = Object();
  final _pin = TextEditingController();
  final _pinFocus = FocusNode(debugLabel: 'Supervisor PIN input');
  final _confirmation = TextEditingController();
  final _confirmationFocus = FocusNode();
  String? _error;

  bool get _isCurrent => mounted && !_closing && _route?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _resetIdleTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) => _showPinKeyboard());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of<SettingsUnlockResult>(context);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive && _promptingBiometric) return;
    if (state != AppLifecycleState.resumed) _dismiss();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _idleTimer?.cancel();
    _dialogFocus.dispose();
    _pin.dispose();
    _pinFocus.dispose();
    _confirmation.dispose();
    _confirmationFocus.dispose();
    super.dispose();
  }

  void _resetIdleTimer() {
    if (_closing || _promptingBiometric) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleLimit, _dismiss);
  }

  void _showPinKeyboard() {
    if (!mounted || _closing || _working) return;
    _pinFocus.requestFocus();
    SystemChannels.textInput.invokeMethod<void>('TextInput.show');
  }

  void _handleFocusChange(bool focused) {
    if (focused) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_promptingBiometric && !_dialogFocus.hasFocus) _dismiss();
    });
  }

  void _dismiss([SettingsUnlockResult? result]) {
    final route = _route;
    final navigator = route?.navigator;
    if (!mounted || _closing || route == null || !route.isActive || navigator == null) return;
    _closing = true;
    _idleTimer?.cancel();
    if (route.isCurrent) {
      navigator.pop(result);
    } else {
      navigator.removeRoute(route);
    }
  }

  Future<void> _tryBiometric() async {
    final authenticate = widget.onBiometric;
    if (!_isCurrent || _working || widget.create || authenticate == null) return;
    _idleTimer?.cancel();
    _pin.clear();
    setState(() {
      _working = true;
      _promptingBiometric = true;
      _error = null;
    });
    try {
      final verified = await authenticate();
      final focused = await AppBiometrics.waitForFocus(() => _isCurrent);
      if (!_isCurrent) return;
      if (!focused) {
        _dismiss();
      } else if (verified) {
        _dismiss(SettingsUnlockResult.unlocked);
      }
    } catch (_) {
      if (_isCurrent) setState(() => _error = '無法完成指紋驗證，請再試一次。');
    } finally {
      if (_isCurrent) {
        setState(() {
          _working = false;
          _promptingBiometric = false;
        });
        _resetIdleTimer();
        _pinFocus.requestFocus();
      }
    }
  }

  Future<void> _submit(String candidate) async {
    if (!_isCurrent || _working) return;
    _resetIdleTimer();
    if (widget.create && (_pin.text != candidate || !SettingsPassword.validForCreation(candidate))) {
      _confirmation.clear();
      setState(() => _error = '兩次輸入的 PIN 不同。');
      return;
    }
    if (!SettingsPassword.validForCreation(candidate)) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      if (widget.create) {
        await widget.password.create(candidate);
      } else if (!await widget.password.verify(candidate)) {
        if (_isCurrent) _dismiss(SettingsUnlockResult.incorrect);
        return;
      }
      if (_isCurrent) _dismiss(SettingsUnlockResult.unlocked);
    } catch (_) {
      if (_isCurrent) setState(() => _error = '無法驗證或儲存設定密碼。');
    } finally {
      if (_isCurrent) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _dialogFocus,
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: _handleFocusChange,
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent || event is KeyRepeatEvent) _resetIdleTimer();
      return KeyEventResult.ignored;
    },
    child: Listener(
      onPointerDown: (_) => _resetIdleTimer(),
      onPointerMove: (_) => _resetIdleTimer(),
      onPointerSignal: (_) => _resetIdleTimer(),
      child: Stack(
        fit: StackFit.expand,
        children: [
          SafeArea(child: _buildDialog()),
          if (!widget.create && widget.onBiometric != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: AppFingerprintFooter(
                tapGroupId: _pinTapGroup,
                onPressed: _working ? null : _tryBiometric,
              ),
            ),
        ],
      ),
    ),
  );

  Widget _buildDialog() => AlertDialog(
    title: Text(widget.create ? '建立主管設定 PIN' : '解鎖設定'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TapRegion(
            groupId: _pinTapGroup,
            onTapOutside: (_) => _dismiss(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PinInput(
                  controller: _pin,
                  focusNode: _pinFocus,
                  label: '六位數 PIN',
                  autofocus: true,
                  readOnly: _working,
                  onChanged: (_) => _resetIdleTimer(),
                  onComplete: widget.create ? (_) => _confirmationFocus.requestFocus() : _submit,
                ),
                if (widget.create) ...[
                  const SizedBox(height: 12),
                  PinInput(
                    controller: _confirmation,
                    focusNode: _confirmationFocus,
                    label: '再次輸入 PIN',
                    readOnly: _working,
                    onChanged: (_) => _resetIdleTimer(),
                    onComplete: _submit,
                  ),
                ],
              ],
            ),
          ),
          if (_error != null)
            Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_working) const LinearProgressIndicator(),
        ],
      ),
    ),
  );
}
