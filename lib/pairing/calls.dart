part of '../pairing_page.dart';

/// Video calls: placing, answering, signalling and ending them.
extension _Calls on _PairingPageState {
  Future<void> _disposeVideo(VideoCall video, {Future<void>? afterViewDetached}) async {
    try {
      await video.close(afterViewDetached: afterViewDetached);
    } catch (error) {
      debugPrint('Unable to release a video call resource: ${error.runtimeType}');
    }
  }

  void _finishCallTiming(String outcome) {
    _callTimingDeadline?.cancel();
    _callTimingDeadline = null;
    final timing = _callTiming;
    _callTiming = null;
    if (timing != null) unawaited(_relay?.sendSessionTiming(timing.finish(outcome)));
  }

  void _finish([String status = '', Future<void>? endSignal]) {
    _finishCallTiming(status.isEmpty ? 'ended' : 'failed');
    final endedCallId = _callId;
    final endedPeer = _callPeer;
    if (_hasPortal && endedCallId != null) {
      CompanionDiagnostics.instance.recordStage(_assistRequested ? 'assist_ended' : 'call_ended');
      if (status.isNotEmpty) {
        CompanionDiagnostics.instance.record(_assistRequested ? 'assist_error' : 'call_error');
      }
    }
    _callTimer?.cancel();
    _connectionTimer?.cancel();
    _volumeTimer?.cancel();
    if (_assistRequested) {
      _settingsOpen = false;
      _showQr = false;
    }
    _closeAssist();
    _volumeRequest = null;
    _companionVolume = 100;
    final video = _video;
    _video = null;
    _setCallPip(false);
    if (video != null) {
      final afterViewDetached = WidgetsBinding.instance.endOfFrame
          .timeout(const Duration(milliseconds: 750), onTimeout: () {});
      final release = _disposeVideo(video, afterViewDetached: afterViewDetached);
      _videoRelease = release;
      unawaited(release.whenComplete(() {
        if (_videoRelease != release) return;
        _videoRelease = null;
        if (_callId == null) {
          unawaited(UpdateSettings.setCallActive(false));
          if (_hasFamilyAndroid) {
            unawaited(_PairingPageState._familyChannel.invokeMethod<void>('dismissCallPip').catchError((Object _) {}));
          }
        }
        if (mounted) _setState(() {});
      }));
    }
    _callId = null;
    if (_familyInBackground && widget.role == 'family') _lockFamily();
    if (_hasPortal) unawaited(_incomingCallAction('end'));
    _callPeer = null;
    _messageId = null;
    _countdown = 0;
    _status = status;
    if (endedCallId != null && endedPeer != null && _online) {
      if (widget.role == 'family' && _peer == endedPeer && !_usingRelayStatus) {
        _postCallUsageId = endedCallId;
      }
      unawaited(_refreshUsageAfterCall(endedPeer, endedCallId, endSignal));
    }
  }

  /// Remote assistance runs over the relay's WSS link only.
  Future<String?> _chooseAssistTransport(Peer peer) async {
    if (_relay?.assistRelayAvailable != true) return '遠端協助服務暫時無法使用，請稍後再試。';
    return _call(peer, assist: true, overRelay: true);
  }

