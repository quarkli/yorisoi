part of '../pairing_page.dart';

/// Home screen shortcuts on the companion: listing, naming, ordering and launching.
extension _HomeShortcuts on _PairingPageState {
  Future<void> _refreshPortalApps() async {
    try {
      final apps = await CompanionPortal.installedApps();
      if (mounted) _setState(() => _portalApps = apps);
    } on PlatformException {
      // Keep the last list if Android is temporarily unavailable.
    } on MissingPluginException {
      // Only the Android build exposes installed apps.
    }
  }

  Future<void> _onPortalEvent(MethodCall call) async {
    if (!mounted) return;
    if (call.method == 'relayNetworkAvailable') {
      _relay?.checkConnection();
      return;
    }
    if (call.method == 'slideshowDockChanged') {
      _setState(() => _slideshowDocked = call.arguments == true);
      return;
    }
    if (call.method != 'home' || _callId != null) return;
    if (_photoPuzzleOpen) _setState(() => _photoPuzzleOpen = false);
    if (_settingsOpen) _closeSettings();
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  Future<void> _onFamilyEvent(MethodCall call) async {
    if (!mounted) return;
    if (call.method == 'openFamilyHelp') {
      await _openHelpFromNotification();
    } else if (call.method == 'familyNetworkAvailable') {
      _relay?.checkConnection();
      unawaited(_requestPendingHelp());
    } else if (call.method == 'pipChanged') {
      final active = call.arguments == true;
      if (active && _video != null) {
        Navigator.of(context).popUntil((route) => route is! PopupRoute);
      }
      if (active) _callHiddenGrace?.cancel();
      _setState(() => _inCallPip = active);
    } else if (call.method == 'callNotVisible' && _callId != null) {
      // Switching apps can stop this screen just before the call window opens.
      final callId = _callId;
      _callHiddenGrace?.cancel();
      _callHiddenGrace = Timer(const Duration(milliseconds: 1500), () {
        if (mounted && _callId == callId && !_inCallPip &&
            WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
          _endCall();
        }
      });
    }
  }

  void _setCallPip(bool enabled) {
    if (!_hasFamilyAndroid || _callPipEnabled == enabled) return;
    _callPipEnabled = enabled;
    unawaited(_PairingPageState._familyChannel.invokeMethod<void>('callPip', enabled).catchError((Object _) {}));
  }

  PortalApp _displayPortalApp(PortalApp app) => (
    packageName: app.packageName,
    label: _portalNames[app.packageName] ?? app.label,
    icon: app.icon,
  );

  Future<String?> _renamePortalApp(PortalApp app) async {
    var alias = _portalNames[app.packageName] ?? '';
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('修改捷徑顯示名稱'),
        content: TextFormField(
          initialValue: alias,
          maxLength: 32,
          decoration: InputDecoration(
            labelText: '顯示名稱',
            hintText: app.label,
            helperText: '留空會使用原本的應用名稱。',
          ),
          onChanged: (value) => alias = value,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, alias.trim()),
            child: const Text('儲存'),
          ),
        ],
      ),
    );
    if (name == null || !mounted || !_settingsOpen || _callId != null) return null;
    final names = Map<String, String>.of(_portalNames);
    if (name.isEmpty) {
      names.remove(app.packageName);
    } else {
      names[app.packageName] = name;
    }
    await _storage.write(key: _PairingPageState._portalNamesKey, value: jsonEncode(names));
    if (mounted) _setState(() => _portalNames = names);
    return null;
  }

  Future<String?> _choosePortalApps() async {
    final installed = await CompanionPortal.installedApps();
    final apps = <PortalApp>[
      (packageName: chatGptVoiceShortcut, label: 'ChatGPT 語音', icon: null),
      ...installed,
    ];
    if (!mounted || !_settingsOpen) return null;
    final selection = await showDialog<List<String>>(
      context: context,
      builder: (_) => PortalAppPicker(apps: apps, selected: _portalShortcuts),
    );
    if (selection == null || !mounted || !_settingsOpen || _callId != null) return null;
    await _storage.write(key: _PairingPageState._portalShortcutsKey, value: jsonEncode(selection));
    if (mounted) _setState(() {
      _portalApps = installed;
      _portalShortcuts = selection;
    });
    return '';
  }

  List<PortalApp> _homePortalApps() {
    final apps = <String, PortalApp>{
      if (_voiceQuestionEnabled)
        voiceQuestionShortcut: (packageName: voiceQuestionShortcut, label: '我有問題', icon: null),
      if (_voiceHelpEnabled)
        voiceHelpShortcut: (packageName: voiceHelpShortcut, label: '需要幫忙', icon: null),
      if (_photoPuzzleEnabled)
        photoPuzzleShortcut: (packageName: photoPuzzleShortcut, label: '照片拼圖', icon: null),
      if (_portalShortcuts.contains(chatGptVoiceShortcut))
        chatGptVoiceShortcut: (packageName: chatGptVoiceShortcut, label: 'ChatGPT 語音', icon: null),
      for (final app in _portalApps)
        if (_portalShortcuts.contains(app.packageName)) app.packageName: _displayPortalApp(app),
    };
    return [
      for (final id in _portalOrder)
        if (apps.remove(id) case final app?) app,
      ...apps.values,
    ];
  }

  Future<void> _reorderPortalApp(String source, String target) async {
    if (_savingPortalOrder || _callId != null || _settingsOpen) return;
    final visible = _homePortalApps().map((app) => app.packageName).toList();
    final from = visible.indexOf(source);
    final to = visible.indexOf(target);
    if (from < 0 || to < 0 || from == to) return;

    final slots = {..._portalOrder, ...visible};
    final shown = visible.toSet();
    visible.insert(to, visible.removeAt(from));
    final reordered = visible.iterator;
    final order = [
      for (final id in slots)
        if (shown.contains(id) && reordered.moveNext()) reordered.current else id,
    ];
    final previous = _portalOrder;
    _setState(() {
      _savingPortalOrder = true;
      _portalOrder = order;
    });
    try {
      await _storage.write(key: _PairingPageState._portalOrderKey, value: jsonEncode(order));
    } catch (_) {
      if (mounted) {
        _setState(() => _portalOrder = previous);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('無法儲存首頁排序。')));
      }
    } finally {
      if (mounted) _setState(() => _savingPortalOrder = false);
    }
  }

  Future<void> _launchPortalApp(PortalApp app) async {
    if (app.packageName == voiceQuestionShortcut || app.packageName == voiceHelpShortcut) {
      final help = app.packageName == voiceHelpShortcut;
      if (_callId == null && (help ? _voiceHelpEnabled : _voiceQuestionEnabled)) {
        await _run(() async {
          if (_realtimeVoiceEnabled && !await _guideVoicePermission()) return null;
          if (mounted && _callId == null) {
            _setState(() => _voiceAssistantMode = help ? VoiceAssistantMode.help : VoiceAssistantMode.question);
          }
          return null;
        });
      }
      return;
    }
    if (app.packageName == photoPuzzleShortcut) {
      if (_photoPuzzleEnabled && _callId == null) _setState(() => _photoPuzzleOpen = true);
      return;
    }
    if (_callId != null && _assist?.connected != true) return;
    if (!_portalShortcuts.contains(app.packageName)) return;
    try {
      if (_portalPackage(app.packageName) case final package?) {
        _lastPortalLaunch = (id: app.packageName, package: package);
      }
      final opened = await CompanionPortal.channel.invokeMethod<bool>('launch', app.packageName);
      if (opened == true) return;
    } catch (_) {
      // The app may have been removed since the shortcut list was loaded.
    }
    if (mounted) {
      _setState(() => _status = '無法開啟 ${app.label}。');
      unawaited(_refreshPortalApps());
    }
  }
}
