import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'mailbox.dart';

class FamilyMember {
  const FamilyMember(this.peer, this.alias, {this.memberOnly = false});

  final Peer peer;
  final String alias;
  final bool memberOnly;
  String get displayName => alias.isEmpty ? '家人 ${peer.id.substring(0, 6)}' : alias;

  factory FamilyMember.fromJson(Map<String, dynamic> data) =>
      FamilyMember(Peer.fromJson(data), data['alias'] as String? ?? '', memberOnly: data['memberOnly'] == true);

  Map<String, dynamic> toJson() => {...peer.toJson(), 'alias': alias, if (memberOnly) 'memberOnly': true};
}

class CareSettings {
  const CareSettings({this.members = const {}, this.supervisorId});

  final Map<String, FamilyMember> members;
  final String? supervisorId;

  factory CareSettings.fromJson(Map<String, dynamic> data) {
    final members = (data['members'] as List).cast<Map<String, dynamic>>()
        .map(FamilyMember.fromJson);
    return CareSettings(
      members: {for (final member in members) member.peer.id: member},
      supervisorId: data['supervisorId'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'members': members.values.map((member) => member.toJson()).toList(),
    'supervisorId': supervisorId,
  };

  CareSettings approve(Peer peer, {bool supervisor = false, String alias = '', bool? memberOnly}) {
    final previous = members[peer.id];
    final updated = FamilyMember(peer, alias.isEmpty ? previous?.alias ?? '' : alias,
        memberOnly: memberOnly ?? previous?.memberOnly ?? false);
    return CareSettings(
      members: {...members, peer.id: updated},
      supervisorId: supervisor && !updated.memberOnly ? peer.id : supervisorId,
    );
  }

  CareSettings rename(String id, String alias) {
    final member = members[id];
    if (member == null) return this;
    return CareSettings(
      members: {...members, id: FamilyMember(member.peer, alias, memberOnly: member.memberOnly)},
      supervisorId: supervisorId,
    );
  }
}

Future<String> _passwordHash(({String password, String salt}) input) async {
  final key = await Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 210000, bits: 256).deriveKey(
    secretKey: SecretKey(utf8.encode(input.password)), nonce: decodeBytes(input.salt),
  );
  return encodeBytes(await key.extractBytes());
}

class SettingsPassword {
  SettingsPassword(this.storage);
  final FlutterSecureStorage storage;
  static const _key = 'settings.password.v1';
  static const _retryKey = 'settings.password.retry.v1';
  static const minLength = 6;
  static const maxLength = 128;

  static bool validForCreation(String value) =>
      value.runes.length >= minLength && value.runes.length <= maxLength && value.trim().isNotEmpty;

  Future<bool> get exists async => await storage.read(key: _key) != null;

  Future<void> create(String password) async {
    final salt = newToken(16);
    final digest = await compute(_passwordHash, (password: password, salt: salt));
    await storage.write(key: _key, value: jsonEncode({'salt': salt, 'digest': digest}));
  }

  Future<bool> change(String currentPassword, String newPassword) async {
    if (!validForCreation(newPassword) || !await verify(currentPassword)) return false;
    await create(newPassword);
    return true;
  }

  Future<bool> verify(String password) async {
    final retry = await storage.read(key: _retryKey);
    final now = DateTime.now().millisecondsSinceEpoch;
    final delayUntil = retry == null ? 0 : int.tryParse(retry) ?? 0;
    if (now < delayUntil) return false;
    final raw = await storage.read(key: _key);
    if (raw == null) return false;
    final saved = jsonDecode(raw) as Map<String, dynamic>;
    final expected = decodeBytes(saved['digest'] as String);
    final candidate = decodeBytes(await compute(
      _passwordHash, (password: password, salt: saved['salt'] as String),
    ));
    var difference = expected.length ^ candidate.length;
    for (var i = 0; i < expected.length && i < candidate.length; i++) {
      difference |= expected[i] ^ candidate[i];
    }
    if (difference != 0) {
      await storage.write(key: _retryKey, value: (now + 3000).toString());
      return false;
    }
    await storage.delete(key: _retryKey);
    return true;
  }
}
