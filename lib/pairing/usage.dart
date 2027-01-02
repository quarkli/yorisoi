part of '../pairing_page.dart';

/// Device status and usage history shared between companion and family.
extension _Usage on _PairingPageState {
  Future<void> _loadCompanionInfo() async {
    try {
      final raw = await _readStartupSetting(_PairingPageState._noticeKey);
      if (raw != null) {
        final saved = Map<String, Object?>.from(jsonDecode(raw) as Map);
        _familyNotes = {
          for (final entry in saved.entries)
            entry.key: _decodeIncomingNotes(entry.value),
        };
      }
    } catch (_) {
      // Notes are optional. A damaged note file must not affect incoming calls.
    }
    try {
      final raw = await _readStartupSetting(_PairingPageState._weatherPlaceKey);
      if (raw != null) _weatherPlace = WeatherPlace.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      // Leave weather unconfigured if the saved city is invalid.
    }
  }

  Future<void> _refreshUsagePermission() async {
    try {
      final allowed = await _PairingPageState._usageChannel.invokeMethod<bool>('allowed') == true;
      if (mounted && allowed != _usageAllowed) _setState(() => _usageAllowed = allowed);
    } on PlatformException {
      // The permission remains hidden if Android cannot report it.
    } on MissingPluginException {
      // Only the Android build exposes device status.
    }
  }

  void _clearUsageSnapshot() {
    _usageExpiry?.cancel();
    _usageRequest = null;
    _postCallUsageId = null;
    _usageDeliveryFailures = 0;
    _companionOffline = false;
    _relayCompanionOnline = false;
    _companionUsage = null;
  }

