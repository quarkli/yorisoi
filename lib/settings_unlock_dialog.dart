import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'care_settings.dart';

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
  double _slide = 0;
  String _password = '';
  String _confirmation = '';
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

  Future<void> _submit() async {
    if (!_isCurrent || _working) return;
    _resetIdleTimer();
    final candidate = _password;
    if (widget.create && (!SettingsPassword.validForCreation(candidate) || candidate != _confirmation)) {
      setState(() => _error =
          '請輸入 ${SettingsPassword.minLength} 至 ${SettingsPassword.maxLength} 個字元，並確認兩次輸入相同。');
      return;
    }
    if (candidate.isEmpty || candidate.runes.length > SettingsPassword.maxLength) {
      _dismiss(SettingsUnlockResult.incorrect);
      return;
    }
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
    title: Text(widget.create ? '建立本機主管設定密碼' : '解鎖設定'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            autofocus: true,
            obscureText: true,
            readOnly: _working,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: '設定密碼', errorText: _error),
            onChanged: (value) {
              _password = value;
              _resetIdleTimer();
            },
          ),
          if (widget.create)
            TextField(
              obscureText: true,
              readOnly: _working,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: '確認密碼'),
              onChanged: (value) {
                _confirmation = value;
                _resetIdleTimer();
              },
            ),
          if (_working) const LinearProgressIndicator(),
        ],
      ),
    ),
    actions: [
      SizedBox(
        width: 280,
        child: LayoutBuilder(builder: (context, bounds) {
          final width = bounds.maxWidth;
          final colors = Theme.of(context).colorScheme;
          final thumbWidth = (width * .53).clamp(0.0, 144.0).toDouble();
          final travel = width - thumbWidth;
          final reverse = Directionality.of(context) == TextDirection.rtl;
          final label = widget.create ? '滑動建立' : '滑動解鎖';
          return SizedBox(
            width: width,
            height: 54,
            child: Stack(
              alignment: Alignment.center,
              children: [
                PositionedDirectional(
                  start: 0,
                  end: 0,
                  top: 3,
                  bottom: 3,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(27),
                    ),
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(end: 13),
                        child: Icon(Icons.keyboard_double_arrow_right, color: colors.onSurfaceVariant),
                      ),
                    ),
                  ),
                ),
                AnimatedPositionedDirectional(
                  duration: _slide == 0 ? const Duration(milliseconds: 150) : Duration.zero,
                  start: travel * _slide,
                  width: thumbWidth,
                  top: 0,
                  bottom: 0,
                  child: Semantics(
                    button: true,
                    label: label,
                    onTap: _working ? null : _submit,
                    child: GestureDetector(
                      key: const ValueKey('settings-unlock-handle'),
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragStart: _working ? null : (_) => _resetIdleTimer(),
                      onHorizontalDragUpdate: _working ? null : (details) {
                        if (travel <= 0) return;
                        _resetIdleTimer();
                        final delta = details.delta.dx * (reverse ? -1 : 1);
                        setState(() => _slide = (_slide + delta / travel).clamp(0.0, 1.0).toDouble());
                      },
                      onHorizontalDragCancel: _working ? null : () => setState(() => _slide = 0),
                      onHorizontalDragEnd: _working ? null : (_) {
                        final completed = _slide >= .9;
                        setState(() => _slide = 0);
                        if (completed) unawaited(_submit());
                      },
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: _working ? colors.surfaceContainer : colors.primary,
                          borderRadius: BorderRadius.circular(27),
                        ),
                        child: Center(
                          child: ExcludeSemantics(
                            child: Text(
                              label,
                              style: TextStyle(
                                color: _working ? colors.onSurface : colors.onPrimary,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }),
      ),
    ],
  );
}
