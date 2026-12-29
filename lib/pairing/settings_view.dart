part of '../pairing_page.dart';

/// The settings page and its tabs.
extension _SettingsView on _PairingPageState {
  List<Widget> _initialPairingContent(Device device, bool canRequest) {
    final family = widget.role == 'family';
    final complete = family ? _peer != null : _care.members.isNotEmpty;
    return [
      Text(family ? (widget.familyAccess == FamilyAccess.member ? '家人（一般）' : '家人（管理者）') : '陪伴端',
          style: Theme.of(context).textTheme.titleLarge),
      _serviceConnectionStatus(),
      const Text('本機裝置 ID'),
      _deviceIdRow(device.address.id),
      _displayNameField(),
      if (!family)
        Center(child: QrImageView(data: device.pairingCode, size: 260, backgroundColor: Colors.white)),
      if (family && !complete) ...[
        FilledButton(
          onPressed: canRequest ? () => _run(() => _scan(device)) : null,
          child: const Text('掃描陪伴端配對碼'),
        ),
        OutlinedButton(onPressed: canRequest ? () => _run(_enterId) : null, child: const Text('輸入陪伴端 ID')),
        if (_familyInvitation case final invitation?) ...[
          const Text('收到陪伴端配對邀請'),
          SelectableText(invitation.peer.id),
          FilledButton(onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, true)) : null,
              child: const Text('接受邀請')),
          OutlinedButton(onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, false)) : null,
              child: const Text('拒絕邀請')),
        ],
      ],
      if (!family && !complete) ...[
        const Text('請家人掃描配對碼或輸入裝置 ID。可請管理者家人先配對。'),
        if (_incoming case final request?) ...[
          SelectableText(request.peer.id),
          FilledButton(
            onPressed: canRequest ? () => _run(() => _answerPairing(
              request, PairingAction.accept, assignSupervisor: !request.memberOnly,
            )) : null,
            child: Text(request.memberOnly ? '接受配對' : '接受並指定為主管'),
          ),
          OutlinedButton(onPressed: canRequest ? () => _run(() => _answerPairing(
            request, PairingAction.reject, assignSupervisor: false,
          )) : null, child: const Text('拒絕')),
        ],
      ],
      if (complete)
        FilledButton(onPressed: _finishingSetup ? null : _completePairingSetup, child: const Text('進入首頁')),
    ];
  }

  Widget _settingsSection(String title) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 8),
    child: Semantics(
      header: true,
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    ),
  );

  Widget _voiceShortcutSetting(VoiceAssistantMode mode) {
    final help = mode == VoiceAssistantMode.help;
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(help ? '需要幫忙' : '我有問題'),
      value: help ? _voiceHelpEnabled : _voiceQuestionEnabled,
      onChanged: _busy ? null : (enabled) => _run(() async {
        await _storage.write(key: help ? _PairingPageState._voiceHelpKey : _PairingPageState._voiceQuestionKey, value: enabled.toString());
        if (mounted) _setState(() {
          if (help) {
            _voiceHelpEnabled = enabled;
          } else {
            _voiceQuestionEnabled = enabled;
          }
        });
        return null;
      }),
    );
  }

  List<Widget> _settingsContent(Device device, bool canRequest) {
    final family = widget.role == 'family';
    final pending = _incoming;
    final wakePermissionMessage = _wakePermissionMessage;
    final canEdit = !_busy && _online && _callId == null;
    final tabs = _settingsTabs;
    final tab = tabs[_settingsTab.clamp(0, tabs.length - 1)];
    return [
      if (!family && _hasPortal) _systemCheckCard(),
      SettingsTabs(
        labels: tabs,
        selected: _settingsTab.clamp(0, tabs.length - 1),
        onSelected: (index) => _setState(() => _settingsTab = index),
      ),
      if (tab == '陪伴端') ...[
        _companionHealthSection(),
        Row(
          children: [
            Expanded(child: _settingsSection('陪伴端配對')),
            IconButton(
              tooltip: '編輯陪伴端配對',
              icon: const Icon(Icons.edit_outlined),
              onPressed: canRequest ? () => _run(() => _chooseCompanionPairing(device)) : null,
            ),
          ],
        ),
        if (_familyInvitation case final invitation?) ...[
          const SizedBox(height: 16),
          const Text('陪伴端配對邀請'),
          _deviceIdRow(invitation.peer.id),
          FilledButton(
            onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, true)) : null,
            child: const Text('接受邀請'),
          ),
          OutlinedButton(
            onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, false)) : null,
            child: const Text('拒絕邀請'),
          ),
        ],
        if (_peer != null) ...[
          const Text('已配對陪伴端'),
          _deviceIdRow(_peer!.id),
        ],
      ],
      if (tab == '此裝置' || (tab == '首頁' && !family)) ...[
        _displayNameField(),
      ],
      if (tab == '此裝置' || tab == '進階') ...[
        _settingsSection('安全與解鎖'),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.lock_outline),
          title: const Text('變更 PIN'),
          onTap: _busy || _callId != null ? null : () => _run(_changeAppPassword),
        ),
        if (CompanionPortal.supported)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('生物識別解鎖'),
            subtitle: Text(_fingerprintAvailable
                ? '也可使用應用保護密碼。'
                : '請先在 Android 登錄支援的生物識別。'),
            value: _fingerprintEnabled,
            onChanged: _busy || (!_fingerprintAvailable && !_fingerprintEnabled)
                ? null : (enabled) => _run(() => _setFingerprintEnabled(enabled)),
          ),
        if (CompanionPortal.supported && !_fingerprintAvailable)
          TextButton(
            onPressed: _busy || _callId != null ? null : () => _run(() async {
              final opened = await _PairingPageState._familyChannel.invokeMethod<bool>('biometricSettings');
              return opened == true ? null : '無法開啟 Android 生物識別設定。';
            }),
            child: const Text('開啟 Android 生物識別設定'),
          ),
      ],
      if (tab == '進階') ...[
        _settingsSection('裝置資訊'),
        const Text('本機裝置 ID'),
        _deviceIdRow(device.address.id),
      ],
      if (tab == '首頁') ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.apps_rounded),
          title: const Text('選擇首頁捷徑'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : () => _run(_choosePortalApps),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('照片拼圖'),
          subtitle: const Text('啟用後會在首頁顯示遊戲圖示，使用已匯入的幻燈片照片。'),
          value: _photoPuzzleEnabled,
          onChanged: _busy ? null : (value) => _run(() async {
            await _storage.write(key: _PairingPageState._photoPuzzleKey, value: value.toString());
            if (mounted) _setState(() => _photoPuzzleEnabled = value);
            return null;
          }),
        ),
        if (_portalShortcuts.isNotEmpty)
          ExpansionTile(
            title: const Text('捷徑顯示名稱'),
            tilePadding: EdgeInsets.zero,
            children: [
              for (final app in _portalApps)
                if (_portalShortcuts.contains(app.packageName))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: PortalAppIcon(app.icon),
                    title: Text(_displayPortalApp(app).label),
                    subtitle: _portalNames.containsKey(app.packageName) ? Text(app.label) : null,
                    trailing: const Icon(Icons.edit),
                    onTap: _busy ? null : () => _run(() => _renamePortalApp(app)),
                  ),
            ],
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('天氣城市'),
          subtitle: Text(_weatherPlace?.name ?? '請選擇平板所在城市'),
          onTap: _busy ? null : () => _run(_chooseWeatherPlace),
          trailing: _weatherPlace == null ? const Icon(Icons.chevron_right) : IconButton(
            tooltip: '移除天氣城市',
            icon: const Icon(Icons.clear),
            onPressed: _busy ? null : () => _run(() async {
              await _storage.delete(key: _PairingPageState._weatherPlaceKey);
              if (mounted) _setState(() => _weatherPlace = null);
              return null;
            }),
          ),
        ),
        SlideshowSettingsPanel(
          settings: _slideshow,
          photoCount: _slideshowPhotos.length,
          docked: _slideshowDocked,
          canAutoWake: _slideshowCanWake,
          exactAlarmAllowed: _slideshowExactAlarmAllowed,
          onHomeSettings: () => _run(() => _careModeAction('homeSettings')),
          onAlarmSettings: () => _run(() async {
            await CompanionPortal.channel.invokeMethod<void>('slideshowAlarmSettings');
            return null;
          }),
          busy: _busy,
          onChanged: (settings) {
            if (!_settingsOpen) return;
            _run(() async {
              final enabling = !_slideshow.enabled && settings.enabled;
              await _readSlideshow('setSlideshowSettings', settings.toMap());
              if (enabling && mounted && _settingsOpen && _slideshowCanWake &&
                  !_slideshowExactAlarmAllowed && await DevicePermissions.explain(
                    context, '允許相簿準時播放',
                    '開啟 Android 的鬧鐘與提醒權限，才能在預定時段準時喚醒裝置播放相簿。',
                  ) && mounted && _settingsOpen && _callId == null) {
                await CompanionPortal.channel.invokeMethod<void>('slideshowAlarmSettings');
              }
              return null;
            });
          },
          onPick: () => _run(_pickSlideshowPhotos),
          onClear: () => _run(_clearSlideshowPhotos),
        ),
      ],
      if (tab == '語音') ...[
        _voiceShortcutSetting(VoiceAssistantMode.question),
        _voiceShortcutSetting(VoiceAssistantMode.help),
        _voiceNicknameSetting(),
        _profileSetting(),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('即時語音助理'),
          subtitle: _relay?.realtimeVoiceAvailable == true
              ? const SettingInfo('對話會傳送至 OpenAI 語音服務', title: '即時語音助理',
                  details: '啟用後，對話音訊、語音暱稱及開放參考的個人資料會傳送至 OpenAI 語音服務。')
              : const Text('這台陪伴裝置的即時語音服務尚未開通。'),
          value: _realtimeVoiceEnabled,
          onChanged: _busy || (!_realtimeVoiceEnabled && _relay?.realtimeVoiceAvailable != true)
              ? null
              : (enabled) => _run(() async {
                  if (enabled && !await _guideVoicePermission()) return null;
                  if (!mounted || !_settingsOpen || _callId != null) return null;
                  await _storage.write(key: _PairingPageState._realtimeVoiceKey, value: enabled.toString());
                  if (mounted) _setState(() => _realtimeVoiceEnabled = enabled);
                  return null;
                }),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.mic_none),
          title: const Text('語音準備'),
          subtitle: const Text('下載本機語音資料並試說一次'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : () => showDialog<void>(
            context: context,
            builder: (_) => const VoicePreparationDialog(),
          ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.record_voice_over_outlined),
          title: const Text('聲紋管理'),
          subtitle: const Text('登錄家人的聲音，讓語音助理分辨是誰在說話'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : () => Navigator.of(context).push<void>(MaterialPageRoute(
            builder: (_) => VoicePrintSettingsPage(elderName: _voiceSalutation),
          )),
        ),
      ],
      if (tab == '照護') ...[
        _careModePanel(),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.home_outlined),
          title: const Text('Android 主畫面設定'),
          subtitle: const Text('可選擇我在，或切回原本的主畫面。'),
          trailing: const Icon(Icons.open_in_new, size: 20),
          onTap: _busy || (_careMode['armed'] == true && _careMode['paused'] != true)
              ? null : () => _run(() async {
            await CompanionPortal.channel.invokeMethod<void>('homeSettings');
            return null;
          }),
        ),
      ],
      if (tab == '來電') ...[
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('背景接聽來電'),
          subtitle: const Text('切換應用或熄屏時保持連線，接收家人來電。'),
          value: _standbyEnabled,
          onChanged: _busy ? null : (enabled) => _run(() => _changeWakeSetting('setStandby', enabled)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('熄屏來電時自動亮屏'),
          value: _standbyAutoWake,
          onChanged: _busy ? null : (enabled) => _run(() => _changeWakeSetting('setAutoWake', enabled)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('使用其他應用時自動返回'),
          subtitle: Text(_standbyAutoReturnAvailable
              ? '已配對家人來電或獲授權家人請求協助時，返回我在並倒數。'
              : '請將我在設為預設主畫面，並開啟「我在照護模式」無障礙服務。'),
          value: _standbyAutoReturn,
          onChanged: _busy || _callId != null || (!_standbyAutoReturnAvailable && !_standbyAutoReturn)
              ? null : (enabled) => _run(() async {
                  await _readStandby('setAutoReturn', enabled);
                  return null;
                }),
        ),
        if (wakePermissionMessage != null)
          Text(wakePermissionMessage, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.notifications_active_outlined),
          title: const Text('背景來電權限'),
          trailing: const Icon(Icons.open_in_new, size: 20),
          onTap: _busy ? null : () => _run(() async {
            final opened = await _incomingCallAction('permissions');
            return opened ? null : '無法開啟 Android 來電設定。';
          }),
        ),
        if (_standbyEnabled && !_standbyBatteryExempt)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.battery_saver),
            title: const Text('電池最佳化豁免'),
            trailing: const Icon(Icons.open_in_new, size: 20),
            onTap: _busy ? null : () => _run(() async {
              await CompanionPortal.channel.invokeMethod<void>('standbyPowerSettings');
              return null;
            }),
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.history),
          title: const Text('熄屏來電紀錄'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : _showWakeDiagnostics,
        ),
        const SizedBox(height: 12),
      ],
      if (tab == '家人') ...[
        _settingsSection('家人配對'),
        OutlinedButton(
          onPressed: _busy ? null : () => _setState(() => _showQr = !_showQr),
          child: Text(_showQr ? '隱藏本機配對碼' : '顯示本機配對碼'),
        ),
        if (_showQr)
          Center(child: QrImageView(data: device.pairingCode, size: 260, backgroundColor: Colors.white)),
        if (_care.supervisorId == null) ...[
          const SizedBox(height: 12),
          const Text('首次設定：指定一台家人裝置為主管。'),
          if (pending != null) ...[
            const Text('新的家人端配對請求'),
            _deviceIdRow(pending.peer.id),
            FilledButton(
              onPressed: canEdit ? () => _run(() => _answerPairing(
                pending, PairingAction.accept, assignSupervisor: !pending.memberOnly,
              )) : null,
              child: Text(pending.memberOnly ? '接受配對' : '接受並指定為主管'),
            ),
            OutlinedButton(
              onPressed: canEdit ? () => _run(() => _answerPairing(
                pending, PairingAction.reject, assignSupervisor: false,
              )) : null,
              child: const Text('拒絕'),
            ),
          ],
        ] else ...[
          const SizedBox(height: 12),
          const Text('新的配對請求由主管家人端遠端核准。'),
        ],
        const SizedBox(height: 12),
        _familyRosterHeader(_care.members.length, canEdit && _care.supervisorId != null),
        for (final member in _care.members.values)
          _familyRosterTile(
            member.peer.id,
            _familyDisplayName(member.peer.id),
            !_busy && _callId == null,
            protected: _care.supervisorId == member.peer.id,
            trailing: _care.supervisorId == member.peer.id
                ? const Text('主管')
                : _care.supervisorId == null && !member.memberOnly
                    ? TextButton(
                        onPressed: !_busy ? () => _run(() => _bootstrapSupervisor(member.peer)) : null,
                        child: const Text('設為主管'),
                      )
                    : null,
          ),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('遠端協助允許名單'),
          subtitle: const Text('先開啟 Android 無障礙服務，再選擇可自動接入的家人。'),
          children: [
            if (_care.members.isEmpty) const Text('請先配對家人裝置。'),
            for (final member in _care.members.values)
              if (!member.memberOnly) ...[
                SwitchListTile(
                  title: Text(_familyDisplayName(member.peer.id)),
                  value: _assistAllowed.contains(member.peer.id),
                  onChanged: _busy || _callId != null ? null
                      : (allowed) => _run(() => _setAssistAllowed(member.peer, allowed)),
                ),
                if (_assistAllowed.contains(member.peer.id))
                  SwitchListTile(
                    contentPadding: const EdgeInsetsDirectional.only(start: 32, end: 12),
                    title: const Text('允許整屏協助'),
                    subtitle: const Text('這位家人可觀看及操作系統設定、通知和其他應用。'),
                    value: _fullDisplayAssistAllowed.contains(member.peer.id),
                    onChanged: _busy || _callId != null ? null
                        : (allowed) => _run(() => _setAssistAllowed(member.peer, allowed, fullDisplay: true)),
                  ),
              ],
          ],
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.accessibility_new),
          title: const Text('遠端協助的無障礙設定'),
          trailing: const Icon(Icons.open_in_new, size: 20),
          onTap: _busy || _assist != null ? null : () => _run(() async {
            await RemoteAssist.platform.invokeMethod<void>('settings');
            return null;
          }),
        ),
        _settingsSection('裝置狀態分享'),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('分享裝置使用狀態'),
          subtitle: const SettingInfo('讓家人看到平板的使用狀態', title: '分享裝置使用狀態',
              details: '讓已配對的家人查看底座狀態、裝置是否移動，以及目前使用的 App。'),
          value: _shareUsage,
          onChanged: _busy || _assist != null ? null : (enabled) => _run(() async {
            await _storage.write(key: _PairingPageState._usageShareKey, value: enabled ? 'true' : 'false');
            if (mounted) {
              _setState(() => _shareUsage = enabled);
              unawaited(_publishUsage());
              unawaited(_setUsageHistoryEnabled(enabled));
            }
            if (enabled && mounted && _settingsOpen && !_usageAllowed &&
                await DevicePermissions.explain(
                  context, '開啟使用情況存取權',
                  '若要讓已配對家人看見目前使用的 App，請在 Android 設定選擇「我在」並授權。',
                  action: '開啟使用情況設定',
                ) && mounted && _settingsOpen && _callId == null) {
              await _PairingPageState._usageChannel.invokeMethod<void>('settings');
            }
            return null;
          }),
        ),
        if (_shareUsage && !_usageAllowed) ...[
          const Text('若要分享目前使用的 App，請在 Android 設定選擇「我在」，開啟使用情況存取權。'),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.query_stats),
            title: const Text('Android 使用情況存取設定'),
            trailing: const Icon(Icons.open_in_new, size: 20),
            onTap: _busy || _assist != null ? null : () => _run(() async {
              await _PairingPageState._usageChannel.invokeMethod<void>('settings');
              return null;
            }),
          ),
        ],
      ],
    ];
  }

  /// The system settings this companion needs, and how to fix each.
  List<SystemCheckItem> _systemChecks() {
    final home = _careMode['defaultHome'] == true;
    final service = _careMode['serviceEnabled'] == true && _careMode['connected'] == true;
    VoidCallback? fix(Future<String?> Function() action) =>
        _busy || _callId != null ? null : () => _run(action);
    return [
      SystemCheckItem('permissions', ok: !_needsCompanionVideoPermissions, onFix: fix(() async {
        await _guideVideoPermissions();
        return null;
      })),
      SystemCheckItem('home', ok: home, onFix: fix(() => _careModeAction('homeSettings'))),
      SystemCheckItem('guard', ok: service, onFix: fix(() => _careModeAction('careModeAccessibility'))),
      SystemCheckItem('armed', ok: _careMode['armed'] == true, onFix: home && service
          ? fix(() => _careModeAction('careModeEnable')) : null),
      SystemCheckItem('standby', ok: _standbyEnabled,
          onFix: fix(() => _changeWakeSetting('setStandby', true))),
      SystemCheckItem('callPermissions', ok: !_standbyEnabled || _wakePermissionMessage == null,
          onFix: fix(() async {
            final opened = await _incomingCallAction('permissions');
            return opened ? null : '無法開啟 Android 來電設定。';
          })),
      SystemCheckItem('battery', ok: !_standbyEnabled || _standbyBatteryExempt, onFix: fix(() async {
        await CompanionPortal.channel.invokeMethod<void>('standbyPowerSettings');
        return null;
      })),
      SystemCheckItem('usage', ok: !_shareUsage || _usageAllowed, onFix: fix(() async {
        await _PairingPageState._usageChannel.invokeMethod<void>('settings');
        return null;
      })),
    ];
  }

  Widget _systemCheckCard() => SystemCheckCard(items: _systemChecks());

  /// The companion's upkeep for family, sent with its device status.
  Future<Map<String, Object?>?> _healthSample() async {
    if (!_hasPortal) return null;
    try {
      final raw = await CompanionPortal.channel.invokeMapMethod<Object?, Object?>('maintenanceStatus')
          .timeout(const Duration(seconds: 2));
      if (raw == null) return null;
      return CompanionHealth.fromMap(raw).withChecks(
        version: _appVersion,
        warnings: [for (final item in _systemChecks()) if (!item.ok) item.key],
      ).toMap();
    } catch (_) {
      return null;
    }
  }

  /// Family's view of the companion: its upkeep, then what the supervisor may change.
  Widget _companionHealthSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      CompanionHealthCard(health: _companionHealth, receivedAt: _companionHealthAt),
      if (_managesCompanion) ..._remoteSettingsSection(),
      const SizedBox(height: 16),
    ],
  );

  bool get _canSendSettings => _managesCompanion && !_familyLocked && _online && !_companionOffline &&
      _callId == null && _peer != null;

  /// Asks the companion for its settings, or sends a change: the reply refreshes the section.
  Future<String?> _sendRemoteSettings([Map<String, Object?>? change]) async {
    final peer = _peer;
    if (!_canSendSettings || peer == null || _settingsRequest != null) return null;
    final request = newToken(16);
    _setState(() {
      _settingsRequest = request;
      if (change != null) _status = '等待陪伴端確認…';
    });
    void failed(String message) {
      if (!mounted || _settingsRequest != request) return;
      _setState(() {
        _settingsRequest = null;
        _status = message;
      });
    }
    _settingsRequestTimeout?.cancel();
    _settingsRequestTimeout = Timer(const Duration(seconds: 12), () => failed('陪伴端尚未回覆，請稍後重新整理。'));
    try {
      final delivered = await _relay!.sendConfirmed(
        peer, change == null ? 'manage-settings-read' : 'manage-settings', request, data: change ?? const {},
      );
      if (!delivered) failed('陪伴端尚未確認收到，請檢查連線。');
    } catch (_) {
      failed('暫時無法聯絡陪伴端。');
    }
    return null;
  }

  Future<String?> _remoteWeather() async {
    var query = '';
    final search = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('搜尋陪伴端所在城市'),
        content: TextField(
          onChanged: (text) => query = text.trim(),
          onSubmitted: (text) => Navigator.pop(dialogContext, text.trim()),
          decoration: const InputDecoration(hintText: '例如臺北'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, query), child: const Text('搜尋')),
        ],
      ),
    );
    if (!mounted || search == null) return null;
    if (search.length < 2 || search.length > 80) return '請輸入 2 到 80 個字元的城市名稱。';
    final places = await findWeatherPlaces(search);
    if (!mounted) return null;
    if (places.isEmpty) return '找不到這個城市，請試試附近城市或英文名稱。';
    final place = await showDialog<WeatherPlace>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('選擇天氣城市'),
        children: [
          for (final place in places)
            SimpleDialogOption(onPressed: () => Navigator.pop(context, place), child: Text(place.name)),
        ],
      ),
    );
    if (!mounted || place == null) return null;
    return _sendRemoteSettings({'weather': place.toJson()});
  }

  Future<String?> _remoteShortcutName(String key, String label, String alias) async {
    var value = alias;
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('修改捷徑顯示名稱'),
        content: TextFormField(
          initialValue: alias,
          maxLength: 32,
          decoration: InputDecoration(labelText: '顯示名稱', hintText: label, helperText: '留空會使用原本的應用名稱。'),
          onChanged: (text) => value = text,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, value.trim()), child: const Text('儲存')),
        ],
      ),
    );
    if (name == null || !mounted) return null;
    return _sendRemoteSettings({'shortcut': {'key': key, 'alias': name}});
  }

  List<Widget> _remoteSettingsSection() {
    final settings = _remoteSettings;
    if (settings == null && !_remoteSettingsAsked && _canSendSettings && _settingsRequest == null) {
      _remoteSettingsAsked = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _settingsOpen) unawaited(_sendRemoteSettings());
      });
    }
    final canEdit = _canSendSettings && !_busy && _settingsRequest == null;
    final shortcuts = settings?['shortcuts'];
    final nickname = settings?['nickname'];
    final weather = settings?['weather'];
    return [
      Row(
        children: [
          Expanded(child: _settingsSection('遠端設定陪伴端')),
          IconButton(
            tooltip: '重新整理',
            icon: const Icon(Icons.refresh),
            onPressed: canEdit ? () => _run(_sendRemoteSettings) : null,
          ),
        ],
      ),
      if (_settingsRequest != null) const LinearProgressIndicator(),
      if (settings == null)
        Text(_canSendSettings ? '按右上角重新整理，讀取陪伴端目前的設定。' : '陪伴端上線後才能遠端設定。')
      else ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.record_voice_over_outlined),
          title: const Text('語音助理暱稱'),
          subtitle: Text(nickname is String && nickname.isNotEmpty ? nickname : '未設定'),
          trailing: const Icon(Icons.edit_outlined),
          onTap: canEdit ? () => _run(() async {
            final name = await _askDisplayName('語音助理怎麼稱呼長輩？', nickname is String ? nickname : '');
            if (name == null || !mounted) return null;
            if (name.isNotEmpty && !_validDisplayName(name)) return '請輸入 24 字以內的暱稱。';
            return _sendRemoteSettings({'nickname': name});
          }) : null,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.wb_sunny_outlined),
          title: const Text('天氣城市'),
          subtitle: Text(weather is String ? weather : '未設定'),
          trailing: const Icon(Icons.edit_outlined),
          onTap: canEdit ? () => _run(_remoteWeather) : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.wifi_find),
          title: const Text('Wi‑Fi 斷線自動重連'),
          value: settings['wifiKeeper'] != false,
          onChanged: canEdit && settings['armed'] == true
              ? (enabled) => _run(() => _sendRemoteSettings({'wifiKeeper': enabled})) : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.nightlight_outlined),
          title: const Text('每日凌晨自動重新開機'),
          subtitle: settings['restartLocked'] == true ? const Text('陪伴端設有螢幕鎖定密碼，不會自動重開機。') : null,
          value: settings['dailyRestart'] != false,
          onChanged: canEdit && settings['armed'] == true
              ? (enabled) => _run(() => _sendRemoteSettings({'dailyRestart': enabled})) : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.cleaning_services_outlined),
          title: const Text('回到首頁時結束剛用過的應用'),
          value: settings['stopApps'] != false,
          onChanged: canEdit && settings['armed'] == true
              ? (enabled) => _run(() => _sendRemoteSettings({'stopApps': enabled})) : null,
        ),
        if (settings['armed'] != true)
          const Text('陪伴端尚未啟用照護模式，Wi‑Fi 重連、凌晨重開機和遠端重新開機要在陪伴端啟用後才能使用。'),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.restart_alt),
          title: const Text('立即重新開機陪伴端'),
          subtitle: const Text('平板卡住或應用凍結時使用'),
          onTap: canEdit && settings['armed'] == true && settings['restartLocked'] != true
              ? () => _run(() async {
                  final confirmed = await showDialog<bool>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text('立即重新開機陪伴端？'),
                      content: const Text('陪伴端平板會馬上重新開機，長輩正在看的畫面會中斷，'
                          '大約一分鐘後回到我在首頁並重新上線。'),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
                        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('重新開機')),
                      ],
                    ),
                  );
                  if (confirmed != true || !mounted) return null;
                  return _sendRemoteSettings({'restart': true});
                })
              : null,
        ),
        if (shortcuts is List && shortcuts.isNotEmpty)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            leading: const Icon(Icons.apps_rounded),
            title: const Text('捷徑顯示名稱'),
            children: [
              for (final item in shortcuts)
                if (item case {'key': final String key, 'label': final String label, 'alias': final String alias})
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(alias.isEmpty ? label : alias),
                    subtitle: alias.isEmpty ? null : Text(label),
                    trailing: const Icon(Icons.edit_outlined),
                    onTap: canEdit ? () => _run(() => _remoteShortcutName(key, label, alias)) : null,
                  ),
            ],
          ),
      ],
    ];
  }

  void _swipeSettings(DragEndDetails details) {
    final speed = details.primaryVelocity ?? 0;
    if (speed.abs() < 300) return;
    final next = (_settingsTab.clamp(0, _settingsTabs.length - 1) + (speed < 0 ? 1 : -1));
    if (next < 0 || next >= _settingsTabs.length) return;
    _setState(() => _settingsTab = next);
  }

  /// The settings page's tabs for this role.
  List<String> get _settingsTabs => widget.role == 'family'
      ? const ['陪伴端', '此裝置', '進階']
      : _hasPortal ? const ['首頁', '語音', '照護', '來電', '家人', '進階'] : const ['家人', '進階'];

  bool get _settingsAdvanced => _settingsOpen && _settingsTabs[_settingsTab.clamp(0, _settingsTabs.length - 1)] == '進階';

  Widget _familyMemberButton() {
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 72),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        shape: _PairingPageState._familyControlShape,
        textStyle: Theme.of(context).textTheme.titleLarge,
      ),
      onPressed: _busy || _unlocking ? null : () => _openSettings(manageMembers: true),
      icon: Badge(
        isLabelVisible: _remoteRequest != null,
        child: const Icon(Icons.groups_outlined, size: 32),
      ),
      label: const Text('管理成員'),
    );
  }

  List<Widget> _familyMembersContent() {
    final remote = _remoteRequest;
    final canEdit = _canEditMembers && !_busy && _rosterRequest == null;
    return [
      if (!_online || _companionOffline) const Text('陪伴端目前未連線。'),
      if (remote != null) ...[
        const Text('新家人配對請求'),
        _deviceIdRow(remote.deviceId),
        FilledButton(
          onPressed: canEdit ? () => _run(() => _reviewRemote(true)) : null,
          child: const Text('核准並加入名單'),
        ),
        OutlinedButton(
          onPressed: canEdit ? () => _run(() => _reviewRemote(false)) : null,
          child: const Text('拒絕'),
        ),
        const SizedBox(height: 16),
      ],
      _familyRosterHeader(_rosterTotal, canEdit),
      for (final member in _roster)
        _familyRosterTile(
          member.id,
          member.name.isEmpty ? '家人 ${member.id.substring(0, 6)}' : member.name,
          canEdit,
          protected: member.id == widget.device.address.id,
        ),
      Wrap(
        spacing: 8,
        children: [
          if (_rosterOffset > 0)
            TextButton(
              onPressed: canEdit ? () => _fetchRoster(_rosterOffset - _PairingPageState._pageSize) : null,
              child: const Text('上一頁'),
            ),
          if (_rosterOffset + _PairingPageState._pageSize < _rosterTotal)
            TextButton(
              onPressed: canEdit ? () => _fetchRoster(_rosterOffset + _PairingPageState._pageSize) : null,
              child: const Text('下一頁'),
            ),
          TextButton(
            onPressed: canEdit ? () => _fetchRoster(_rosterOffset) : null,
            child: const Text('重新整理'),
          ),
        ],
      ),
    ];
  }

  Widget _familyRosterHeader(int count, bool canInvite) => Row(
    children: [
      Expanded(child: Text('來電允許名單（$count）')),
      IconButton(
        tooltip: '追加家人',
        icon: const Icon(Icons.person_add_outlined),
        onPressed: canInvite ? () => _run(_chooseFamilyInvite) : null,
      ),
    ],
  );

  Widget _familyRosterTile(String id, String name, bool canRemove, {
    required bool protected,
    Widget? trailing,
  }) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(name),
    subtitle: _deviceIdRow(id, action: protected ? null : _removeFamilyButton(id, name, canRemove)),
    trailing: trailing,
  );

  Widget _familyCallActions(Peer peer, bool canRequest) {
    final style = FilledButton.styleFrom(
      minimumSize: const Size(0, 108),
      textStyle: Theme.of(context).textTheme.titleLarge,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
      shape: _PairingPageState._familyControlShape,
    );
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(24, 8, 24, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.tonal(
                  style: style,
                  onPressed: canRequest ? () => _run(() => _call(peer)) : null,
                  child: _familyActionLabel(Icons.videocam_outlined, '視訊通話'),
                ),
              ),
              if (_hasFamilyAndroid) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.tonal(
                    style: style,
                    onPressed: canRequest && _allowsRemoteAssist
                        ? () => _run(() => _chooseAssistTransport(peer))
                        : null,
                    child: _familyActionLabel(Icons.screen_share_outlined, '遠端協助'),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _familyActionLabel(IconData icon, String label) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 44),
      const SizedBox(height: 6),
      Text(label, textAlign: TextAlign.center),
    ],
  );

  Widget _serviceConnectionStatus() => Text(
    _online ? '服務連線成功' : '服務連線中斷',
    textAlign: TextAlign.center,
    style: _online ? null : TextStyle(color: Theme.of(context).colorScheme.error),
  );
}
