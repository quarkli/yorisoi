part of '../pairing_page.dart';

/// Notes family leave on the companion home screen.
extension _Notes on _PairingPageState {
  Map<String, HomeNote> _decodeIncomingNotes(Object? value) {
    final legacy = HomeNote.decode(value);
    if (legacy != null) return {_PairingPageState._legacyNoteId: legacy};
    if (value is! Map) return {};
    return {
      for (final entry in value.entries)
        if (entry.key is String && _PairingPageState._noteIdPattern.hasMatch(entry.key as String))
          if (HomeNote.decode(entry.value) case final note?) entry.key as String: note,
    };
  }

  Future<void> _writeNotes(Future<void> Function() write) {
    final result = _noteWrites.then((_) => write());
    _noteWrites = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Iterable<HomeNote> get _allHomeNotes sync* {
    for (final notes in _familyNotes.values) {
      yield* notes.values;
    }
    for (final entry in _outgoingNotes.values) {
      if (entry.sent != null) yield entry.sent!;
      if (entry.pending != null) yield entry.pending!;
    }
  }

  void _scheduleNoteRefresh() {
    _noteBoundary?.cancel();
    final now = DateTime.now();
    DateTime? next;
    var expired = false;
    for (final note in _allHomeNotes) {
      expired |= note.expiredAt(now);
      for (final date in [note.start, note.end].whereType<DateTime>()) {
        if (date.isAfter(now) && (next == null || date.isBefore(next))) next = date;
      }
    }
    if (next != null) {
      _noteBoundary = Timer(next.difference(now), () {
        if (!mounted) return;
        _setState(() {});
        _scheduleNoteRefresh();
      });
    }
    if (expired) unawaited(_clearExpiredNotes());
  }

  Future<void> _clearExpiredNotes() async {
    try {
      await _writeNotes(() async {
        if (!mounted) return;
        final now = DateTime.now();
        if (_hasPortal) {
          final kept = <String, Map<String, HomeNote>>{};
          for (final author in _familyNotes.entries) {
            final notes = Map<String, HomeNote>.of(author.value)
              ..removeWhere((_, note) => note.expiredAt(now));
            if (notes.isNotEmpty) kept[author.key] = notes;
          }
          if (kept.values.fold(0, (n, notes) => n + notes.length) !=
              _familyNotes.values.fold(0, (n, notes) => n + notes.length)) {
            await _saveIncomingNotes(kept);
          }
        } else if (_peer case final peer?) {
          final kept = <String, ({HomeNote? sent, HomeNote? pending})>{};
          var changed = false;
          for (final entry in _outgoingNotes.entries) {
            final old = entry.value;
            final sentExpired = old.sent?.expiredAt(now) == true;
            final sent = sentExpired ? null : old.sent;
            final pendingExpired = old.pending?.expiredAt(now) == true ||
                (sentExpired && old.pending?.text.isEmpty == true);
            final pending = pendingExpired ? null : old.pending;
            changed |= sentExpired || pendingExpired;
            if (sent != null || pending != null) kept[entry.key] = (sent: sent, pending: pending);
          }
          if (changed) await _saveOutgoingNotes(peer, kept);
        }
      });
    } catch (_) {
      // Overdue notes remain hidden. Try storing the cleanup again on resume.
    }
  }

  Future<void> _saveIncomingNotes(Map<String, Map<String, HomeNote>> notes) async {
    await _storage.write(key: _PairingPageState._noticeKey, value: jsonEncode({
      for (final author in notes.entries)
        author.key: {for (final entry in author.value.entries) entry.key: entry.value.toJson()},
    }));
    if (mounted) {
      _setState(() => _familyNotes = notes);
      _scheduleNoteRefresh();
    }
  }

  Future<void> _receiveFamilyNote(Peer peer, String request, String id, Object? value) async {
    final note = HomeNote.decode(value);
    if (note == null || utf8.encode(note.text).length > 1500) return;
    var saved = false;
    try {
      await _writeNotes(() async {
        if (!mounted || _care.members[peer.id]?.peer != peer) return;
        final notes = Map<String, Map<String, HomeNote>>.of(_familyNotes)
          ..removeWhere((author, _) => !_care.members.containsKey(author));
        final authored = Map<String, HomeNote>.of(notes[peer.id] ?? {});
        if (note.text.isEmpty || note.expiredAt(DateTime.now())) {
          authored.remove(id);
        } else {
          authored[id] = note;
        }
        if (authored.isEmpty) {
          notes.remove(peer.id);
        } else {
          notes[peer.id] = authored;
        }
        await _saveIncomingNotes(notes);
        saved = true;
      });
    } catch (_) {
      // Acknowledge only after writing the note.
    }
    try {
      await _relay?.send(peer, 'companion-note-saved', request, data: {'ok': saved});
    } catch (_) {
      // The sender can retry after reconnecting.
    }
  }

  Future<void> _loadFamilyHomeNote(Peer? peer) async {
    final notes = <String, ({HomeNote? sent, HomeNote? pending})>{};
    if (peer != null) {
      try {
        final raw = await _storage.read(key: _homeNoteKey(peer));
        if (raw != null) {
          final state = jsonDecode(raw) as Map;
          final entries = state['entries'];
          if (entries is Map) {
            for (final entry in entries.entries) {
              final id = entry.key;
              final value = entry.value;
              if (id is String && _PairingPageState._noteIdPattern.hasMatch(id) && value is Map) {
                notes[id] = (sent: HomeNote.decode(value['sent']), pending: HomeNote.decode(value['pending']));
              }
            }
          } else {
            final sent = HomeNote.decode(state['sent']);
            final pending = HomeNote.decode(state['pending']);
            if (sent != null || pending != null) notes[_PairingPageState._legacyNoteId] = (sent: sent, pending: pending);
          }
        } else {
          final old = await _storage.read(key: 'family.note.draft.${peer.id}');
          if (old != null && old.isNotEmpty) notes[_PairingPageState._legacyNoteId] = (sent: null, pending: HomeNote.decode(old));
        }
      } catch (_) {
        // An unreadable note must not prevent using the app.
      }
    }
    if (!mounted || _peer != peer) return;
    _setState(() => _outgoingNotes = notes);
    _scheduleNoteRefresh();
  }

  Future<void> _saveOutgoingNotes(
    Peer peer, Map<String, ({HomeNote? sent, HomeNote? pending})> notes,
  ) async {
    await _storage.write(key: _homeNoteKey(peer), value: jsonEncode({
      'entries': {
        for (final entry in notes.entries) entry.key: {
          'sent': entry.value.sent?.toJson(), 'pending': entry.value.pending?.toJson(),
        },
      },
    }));
    if (!mounted || _peer != peer) return;
    _setState(() => _outgoingNotes = notes);
    _scheduleNoteRefresh();
  }

  Future<String?> _editFamilyNote([String? id]) async {
    final peer = _peer;
    if (peer == null || _settingsOpen || _callId != null) return null;
    final entry = _outgoingNotes[id];
    final chosen = await editHomeNote(context, entry?.pending ?? entry?.sent);
    if (chosen == null || !mounted || _settingsOpen || _callId != null || _peer != peer) return null;
    return _sendFamilyNote(peer, id ?? newToken(16), chosen);
  }

  Future<void> _confirmDeleteFamilyNote(Peer peer, String id) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('刪除留言？'),
        content: const Text('這則留言會從陪伴端首頁移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('刪除'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted && _peer == peer && _outgoingNotes.containsKey(id)) {
      await _run(() => _sendFamilyNote(peer, id, const HomeNote('')));
    }
  }