  void _observeUsage() {
    _usagePoll?.cancel();
    final peer = _peer;
    if (!_online || peer == null || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    if (_relay?.watchDeviceStatus(peer) == true) return;
    _startLegacyUsagePolling();
  }

  void _startLegacyUsagePolling() {
    _usagePoll?.cancel();
    if (!_online || _peer == null || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    unawaited(_queryUsage());
    _usagePoll = Timer.periodic(const Duration(seconds: 12), (_) => unawaited(_queryUsage()));
  }

  Future<void> _queryUsage() async {
    final peer = _peer;
    if (_usingRelayStatus || !_online || peer == null || _callId != null || _settingsOpen || _familyLocked ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    final request = newToken(16);
    _usageRequest = request;
    final relay = _relay;
    if (relay == null) return;
    try {
      final forwarded = await relay.sendConfirmed(peer, 'companion-usage-query', request);
      if (!mounted || !_online || _peer != peer || _relay != relay ||
          _usageRequest != request || _usingRelayStatus) return;
      if (forwarded) {
        _usageDeliveryFailures = 0;
        if (_companionOffline) _setState(() => _companionOffline = false);
      } else if (++_usageDeliveryFailures >= 2 && !_companionOffline) {
        _setState(() {
          _usageExpiry?.cancel();
          _companionUsage = null;
          _companionOffline = true;
        });
      }
    } catch (_) {
      // The local connection monitor handles failure to reach the relay itself.
    }
  }

  void _receiveUsageStatus(String callId, Map<String, dynamic> message) {
    final afterCall = message['afterCall'] == true;
    final expectedId = afterCall ? _postCallUsageId : _usageRequest;
    if (callId != expectedId || (afterCall && _callId != null)) return;
    _usageDeliveryFailures = 0;
    _postCallUsageId = null;
    if (!afterCall) _usageRequest = null;
    _setUsageSnapshot(message, const Duration(seconds: 30));
  }

  Future<void> _receiveRelayUsage(Map<String, dynamic> frame) async {
    final peer = _peer;
    final relay = _relay;
    if (!_online || peer == null || frame['companion'] != peer.id ||
        relay == null || !relay.deviceStatusAvailable) return;
    _usagePoll?.cancel();
    if (frame['state'] == 'legacy') {
      final switched = !_legacyCompanionStatus;
      _setState(() {
        if (switched) _clearUsageSnapshot();
        _legacyCompanionStatus = true;
      });
      _startLegacyUsagePolling();
      return;
    }
    final online = frame['state'] == 'online';
    final validFor = frame['validFor'];
    final stopwatch = Stopwatch()..start();
    final message = online && validFor is int && validFor > 0 && validFor <= 35000
        ? await relay.openDeviceStatus(peer, frame) : null;
    if (!mounted || _peer != peer || _relay != relay || !_online) return;
    final remaining = validFor is int ? validFor - stopwatch.elapsedMilliseconds : 0;
    _setState(() {
      _clearUsageSnapshot();
      _legacyCompanionStatus = false;
      _relayCompanionOnline = online;
      _companionOffline = !online;
    });
    _restartConnectionChanged(online);
    if (message != null && remaining > 0) {
      _setUsageSnapshot(message, Duration(milliseconds: remaining));
    }
  }

  void _setUsageSnapshot(Map<String, dynamic> message, Duration lifetime) {
    final app = message['app'];
    final moving = message['moving'];
    _setState(() {
      _companionUsage = {
        'sharing': message['sharing'] == true,
        'docked': message['docked'] == true,
        'interactive': message['interactive'] == true,
        'moving': moving is bool ? moving : null,
        'app': app is String && app.runes.length <= 64 ? app : null,
        'usageAllowed': message['usageAllowed'] == true,
        'otherApp': message['otherApp'] == true,
        'callBusy': message['callBusy'] == true,
        if (message['battery'] case final int battery when battery >= 0 && battery <= 100)
          'battery': battery,
        'powered': message['powered'] == true,
      };
      if (message['health'] case final Map<Object?, Object?> health) {
        _companionHealth = CompanionHealth.fromMap(health);
        _companionHealthAt = DateTime.now();
      }
    });
    unawaited(_syncPendingFamilyNotes());
    if (!_supervisorKnown) {
      unawaited(_fetchRoster(_familyMembersOpen ? _rosterOffset : 0));
    }
    _usageExpiry?.cancel();
    _usageExpiry = Timer(lifetime, () {
      if (mounted) _setState(() => _companionUsage = null);
    });
  }

  Future<void> _refreshUsageAfterCall(Peer peer, String callId, Future<void>? endSignal) async {
    // Let the companion clear its busy state before sending or requesting a snapshot.
    if (endSignal != null) await endSignal;
    if (!mounted || !_online || _callId != null) return;
    if (widget.role == 'family') {
      if (_peer == peer && !_usingRelayStatus) _observeUsage();
    } else if (_care.members[peer.id]?.peer == peer &&
        (_relay?.deviceStatusAvailable != true || _lastUsageRequestByPeer.containsKey(peer.id))) {
      await _reportUsage(peer, callId, afterCall: true);
    }
  }

  Future<Map<String, Object?>?> _sampleUsage() async {
    if (!_hasPortal || !_shareUsage) return null;
    final pending = _usageSample ??= _PairingPageState._usageChannel.invokeMapMethod<String, Object?>('sample')
        .timeout(const Duration(seconds: 3));
    try {
      final sample = await pending;
      return sample == null ? null : _describeCurrentUse(sample);
    } catch (_) {
      return null;
    } finally {
      if (identical(_usageSample, pending)) _usageSample = null;
    }
  }

  /// The Android package a home shortcut opens, or null for 我在's own features.
  String? _portalPackage(String id) => id == chatGptVoiceShortcut
      ? 'com.openai.chatgpt'
      : id.startsWith('brave-pwa:')
          ? 'com.brave.browser'
          : id.startsWith('builtin:') ? null : id;

  /// The name family set for a shortcut, else the name the home screen shows.
  String? _usageLabel(String key) {
    final alias = _portalNames[key]?.trim();
    if (alias != null && alias.isNotEmpty) return alias;
    if (_PairingPageState._builtInUsageLabels[key] case final label?) return label;
    for (final app in _portalApps) {
      if (app.packageName == key) return app.label;
    }
    return null;
  }

  /// The 我在 feature open on the companion screen, as its home shortcut id.
  String? get _featureUsageKey => switch (_voiceAssistantMode) {
        VoiceAssistantMode.help => voiceHelpShortcut,
        VoiceAssistantMode.question => voiceQuestionShortcut,
        null => _photoPuzzleOpen ? photoPuzzleShortcut : null,
      };

  /// Names what the companion is doing the way family knows it: a shortcut's
  /// alias rather than its browser, and 我在's own features instead of idle.
  Map<String, Object?> _describeCurrentUse(Map<String, Object?> sample) {
    final described = Map<String, Object?>.of(sample)..remove('package');
    String limit(String value) => String.fromCharCodes(value.runes.take(64));
    final feature = _featureUsageKey;
    if (sample['interactive'] == true && sample['otherApp'] != true && feature != null &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      described['app'] = limit(_usageLabel(feature) ?? '我在');
      described['otherApp'] = true;
      described['builtIn'] = true;
      return described;
    }
    final package = sample['package'];
    if (sample['otherApp'] == true && package is String) {
      final launch = _lastPortalLaunch;
      final key = launch != null && launch.package == package ? launch.id : package;
      final label = _usageLabel(key);
      if (label != null && label.isNotEmpty) described['app'] = limit(label);
    }
    return described;
  }

  Future<void> _setUsageHistoryEnabled(bool enabled) async {
    if (!_hasPortal) return;
    try {
      await _PairingPageState._usageChannel.invokeMethod<void>('historyEnabled', enabled);
      // A maintenance window left open by a restart must not hide later use.
      if (enabled && !_usageExcluded) await _PairingPageState._usageChannel.invokeMethod<void>('endExclusion');
    } catch (_) {
      // History is optional; the live status keeps working without it.
    }
  }

  void _queueUsageHistorySync() {
    if (!_hasPortal || _usageHistorySyncQueued) return;
    _usageHistorySyncQueued = true;
    scheduleMicrotask(() {
      _usageHistorySyncQueued = false;
      if (mounted) _syncUsageHistory();
    });
  }

  /// Records feature and call time, and marks maintenance (settings, remote
  /// assistance) so it is not counted as the companion's own use.
  void _syncUsageHistory({bool ending = false}) {
    if (!_hasPortal || !_shareUsage) return;
    final now = DateTime.now();
    final visible = !ending && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    void record(String key, String kind, DateTime start) {
      unawaited(_PairingPageState._usageChannel.invokeMethod<void>('recordSpan', {
        'key': key, 'kind': kind,
        'start': start.millisecondsSinceEpoch, 'end': now.millisecondsSinceEpoch,
      }).catchError((Object _) {}));
    }

    final feature = visible ? _featureUsageKey : null;
    if (feature != _usageFeature) {
      final previous = _usageFeature;
      final since = _usageFeatureSince;
      if (previous != null && since != null) record(previous, 'feature', since);
      _usageFeature = feature;
      _usageFeatureSince = feature == null ? null : now;
    }
    final inCall = !ending && _callId != null && !_assistRequested && _video?.connected == true;
    if (inCall && _usageCallSince == null) _usageCallSince = now;
    final callSince = _usageCallSince;
    if (!inCall && callSince != null) {
      record(videoCallUsageKey, 'call', callSince);
      _usageCallSince = null;
    }
    final excluded = !ending && (_settingsOpen || _assist != null || (_callId != null && _assistRequested));
    if (excluded != _usageExcluded) {
      _usageExcluded = excluded;
      unawaited(_PairingPageState._usageChannel.invokeMethod<void>(excluded ? 'beginExclusion' : 'endExclusion')
          .catchError((Object _) {}));
    }
  }

  Future<void> _reportUsageHistory(Peer peer, String request, Map<String, dynamic> message) async {
    Future<void> reply(Map<String, Object?> data) async {
      try {
        // Every answer carries the companion's version, so the family sees it even without history.
        await _relay?.send(peer, 'companion-usage-history', request,
            data: {...data, if (_appVersion != null) 'version': _appVersion});
      } catch (_) {
        // The family page shows that the history is unavailable.
      }
    }

    final unit = UsagePeriodUnit.values.asNameMap()[message['unit']];
    final offset = message['offset'];
    if (!_shareUsage || unit == null || offset is! int || offset > 0 || offset < -400) {
      await reply({'ok': false});
      return;
    }
    final period = UsagePeriod.of(unit, offset, DateTime.now());
    Map<String, Object?>? raw;
    try {
      raw = await _PairingPageState._usageChannel.invokeMapMethod<String, Object?>('history', {
        'from': period.fromDay, 'to': period.toDay,
      }).timeout(const Duration(seconds: 8));
    } catch (_) {
      raw = null;
    }
    if (!mounted || _care.members[peer.id]?.peer != peer) return;
    if (raw == null || raw['enabled'] != true) {
      await reply({'ok': false});
      return;
    }
    final totals = <String, ({String kind, int count, int ms})>{};
    for (final row in (raw['rows'] as List? ?? const []).whereType<Map>()) {
      final key = row['key'];
      final kind = row['kind'];
      final count = row['count'];
      final ms = row['ms'];
      if (key is! String || kind is! String || count is! int || ms is! int) continue;
      final native = row['label'];
      final label = _usageLabel(key) ?? (native is String && native.isNotEmpty ? native : key);
      final name = String.fromCharCodes(label.runes.take(64));
      final previous = totals[name];
      totals[name] = (
        kind: kind,
        count: (previous?.count ?? 0) + count,
        ms: (previous?.ms ?? 0) + ms,
      );
    }
    final since = raw['since'];
    final report = UsageReport(
      title: period.title,
      entries: [
        for (final entry in totals.entries)
          if (entry.value.count > 0 || entry.value.ms >= 1000)
            UsageEntry(entry.key, entry.value.kind, entry.value.count, entry.value.ms ~/ 1000),
      ],
      sinceDay: since is int ? since : null,
      usageAllowed: raw['usageAllowed'] != false,
    );
    await reply({'ok': true, ...report.toMessage()});
  }

  Future<UsageReport?> _loadUsageHistory(UsagePeriodUnit unit, int offset) async {
    final peer = _peer;
    final relay = _relay;
    if (peer == null || relay == null || !_online) return null;
    final request = newToken(16);
    final answer = Completer<Map<String, dynamic>>();
    _usageHistoryRequests[request] = answer;
    try {
      await relay.send(peer, 'companion-usage-history-query', request,
          data: {'unit': unit.name, 'offset': offset});
      final message = await answer.future.timeout(const Duration(seconds: 15));
      final version = message['version'];
      if (version is String && version.isNotEmpty && version.runes.length <= 40) {
        _companionAppVersion.value = version;
      }
      return message['ok'] == true ? UsageReport.fromMessage(message) : null;
    } catch (_) {
      return null;
    } finally {
      _usageHistoryRequests.remove(request);
    }
  }

  /// A call or remote assistance is being set up or running: the usage page waits,
  /// so opening it cannot interrupt the session.
  bool get _sessionActive =>
      _busy || _callId != null || _videoRelease != null || _companionCallBusy;

  void _openUsageHistory() {
    if (_sessionActive) return;
    final name = _peerNames[_peer?.id];
    _companionAppVersion.value = null;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => FamilyUsageStatsPage(
        title: '${name == null || name.isEmpty ? '陪伴端' : name}的使用記錄',
        load: _loadUsageHistory,
        companionVersion: _companionAppVersion,
      ),
    ));
  }

  Future<void> _publishUsage() async {
    final relay = _relay;
    if (widget.role != 'companion' || !_online || relay == null ||
        !relay.deviceStatusAvailable) return;
    _statusDirty = true;
    if (_publishingStatus) return;
    _publishingStatus = true;
    try {
      while (_statusDirty && mounted && _online && _relay == relay && relay.deviceStatusAvailable) {
        _statusDirty = false;
        final members = _care.members.values.map((member) => member.peer).toList();
        final sample = await _sampleUsage();
        if (!mounted || !_online || _statusDirty) continue;
        final health = await _healthSample();
        if (!mounted || !_online || _statusDirty) continue;
        final status = <String, Object?>{
          if (_shareUsage && sample != null) ...sample,
          'sharing': _shareUsage && sample != null,
          'callBusy': _callId != null,
        };
        // Upkeep rides along only while the sealed status stays within the relay's limit.
        if (health != null && fitsDeviceStatus({...status, 'health': health})) status['health'] = health;
        await relay.publishDeviceStatus(members, status, () => mounted && _online && !_statusDirty);
      }
    } catch (_) {
      // The next report retries when the relay is reachable.
    } finally {
      _publishingStatus = false;
    }
  }

  Future<void> _reportUsage(Peer peer, String request, {bool afterCall = false}) async {
    final now = DateTime.now();
    _lastUsageRequestByPeer.removeWhere((_, time) => now.difference(time).inSeconds >= 5);
    if (afterCall) {
      _lastUsageRequestByPeer.remove(peer.id);
    } else {
      if (_lastUsageRequestByPeer.containsKey(peer.id)) return;
      _lastUsageRequestByPeer[peer.id] = now;
    }
    try {
      final sample = await _sampleUsage();
      if (!mounted || !_online || _care.members[peer.id]?.peer != peer ||
          (afterCall && _callId != null)) return;
      await _relay?.send(peer, 'companion-usage-status', request,
        data: {
          if (afterCall) 'afterCall': true,
          if (_shareUsage && sample != null) ...sample,
          'sharing': _shareUsage && sample != null,
          'callBusy': _callId != null,
        });
    } catch (_) {
      // Status is optional and must never interrupt call signaling.
    }
  }

  Widget _companionUsageCard() {
    final name = _peerNames[_peer?.id];
    final usage = _companionUsage;
    final details = switch ((usage?['docked'], usage?['interactive'], usage?['moving'])) {
      (true, _, _) => '已連接底座',
      (false, false, _) => '未連接底座 · 待機',
      (false, true, true) => '未連接底座 · 偵測到移動，可能手持',
      (false, true, false) => '未連接底座 · 未偵測到明顯移動',
      _ => '未連接底座 · 手持狀態未知',
    };
    final app = usage?['app'];
    final usingOtherApp = usage?['otherApp'] == true;
    final busy = _callId != null || _companionCallBusy;
    final colors = Theme.of(context).colorScheme;
    final background = !_online || _companionOffline || (usage == null && !busy)
        ? colors.surfaceContainerHighest
        : busy
          ? Colors.red.shade100
          : usage?['sharing'] != true
            ? colors.surfaceContainerHighest
            : usage?['docked'] != true || usingOtherApp
              ? Colors.yellow.shade100
              : Colors.green.shade100;
    final text = !_online ? '等待連線'
        : _companionOffline ? '陪伴端未連線'
        : busy ? '通話或遠端協助中'
        : usage == null ? (_relayCompanionOnline ? '陪伴端已連線' : '暫無裝置狀態')
        : usage['sharing'] != true ? '陪伴端未開啟使用狀態分享'
        : details;
    return Card(
      margin: EdgeInsets.zero,
      shape: _PairingPageState._familyControlShape,
      color: background,
      child: ListTile(
        textColor: ThemeData.estimateBrightnessForColor(background) == Brightness.dark
            ? Colors.white : Colors.black87,
        iconColor: ThemeData.estimateBrightnessForColor(background) == Brightness.dark
            ? Colors.white : Colors.black87,
        contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        onTap: _online && !_sessionActive ? _openUsageHistory : null,
        trailing: _online && !_sessionActive
            // Shrinks rather than overflow when the tile is short or text is large.
            ? FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.bar_chart, size: 32),
                    if (usage?['sharing'] == true && usage?['battery'] is int)
                      CompanionBatteryLevel(
                        percent: usage!['battery'] as int,
                        powered: usage['powered'] == true,
                        width: 32,
                      ),
                  ],
                ),
              )
            : null,
        leading: const Icon(Icons.tablet_android, size: 36),
        title: Text(
          name == null || name.isEmpty ? '陪伴裝置狀態' : name,
          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          usingOtherApp && app is String && app.isNotEmpty
              ? '$text\n正在使用「$app」'
              : usage?['sharing'] == true && usage?['usageAllowed'] != true
                ? '$text\n請在陪伴端的「我在」設定開啟 Android 使用情況存取權，以查看正在使用的 App。'
                : text,
          style: const TextStyle(fontSize: 18),
        ),
      ),
    );
  }
}
