part of '../pairing_page.dart';

/// Names and profiles exchanged between paired devices.
extension _Profile on _PairingPageState {
  String _familyDisplayName(String id) {
    final member = _care.members[id];
    if (member == null) return '家人';
    return _peerNames[id] ?? member.displayName;
  }

  Future<void> _loadPeerName(Peer peer) async {
    try {
      final saved = await _readStartupSetting('profile.peerName.${peer.id}');
      if (saved != null && saved.isNotEmpty) _peerNames[peer.id] = saved;
    } catch (_) {
      // The peer remains available using the original label.
    }
  }

  Future<void> _sendProfile(Peer peer, {required bool queryReply}) async {
    try {
      await _relay?.send(peer, 'device-display-name', newToken(16), data: {
        'name': _displayName,
        'reply': queryReply,
      });
    } catch (_) {
      // Names will resync the next time the authenticated link is ready.
    }
  }

  Future<void> _broadcastProfile({required bool queryReply}) async {
    final peers = widget.role == 'family'
        ? [_peer].whereType<Peer>()
        : _care.members.values.map((member) => member.peer);
    await Future.wait([for (final peer in peers) _sendProfile(peer, queryReply: queryReply)]);
  }

  Future<void> _receiveProfile(Peer peer, Map<String, dynamic> message) async {
    final raw = message['name'];
    if (raw is! String || !_validDisplayName(raw)) return;
    final name = raw.trim();
    if (_peerNames[peer.id] != (name.isEmpty ? null : name)) {
      try {
        await _storage.write(key: 'profile.peerName.${peer.id}', value: name);
      } catch (_) {
        // Still show the authenticated name while this app instance is open.
      }
      if (!mounted) return;
      _setState(() {
        if (name.isEmpty) {
          _peerNames.remove(peer.id);
        } else {
          _peerNames[peer.id] = name;
        }
      });
    }
    if (message['reply'] == true) unawaited(_sendProfile(peer, queryReply: false));
  }

  Future<String?> _askDisplayName(String title, String current) {
    var value = current;
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: current,
          maxLength: 24,
          onChanged: (text) => value = text,
          onFieldSubmitted: (text) => Navigator.pop(context, text.trim()),
          decoration: const InputDecoration(hintText: '可留空'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, value.trim()), child: const Text('儲存')),
        ],
      ),
    );
  }

  Widget _voiceNicknameSetting() => ListTile(
    contentPadding: EdgeInsets.zero,
    title: const Text('語音助理暱稱'),
    subtitle: Text(_voiceNickname.isEmpty ? '選填，未設定時使用「使用者名稱」' : _voiceNickname),
    trailing: const Icon(Icons.edit_outlined),
    onTap: _busy ? null : () => _run(() async {
      final name = await _askDisplayName('語音助理怎麼稱呼你？', _voiceNickname);
      if (name == null || !mounted || !_settingsOpen) return null;
      if (!_validDisplayName(name)) return '請輸入 24 字以內的暱稱。';
      await _storage.write(key: _PairingPageState._voiceNicknameKey, value: name);
      if (mounted) _setState(() => _voiceNickname = name);
      return null;
    }),
  );

  Widget _profileSetting() => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.badge_outlined),
    title: const Text('個人資料'),
    subtitle: Text(_profile.isEmpty
        ? '選填：姓名、住址、電話、家人聯絡方式、生活與健康備註'
        : _profile.summary + (_profile.shareWithVoice ? '\n語音助理可參考' : '\n語音助理不參考')),
    trailing: const Icon(Icons.chevron_right),
    onTap: _busy ? null : () => _run(() async {
      final profile = await Navigator.push<CompanionProfile>(context, MaterialPageRoute(
        builder: (_) => CompanionProfilePage(initial: _profile),
      ));
      if (profile == null || !mounted || !_settingsOpen) return null;
      await _storage.write(key: CompanionProfile.storageKey, value: profile.encode());
      if (mounted) _setState(() => _profile = profile);
      return null;
    }),
  );

  Widget _displayNameField() => ListTile(
    contentPadding: EdgeInsets.zero,
    title: const Text('使用者名稱'),
    subtitle: Text(_displayName.isEmpty ? '尚未設定' : _displayName),
    trailing: const Icon(Icons.edit_outlined),
    onTap: _busy ? null : () => _run(() async {
      final name = await _askDisplayName('設定使用者名稱', _displayName);
      if (name == null || !mounted || !_canEditPairing) return null;
      if (!_validDisplayName(name)) return '使用者名稱格式不正確。';
      await _storage.write(key: 'profile.displayName.v1', value: name);
      if (mounted) _setState(() => _displayName = name);
      unawaited(_broadcastProfile(queryReply: false));
      return null;
    }),
  );
}