  Future<String?> _sendFamilyNote(Peer peer, String id, HomeNote note) async {
    if (note.expiredAt(DateTime.now())) return '留言已到期，請選擇新的有效期間。';
    await _writeNotes(() async {
      if (!mounted || _peer != peer) return;
      await _saveOutgoingNotes(peer, {
        ..._outgoingNotes, id: (sent: _outgoingNotes[id]?.sent, pending: note),
      });
    });
    unawaited(_syncPendingFamilyNotes());
    return '';
  }

  Future<void> _syncPendingFamilyNotes() async {
    final peer = _peer;
    final relay = _relay;
    if (!mounted || !_online || peer == null || relay == null) return;
    if (_syncingFamilyNotes) {
      _familyNoteSyncRequested = true;
      return;
    }
    _familyNoteSyncRetry?.cancel();
    _familyNoteSyncRetry = null;
    _syncingFamilyNotes = true;
    try {
      while (mounted && _online && _peer == peer && _relay == relay) {
        final now = DateTime.now();
        final next = _outgoingNotes.entries.where((entry) {
          final pending = entry.value.pending;
          return pending != null && !pending.expiredAt(now);
        }).firstOrNull;
        if (next == null) break;
        final note = next.value.pending!;
        if (!await _deliverFamilyNote(relay, peer, next.key, note)) break;
      }
    } catch (_) {
      // The locally saved change remains pending and will be retried.
    } finally {
      _syncingFamilyNotes = false;
      final requested = _familyNoteSyncRequested;
      _familyNoteSyncRequested = false;
      if (mounted && _online && _peer != null) {
        if (requested) {
          unawaited(_syncPendingFamilyNotes());
        } else {
          final now = DateTime.now();
          if (_outgoingNotes.values.any((entry) =>
              entry.pending != null && !entry.pending!.expiredAt(now))) {
            _familyNoteSyncRetry = Timer(
              const Duration(seconds: 15), _syncPendingFamilyNotes,
            );
          }
        }
      }
    }
  }