  Future<String?> _call(Peer peer, {bool assist = false, bool overRelay = false}) async {
    if (!_online || _companionOffline) return '陪伴端目前未連線。';
    if (_videoRelease != null) return '正在釋放上一次通話的設備，請稍候。';
    if (_callId != null || _companionCallBusy) return '陪伴端通話或遠端協助中。';
    if (_familyLocked || (assist && !_allowsRemoteAssist)) return '此裝置目前無法發起此操作。';
    if (!assist && !await _guideVideoPermissions()) return null;
    if (!mounted || _familyLocked || !_online || _companionOffline ||
        _callId != null || _videoRelease != null || _companionCallBusy || _peer != peer) return null;
    final callId = newToken(16);
    _usageRequest = null;
    _postCallUsageId = null;
    _callId = callId;
    _callPeer = peer;
    _assistRequested = assist;
    _assistOverRelay = assist && overRelay && _relay?.assistRelayAvailable == true;
    final timing = SessionTiming(callId, assist ? 'assist' : 'video', _assistOverRelay ? 'wss' : 'webrtc');
    _callTiming = timing;
    if (assist) {
      _assistSetupClock = Stopwatch()..start();
      if (!_assistOverRelay) _warmAssistIceServers();
    }
    _status = '';
    try {
      _messageId = await _relay!.send(peer, assist ? 'assist-invite' : 'video-invite', callId,
        data: {if (_assistOverRelay) 'assistRelay': 1});
      timing.mark('invite_sent');
      if (!mounted || _callId != callId) return null;
      if (_assistOverRelay) _warmAssistLink(peer, callId, family: true);
      _callTimer = Timer(const Duration(seconds: 20), () {
        if (mounted && _callId == callId) {
          _finishCallTiming('timeout');
          _setState(() => _finish(assist ? '遠端協助未接通。' : '對方未接通。'));
        }
      });
      return null;
    } catch (_) {
      _finish('無法送出來電，請確認連線。');
      return _status;
    }
  }

