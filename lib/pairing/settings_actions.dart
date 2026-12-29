part of '../pairing_page.dart';

/// Opening and unlocking settings, resetting, and care mode actions.
extension _SettingsActions on _PairingPageState {
  Future<void> _openSettings({bool manageMembers = false}) async {
    if (_unlocking || _settingsOpen || _familyMembersOpen ||
        (manageMembers && !_managesCompanion)) return;
    _settingsTab = 0;
    _remoteSettingsAsked = false;
    final actingPeer = _callPeer;
    if (_assist?.connected == true && actingPeer != null && _canGrantAssist(actingPeer) &&
        actingPeer.id == _care.supervisorId) {
      _setState(() => _settingsOpen = true);
      return;
    }
    if (_callId != null) return;
    _setState(() => _unlocking = true);
    try {
      final password = SettingsPassword(_storage);
      final create = !await password.exists;
      if (!mounted || _callId != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final result = await _requestSettingsAuthorization(
        password: password,
        create: create,
        canContinue: () => mounted && _callId == null && !_familyLocked &&
            (!manageMembers || _managesCompanion),
        useAppUnlockPage: widget.role == 'family',
      );
      if (!mounted) return;
      if (result == SettingsUnlockResult.incorrect) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('密碼不正確，請稍後再試。'),
          duration: Duration(milliseconds: 1500),
        ));
        return;
      }
      if (result != SettingsUnlockResult.unlocked || _callId != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      if (manageMembers) {
        if (!_managesCompanion) return;
        _setState(() {
          _familyMembersOpen = true;
          _status = '';
        });
        await _fetchRoster(0);
        return;
      }
      _setState(() => _settingsOpen = true);
      if (_hasPortal) {
        await _readStandby('wakeReadiness');
        await _readSlideshow();
        await _refreshCareMode();
      }
      if (CompanionPortal.supported) await _refreshFingerprintAvailability();
    } catch (_) {
      if (mounted) _setState(() => _status = '無法讀取設定密碼。');
    } finally {
      if (mounted) _setState(() => _unlocking = false);
    }
  }

  Future<String> _authenticateSettings() async {
    try {
      return await _PairingPageState._familyChannel.invokeMethod<String>('authenticateSettings') ?? 'password';
    } on PlatformException {
      return 'password';
    } on MissingPluginException {
      return 'password';
    }
  }

  Future<SettingsUnlockResult?> _requestSettingsAuthorization({
    required SettingsPassword password,
    required bool create,
    required bool Function() canContinue,
    bool useAppUnlockPage = false,
  }) async {
    if (!canContinue()) return null;
    if (useAppUnlockPage && !create) {
      final verified = await Navigator.of(context).push<bool>(MaterialPageRoute(
        builder: (_) => AppPasswordPage.forSettings(
          password: password,
          onBiometric: _fingerprintEnabled
              ? () async => canContinue() && await _authenticateSettings() == 'unlocked' && canContinue()
              : null,
        ),
      ));
      if (verified == null || !canContinue()) return null;
      return verified ? SettingsUnlockResult.unlocked : SettingsUnlockResult.incorrect;
    }
    if (!create && _fingerprintEnabled) {
      final biometric = await _authenticateSettings();
      if (!await AppBiometrics.waitForFocus(canContinue) || !canContinue()) return null;
      if (biometric == 'unlocked') return SettingsUnlockResult.unlocked;
    }
    return showDialog<SettingsUnlockResult>(
      context: context,
      builder: (_) => SettingsUnlockDialog(password: password, create: create),
    );
  }

  Future<void> _refreshFingerprintAvailability() async {
    var available = false;
    try {
      available = await _PairingPageState._familyChannel.invokeMethod<bool>('fingerprintAvailable') == true;
    } on PlatformException {
      // Keep password unlock available.
    } on MissingPluginException {
      // The platform biometric prompt is unavailable.
    }
    if (mounted) _setState(() => _fingerprintAvailable = available);
  }

  Future<String?> _setFingerprintEnabled(bool enabled) async {
    if (enabled && await _authenticateSettings() != 'unlocked') return null;
    if (!mounted || !_settingsOpen || _callId != null || !await AppBiometrics.waitForFocus(() => mounted)) return null;
    if (!mounted || !_settingsOpen || _callId != null) return null;
    await _storage.write(key: _PairingPageState._fingerprintKey, value: enabled ? 'true' : 'false');
    if (mounted) _setState(() => _fingerprintEnabled = enabled);
    return null;
  }

  void _closeSettings() {
    _setState(() {
      _settingsOpen = false;
      _showQr = false;
    });
  }

  Future<String?> _resetApplication() async {
    if (!_settingsOpen || _callId != null || _outgoing != null) return null;

    Future<bool> confirm(String title, String message, String action) async {
      return await showDialog<bool>(
        context: context,
        builder: (dialogContext) {
          final colors = Theme.of(dialogContext).colorScheme;
          return AlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: colors.error,
                  foregroundColor: colors.onError,
                ),
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(action),
              ),
            ],
          );
        },
      ) == true;
    }

    if (!await confirm(
      '重設「我在」？',
      '這會清除本機設定、配對、留言、匯入的照片和 PIN。再次開啟時需要重新設定並配對。',
      '繼續',
    ) || !mounted || !_settingsOpen || _callId != null || _outgoing != null) return null;
    if (!await confirm(
      '確定清除所有本機資料？',
      '清除後無法復原。',
      '清除並重設',
    ) || !mounted || !_settingsOpen || _callId != null || _outgoing != null) return null;

    await widget.onReset();
    return null;
  }

  Future<String?> _bootstrapSupervisor(Peer peer) async {
    if (!_settingsOpen || _care.supervisorId != null || _callId != null ||
        _care.members[peer.id]?.memberOnly == true) return null;
    await _updateCare((care) => care.approve(peer, supervisor: true));
    await _notifySupervisor();
    return '';
  }

  Future<void> _refreshCareMode() async {
    try {
      final status = await CompanionPortal.channel.invokeMapMethod<String, bool>('careModeStatus');
      if (!mounted || status == null) return;
      _setState(() => _careMode = status);
      if (status['paused'] == true) {
        _careModeRefresh ??= Timer.periodic(const Duration(seconds: 10), (_) => unawaited(_refreshCareMode()));
      } else {
        _careModeRefresh?.cancel();
        _careModeRefresh = null;
      }
    } on MissingPluginException {
      // The Android activity is unavailable.
    } on PlatformException {
      // Refresh again when returning to the app.
    }
  }

  Future<bool> _authorizeCareMode() async {
    if (!_settingsOpen || _callId != null) return false;
    final result = await _requestSettingsAuthorization(
      password: SettingsPassword(_storage),
      create: false,
      canContinue: () => mounted && _settingsOpen && _callId == null,
    );
    if (mounted && result == SettingsUnlockResult.incorrect) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('密碼不正確。')));
    }
    return mounted && _settingsOpen && _callId == null && result == SettingsUnlockResult.unlocked;
  }

  Future<String?> _careModeAction(String method, [Object? argument]) async {
    if (!_settingsOpen || _callId != null) return null;
    if ((method == 'careModeExit' || (method == 'careModeMaintenance' && argument == true)) &&
        !await _authorizeCareMode()) return null;
    if (method == 'careModeEnable') {
      final enabled = await CompanionPortal.channel.invokeMethod<bool>(method);
      await _refreshCareMode();
      return enabled == true ? '' : '請先設為預設主畫面，並啟用「我在照護模式」無障礙服務。';
    }
    await CompanionPortal.channel.invokeMethod<void>(method, argument);
    await _refreshCareMode();
    return switch (method) {
      'careModeExit' => '照護模式已退出，可在 Android 設定中選回原本的主畫面。',
      'careModeMaintenance' => argument == true ? '已暫停攔截 5 分鐘。' : '已恢復照護模式。',
      _ => null,
    };
  }

  Future<String?> _restartNow() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('立即重新開機？'),
        content: const Text('平板會馬上重新開機，大約一分鐘後回到我在首頁。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('重新開機')),
        ],
      ),
    );
    if (confirmed != true) return null;
    final result = await CompanionPortal.channel.invokeMethod<String>('careModeRestartNow');
    return switch (result) {
      'restarting' => '正在重新開機…',
      'locked' => '平板設有螢幕鎖定密碼，重新開機後要輸入密碼我在才能啟動，所以不會重新開機。',
      'not_found' => '找不到「重新啟動」按鈕，這台平板可能不支援自動重新開機。',
      'menu_missing' => '無法開啟電源選單。',
      'no_restart' => '已按下「重新啟動」，但平板沒有重新開機。',
      'busy' => '正在處理中。',
      _ => '請先啟用照護模式。',
    };
  }

  Future<String?> _reconnectWifiNow() async {
    final result = await CompanionPortal.channel.invokeMethod<String>('careModeWifiNow');
    return switch (result) {
      'toggled' => '已將 Wi‑Fi 關閉再打開，平板正在重新連線。',
      'not_found' => '找不到 Wi‑Fi 開關，這台平板可能不支援自動重連。',
      'locked' => '螢幕已鎖定，無法操作 Wi‑Fi 設定。',
      'busy' => '正在處理中。',
      _ => '請先啟用照護模式。',
    };
  }

  Widget _careModePanel() {
    final home = _careMode['defaultHome'] == true;
    final service = _careMode['serviceEnabled'] == true && _careMode['connected'] == true;
    final armed = _careMode['armed'] == true;
    final paused = _careMode['paused'] == true;
    final canEdit = !_busy && _callId == null;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      leading: const Icon(Icons.admin_panel_settings_outlined),
      title: const Text('照護模式'),
      subtitle: Text(armed
          ? (paused ? '已暫停攔截' : home && service ? '防誤觸已啟用' : '請完成系統設定')
          : '可限制進入 Android 設定'),
      children: [
        const Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text('照護模式會收起通知欄，並將未允許的應用帶回我在。管理員可驗證 PIN 暫停攔截。'),
        ),
        if (!armed || !home || !service) ...[
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(home ? Icons.check_circle_outline : Icons.home_outlined),
            title: const Text('設為 Android 預設主畫面'),
            onTap: canEdit ? () => _run(() => _careModeAction('homeSettings')) : null,
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(service ? Icons.check_circle_outline : Icons.accessibility_new),
            title: const Text('開啟「我在照護模式」無障礙服務'),
            onTap: canEdit ? () => _run(() => _careModeAction('careModeAccessibility')) : null,
          ),
          if (!service)
            TextButton(
              onPressed: canEdit ? () => _run(() => _careModeAction('careModeAppInfo')) : null,
              child: const Text('開關反灰？前往應用程式資訊允許受限制的設定'),
            ),
          if (!armed)
            FilledButton(
              onPressed: canEdit && home && service ? () => _run(() => _careModeAction('careModeEnable')) : null,
              child: const Text('啟用照護模式'),
            ),
        ],
        if (armed) ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Wi‑Fi 斷線自動重連'),
            subtitle: const SettingInfo('斷線時，在沒人使用時自動重連', title: 'Wi‑Fi 斷線自動重連',
                details: 'Wi‑Fi 斷線或被關閉時，等沒人使用平板（螢幕關著，或停在我在首頁 5 分鐘沒碰），'
                    '再自動把 Wi‑Fi 關掉再打開。螢幕關著時會先亮起螢幕並滑開鎖定畫面，畫面會閃過 Wi‑Fi 設定幾秒。'),
            value: _careMode['wifiKeeper'] != false,
            onChanged: canEdit ? (enabled) => _run(() async {
              await CompanionPortal.channel.invokeMethod<void>('careModeWifiKeeper', enabled);
              await _refreshCareMode();
              return null;
            }) : null,
          ),
          TextButton(
            onPressed: canEdit ? () => _run(_reconnectWifiNow) : null,
            child: const Text('測試 Wi‑Fi 重連'),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('每日凌晨自動重新開機'),
            subtitle: _careMode['restartLocked'] == true
                ? const Text('平板設有螢幕鎖定密碼，不會自動重新開機。')
                : const SettingInfo('凌晨 3–5 點沒人使用時重開一次', title: '每日凌晨自動重新開機',
                    details: '每天凌晨 3 到 5 點，沒人使用平板時（螢幕關著，或停在我在首頁 5 分鐘沒碰，且沒有通話或播放）'
                        '重新開機一次，結束凍結或堆積的應用。電量低於 15% 且沒在充電時不會重新開機。'
                        '平板設有螢幕鎖定密碼時不會重新開機，因為重開後要輸入密碼我在才能啟動。'),
            value: _careMode['dailyRestart'] != false,
            onChanged: canEdit ? (enabled) => _run(() async {
              await CompanionPortal.channel.invokeMethod<void>('careModeDailyRestart', enabled);
              await _refreshCareMode();
              return null;
            }) : null,
          ),
          TextButton(
            onPressed: canEdit ? () => _run(_restartNow) : null,
            child: const Text('測試重新開機'),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('回到首頁時結束剛用過的應用'),
            subtitle: const SettingInfo('從首頁捷徑打開的應用，回首頁就關閉', title: '回到首頁時結束剛用過的應用',
                details: '從我在首頁捷徑打開的應用，回到首頁時會自動「強制停止」，避免應用在背景堆積或凍結。'
                    '畫面會閃過該應用的「應用程式資訊」頁約 2 秒。被停止的應用在下次打開前收不到通知，'
                    '例如 LINE 會收不到訊息和來電；YouTube 縮小的小視窗也會一起關閉。'),
            value: _careMode['stopApps'] != false,
            onChanged: canEdit ? (enabled) => _run(() async {
              await CompanionPortal.channel.invokeMethod<void>('careModeStopApps', enabled);
              await _refreshCareMode();
              return null;
            }) : null,
          ),
          OutlinedButton(
            onPressed: canEdit ? () => _run(() => _careModeAction('careModeMaintenance', !paused)) : null,
            child: Text(paused ? '恢復照護模式' : '暫停攔截 5 分鐘'),
          ),
          OutlinedButton(
            onPressed: canEdit ? () => _run(() => _careModeAction('careModeExit', true)) : null,
            child: const Text('退出照護模式'),
          ),
        ],
      ],
    );
  }
}