  Future<bool> _deliverFamilyNote(LiveRelay relay, Peer peer, String id, HomeNote note) async {
    final request = newToken(16);
    final saved = Completer<bool>();
    _noticeDelivery = (request: request, saved: saved);
    try {
      final delivered = await relay.sendConfirmed(peer, 'companion-note-entry', request, data: {
        'id': id, 'note': note.text.isEmpty ? null : note.toJson(),
      });
      if (!delivered ||
          !await saved.future.timeout(const Duration(seconds: 8), onTimeout: () => false)) {
        return false;
      }
      await _writeNotes(() async {
        if (!mounted || _peer != peer) return;
        final current = _outgoingNotes[id];
        if (current == null) return;
        final notes = Map<String, ({HomeNote? sent, HomeNote? pending})>.of(_outgoingNotes);
        final pending = identical(current.pending, note) ? null : current.pending;
        final sent = note.text.isEmpty || note.expiredAt(DateTime.now()) ? null : note;
        if (sent == null && pending == null) {
          notes.remove(id);
        } else {
          notes[id] = (sent: sent, pending: pending);
        }
        await _saveOutgoingNotes(peer, notes);
      });
      return true;
    } finally {
      if (_noticeDelivery?.request == request) _noticeDelivery = null;
    }
  }

  bool _hasFamilyNote(({HomeNote? sent, HomeNote? pending}) entry, DateTime now) {
    final sent = entry.sent;
    final pending = entry.pending;
    return (sent != null && !sent.expiredAt(now)) ||
        (pending != null && !pending.expiredAt(now));
  }

  Widget _familyNoteButton() {
    final now = DateTime.now();
    final count = _outgoingNotes.values.where((entry) => _hasFamilyNote(entry, now)).length;
    return _familyMessageButton(
      icon: const Icon(Icons.chat_bubble_outline, size: 48),
      label: '陪伴留言',
      count: '（$count 則）',
      onPressed: _busy ? null : () => _setState(() => _familyNotesOpen = true),
    );
  }