  Future<void> _onFrame(Map<String, dynamic> frame) async {
    if (!mounted) return;
    if (frame['type'] == 'device-status' && widget.role == 'family') {
      await _receiveRelayUsage(frame);
      return;
    }
    final messageId = frame['messageId'];
    if (frame['type'] == 'delivery-pending' || frame['type'] == 'delivered') {
      // The relay keeps an unconfirmed invite and resends it once the companion is back.
      if (messageId is String && messageId == _messageId && _callId != null && _countdown == 0 &&
          _video == null && _assist == null) {
        _setState(() => _status = frame['type'] == 'delivered'
            ? (_status == _PairingPageState._retryingInvite ? '' : _status) : _PairingPageState._retryingInvite);
      }
      return;
    }
    if (frame['type'] == 'delivery') {
      if (messageId is String && messageId == _messageId && frame['sent'] == false &&
          frame['queued'] == true && _callId != null) {
        _setState(() => _status = _PairingPageState._retryingInvite);
      } else if (messageId is String && messageId == _messageId && frame['sent'] == false) {
        _setState(() {
          if (_callPeer == _peer && !_usingRelayStatus) {
            _clearUsageSnapshot();
            _companionOffline = true;
          }
          _finish('對方目前未連線。');
        });
      }
      if (messageId == _pairingMessageId && frame['sent'] == false) {
        _setState(() => _clearPairing('陪伴端目前未連線。請開啟陪伴端 App 後再試。'));
      }
      if (messageId is String && messageId == _invitationMessageId && frame['sent'] == false) {
        _clearSentInvitation();
        await _reportInvitation('家人裝置目前未連線。請讓家人開啟 App 後再邀請。');
      }
      if (messageId == _pairingReplyMessageId) {
        _pairingReplyMessageId = null;
        if (frame['sent'] == false) {
          _setState(() => _status = '家人端未收到回覆。請讓家人端重新送出請求。');
        }
      }
      return;
    }
    final expiry = frame['expiresAt'];
    if (messageId is! String || expiry is! int) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _seen.removeWhere((_, expiry) => expiry <= now);
    if (_seen.containsKey(messageId) || expiry > now + 60000) return;
    final pairing = await _relay!.openPairing(frame);
    if (!mounted) return;
    if (pairing != null) {
      _seen[messageId] = expiry;
      await _onPairing(pairing);
      return;
    }
    final from = frame['from'];
    final family = widget.role == 'family';
    final peer = family ? _peer : _care.members[from]?.peer;
    if (peer == null) return;
    final message = await _relay!.open(peer, frame);
    if (!mounted || message == null ||
        (family ? _peer != peer : _care.members[from]?.peer != peer)) return;
    final callId = message['callId'];
    if (callId is! String) return;
    _seen[messageId] = expiry;
    final kind = message['kind'];
    // An authenticated message from the paired companion confirms it is reachable.
    if (family && !_usingRelayStatus) {
      _usageDeliveryFailures = 0;
      if (_companionOffline) _setState(() => _companionOffline = false);
    }
    if (kind == 'family-help-request' && family) {
      await _receiveFamilyHelp(peer, callId, message);
      return;
    }
    if (kind == 'family-help-saved' && !family) {
      await _acknowledgeFamilyHelp(peer, callId);
      return;
    }
    if (kind == 'family-help-sync' && !family) {
      unawaited(_flushHelpQueue(only: peer));
      return;
    }
    if (kind == 'companion-usage-query' && !family) {
      unawaited(_reportUsage(peer, callId));
      return;
    }
    if (kind == 'companion-usage-status' && family) {
      if (!_usingRelayStatus) _receiveUsageStatus(callId, message);
      return;
    }
    if (kind == 'companion-usage-history-query' && !family) {
      unawaited(_reportUsageHistory(peer, callId, message));
      return;
    }
    if (kind == 'companion-usage-history' && family) {
      final pending = _usageHistoryRequests[callId];
      if (pending != null && !pending.isCompleted) pending.complete(message);
      return;
    }
    if (kind == 'device-display-name') {
      await _receiveProfile(peer, message);
      return;
    }
    if (_hasPortal && kind == 'companion-note-entry') {
      final id = message['id'];
      final value = message['note'];
      if (id is String && _PairingPageState._noteIdPattern.hasMatch(id) && message.containsKey('note')) {
        await _receiveFamilyNote(peer, callId, id, value == null ? '' : value);
      }
      return;
    }
    if ((kind == 'companion-note' || kind == 'companion-note-dated') && _hasPortal) {
      await _receiveFamilyNote(peer, callId, _PairingPageState._legacyNoteId,
          kind == 'companion-note' ? message['text'] : message['note']);
      return;
    }
    if (kind == 'companion-note-saved' && family) {
      final delivery = _noticeDelivery;
      if (delivery != null && delivery.request == callId && !delivery.saved.isCompleted) {
        delivery.saved.complete(message['ok'] == true);
      }
      return;
    }
    if (kind is String && kind.startsWith('manage-')) {
      await _onManagement(peer, kind, callId, message);
      return;
    }
    if (!family && (kind == 'video-invite' || kind == 'assist-invite') && _callId == null) {
      final assist = kind == 'assist-invite';
      if (_videoRelease != null) {
        await _relay!.send(peer, assist ? 'assist-reject' : 'video-reject', callId);
        return;
      }
      if (_hasPortal) CompanionDiagnostics.instance.recordStage(
        assist ? 'assist_invite_received' : 'call_invite_received',
      );
      final overRelay = assist && message['assistRelay'] == 1 && _relay?.assistRelayAvailable == true;
      if (assist && !_canGrantAssist(peer)) {
        await _relay!.send(peer, 'assist-reject', callId);
        return;
      }
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _clearWakeInvite();
        _showIncomingCall(peer, callId, assist: assist, overRelay: overRelay);
      } else if (_hasPortal && _wakeInvite == null) {
        // The sender stops waiting after 20 seconds. Reserve five seconds
        // for the visible countdown within the 25-second envelope lifetime.
        final wakeUntil = expiry - 10000;
        final remaining = wakeUntil - DateTime.now().millisecondsSinceEpoch;
        if (remaining <= 0) return;
        final invite = (peer: peer, id: callId, wakeUntil: wakeUntil, assist: assist, overRelay: overRelay);
        _wakeInvite = invite;
        unawaited(UpdateSettings.setCallActive(true));
        _wakeExpiry = Timer(Duration(milliseconds: remaining), _discardWakeInvite);
        final shown = await _incomingCallAction(assist ? 'notifyAssist' : 'notify', wakeUntil);
        if (!shown && _wakeInvite == invite) _discardWakeInvite();
      }
      return;
    }
    if (!family && (kind == 'video-end' || kind == 'assist-end') &&
        _wakeInvite?.id == callId && _wakeInvite?.peer == peer) {
      _discardWakeInvite();
      return;
    }
    if (callId != _callId || _callPeer?.id != peer.id) return;
    if (_assistRequested) {
      if (kind == 'assist-end' || (family && kind == 'assist-reject')) {
        final status = kind == 'assist-reject' ? '對方未允許或無法接入遠端協助。'
            : family && _assistOverRelay && _assist?.image == null
              ? '遠端協助已結束，請再試一次。'
              : '';
        _setState(() => _finish(status));
      } else if (family && kind == 'assist-accept' && _assist == null) {
        _assistOverRelay = _assistOverRelay && message['assistRelay'] == 1;
        _callTiming?.transport = _assistOverRelay ? 'wss' : 'webrtc';
        unawaited(_startAssistLink(peer, callId, family: true, trickleIce: message['trickleIce'] == true));
      } else if (_assistOverRelay) {
        return;
      } else if (kind == 'assist-ice') {
        final assist = _assist;
        final batch = message['candidates'];
        if (assist != null && batch is List && batch.length <= 6) {
          await _addCallCandidates(batch, assist.addRemoteIce);
        }
      } else if (kind == (family ? 'assist-answer' : 'assist-offer')) {
        final assist = _assist;
        if (assist != null) {
          try {
            final sdp = assist.parts.add(message);
            if (sdp != null) {
              if (!family) assist.trickleIce = message['trickleIce'] == true;
              unawaited(_receiveAssistDescription(peer, assist, sdp));
            }
          } catch (_) {
            _endCall('遠端協助連線資料不完整。');
          }
        }
      }
      return;
    }
    if (kind == 'video-end' || (family && kind == 'video-reject')) {
      _setState(() => _finish(kind == 'video-end' ? '' : '陪伴端已拒絕來電。'));
      return;
    }
    if (family && kind == 'video-accept' && _video == null) {
      _callTiming?.mark('accepted');
      final video = _openVideo();
      video.trickleIce = message['trickleIce'] == true;
      unawaited(_createOffer(peer, callId, video));
      return;
    }
    final video = _video;
    if (video == null) return;
    if (kind == 'video-ice') {
      final batch = message['candidates'];
      if (batch is List && batch.length <= 2) {
        if (batch.any((candidate) => candidate is Map && '${candidate['candidate']}'.contains(' typ relay'))) {
          _callTiming?.mark('remote_relay');
        }
        await _addCallCandidates(batch, video.addRemoteIce);
      }
      return;
    }
    if (kind == 'video-volume' && !family) {
      await _applyVolume(peer, callId, video, message);
      return;
    }
    if (kind == 'video-volume-result' && family) {
      _receiveVolumeResult(message);
      return;
    }
    if (family ? kind != 'video-answer' : kind != 'video-offer') return;
    try {
      final sdp = video.descriptionParts.add(message);
      if (sdp != null) {
        if (!family) video.trickleIce = message['trickleIce'] == true;
        _callTiming?.mark('description_received');
        unawaited(_receiveDescription(peer, callId, video, sdp));
      }
    } catch (_) {
      _endCall('通話連線資料不完整。請再試一次。');
    }
  }

  Future<void> _addCallCandidates(List<dynamic> batch,
      Future<void> Function(Map<String, dynamic>) receive) async {
    for (final candidate in batch.whereType<Map<String, dynamic>>()) {
      try {
        await receive(candidate);
      } catch (_) {
        // A rejected candidate does not invalidate the other paths.
      }
    }
  }

  VideoCall _openVideo() {
    _callTimer?.cancel();
    var loggedConnected = false;
    var hasFirstFrame = false;
    final timing = _callTiming;
    late final VideoCall video;
    video = VideoCall(
      backgroundPreference: _backgroundBlur,
      iceServers: _relay?.iceServers,
      onPrepared: () => timing?.mark('media_ready'),
      onRemoteFirstFrame: () {
        hasFirstFrame = true;
        timing?.mark('first_frame');
        if (video.connected && identical(_callTiming, timing)) _finishCallTiming('connected');
      },
      onReleaseStage: _hasPortal ? CompanionDiagnostics.instance.recordStage : null,
      onReleaseDetail: _hasFamilyAndroid ? (stage) {
        unawaited(_PairingPageState._familyChannel.invokeMethod<void>('callReleaseStage', stage).catchError((Object _) {}));
      } : null,
      onChanged: () {
        if (!mounted || _video != video) return;
        if (video.connected) {
          if (timing != null && timing.path == null && !loggedConnected) {
            unawaited(video.selectedPath().then((route) => timing.path ??= route));
          }
          timing?.mark('connected');
          if (timing != null && identical(_callTiming, timing)) {
            if (hasFirstFrame) {
              _finishCallTiming('connected');
            } else {
              // A caller can keep the camera off for the entire session.
              _callTimingDeadline ??= Timer(const Duration(seconds: 12), () {
                if (identical(_callTiming, timing)) _finishCallTiming('connected');
              });
            }
          }
          if (_hasPortal && !loggedConnected) {
            loggedConnected = true;
            CompanionDiagnostics.instance.recordStage('call_media_connected');
          }
          _connectionTimer?.cancel();
          _setCallPip(true);
        }
        _setState(() {});
      },
      onFailure: () {
        if (_video == video) _endCall('媒體連線已中斷。請確認兩端的網路後再試。');
      },
    );
    _setState(() {
      _video = video;
      _countdown = 0;
    });
    _connectionTimer = Timer(const Duration(seconds: 65), () {
      if (_video == video) {
        _finishCallTiming('timeout');
        _endCall('連線逾時。請確認兩端的權限與網路後再試。');
      }
    });
    return video;
  }

  Future<void> _saveBackgroundBlur(BackgroundBlurPreference preference) async {
    await _storage.write(key: _PairingPageState._backgroundBlurKey, value: jsonEncode({
      'enabled': preference.enabled, 'level': preference.level,
    }));
    if (mounted) _setState(() => _backgroundBlur = preference);
  }

  void _playCountdownTone() {
    if (_hasPortal) {
      unawaited(_incomingCallAction('playCountdownTone'));
    } else {
      unawaited(SystemSound.play(SystemSoundType.alert));
    }
  }

  void _showIncomingCall(Peer peer, String callId, {
    bool fromBackground = false, bool assist = false, bool overRelay = false,
  }) {
    if (assist && fromBackground) {
      unawaited(CompanionPortal.channel.invokeMethod<void>('assistDismissSwipe').catchError((Object _) {}));
    }
    Navigator.of(context).popUntil((route) => route is! PopupRoute);
    unawaited(_incomingCallAction('dismissNotification'));
    if (fromBackground) unawaited(_incomingCallAction('wakeCountdown'));
    _setState(() {
      _settingsOpen = false;
      _voiceAssistantMode = null;
      _photoPuzzleOpen = false;
      _showQr = false;
      _callId = callId;
      _callPeer = peer;
      _assistRequested = assist;
      _assistOverRelay = overRelay;
      _callTiming = SessionTiming(callId, assist ? 'assist' : 'video', overRelay ? 'wss' : 'webrtc');
      _countdown = 5;
      _status = '';
    });
    if (assist && !overRelay) _warmAssistIceServers();
    if (assist && overRelay) _warmAssistLink(peer, callId, family: false);
    _playCountdownTone();
    // An invite brings 我在 to the front from another app; that can take a moment,
    // so the countdown waits for it and only gives up if it stays in the background.
    var away = 0;
    _callTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _callId != callId) {
        timer.cancel();
        return;
      }
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        if (++away >= 4) _endCall();
        return;
      }
      away = 0;
      if (_countdown <= 1) {
        unawaited(_reply(peer, true));
      } else {
        _setState(() => _countdown--);
      }
    });
  }

  Future<void> _reply(Peer peer, bool accepted) async {
    final callId = _callId;
    if (callId == null || _countdown == 0) return;
    _callTimer?.cancel();
    if (_assistRequested) {
      unawaited(_incomingCallAction('stopCountdownTone'));
      _setState(() => _countdown = 0);
      if (accepted && _canGrantAssist(peer)) {
        await _startAssistLink(peer, callId, family: false);
      } else {
        _setState(() => _finish());
        await _sendAssistRejected(peer, callId);
      }
      return;
    }
    String? permissionError;
    if (accepted && _hasPortal) {
      final missing = await DevicePermissions.missing(DevicePermissions.video);
      if (!mounted || _callId != callId || _countdown == 0) return;
      if (missing?.isNotEmpty == true) {
        permissionError = '接聽視訊前，請開啟攝影機和麥克風權限。';
        accepted = false;
        unawaited(_refreshDevicePermissions());
      }
    }
    if (accepted) {
      _callTiming?.mark('accepted');
      _setState(() => _countdown = 0);
      if (_hasPortal) {
        unawaited(_incomingCallAction('stopCountdownTone'));
        unawaited(_incomingCallAction('pauseMediaForAcceptedCall'));
      }
      final video = _openVideo(); unawaited(video.prepare().catchError((Object _) {}));
    } else {
      _setState(() => _finish(permissionError ?? ''));
    }
    try {
      await _relay!.send(peer, accepted ? 'video-accept' : 'video-reject', callId,
        data: {if (accepted) 'trickleIce': true});
    } catch (_) {
      if (mounted && (accepted ? _callId == callId : _callId == null)) {
        _setState(() => _finish('無法送出來電回覆。'));
      }
    }
  }

  Future<void> _createOffer(Peer peer, String callId, VideoCall video) async {
    try {
      await video.prepare();
      await _sendVideoDescription(peer, callId, video, 'video-offer', video.offer);
    } catch (_) {
      if (_video == video) _endCall('無法建立通話（診斷碼 V-OFFER）。請確認權限與網路。');
    }
  }

  Future<void> _receiveDescription(Peer peer, String callId, VideoCall video, String sdp) async {
    try {
      if (widget.role == 'family') {
        await video.acceptAnswer(sdp);
      } else {
        await video.prepare();
        await _sendVideoDescription(peer, callId, video, 'video-answer', () => video.answer(sdp));
      }
    } catch (_) {
      if (_video == video) _endCall('無法建立通話（診斷碼 V-ANSWER）。請確認權限與網路。');
    }
  }

  Future<void> _sendVideoDescription(Peer peer, String callId, VideoCall video,
      String kind, Future<String> Function() create) async {
    final timing = _callTiming;
    await _sendMediaDescription(
      peer, callId, kind, create,
      canSend: () => mounted && _video == video && _callId == callId,
      trickleIce: video.trickleIce,
      iceKind: 'video-ice',
      onLocalIce: (handler) => video.onLocalIce = handler,
      onCandidate: (candidate) {
        if ('${candidate['candidate']}'.contains(' typ relay')) timing?.mark('local_relay');
      },
    );
    timing?.mark('description_sent');
  }

  Future<void> _sendAssistDescription(Peer peer, RemoteAssist assist, String kind,
      Future<String> Function() create) async {
    await _sendMediaDescription(
      peer, assist.id, kind, create,
      canSend: () => mounted && _assist == assist && _callId == assist.id,
      trickleIce: assist.trickleIce,
      iceKind: 'assist-ice',
      onLocalIce: (handler) => assist.onLocalIce = handler,
      maxCandidates: 6,
    );
  }

  Future<void> _sendMediaDescription(Peer peer, String callId, String kind,
      Future<String> Function() create, {
    required bool Function() canSend,
    required bool trickleIce,
    required String iceKind,
    required void Function(void Function(Map<String, dynamic>)) onLocalIce,
    void Function(Map<String, dynamic> candidate)? onCandidate,
    int maxCandidates = 2,
  }) async {
    final pending = <Map<String, dynamic>>[];
    var descriptionSent = false;
    var sending = false;
    Future<void> flush() async {
      if (!descriptionSent || sending) return;
      sending = true;
      try {
        while (canSend() && pending.isNotEmpty) {
          // Most calls between two homes connect through the TURN relay: send those first.
          prioritizeCallIce(pending);
          final batch = takeCallIceBatch(pending, maxCandidates: maxCandidates);
          await _relay!.send(peer, iceKind, callId, data: {'candidates': batch});
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      } catch (_) {
        if (canSend()) _endCall('無法傳送連線資料。');
      } finally {
        sending = false;
      }
    }
    if (trickleIce) {
      onLocalIce((candidate) {
        if (!canSend()) return;
        onCandidate?.call(candidate);
        if (pending.length < 64) pending.add(candidate);
        unawaited(flush());
      });
    }
    await _sendDescription(peer, callId, kind, await create(), trickleIce: trickleIce);
    descriptionSent = true;
    unawaited(flush());
  }

  Future<void> _sendDescription(Peer peer, String callId, String kind, String sdp,
      {bool trickleIce = false}) async {
    for (final part in splitCallDescription(sdp)) {
      if (!mounted || _callId != callId) return;
      final delivered = await _relay!.sendConfirmed(peer, kind, callId,
        data: {...part, if (trickleIce) 'trickleIce': true});
      if (!delivered) throw StateError('SDP part was not delivered');
    }
  }

  Future<void> _chooseCompanionVolume(VideoCall video) async {
    var selected = _companionVolume;
    final percent = await showDialog<int>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('陪伴端播放音量'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('$selected%'),
              Slider(
                value: selected.toDouble(),
                min: callVolumes.first.toDouble(),
                max: callVolumes.last.toDouble(),
                divisions: callVolumes.length - 1,
                label: '$selected%',
                onChanged: (value) => setDialogState(() => selected = value.round()),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, selected),
              child: const Text('套用'),
            ),
          ],
        ),
      ),
    );
    final callId = _callId;
    final peer = _callPeer;
    if (!mounted || _video != video || !video.connected || _volumeRequest != null ||
        percent == null || callId == null || peer == null) return;
    final request = newToken(16);
    _setState(() => _volumeRequest = request);
    _volumeTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _volumeRequest == request) _volumeFailed();
    });
    try {
      await _relay!.send(peer, 'video-volume', callId, data: {
        'volumeRequest': request, 'percent': percent,
      });
    } catch (_) {
      if (mounted && _volumeRequest == request) _volumeFailed();
    }
  }

  Future<void> _applyVolume(Peer peer, String callId, VideoCall video, Map<String, dynamic> message) async {
    final request = message['volumeRequest'];
    final percent = message['percent'];
    if (request is! String || request.length != 22 || percent is! int ||
        !callVolumes.contains(percent)) return;
    var applied = false;
    try {
      applied = await video.setPlaybackVolume(percent);
    } catch (_) {
      // Report that playback gain could not be changed.
    }
    if (!mounted || _video != video) return;
    try {
      await _relay!.send(peer, 'video-volume-result', callId, data: {
        'volumeRequest': request, 'applied': applied, 'percent': video.playbackVolume,
      });
    } catch (_) {
      // The family side will time out without a response.
    }
  }

  void _receiveVolumeResult(Map<String, dynamic> message) {
    final percent = message['percent'];
    if (_volumeRequest == null || message['volumeRequest'] != _volumeRequest ||
        percent is! int || !callVolumes.contains(percent)) return;
    if (message['applied'] != true) {
      _volumeFailed();
      return;
    }
    _volumeTimer?.cancel();
    _setState(() {
      _volumeRequest = null;
      _companionVolume = percent;
    });
  }

  void _volumeFailed() {
    _volumeTimer?.cancel();
    _setState(() => _volumeRequest = null);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('陪伴端未確認音量調整。請確認兩端版本後再試。')),
    );
  }

  void _endCall([String status = '']) {
    final callId = _callId;
    final peer = _callPeer;
    final relay = _relay;
    if (!mounted || callId == null) return;
    final endKind = _assistRequested ? 'assist-end' : 'video-end';
    final endSignal = peer != null && relay != null
        ? _notifyCallEnded(relay, peer, callId, endKind)
        : null;
    _setState(() => _finish(status, endSignal));
  }

  Future<void> _notifyCallEnded(LiveRelay relay, Peer peer, String callId, String kind) async {
    try {
      final delivered = await relay.sendConfirmed(peer, kind, callId);
      if (!delivered && _hasPortal) CompanionDiagnostics.instance.recordStage('call_end_not_delivered');
    } catch (_) {
      // Capture and playback are already closed locally.
    }
  }
}
