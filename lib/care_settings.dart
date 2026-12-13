import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'mailbox.dart';

class FamilyMember {
  const FamilyMember(this.peer, {this.memberOnly = false});

  final Peer peer;
  final bool memberOnly;
  String get displayName => '家人 ${peer.id.substring(0, 6)}';

  factory FamilyMember.fromJson(Map<String, dynamic> data) =>
      FamilyMember(Peer.fromJson(data), memberOnly: data['memberOnly'] == true);

  Map<String, dynamic> toJson() => {...peer.toJson(), if (memberOnly) 'memberOnly': true};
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

  CareSettings approve(Peer peer, {bool supervisor = false, bool? memberOnly}) {
    final previous = members[peer.id];
    final updated = FamilyMember(peer,
        memberOnly: memberOnly ?? previous?.memberOnly ?? false);
    return CareSettings(
      members: {...members, peer.id: updated},
      supervisorId: supervisor && !updated.memberOnly ? peer.id : supervisorId,
    );
  }


}

Future<String> _passwordHash(({String password, String salt}) input) async {
  final key = await Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 210000, bits: 256).deriveKey(
    secretKey: SecretKey(utf8.encode(input.password)), nonce: decodeBytes(input.salt),
  );
  return encodeBytes(await key.extractBytes());
}

enum PinCheck { verified, incorrect, retryLater }

String pinRetryMessage(Duration wait) =>
    '剛才的 PIN 不正確，請等 ${(wait.inMilliseconds / 1000).ceil()} 秒後再輸入。';

class SettingsPassword {
  SettingsPassword(this.storage);
  final FlutterSecureStorage storage;
  static const _key = 'settings.password.v1';
  static const _retryKey = 'settings.password.retry.v1';
  static const pinLength = 6;

  static bool validForCreation(String value) =>
      value.length == pinLength && RegExp(r'^[0-9]+$').hasMatch(value);

  Future<bool> get exists async => await storage.read(key: _key) != null;

  Future<void> create(String password) async {
    if (!validForCreation(password)) throw const FormatException('PIN 必須是六位數字。');
    final salt = newToken(16);
    final digest = await compute(_passwordHash, (password: password, salt: salt));
    await storage.write(key: _key, value: jsonEncode({'salt': salt, 'digest': digest}));
  }

  Future<bool> change(String currentPassword, String newPassword) async {
    if (!validForCreation(newPassword) || !await verify(currentPassword)) return false;
    await create(newPassword);
    return true;
  }

  Future<bool> verify(String password) async => await check(password) == PinCheck.verified;

  /// Time left before another PIN attempt is accepted after a wrong one.
  Future<Duration> retryDelay() async {
    final retry = await storage.read(key: _retryKey);
    final delayUntil = retry == null ? 0 : int.tryParse(retry) ?? 0;
    final left = delayUntil - DateTime.now().millisecondsSinceEpoch;
    return left > 0 ? Duration(milliseconds: left) : Duration.zero;
  }

  /// Unlike [verify], tells a wrong PIN apart from an attempt made during the
  /// cooldown, so a correct PIN typed right after a mistake is not called wrong.
  Future<PinCheck> check(String password) async {
    if (!validForCreation(password)) return PinCheck.incorrect;
    if (await retryDelay() > Duration.zero) return PinCheck.retryLater;
    final now = DateTime.now().millisecondsSinceEpoch;
    final raw = await storage.read(key: _key);
    if (raw == null) return PinCheck.incorrect;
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
      return PinCheck.incorrect;
    }
    await storage.delete(key: _retryKey);
    return PinCheck.verified;
  }
}
