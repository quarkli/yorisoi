part of '../pairing_page.dart';

/// Help requests from the companion and family's inbox for them.
extension _Help on _PairingPageState {
  Future<void> _requestPendingHelp() async {
    final peer = _peer;
    final relay = _relay;
    if (!_online || peer == null || relay == null) return;
    try {
      await relay.send(peer, 'family-help-sync', newToken(16));
    } catch (_) {
      // A reconnect or the companion retry will check the outbox again.
    }
  }

  List<FamilyHelpMessage> _savedHelp(Map<String, dynamic> entries, int now) {
    final messages = [
      for (final entry in entries.entries)
        if (FamilyHelpMessage.decode(entry.key, entry.value, now) case final message?) message,
    ]..sort((a, b) => b.sentAt.compareTo(a.sentAt));
    final retained = messages.take(FamilyHelpMessage.limit).toList();
    final ids = retained.map((message) => message.id).toSet();
    entries.removeWhere((id, _) => !ids.contains(id));
    return retained;
  }

  List<FamilyHelpMessage> _pendingHelp(Map<String, dynamic> entries, int now) {
    return _savedHelp(entries, now).where((message) {
      final raw = entries[message.id];
      final targets = raw is Map ? raw['recipients'] : null;
      if (targets is List && !message.expiredAt(now)) {
        targets.removeWhere((id) => !_care.members.containsKey(id));
        if (targets.isNotEmpty) return true;
      }
      entries.remove(message.id);
      return false;
    }).toList();
  }

  Future<void> _openHelpFromNotification() async {
    final peer = _peer;
    if (!_hasFamilyAndroid || !mounted || _familyLocked || _familyInBackground ||
        _callId != null || peer == null || widget.doingSetup) return;
    try {
      final id = await _PairingPageState._familyChannel.invokeMethod<String>('consumeFamilyHelpNotification');
      if (id != null && mounted && !_familyLocked && _peer == peer && _callId == null) {
        _setState(() {
          _familyHelpOpen = true;
          _settingsOpen = false;
          _familyNotesOpen = false;
          _familyMembersOpen = false;
        });
        unawaited(_markFamilyHelpRead(peer, id));
        unawaited(_refreshSosReminderPermission());
      }
    } catch (_) {
      // The inbox is still accessible directly from the family home screen.
    }
  }

  Future<void> _loadHelpInbox(Peer peer) async {
    try {
      final messages = await _helpStorage.change(_helpInboxKey(peer), (entries) =>
        _savedHelp(entries, DateTime.now().millisecondsSinceEpoch),
      );
      if (mounted && _peer == peer) {
        _setState(() => _familyInbox = messages.where((message) => !message.deleted).toList());
      }
    } catch (_) {
      // Failure to load the inbox must not block calls.
    }
  }

