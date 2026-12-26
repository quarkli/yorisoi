part of '../pairing_page.dart';

/// The home page for companion and family.
extension _HomeView on _PairingPageState {
  List<Widget> _homeContent() {
    final peer = _peer;
    final caller = _callPeer;
    if (widget.role == 'family') {
      return [
        if (peer == null) ...[
          const Text('把這台裝置的 ID 傳給主管，請主管邀請你配對。'),
          const SizedBox(height: 8),
          _deviceIdRow(widget.device.address.id),
          FilledButton(
            onPressed: _unlocking ? null : _openSettings,
            child: const Text('直接配對陪伴端'),
          ),
          if (_familyInvitation != null)
            const Text('已收到陪伴端邀請，請開啟設定確認。'),
        ],
        if (peer != null) _companionUsageCard(),
        if (peer != null && _callId == null) ...[
          const SizedBox(height: 12),
          _familyNoteButton(),
          const SizedBox(height: 12),
          _familyHelpButton(peer),
          if (_managesCompanion) ...[
            const SizedBox(height: 12),
            _familyMemberButton(),
          ],
        ],
        if (_callId != null)
          OutlinedButton(
            onPressed: () => _endCall(),
            child: const Text('取消呼叫'),
          ),
      ];
    }
    final incoming = _countdown > 0 && caller != null
        ? (
            name: _familyDisplayName(caller.id),
            seconds: _countdown,
            onDecline: () { unawaited(_reply(caller, false)); },
          )
        : null;
    return [
      if (incoming == null && _hasPortal && _wakePermissionMessage != null)
        Card(
          child: ListTile(
            leading: const Icon(Icons.notifications_off_outlined),
            title: Text('背景來電尚未就緒：$_wakePermissionMessage'),
            trailing: TextButton(
              onPressed: _unlocking ? null : _openSettings,
              child: const Text('前往授權'),
            ),
          ),
        ),
      CompanionPortal(
        online: _online,
        paired: _care.members.isNotEmpty,
        incoming: incoming,
        incomingAssist: _assistRequested,
        onAdminUnlock: _careMode['armed'] == true ? _openSettings : null,
        information: _hasPortal ? (status) => CompanionInfo(
          status: status,
          data: _infoData,
          place: _weatherPlace,
          notes: _visibleHomeNotes(),
        ) : null,
        apps: _homePortalApps(),
        onReorder: _savingPortalOrder ? null : _reorderPortalApp,
        onLaunch: _launchPortalApp,
      ),
    ];
  }

  List<DisplayHomeNote> _visibleHomeNotes() {
    final now = DateTime.now();
    return [
      for (final author in _familyNotes.entries)
        if (_care.members[author.key] case final member?)
          for (final entry in author.value.entries)
            if (entry.value.visibleAt(now))
              (id: '${author.key}:${entry.key}', name: _familyDisplayName(member.peer.id), text: entry.value.text),
    ];
  }
}