  Widget _familyMessageButton({
    required Widget icon,
    required String label,
    required String count,
    required VoidCallback? onPressed,
  }) => OutlinedButton(
    style: OutlinedButton.styleFrom(
      minimumSize: const Size(0, 84),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      shape: _PairingPageState._familyControlShape,
    ),
    onPressed: onPressed,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        icon,
        const SizedBox(height: 8),
        Text(label, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 4),
        Text(count, style: Theme.of(context).textTheme.bodyMedium),
      ],
    ),
  );

  Widget _familyNoteCard(Peer peer) {
    final now = DateTime.now();
    final entries = _outgoingNotes.entries
        .where((entry) => _hasFamilyNote(entry.value, now)).toList().reversed;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (entries.isEmpty)
              const Text('目前沒有留言。')
            else
              Text('點留言可以編輯，左右滑動可以刪除。', style: Theme.of(context).textTheme.bodySmall),
            for (final entry in entries)
              _familyNoteRow(peer, entry.key, entry.value, now),
          ],
        ),
      ),
    );
  }

  Widget _familyNoteRow(Peer peer, String id, ({HomeNote? sent, HomeNote? pending}) entry, DateTime now) {
    final note = entry.sent?.expiredAt(now) == true ? null : entry.sent;
    final pending = entry.pending?.expiredAt(now) == true ? null : entry.pending;
    final deleting = pending?.text.isEmpty == true;
    final displayed = deleting ? note : pending ?? note;
    if (displayed == null && !deleting) return const SizedBox.shrink();
    final theme = Theme.of(context);
    Widget swipeBackground(Alignment alignment) => Container(
      color: theme.colorScheme.errorContainer,
      alignment: alignment,
      padding: const EdgeInsets.symmetric(horizontal: 22),
      child: Icon(Icons.delete_outline, color: theme.colorScheme.onErrorContainer),
    );
    // Like help messages: swipe either way to delete, tap to edit.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 1),
        Dismissible(
          key: ValueKey('family-note-$id'),
          direction: _busy || deleting ? DismissDirection.none : DismissDirection.horizontal,
          background: swipeBackground(Alignment.centerLeft),
          secondaryBackground: swipeBackground(Alignment.centerRight),
          confirmDismiss: (_) async {
            await _confirmDeleteFamilyNote(peer, id);
            return false;
          },
          child: InkWell(
            onTap: _busy || deleting ? null : () => _run(() => _editFamilyNote(id)),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _familyNoteDeliveryBadge(delivered: pending == null),
                      const Spacer(),
                      if (!deleting) Icon(Icons.chevron_right, color: theme.colorScheme.outline),
                    ],
                  ),
                  if (displayed != null) ...[
                    ..._familyNoteDetails(displayed),
                    if (!displayed.visibleAt(now)) const Text('尚未開始'),
                  ],
                  if (deleting) const Text('待同步刪除'),
                ],
              ),
            ),
          ),
        ),
        if (pending != null)
          TextButton(
            onPressed: _busy || !_online ? null : _syncPendingFamilyNotes,
            child: const Text('重新送出'),
          ),
      ],
    );
  }

  Widget _familyNoteDeliveryBadge({required bool delivered}) {
    final theme = Theme.of(context);
    final color = delivered ? theme.colorScheme.primary : theme.colorScheme.error;
    return DecoratedBox(
      decoration: ShapeDecoration(
        shape: StadiumBorder(side: BorderSide(color: color)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(9, 4, 10, 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(delivered ? Icons.check_circle_outline : Icons.schedule,
                color: color, size: 16),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                delivered ? '已送達' : '未送達',
                style: theme.textTheme.labelMedium?.copyWith(color: color),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _familyNoteDetails(HomeNote note) {
    final start = note.start?.toLocal();
    final end = note.lastDay;
    String date(DateTime value) => '${value.year}/${value.month}/${value.day}';
    return [
      Text(
        note.text,
        style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
      ),
      if (start != null && end != null) ...[
        const SizedBox(height: 4),
        Text(date(start)),
        if (!DateUtils.isSameDay(start, end)) Text(date(end)),
      ],
    ];
  }
}