  Future<void> _receiveFamilyHelp(Peer peer, String id, Map<String, dynamic> data) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final message = FamilyHelpMessage.decode(id, {
      'text': data['text'],
      'sentAt': data['sentAt'],
      'emergency': data['emergency'],
      'conversation': data['conversation'],
    }, now);
    if (message == null || message.expiredAt(now)) return;
    if (!_postingFamilyHelp.add(id)) return;
    try {
      final (inbox, shouldNotify) = await _helpStorage.change(_helpInboxKey(peer), (entries) {
        _savedHelp(entries, now);
        final entry = entries.putIfAbsent(id, () => {
          ...message.toJson(), if (_hasFamilyAndroid) 'noticePending': true,
        });
        final shouldNotify = entry is Map && entry['noticePending'] == true &&
            entry['deleted'] != true && entry['unread'] != false;
        return (_savedHelp(entries, now), shouldNotify);
      });
      if (!mounted || _peer != peer || !inbox.any((item) => item.id == id)) return;
      _setState(() => _familyInbox = inbox.where((item) => !item.deleted).toList());
      if (shouldNotify && _hasFamilyAndroid) {
        final stored = inbox.firstWhere((item) => item.id == id);
        final posted = await _PairingPageState._familyChannel.invokeMethod<bool>('familyHelpNotification', {
          'id': id, 'text': stored.text, 'emergency': stored.emergency,
        });
        if (posted != true) return;
        await _helpStorage.change(_helpInboxKey(peer), (entries) {
          final entry = entries[id];
          if (entry is Map) entry.remove('noticePending');
        });
        if (!mounted || _peer != peer) return;
      }
      await _relay?.send(peer, 'family-help-saved', id);
    } catch (_) {
      // The companion retries if persistence, notification, or acknowledgement fails.
    } finally {
      _postingFamilyHelp.remove(id);
    }
  }

  /// The watchdog restarted this companion, or put the previous version back,
  /// while nobody could reach it: tell the family now that it is connected again.
  Future<void> _reportRecovery() async {
    if (!_hasPortal || _care.members.isEmpty) return;
    String? event;
    try {
      event = await CompanionPortal.channel.invokeMethod<String>('takeRecoveryNotice');
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
    final text = switch (event) {
      'restart' => '陪伴端剛才連不上伺服器，已自動重新啟動，現在恢復連線。',
      'rollback' => '陪伴端更新後無法連線，已自動改回上一版，現在恢復連線。',
      _ => null,
    };
    if (text != null) await _sendFamilyHelp(text, emergency: false);
  }

  /// How the assistant addresses the companion: the voice nickname if one is set,
  /// otherwise the companion's name the family sees, such as 李爺爺.
  String get _voiceSalutation => _voiceNickname.isNotEmpty ? _voiceNickname : _displayName.trim();

  /// 0.9.3 to 0.9.11 saved the whole 需要幫忙 conversation to send to family.
  /// Family now get only the message the companion confirms: drop any leftover.
  Future<void> _sendLeftoverVoiceDraft() async {
    try {
      await _helpStorage.change(_PairingPageState._voiceDraftKey, (entries) => entries.clear());
    } catch (_) {
      // Nothing is sent from it either way.
    }
  }

  Future<FamilyHelpResult> _sendFamilyHelp(String text, {
    required bool emergency, String? conversation, String? id,
  }) async {
    final recipients = _care.members.keys.toList();
    if (recipients.isEmpty) return FamilyHelpResult.noFamily;
    final now = DateTime.now().millisecondsSinceEpoch;
    final message = FamilyHelpMessage(id ?? newToken(16), text, now, emergency: emergency, conversation: conversation);
    try {
      final saved = await _helpStorage.change(_PairingPageState._helpOutboxKey, (entries) {
        final pending = _pendingHelp(entries, now).length;
        if (pending >= (emergency ? FamilyHelpMessage.limit : 30)) return false;
        entries[message.id] = {...message.toJson(), 'recipients': recipients};
        return true;
      });
      if (!saved) {
        CompanionDiagnostics.instance.recordStage('help_queue_failed');
        return FamilyHelpResult.unavailable;
      }
    } catch (_) {
      CompanionDiagnostics.instance.recordStage('help_queue_failed');
      return FamilyHelpResult.unavailable;
    }
    CompanionDiagnostics.instance.recordStage('help_queued');
    if (!mounted || !_online) return FamilyHelpResult.queued;
    final receipt = Completer<bool>();
    _helpReceipts[message.id] = receipt;
    unawaited(_flushHelpQueue(priority: message.id));
    try {
      final delivered = await receipt.future.timeout(const Duration(seconds: 4), onTimeout: () => false);
      if (delivered) CompanionDiagnostics.instance.recordStage('help_delivery_confirmed');
      return delivered ? FamilyHelpResult.delivered : FamilyHelpResult.queued;
    } finally {
      _helpReceipts.remove(message.id);
    }
  }

  Future<void> _acknowledgeFamilyHelp(Peer peer, String id) async {
    try {
      final accepted = await _helpStorage.change(_PairingPageState._helpOutboxKey, (entries) {
        final raw = entries[id];
        final targets = raw is Map ? raw['recipients'] : null;
        if (targets is! List || !targets.contains(peer.id)) return false;
        targets.remove(peer.id);
        if (targets.isEmpty) entries.remove(id);
        return true;
      });
      final receipt = _helpReceipts[id];
      if (accepted && receipt != null && !receipt.isCompleted) receipt.complete(true);
    } catch (_) {
      // Retrying an acknowledged request is safe because its message ID is stable.
    }
  }

  Future<void> _flushHelpQueue({String? priority, Peer? only}) async {
    final relay = _relay;
    if (!mounted || !_online || relay == null) return;
    if (_sendingHelpQueue) {
      if (priority != null) _pendingHelpPriority = priority;
      return;
    }
    _sendingHelpQueue = true;
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      final batch = await _helpStorage.change(_PairingPageState._helpOutboxKey, (entries) {
        final messages = _pendingHelp(entries, now);
        return <(FamilyHelpMessage, String)>[
          for (final message in messages)
            for (final id in (entries[message.id]['recipients'] as List).whereType<String>())
              if (only == null || only.id == id) (message, id),
        ];
      });
      _helpAttempts.removeWhere((_, attemptedAt) => now - attemptedAt > FamilyHelpMessage.lifetime.inMilliseconds);
      batch.sort((a, b) {
        if (a.$1.emergency != b.$1.emergency) return a.$1.emergency ? -1 : 1;
        if (a.$1.id == priority && b.$1.id != priority) return -1;
        if (b.$1.id == priority && a.$1.id != priority) return 1;
        return (_helpAttempts[(a.$1.id, a.$2)] ?? 0)
            .compareTo(_helpAttempts[(b.$1.id, b.$2)] ?? 0);
      });
      var sent = 0;
      for (final (message, id) in batch) {
        if (!mounted || !_online || _relay != relay) break;
        final peer = _care.members[id]?.peer;
        if (peer == null) continue;
        final key = (message.id, id);
        if (now - (_helpAttempts[key] ?? 0) < 8000) continue;
        _helpAttempts[key] = now;
        await relay.send(peer, 'family-help-request', message.id,
          data: {
            'text': message.text, 'sentAt': message.sentAt, if (message.emergency) 'emergency': true,
            if (message.conversation != null) 'conversation': message.conversation!,
          },
        );
        if (!message.emergency && ++sent >= 6) break;
      }
    } catch (_) {
      // Keep the durable queue for the next reconnect or retry.
    } finally {
      _sendingHelpQueue = false;
      final next = _pendingHelpPriority;
      _pendingHelpPriority = null;
      if (next != null) unawaited(_flushHelpQueue(priority: next));
    }
  }

  Future<void> _markFamilyHelpRead(Peer peer, String id) async {
    try {
      await _helpStorage.change(_helpInboxKey(peer), (entries) {
        final raw = entries[id];
        if (raw is Map) {
          raw['unread'] = false;
          raw.remove('noticePending');
        }
      });
      _dismissFamilyHelpNotification(id);
      await _loadHelpInbox(peer);
    } catch (_) {
      // Keep the unread badge if the local write fails.
    }
  }

  Future<bool> _deleteHelpRecords(Peer peer, Set<String> ids) async {
    try {
      await _helpStorage.change(_helpInboxKey(peer), (entries) {
        for (final id in ids) {
          final raw = entries[id];
          if (raw is Map) {
            raw['deleted'] = true;
            raw['unread'] = false;
            raw.remove('noticePending');
            raw.remove('text');
          }
        }
      });
      ids.forEach(_dismissFamilyHelpNotification);
      await _loadHelpInbox(peer);
      return true;
    } catch (_) {
      return false;
    }
  }

  void _dismissFamilyHelpNotification(String id) {
    if (_hasFamilyAndroid) {
      unawaited(_PairingPageState._familyChannel.invokeMethod<void>('dismissFamilyHelpNotification', id)
          .catchError((Object _) {}));
    }
  }

  void _openHelpInbox(Peer peer) {
    _setState(() => _familyHelpOpen = true);
    if (_hasFamilyAndroid) unawaited(_refreshSosReminderPermission());
    unawaited(_requestPendingHelp());
    unawaited(_loadHelpInbox(peer));
  }

  Future<void> _refreshSosReminderPermission() async {
    try {
      final allowed = await _PairingPageState._familyChannel.invokeMethod<bool>('canScheduleSosReminder');
      if (mounted) _setState(() => _needsSosReminderPermission = allowed == false);
    } catch (_) {
      // The SOS inbox remains available if Android cannot query alarm settings.
    }
  }

  Future<void> _allowSosReminder() async {
    try {
      await _PairingPageState._familyChannel.invokeMethod<void>('allowSosReminder');
    } catch (_) {
      // Inexact Android alarms still provide a fallback reminder.
    }
  }

  Widget _familyHelpButton(Peer peer) {
    final unread = _familyInbox.where((message) => message.unread).length;
    return _familyMessageButton(
      icon: Badge(
        isLabelVisible: unread > 0,
        backgroundColor: _PairingPageState._helpNoticeColor,
        child: const Icon(Icons.notifications_active_outlined, size: 48),
      ),
      label: '求助訊息',
      count: unread > 0 ? '（$unread 則未讀）' : '（${_familyInbox.length} 則）',
      onPressed: _busy ? null : () => _openHelpInbox(peer),
    );
  }
}
