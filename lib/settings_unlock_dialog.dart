import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'care_settings.dart';
import 'pin_input.dart';

enum SettingsUnlockResult { unlocked, incorrect }

class SettingsUnlockDialog extends StatefulWidget {
  const SettingsUnlockDialog({
    super.key,
    required this.password,
    required this.create,
  });

  final SettingsPassword password;
  final bool create;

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
  final _pin = TextEditingController();
  final _confirmation = TextEditingController();
  final _confirmationFocus = FocusNode();
  bool _legacy = false;
  String? _error;

  bool get _isCurrent => mounted && !_closing && _route?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _resetIdleTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of<SettingsUnlockResult>(context);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _dismiss();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _idleTimer?.cancel();
    _dialogFocus.dispose();
    _pin.dispose();
    _confirmation.dispose();
    _confirmationFocus.dispose();
    super.dispose();
  }

  void _resetIdleTimer() {
    if (_closing) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleLimit, _dismiss);
  }

  void _handleFocusChange(bool focused) {
    if (focused) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_dialogFocus.hasFocus) _dismiss();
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

  Future<void> _submit(String candidate) async {
    if (!_isCurrent || _working) return;
    _resetIdleTimer();
    if (widget.create && (_pin.text != candidate || !SettingsPassword.validForCreation(candidate))) {
      _confirmation.clear();
      setState(() => _error = '兩次輸入的 PIN 不同。');
      return;
    }
    if (candidate.isEmpty) return;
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
      child: _buildDialog(),
    ),
  );

  Widget _buildDialog() => AlertDialog(
    title: Text(widget.create ? '建立主管設定 PIN' : '解鎖設定'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          PinInput(
            key: ValueKey(_legacy),
            controller: _pin,
            label: _legacy ? '舊密碼' : '六位數 PIN',
            autofocus: true,
            readOnly: _working,
            legacy: _legacy,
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
          if (_error != null)
            Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_working) const LinearProgressIndicator(),
        ],
      ),
    ),
    actions: [
      if (_legacy)
        TextButton(onPressed: _working ? null : () => _submit(_pin.text), child: const Text('驗證舊密碼')),
      if (!widget.create)
        TextButton(
          onPressed: _working ? null : () {
            _pin.clear();
            setState(() => _legacy = !_legacy);
            _resetIdleTimer();
          },
          child: Text(_legacy ? '使用 PIN' : '使用舊密碼'),
        ),
      TextButton(onPressed: () => _dismiss(), child: const Text('取消')),
    ],
  );
}
