part of '../pairing_page.dart';

/// Remote assistance: who may help, and the link to the helper.
extension _Assist on _PairingPageState {
  Future<bool> _incomingCallAction(String method, [int? expiry]) async {
    try {
      final value = await _PairingPageState._incomingCallChannel.invokeMethod<Object?>(method, expiry);
      return !method.startsWith('notify') || value == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  void _clearWakeInvite() {
    _wakeExpiry?.cancel();
    _wakeExpiry = null;
    _wakeInvite = null;
  }

  void _discardWakeInvite() {
    if (_wakeInvite == null) return;
    _clearWakeInvite();
    if (_callId == null) unawaited(UpdateSettings.setCallActive(false));
    unawaited(_incomingCallAction('end'));
  }

  Future<void> _loadAssistPermissions() async {
    try {
      final access = await _readStartupSetting(_PairingPageState._assistAllowedKey);
      if (access == null) return;
      final saved = jsonDecode(access);
      if (saved is List) {
        _assistAllowed = saved.whereType<String>().toSet();
      } else if (saved is Map<String, dynamic>) {
        _assistAllowed = (saved['allowed'] as List?)?.whereType<String>().toSet() ?? {};
        _fullDisplayAssistAllowed = ((saved['fullDisplay'] as List?)?.whereType<String>().toSet() ?? <String>{})
            .intersection(_assistAllowed);
      }
    } catch (_) {
      // These preferences must not prevent ordinary calls.
    }
  }

  bool _canGrantAssist(Peer peer) => _hasPortal &&
      _care.members[peer.id]?.peer == peer && _care.members[peer.id]?.memberOnly != true && _assistAllowed.contains(peer.id);

  Future<String?> _setAssistAllowed(Peer peer, bool allowed, {bool fullDisplay = false}) async {
    if (allowed && await RemoteAssist.platform.invokeMethod<bool>('available') != true) {
      if (mounted && _settingsOpen && _callId == null &&
          await DevicePermissions.explain(
            context, '開啟遠端協助權限',
            '請到 Android 無障礙設定開啟「我在遠端協助」，返回後即可授權已配對的家人。',
            action: '開啟無障礙設定',
          ) && mounted && _settingsOpen && _callId == null) {
        await RemoteAssist.platform.invokeMethod<void>('settings');
      }
      return null;
    }
    if (!mounted || !_settingsOpen || _callId != null) return null;
    if (_care.members[peer.id]?.peer != peer || _care.members[peer.id]?.memberOnly == true) return null;
    final next = _assistAllowed.intersection(_care.members.keys.toSet());
    final full = _fullDisplayAssistAllowed.intersection(next);
    if (fullDisplay) {
      if (!next.contains(peer.id)) return null;
      if (allowed) {
        full.add(peer.id);
      } else {
        full.remove(peer.id);
      }
    } else if (allowed) {
      next.add(peer.id);
    } else {
      next.remove(peer.id);
      full.remove(peer.id);
    }
    await _storage.write(key: _PairingPageState._assistAllowedKey, value: jsonEncode({
      'allowed': next.toList(),
      'fullDisplay': full.toList(),
    }));
    if (mounted) _setState(() {
      _assistAllowed = next;
      _fullDisplayAssistAllowed = full;
    });
    return null;
  }

  Future<void> _sendAssistRejected(Peer peer, String callId) async {
    try {
      await _relay?.send(peer, 'assist-reject', callId);
    } catch (_) {
      // The sender will time out if it cannot receive the rejection.
    }
  }

  /// Joins the assistance relay while the invite is answered, so the session is
  /// ready the moment the companion accepts.
  void _warmAssistLink(Peer peer, String callId, {required bool family}) {
    _warmAssist?.close();
    final link = AssistWebSocket(widget.device, peer, callId, family: family);
    _warmAssist = link;
    unawaited(link.open().catchError((Object _) {
      // Accepting opens a fresh link if this one could not join.
    }));
  }

  AssistWebSocket? _takeWarmAssist(String callId) {
    final link = _warmAssist;
    _warmAssist = null;
    if (link == null || link.closed || link.call != callId) {
      link?.close();
      return null;
    }
    return link;
  }

  void _closeAssist() {
    _warmAssist?.close();
    _warmAssist = null;
    final assist = _assist;
    _assist = null;
    _assistRequested = false;
    _assistOverRelay = false;
    _assistSetupClock?.stop();
    _assistSetupClock = null;
    _assistIceServers = null;
    _assistLimit?.cancel();
    _assistLimit = null;
    if (assist != null) unawaited(assist.close().catchError((Object _) {}));
  }

  void _warmAssistIceServers() {
    _assistIceServers = _relay?.iceServers().catchError((Object _) => fallbackIceServers);
  }

  Future<void> _startAssistLink(Peer peer, String callId, {
    required bool family,
    bool trickleIce = false,
  }) async {
    if (!mounted || _callId != callId) return;
    _callTimer?.cancel();
    final timing = _callTiming;
    timing?.mark('accepted');
    if (!family) {
      try {
        final started = await RemoteAssist.platform.invokeMethod<bool>('begin', {
          'session': callId,
          'name': _familyDisplayName(peer.id),
          'fullDisplay': _fullDisplayAssistAllowed.contains(peer.id),
          'packages': [
            ..._portalShortcuts,
          ],
        });
        if (started != true || !mounted || _callId != callId) {
          if (started == true) await RemoteAssist.platform.invokeMethod<void>('end', callId);
          if (mounted && _callId == callId) {
            _setState(() => _finish('請確認平板已解鎖，且已啟用遠端協助無障礙服務。'));
            await _sendAssistRejected(peer, callId);
          }
          return;
        }
      } catch (_) {
        if (mounted && _callId == callId) _setState(() => _finish('無法開啟遠端協助。'));
        await _sendAssistRejected(peer, callId);
        return;
      }
    }
    final warming = _assistIceServers;
    final overRelay = _assistOverRelay;
    const relayFailed = '遠端協助未能連線，請再試一次。';
    var loggedConnected = false;
    final assist = RemoteAssist(
      id: callId, family: family,
      relay: overRelay ? (device: widget.device, peer: peer) : null,
      warmed: overRelay ? _takeWarmAssist(callId) : null,
      setupClock: _assistSetupClock,
      onFirstFrameDelivered: _hasPortal ? () {
        CompanionDiagnostics.instance.recordStage('assist_first_frame');
        timing?.mark('first_frame');
        if (identical(_callTiming, timing)) _finishCallTiming('connected');
      } : null,
      iceServers: warming == null ? _relay?.iceServers : () => warming,
      onChanged: () {
        if (!mounted || _callId != callId) return;
        if (_assist?.connected == true) {
          timing?.mark('connected');
          if (_assist?.image != null) {
            timing?.mark('first_frame');
            if (identical(_callTiming, timing)) _finishCallTiming('connected');
          }
          _connectionTimer?.cancel();
          if (_hasPortal && !loggedConnected) {
            loggedConnected = true;
            CompanionDiagnostics.instance.recordStage(overRelay ? 'assist_wss_ready' : 'assist_webrtc_ready');
          }
        }
        _setState(() {});
      },
      onFailure: () {
        if (_callId == callId) _endCall(overRelay
            ? '遠端協助已中斷，請再試一次。'
            : '遠端協助連線已中斷（診斷碼 A-PEER）。');
      },
    );
    assist.trickleIce = trickleIce;
    _setState(() {
      _assist = assist;
      _status = '';
    });
    _assistLimit = Timer(const Duration(minutes: 10), () => _endCall('已達遠端協助的 10 分鐘上限。'));
    _connectionTimer = Timer(const Duration(seconds: 50), () {
      _finishCallTiming('timeout');
      _endCall('遠端協助連線逾時。');
    });
    try {
      if (overRelay && !family) {
        await _relay!.send(peer, 'assist-accept', callId, data: {'assistRelay': 1});
        if (!mounted || _assist != assist) return;
      }
      await assist.prepare();
      timing?.mark('transport_ready');
      if (!mounted || _assist != assist || overRelay) return;
      if (family) {
        await _sendAssistDescription(peer, assist, 'assist-offer', assist.offer);
      } else {
        await _relay!.send(peer, 'assist-accept', callId, data: {'trickleIce': true});
      }
    } catch (_) {
      if (mounted && _assist == assist) _endCall(overRelay
          ? relayFailed : '無法建立遠端協助（診斷碼 A-OFFER）。');
    }
  }

  Future<void> _receiveAssistDescription(Peer peer, RemoteAssist assist, String sdp) async {
    try {
      if (assist.family) {
        await assist.acceptAnswer(sdp);
      } else {
        await _sendAssistDescription(peer, assist, 'assist-answer', () => assist.answer(sdp));
      }
    } catch (_) {
      if (mounted && _assist == assist) _endCall('無法建立遠端協助（診斷碼 A-ANSWER）。');
    }
  }
}
