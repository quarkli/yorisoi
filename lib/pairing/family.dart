part of '../pairing_page.dart';

/// Pairing, invitations and the supervisor's management of family members.
extension _Family on _PairingPageState {
  Future<String?> _scan(Device device) async {
    final granted = await DevicePermissions.guide(context, const [DevicePermission.camera],
      title: '開啟掃描配對碼權限',
      explanation: '掃描 QR 碼需要攝影機，也可以選擇手動輸入裝置 ID。',
    );
    if (!mounted || !granted || !_canEditPairing) return null;
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _ScannerPage()),
    );
    if (!mounted || raw == null) return null;
    if (raw.length > 2048) throw const FormatException('配對資料格式錯誤。');
    final json = jsonDecode(raw);
    if (json is! Map<String, dynamic> || json['v'] != 2) {
      throw const FormatException('請掃描同版本 App 的配對碼。');
    }
    final peer = Peer.fromJson(json);
    if (peer.id == device.address.id || peer.role == device.address.role) {
      throw const FormatException('請掃描另一種角色的裝置。');
    }
    return _requestPairing(peer.id, expectedKey: peer.publicKey);
  }

  Future<String?> _enterId() async {
    String input = '';
    final target = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('輸入陪伴端裝置 ID'),
        content: TextField(
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (value) => input = value,
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, input), child: const Text('送出請求')),
        ],
      ),
    );
    if (target == null || !mounted) return null;
    return _requestPairing(target.trim());
  }

  Future<String?> _requestPairing(String target, {String? expectedKey}) async {
    if (!_canEditPairing) return null;
    if (!isDeviceId(target) || target == widget.device.address.id) {
      throw const FormatException('請輸入有效的陪伴端裝置 ID。');
    }
    await _sendFamilyPairing(target, PairingAction.request, newToken(16), expectedKey);
    return null;
  }

  Future<void> _sendFamilyPairing(
    String target, PairingAction action, String id, String? expectedKey,
  ) async {
    _setState(() {
      _outgoing = (id: id, target: target, key: expectedKey);
      _status = _Family._awaitingPairing;
    });
    _pairingTimer = Timer(pairingRequestLifetime + _PairingPageState._approvalExtension, () {
      if (mounted && _outgoing?.id == id) {
        _setState(() => _clearPairing('配對請求已逾時，請再試一次。'));
      }
    });
    try {
      final messageId = await _relay!.sendPairing(target, action, id,
          memberOnly: widget.familyAccess == FamilyAccess.member);
      if (_outgoing?.id == id) _pairingMessageId = messageId;
    } catch (_) {
      if (mounted && _outgoing?.id == id) {
        _setState(() => _clearPairing('無法送出配對請求，請確認連線。'));
      }
    }
  }

  Future<void> _onPairing(PairingSignal signal) async {
    if (signal.action == PairingAction.invite) {
      if (_peer != null || _outgoing != null || _familyInvitation != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final duration = signal.expiry + _PairingPageState._approvalExtension.inMilliseconds -
          DateTime.now().millisecondsSinceEpoch;
      if (duration <= 0) return;
      _setState(() => _familyInvitation = signal);
      _invitationTimer = Timer(Duration(milliseconds: duration), () {
        if (mounted && _familyInvitation == signal) _setState(() => _familyInvitation = null);
      });
      return;
    }
    if (signal.action == PairingAction.inviteAccept || signal.action == PairingAction.inviteReject) {
      await _finishInvitation(signal);
      return;
    }
    if (signal.action == PairingAction.request) {
      if (_callId != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final member = _care.members[signal.peer.id];
      if (member != null && member.peer.publicKey == signal.peer.publicKey) {
        try {
          if (signal.memberOnly && !member.memberOnly && _care.supervisorId != signal.peer.id) {
            await _updateCare((care) => care.approve(signal.peer, memberOnly: true));
          }
          await _relay!.sendPairing(signal.peer.id, PairingAction.accept, signal.requestId);
        } catch (_) {
          // A recognized family device can retry the pairing request.
        }
        return;
      }
      if (_incoming != null) return;
      final remaining = signal.expiry + _PairingPageState._approvalExtension.inMilliseconds -
          DateTime.now().millisecondsSinceEpoch;
      if (remaining <= 0) return;
      _setState(() => _incoming = signal);
      _pairingTimer = Timer(Duration(milliseconds: remaining), () {
        if (mounted && _incoming == signal) {
          _setState(() => _clearPairing('配對請求已逾時。'));
        }
      });
      await _notifySupervisor();
      return;
    }
    if (signal.action != PairingAction.accept && signal.action != PairingAction.reject) return;
    final request = _outgoing;
    if (request == null || signal.requestId != request.id || signal.peer.id != request.target ||
        (request.key != null && request.key != signal.peer.publicKey)) return;
    _pairingTimer?.cancel();
    try {
      if (signal.action == PairingAction.accept) await _savePeer(signal.peer);
      if (mounted) _setState(() => _clearPairing(signal.action == PairingAction.accept
          ? '配對完成。'
          : '陪伴端已拒絕配對。'));
    } catch (_) {
      if (mounted) _setState(() => _clearPairing('無法儲存配對，請再試一次。'));
    }
  }

  Future<String?> _answerPairing(
    PairingSignal request,
    PairingAction action, {
    required bool assignSupervisor,
  }) async {
    if (_incoming != request || request.expiry + _PairingPageState._approvalExtension.inMilliseconds <=
        DateTime.now().millisecondsSinceEpoch) {
      return '配對請求已逾時。';
    }
    _pairingTimer?.cancel();
    try {
      if (action == PairingAction.accept) {
        await widget.device.keyFor(request.peer);
        await _updateCare((care) => care.approve(
          request.peer, supervisor: assignSupervisor, memberOnly: request.memberOnly,
        ));
      }
      _pairingReplyMessageId =
          await _relay!.sendPairing(request.peer.id, action, request.requestId);
      if (action == PairingAction.accept) {
        unawaited(_sendProfile(request.peer, queryReply: true));
        await _completePairingSetup();
      }
      return '';
    } finally {
      if (mounted) _setState(() => _clearPairing(''));
    }
  }

  Future<void> _savePeer(Peer peer) async {
    await widget.device.keyFor(peer);
    await _storage.write(key: 'family.peer.v1', value: jsonEncode(peer.toJson()));
    if (mounted) {
      _invitationTimer?.cancel();
      if (_peer != peer) {
        _familyNoteSyncRetry?.cancel();
        final delivery = _noticeDelivery;
        if (delivery != null && !delivery.saved.isCompleted) delivery.saved.complete(false);
      }
      _setState(() {
        if (_peer != peer) {
          _outgoingNotes = {};
          _familyInbox = [];
          _familyHelpOpen = false;
          _clearUsageSnapshot();
        }
        _peer = peer;
        _legacyCompanionStatus = false;
        _familyInvitation = null;
        _isSupervisor = false;
        _supervisorKnown = false;
        _familyMembersOpen = false;
        _remoteRequest = null;
        _roster = [];
        _clearRosterRequest();
      });
      _peerNames.clear();
      await _loadPeerName(peer);
      await _loadFamilyHomeNote(peer);
      unawaited(_loadHelpInbox(peer));
      unawaited(_requestPendingHelp());
      if (!mounted || _peer != peer) return;
      unawaited(_syncPendingFamilyNotes());
      unawaited(_sendProfile(peer, queryReply: true));
      _observeUsage();
      await _fetchRoster(0);
      await _completePairingSetup();
    }
  }

  void _clearPairing(String status) {
    _pairingTimer?.cancel();
    _incoming = null;
    _outgoing = null;
    _pairingMessageId = null;
    _status = status;
  }

  Future<void> _updateCare(FutureOr<CareSettings> Function(CareSettings) edit) {
    final update = _settingsWrite.then((_) async {
      final next = await edit(_care);
      await _storage.write(key: 'companion.settings.v1', value: jsonEncode(next.toJson()));
      _care = next;
      if (mounted) _setState(() {});
      unawaited(_publishUsage());
    });
    _settingsWrite = update.catchError((Object _) {});
    return update;
  }

  Map<String, dynamic>? _pendingApproval() {
    final pending = _incoming;
    if (pending == null) return null;
    final expires = pending.expiry + _PairingPageState._approvalExtension.inMilliseconds;
    if (expires <= DateTime.now().millisecondsSinceEpoch) return null;
    return {'requestId': pending.requestId, 'deviceId': pending.peer.id, 'expiresAt': expires};
  }

  Future<void> _notifySupervisor() async {
    final supervisor = _care.members[_care.supervisorId]?.peer;
    final pending = _pendingApproval();
    if (supervisor == null || pending == null || !_online) return;
    try {
      await _relay!.send(supervisor, 'manage-pending', newToken(16), data: {'pending': pending});
    } catch (_) {
      // The pending request can also be fetched from the supervisor settings.
    }
  }

  bool get _canEditMembers => _familyMembersOpen && _managesCompanion &&
      !_familyLocked && _online && !_companionOffline && _callId == null;

  void _clearRosterRequest() {
    _rosterTimeout?.cancel();
    _rosterTimeout = null;
    _rosterRequest = null;
  }

  void _closeFamilyMembers() {
    _setState(() {
      _familyMembersOpen = false;
      _status = '';
    });
  }

  Future<void> _fetchRoster(int offset) async {
    final peer = _peer;
    if (!_online || peer == null || !_allowsRemoteAssist || _familyLocked || _rosterRequest != null) return;
    await _requestManagement(peer, 'manage-read', {'offset': offset});
  }

  Future<String?> _sendManagement(String kind, Map<String, dynamic> data) async {
    final peer = _peer;
    if (!_canEditMembers || peer == null || _rosterRequest != null) return null;
    await _requestManagement(peer, kind, {...data, 'offset': _rosterOffset});
    return null;
  }

  Future<void> _requestManagement(Peer peer, String kind, Map<String, dynamic> data) async {
    final request = newToken(16);
    _setState(() {
      _rosterRequest = request;
      if (_familyMembersOpen) {
        _status = kind == 'manage-read' ? '' : '等待陪伴端確認…';
      }
    });
    void failed(String message) {
      if (!mounted || _rosterRequest != request) return;
      _setState(() {
        _clearRosterRequest();
        if (_familyMembersOpen) _status = message;
      });
    }

    _rosterTimeout = Timer(
      const Duration(seconds: 12),
      () => failed('陪伴端尚未回覆，請重新整理確認。'),
    );
    try {
      final delivered = await _relay!.sendConfirmed(peer, kind, request, data: data);
      if (!delivered) failed('陪伴端尚未確認收到，請檢查連線後重新整理。');
    } catch (_) {
      failed('暫時無法聯絡陪伴端，請重新整理。');
    }
  }

  Future<void> _onManagement(
    Peer peer, String kind, String transaction, Map<String, dynamic> message,
  ) async {
    if (widget.role == 'family') {
      if (kind == 'manage-invitation-status' && _managesCompanion) {
        if (_familyMembersOpen) {
          final status = message['status'];
          unawaited(_fetchRoster(_rosterOffset));
          if (mounted && _familyMembersOpen && status is String) {
            _setState(() => _status = status);
          }
        }
      } else {
        _readManagement(kind, transaction, message);
      }
      return;
    }
    if (peer.id != _care.supervisorId || _care.members[peer.id]?.memberOnly == true) {
      if (kind == 'manage-read') {
        try {
          await _relay!.send(peer, 'manage-role', transaction, data: {'supervisor': false});
        } catch (_) {
          // The family app may have disconnected before the role reply.
        }
      }
      return;
    }
    if (kind == 'manage-settings' && message['restart'] == true) {
      // Reply before restarting: the tablet goes offline as soon as it restarts.
      final status = await _remoteRestartCheck();
      try {
        await _relay!.send(peer, 'manage-settings-state', transaction, data: await _remoteSettingsState(status));
      } catch (_) {
        // Restart anyway: the supervisor sees the companion go offline and return.
      }
      if (status == _remoteRestarting) {
        await Future<void>.delayed(const Duration(seconds: 2));
        try {
          await CompanionPortal.channel.invokeMethod<String>('careModeRestartNow');
        } catch (_) {
          // The guard service records why a restart did not happen.
        }
      }
      return;
    }
    if (kind == 'manage-settings-read' || kind == 'manage-settings') {
      final status = kind == 'manage-settings' ? await _applyRemoteSettings(message) : null;
      try {
        await _relay!.send(peer, 'manage-settings-state', transaction, data: await _remoteSettingsState(status));
      } catch (_) {
        // The supervisor can refresh after reconnecting.
      }
      return;
    }
    if (!const {'manage-read', 'manage-authorize', 'manage-invite', 'manage-remove'}.contains(kind)) return;
    String? status;
    if (kind == 'manage-authorize') {
      final pending = _incoming;
      final accepted = message['accepted'];
      if (pending == null || pending.requestId != message['requestId'] ||
          pending.peer.id != message['deviceId'] || accepted is! bool) {
        status = '配對請求已失效，請家人端重新提出。';
      } else {
        try {
          status = await _answerPairing(
            pending, accepted ? PairingAction.accept : PairingAction.reject,
            assignSupervisor: false,
          );
        } catch (_) {
          status = '無法回覆配對。請讓家人端重新送出請求。';
        }
      }
    } else if (kind == 'manage-invite') {
      status = await _inviteFamilyOnCompanion(message);
    } else if (kind == 'manage-remove') {
      try {
        status = await _removeFamilyOnCompanion(message['deviceId']);
      } catch (_) {
        status = '無法移除家人，請重新整理後再試。';
      }
    }
    final requestedOffset = message['offset'];
    final length = _care.members.length;
    final maxOffset = length == 0 ? 0 : ((length - 1) ~/ _PairingPageState._pageSize) * _PairingPageState._pageSize;
    final offset = requestedOffset is int ? requestedOffset.clamp(0, maxOffset).toInt() : 0;
    final members = _care.members.values.skip(offset).take(_PairingPageState._pageSize);
    try {
      await _relay!.send(peer, 'manage-state', transaction, data: {
        'offset': offset, 'total': length, 'pending': _pendingApproval(),
        'members': [
          for (final member in members) {
            'id': member.peer.id,
            'name': _peerNames[member.peer.id] ?? '',
            'alias': _peerNames[member.peer.id] ?? '', // Older family clients read this field.
          },
        ],
        if (status != null) 'status': status,
      });
    } catch (_) {
      // The supervisor can refresh the page after reconnecting.
    }
  }

  /// What the supervisor may change from afar, as it stands on this companion.
  Future<Map<String, Object?>> _remoteSettingsState(String? status) async {
    Map<Object?, Object?>? upkeep;
    try {
      upkeep = await CompanionPortal.channel.invokeMapMethod<Object?, Object?>('maintenanceStatus')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      upkeep = null;
    }
    return {
      'nickname': _voiceNickname,
      'weather': _weatherPlace?.name,
      'wifiKeeper': upkeep?['wifiKeeper'] != false,
      'dailyRestart': upkeep?['dailyRestart'] != false,
      'restartLocked': upkeep?['restartLocked'] == true,
      'armed': _careMode['armed'] == true,
      'shortcuts': [
        for (final app in _portalApps.where((app) => _portalShortcuts.contains(app.packageName)).take(24))
          {'key': app.packageName, 'label': app.label, 'alias': _portalNames[app.packageName] ?? ''},
      ],
      if (status != null) 'status': status,
    };
  }

  static const _remoteRestarting = '陪伴端正在重新開機，大約一分鐘後會重新上線。';
  static const _waitingForCompanion = '等待陪伴端確認…';
  static const _awaitingPairing = '等待陪伴端接受或拒絕配對…';
  static const _remoteRestarted = '陪伴端已重新開機，現在已上線。';

  /// Family: the restart message stays until the companion has gone offline and come back.
  void _watchCompanionRestart() {
    _restartWatch?.cancel();
    _restartSawOffline = false;
    // A restart that never shows offline (or never returns) still clears the message.
    _restartWatch = Timer(const Duration(minutes: 5), () {
      _restartWatch = null;
      if (mounted && _status == _remoteRestarting) _setState(() => _status = '');
    });
  }

  /// Family: the companion's connection changed while a restart was being watched.
  void _restartConnectionChanged(bool online) {
    if (_restartWatch == null) return;
    if (!online) {
      _restartSawOffline = true;
      return;
    }
    if (!_restartSawOffline) return;
    _restartWatch?.cancel();
    _restartWatch = null;
    if (_status != _remoteRestarting) return;
    _setState(() => _status = _remoteRestarted);
    Timer(const Duration(seconds: 10), () {
      if (mounted && _status == _remoteRestarted) _setState(() => _status = '');
    });
  }

  /// Whether the supervisor's restart can go ahead, as the status to send back.
  Future<String> _remoteRestartCheck() async {
    if (!_hasPortal || _careMode['armed'] != true) return '陪伴端尚未啟用照護模式，無法遠端重新開機。';
    if (_callId != null) return '陪伴端正在通話中，請結束通話後再重新開機。';
    try {
      final upkeep = await CompanionPortal.channel.invokeMapMethod<Object?, Object?>('maintenanceStatus')
          .timeout(const Duration(seconds: 2));
      if (upkeep?['restartLocked'] == true) {
        return '陪伴端設有螢幕鎖定密碼，重新開機後要輸入密碼才能啟動，所以不會遠端重新開機。';
      }
    } catch (_) {
      return '陪伴端暫時無法重新開機，請再試一次。';
    }
    return _remoteRestarting;
  }

  /// Applies a change the supervisor sent; each field is checked as the local settings check it.
  Future<String> _applyRemoteSettings(Map<String, dynamic> message) async {
    if (!_hasPortal) return '這台陪伴端不支援遠端設定。';
    try {
      if (message['nickname'] case final String name) {
        final trimmed = name.trim();
        if (trimmed.isNotEmpty && !_validDisplayName(trimmed)) return '請輸入 24 字以內的暱稱。';
        await _storage.write(key: _PairingPageState._voiceNicknameKey, value: trimmed);
        if (mounted) _setState(() => _voiceNickname = trimmed);
      }
      final weather = message['weather'];
      if (weather == false) {
        await _storage.delete(key: _PairingPageState._weatherPlaceKey);
        if (mounted) _setState(() => _weatherPlace = null);
      } else if (weather is Map) {
        final name = weather['name'];
        final latitude = weather['latitude'];
        final longitude = weather['longitude'];
        if (name is! String || name.isEmpty || name.length > 160 || latitude is! num || longitude is! num ||
            latitude.abs() > 90 || longitude.abs() > 180) {
          return '天氣城市資料不正確。';
        }
        final place = WeatherPlace(name, latitude.toDouble(), longitude.toDouble());
        await _storage.write(key: _PairingPageState._weatherPlaceKey, value: jsonEncode(place.toJson()));
        if (mounted) _setState(() => _weatherPlace = place);
      }
      if (message['wifiKeeper'] case final bool enabled) {
        await CompanionPortal.channel.invokeMethod<void>('careModeWifiKeeper', enabled);
      }
      if (message['dailyRestart'] case final bool enabled) {
        await CompanionPortal.channel.invokeMethod<void>('careModeDailyRestart', enabled);
      }
      if (message['shortcut'] case {'key': final String key, 'alias': final String alias}) {
        final trimmed = alias.trim();
        if (!_portalShortcuts.contains(key) || trimmed.runes.length > 32) return '捷徑名稱不正確。';
        final names = Map<String, String>.of(_portalNames);
        if (trimmed.isEmpty) {
          names.remove(key);
        } else {
          names[key] = trimmed;
        }
        await _storage.write(key: _PairingPageState._portalNamesKey, value: jsonEncode(names));
        if (mounted) _setState(() => _portalNames = names);
      }
      unawaited(_refreshCareMode());
      return '陪伴端設定已更新。';
    } catch (_) {
      return '陪伴端無法儲存設定，請再試一次。';
    }
  }

  Future<String> _inviteFamilyOnCompanion(Map<String, dynamic> message) async {
    final target = message['deviceId'];
    if (target is! String || !isDeviceId(target) || target == widget.device.address.id) {
      return '家人裝置 ID 格式錯誤。';
    }
    if (_care.members.containsKey(target)) return '這台裝置已在家人名單中。';
    if (_sentInvitation != null) return '等待上一位家人回覆邀請。';
    final id = newToken(16);
    final expires = DateTime.now().add(_PairingPageState._invitationLifetime).millisecondsSinceEpoch;
    _sentInvitation = (id: id, target: target, expires: expires);
    try {
      _invitationMessageId = await _relay!.sendPairing(target, PairingAction.invite, id);
    } catch (_) {
      _clearSentInvitation();
      return '無法送出邀請，請確認陪伴端連線。';
    }
    _invitationTimer = Timer(_PairingPageState._invitationLifetime, () {
      if (!mounted || _sentInvitation?.id != id) return;
      _clearSentInvitation();
      unawaited(_reportInvitation('家人配對邀請已逾時。'));
    });
    return '已送出邀請，等待家人端確認。';
  }

  void _clearSentInvitation() {
    _invitationTimer?.cancel();
    _sentInvitation = null;
    _invitationMessageId = null;
  }

  Future<void> _finishInvitation(PairingSignal signal) async {
    final sent = _sentInvitation;
    if (sent == null || signal.requestId != sent.id || signal.peer.id != sent.target ||
        sent.expires <= DateTime.now().millisecondsSinceEpoch) return;
    _clearSentInvitation();
    if (signal.action == PairingAction.inviteReject) {
      await _reportInvitation('家人端已拒絕配對邀請。');
      return;
    }
    try {
      await widget.device.keyFor(signal.peer);
      await _updateCare((care) => care.approve(signal.peer, memberOnly: signal.memberOnly));
      _pairingReplyMessageId = await _relay!.sendPairing(
        signal.peer.id, PairingAction.accept, sent.id,
      );
      unawaited(_sendProfile(signal.peer, queryReply: true));
      await _reportInvitation('已將家人加入來電允許名單。');
    } catch (_) {
      await _reportInvitation('無法完成邀請，請確認連線後再試。');
    }
  }

  Future<void> _reportInvitation(String message) async {
    final supervisor = _care.members[_care.supervisorId]?.peer;
    if (supervisor == null || !_online) return;
    try {
      await _relay!.send(supervisor, 'manage-invitation-status', newToken(16), data: {'status': message});
    } catch (_) {
      // The supervisor can refresh the roster after reconnecting.
    }
  }

  Future<String?> _answerInvitation(PairingSignal invitation, bool accept) async {
    if (!_canEditPairing || _familyInvitation != invitation || _peer != null ||
        _outgoing != null) return null;
    _invitationTimer?.cancel();
    _setState(() => _familyInvitation = null);
    if (!accept) {
      await _relay!.sendPairing(invitation.peer.id, PairingAction.inviteReject, invitation.requestId);
      return '';
    }
    await _sendFamilyPairing(
      invitation.peer.id, PairingAction.inviteAccept, invitation.requestId, invitation.peer.publicKey,
    );
    return null;
  }

  Future<String?> _chooseCompanionPairing(Device device) async {
    final scan = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('陪伴端配對'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('掃描陪伴端配對碼'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('輸入陪伴端 ID'),
          ),
        ],
      ),
    );
    if (!mounted || scan == null) return null;
    return scan ? _scan(device) : _enterId();
  }

  Future<String?> _removeFamilyOnCompanion(Object? target) async {
    if (target is! String || !isDeviceId(target) || target == _care.supervisorId) {
      return '無法移除此裝置。';
    }
    if (_callId != null) return '請在通話或遠端協助結束後再移除家人。';
    if (!_care.members.containsKey(target)) return null;
    await _updateCare((care) async {
      if (_callId != null || target == care.supervisorId) {
        throw const FormatException('目前無法移除此裝置。');
      }
      final allowed = _assistAllowed.difference({target});
      final fullDisplay = _fullDisplayAssistAllowed.difference({target});
      await _storage.write(key: _PairingPageState._assistAllowedKey, value: jsonEncode({
        'allowed': allowed.toList(),
        'fullDisplay': fullDisplay.toList(),
      }));
      _assistAllowed = allowed;
      _fullDisplayAssistAllowed = fullDisplay;
      return CareSettings(
        members: Map<String, FamilyMember>.of(care.members)..remove(target),
        supervisorId: care.supervisorId,
      );
    });
    return null;
  }

  Future<String?> _confirmRemoveFamily(String id, String name) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('移除家人？'),
        content: Text('移除「$name」後，這台裝置需要重新配對才能聯絡陪伴端。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Theme.of(dialogContext).colorScheme.error),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || id == widget.device.address.id) return null;
    if (widget.role == 'family') return _sendManagement('manage-remove', {'deviceId': id});
    if (!_settingsOpen) return null;
    return _removeFamilyOnCompanion(id);
  }

  Widget _removeFamilyButton(String id, String name, bool enabled) => IconButton(
    tooltip: '移除家人',
    icon: const Icon(Icons.delete_outline),
    onPressed: enabled ? () => _run(() => _confirmRemoveFamily(id, name)) : null,
  );

  Future<String?> _chooseFamilyInvite() async {
    var id = '';
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('追加家人'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: '家人裝置 ID'),
              onChanged: (value) => id = value.trim(),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, id),
            child: const Text('發出邀請'),
          ),
        ],
      ),
    );
    if (!mounted || result == null) return null;
    if (!isDeviceId(result) || result == widget.device.address.id || result == _peer?.id) {
      throw const FormatException('請確認家人裝置 ID。');
    }
    final data = {'deviceId': result, 'alias': ''};
    if (widget.role == 'family') return _sendManagement('manage-invite', data);
    if (!_settingsOpen || !_online || _callId != null) return null;
    return _inviteFamilyOnCompanion(data);
  }

  Future<void> _startFamilyPresence() async {
    try {
      await _PairingPageState._familyChannel.invokeMethod<void>('familyPresence');
      final exempt = await _PairingPageState._familyChannel.invokeMethod<bool>('familyBatteryExempt');
      if (mounted && exempt != null) _setState(() => _needsFamilyPowerSettings = !exempt);
    } on PlatformException {
      // The foreground relay still works if Android rejects the service.
    } on MissingPluginException {
      // Only a foreground Android Activity starts the service.
    }
  }

  Future<String?> _openFamilyPowerSettings() async {
    if (await DevicePermissions.explain(
      context,
      '允許背景接收求助',
      '請在 Android 電池最佳化設定允許「我在」在背景使用電量，讓鎖屏待機的家人端繼續接收求助與 SOS。',
      action: '開啟電池設定',
    ) && mounted && !_familyLocked && _callId == null) {
      await _PairingPageState._familyChannel.invokeMethod<void>('familyPowerSettings');
    }
    return null;
  }

  Widget _deviceIdRow(String id, {Widget? action}) => Row(
    children: [
      Expanded(child: SelectableText(id)),
      if (CompanionPortal.supported)
        IconButton(
          tooltip: '分享裝置 ID',
          icon: const Icon(Icons.share_outlined),
          onPressed: () => _run(() async {
            await _PairingPageState._familyChannel.invokeMethod<void>('shareDeviceId', id);
            return null;
          }),
        ),
      IconButton(
        tooltip: '複製裝置 ID',
        icon: const Icon(Icons.copy),
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: id));
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已複製裝置 ID。')),
          );
        },
      ),
      if (action != null) action,
    ],
  );

  bool _validDisplayName(String name) => name.runes.length <= 24 && !name.contains(RegExp(r'[\u0000-\u001F]'));

  void _readManagement(String kind, String transaction, Map<String, dynamic> message) {
    if (!_allowsRemoteAssist || _familyLocked) return;
    if (kind == 'manage-settings-state') {
      if (transaction != _settingsRequest) return;
      _settingsRequestTimeout?.cancel();
      final status = message['status'];
      _setState(() {
        _settingsRequest = null;
        _remoteSettings = message;
        // Shown wherever family is now: the home too, if settings were closed meanwhile.
        if (status is String) {
          _status = status;
        } else if (_status == _waitingForCompanion) {
          _status = '';
        }
      });
      if (status == _remoteRestarting) _watchCompanionRestart();
      return;
    }
    if (kind == 'manage-role' && transaction == _rosterRequest && message['supervisor'] == false) {
      _remoteApprovalTimer?.cancel();
      _setState(() {
        _clearRosterRequest();
        _isSupervisor = false;
        _supervisorKnown = true;
        _familyMembersOpen = false;
        _remoteRequest = null;
        _roster = [];
      });
      return;
    }
    if (kind != 'manage-pending' &&
        (kind != 'manage-state' || transaction != _rosterRequest)) return;
    final pending = message['pending'];
    final requestId = pending is Map ? pending['requestId'] : null;
    final id = pending is Map ? pending['deviceId'] : null;
    final expiry = pending is Map ? pending['expiresAt'] : null;
    final remaining = expiry is int ? expiry - DateTime.now().millisecondsSinceEpoch : 0;
    _remoteApprovalTimer?.cancel();
    _setState(() {
      _isSupervisor = true;
      _supervisorKnown = true;
      _remoteRequest = requestId is String && id is String &&
              remaining > 0 && remaining <= (pairingRequestLifetime + _PairingPageState._approvalExtension).inMilliseconds
          ? (requestId: requestId, deviceId: id) : null;
      if (kind != 'manage-state') return;
      _clearRosterRequest();
      final members = message['members'];
      if (members is List) {
        _roster = [
          for (final item in members)
            if (item is Map && item['id'] is String && isDeviceId(item['id'] as String))
              (id: item['id'] as String, name: item['name'] is String ? item['name'] as String : ''),
        ];
      }
      _rosterOffset = message['offset'] is int ? message['offset'] as int : 0;
      _rosterTotal = message['total'] is int ? message['total'] as int : 0;
      final status = message['status'];
      if (_familyMembersOpen && status is String) _status = status;
    });
    if (_remoteRequest != null) {
      _remoteApprovalTimer = Timer(Duration(milliseconds: remaining), () {
        if (mounted) _setState(() => _remoteRequest = null);
      });
    }
  }

  Future<String?> _reviewRemote(bool accepted) async {
    final pending = _remoteRequest;
    if (pending == null) return null;
    return _sendManagement('manage-authorize', {
      'requestId': pending.requestId, 'deviceId': pending.deviceId,
      'accepted': accepted, 'alias': '',
    });
  }
}
