import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:yorisoi/care_settings.dart';
import 'package:yorisoi/device_permissions.dart';
import 'package:yorisoi/mailbox.dart';
import 'package:yorisoi/main.dart';
import 'package:yorisoi/video_call.dart';

class _CandidateReceiver implements RTCPeerConnection {
  final descriptionInstalled = Completer<void>();
  final candidates = <String>[];

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) =>
      descriptionInstalled.future;

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    candidates.add(candidate.candidate!);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final role in ['family', 'companion']) {
    testWidgets('a saved $role role opens the main screen without showing the chooser', (tester) async {
      final device = Device(Peer(newToken(32), newToken(32), role), newToken(32), newToken(32));
      FlutterSecureStorage.setMockInitialValues({'device.v2': jsonEncode(device.toJson())});
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));

      await tester.pumpWidget(MaterialApp(
        home: DeviceHome(deviceScreenBuilder: (device, _) => Center(
          child: Text('device role: ${device.address.role}'),
        )),
      ));
      await tester.pump();

      expect(find.byType(RoleSelectionPage), findsNothing);
      expect(find.text('device role: $role'), findsOneWidget);
    });
  }

  testWidgets('new installs show password confirmation before role selection', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));

    await tester.pumpWidget(const MaterialApp(home: DeviceHome()));
    await tester.pump();

    expect(find.text('設定應用保護 PIN'), findsOneWidget);
    expect(find.text('再次輸入 PIN'), findsOneWidget);
    expect(find.byType(RoleSelectionPage), findsNothing);
  });

  testWidgets('notification permission is requested only with consent', (tester) async {
    const channel = MethodChannel('yorisoi/permissions');
    final messenger = tester.binding.defaultBinaryMessenger;
    var opened = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.arguments, ['familyNotifications']);
      if (call.method == 'missing') return opened == 0 ? ['familyNotifications'] : <String>[];
      expect(call.method, 'open');
      opened++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    bool? allowed;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) {
      return TextButton(
        onPressed: () async {
          allowed = await DevicePermissions.guide(context, DevicePermissions.familyNotifications,
            title: '開啟家人端通知',
            explanation: DevicePermissions.notificationExplanation,
          );
        },
        child: const Text('設定通知'),
      );
    }))));
    await tester.tap(find.text('設定通知'));
    await tester.pumpAndSettle();
    expect(opened, 0);
    await tester.tap(find.text('稍後再說'));
    await tester.pumpAndSettle();
    expect(allowed, isFalse);
    expect(opened, 0);

    await tester.tap(find.text('設定通知'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('前往授權'));
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(allowed, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test('new app PINs require exactly six ASCII digits', () {
    expect(SettingsPassword.validForCreation('123456'), isTrue);
    expect(SettingsPassword.validForCreation('12345'), isFalse);
    expect(SettingsPassword.validForCreation('1234567'), isFalse);
    expect(SettingsPassword.validForCreation('abcd12'), isFalse);
    expect(SettingsPassword.validForCreation('001234'), isTrue);
  });

  test('changing the password requires the current password and supports six digits', () async {
    FlutterSecureStorage.setMockInitialValues({});
    addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
    const storage = FlutterSecureStorage();
    final password = SettingsPassword(storage);
    await password.create('654321');
    expect(await password.change('654321', '123456'), isTrue);
    expect(await password.verify('123456'), isTrue);

    final saved = await storage.read(key: 'settings.password.v1');
    expect(await password.change('654321', '111111'), isFalse);
    expect(await storage.read(key: 'settings.password.v1'), saved);
  });

  test('switching roles preserves the stored device identity and keys', () async {
    final original = await Device.generate('companion');
    final changed = Device.fromJson(original.withRole('family').toJson());
    expect(changed.address.role, 'family');
    expect(changed.address.id, original.address.id);
    expect(changed.address.publicKey, original.address.publicKey);
    expect(changed.identitySeed, original.identitySeed);
    expect(changed.seed, original.seed);
  });

  test('companion keeps the supervisor and existing callers when approving a new family device', () async {
    final supervisor = await Device.generate('family');
    final member = await Device.generate('family');
    final updated = const CareSettings()
        .approve(supervisor.address, supervisor: true)
        .approve(member.address);
    final saved = updated.toJson();
    final members = saved['members'] as List<Map<String, dynamic>>;
    members.first['alias'] = '舊別名';
    final restored = CareSettings.fromJson(saved);
    expect(restored.supervisorId, supervisor.address.id);
    expect(restored.members.keys, unorderedEquals([supervisor.address.id, member.address.id]));
    expect(restored.members[supervisor.address.id]?.displayName, '家人 ${supervisor.address.id.substring(0, 6)}');
    expect(restored.members[member.address.id]?.displayName, '家人 ${member.address.id.substring(0, 6)}');
  });

  test('WebRTC description fits relay frames and reassembles in order', () {
    final description = List.filled(650, 'a=candidate:測試\r\n').join();
    final parts = splitCallDescription(description).toList();
    expect(parts.length, greaterThan(1));
    final receiving = CallDescriptionParts();
    for (final part in parts.take(parts.length - 1)) {
      expect(receiving.add(part), isNull);
    }
    expect(receiving.add(parts.last), description);
    expect(() => CallDescriptionParts().add(parts.last), throwsFormatException);
  });

  test('trickled candidates wait for the remote description and preserve their order', () async {
    final receiver = _CandidateReceiver();
    final pending = RemoteIceCandidates();
    Map<String, dynamic> candidate(String id) => {
      'candidate': 'candidate:$id', 'mid': '0', 'index': 0,
    };

    await pending.add(receiver, candidate('before'));
    final installing = pending.setDescription(
      receiver, RTCSessionDescription('v=0', 'offer'), isClosed: () => false,
    );
    await pending.add(receiver, candidate('during'));
    await pending.add(receiver, {'candidate': '', 'index': 0});
    expect(receiver.candidates, isEmpty);

    receiver.descriptionInstalled.complete();
    await installing;
    await pending.add(receiver, candidate('after'));
    expect(receiver.candidates, ['candidate:before', 'candidate:during', 'candidate:after']);
  });

  test('ICE batches preserve order and fit encrypted relay frames', () async {
    final pending = [
      for (var index = 0; index < 8; index++)
        <String, dynamic>{'candidate': 'candidate:$index ${List.filled(850, 'x').join()}',
          'mid': '0', 'index': 0},
    ];
    final original = List.of(pending);
    final secret = await AesGcm.with256bits().newSecretKey();
    final sent = <Map<String, dynamic>>[];
    while (pending.isNotEmpty) {
      final batch = takeCallIceBatch(pending, maxCandidates: 6);
      expect(batch.length, lessThanOrEqualTo(6));
      final payload = utf8.encode(jsonEncode({
        'kind': 'assist-ice', 'callId': newToken(16), 'candidates': batch,
      }));
      final box = await AesGcm.with256bits().encrypt(payload, secretKey: secret);
      expect(encodeBytes(box.concatenation()).length, lessThanOrEqualTo(4096));
      sent.addAll(batch);
    }
    expect(sent, original);
  });

  test('one-way pairing authenticates the sender, recipient, and reply', () async {
    final family = await Device.generate('family');
    final companion = await Device.generate('companion');
    final other = await Device.generate('companion');
    final requestId = newToken(16);
    final expiry = DateTime.now().add(const Duration(seconds: 30)).millisecondsSinceEpoch;
    Future<Map<String, dynamic>> frame(Device sender, String to, PairingAction action,
        {bool memberOnly = false}) async {
      final id = newToken(16);
      return {
        'type': 'event', 'from': sender.address.id, 'messageId': id,
        'expiresAt': expiry,
        'envelope': await sender.sealPairing(action, to, requestId, id, expiry, memberOnly: memberOnly),
      };
    }
    LiveRelay relay(Device device) => LiveRelay(device, (_) {}, (_) async {});
    final request = await frame(family, companion.address.id, PairingAction.request);
    final opened = await relay(companion).openPairing(request);
    expect(opened?.requestId, requestId);
    expect(opened?.memberOnly, isFalse);
    final ordinary = await frame(family, companion.address.id, PairingAction.request, memberOnly: true);
    expect((await relay(companion).openPairing(ordinary))?.memberOnly, isTrue);
    final ordinaryBody = jsonDecode(utf8.decode(decodeBytes(ordinary['envelope'] as String))) as Map;
    ordinaryBody['memberSignature'] = newToken(64);
    expect(await relay(companion).openPairing({
      ...ordinary, 'envelope': encodeBytes(utf8.encode(jsonEncode(ordinaryBody))),
    }), isNull);
    final ordinaryRoster = const CareSettings().approve(family.address, supervisor: true, memberOnly: true);
    expect(ordinaryRoster.supervisorId, isNull);
    expect(CareSettings.fromJson(ordinaryRoster.toJson()).members[family.address.id]?.memberOnly, isTrue);
    expect(opened?.peer.publicKey, family.address.publicKey);
    expect(await relay(other).openPairing(request), isNull);
    expect(await relay(companion).openPairing({...request, 'messageId': newToken(16)}), isNull);
    final accepted = await frame(companion, family.address.id, PairingAction.accept);
    expect((await relay(family).openPairing(accepted))?.action, PairingAction.accept);
    expect(await relay(family).openPairing({...accepted, 'from': other.address.id}), isNull);

    final invite = await frame(companion, family.address.id, PairingAction.invite);
    expect((await relay(family).openPairing(invite))?.requestId, requestId);
    expect(await relay(other).openPairing(invite), isNull);
    final consent = await frame(family, companion.address.id, PairingAction.inviteAccept);
    expect((await relay(companion).openPairing(consent))?.action, PairingAction.inviteAccept);
    final wrongRole = await frame(family, companion.address.id, PairingAction.invite);
    expect(await relay(companion).openPairing(wrongRole), isNull);
  });

  test('paired devices derive the same key and an unrelated device cannot', () async {
    final family = await Device.generate('family');
    final companion = await Device.generate('companion');
    final other = await Device.generate('family');
    final sendingKey = await family.keyFor(companion.address);
    final receivingKey = await companion.keyFor(family.address);
    final unrelatedKey = await companion.keyFor(other.address);
    final aes = AesGcm.with256bits();
    final sealed = await aes.encrypt(
      [1, 2, 3], secretKey: sendingKey, aad: [4, 5, 6],
    );
    expect(await aes.decrypt(sealed, secretKey: receivingKey, aad: [4, 5, 6]), [1, 2, 3]);
    await expectLater(
      aes.decrypt(sealed, secretKey: unrelatedKey, aad: [4, 5, 6]),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
    await expectLater(
      aes.decrypt(sealed, secretKey: receivingKey, aad: [6, 5, 4]),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
    expect(family.pairingCode, isNot(contains(family.identitySeed)));
    expect(family.pairingCode, isNot(contains(family.seed)));
  });

  test('local device identity survives serialization and signs the relay challenge', () async {
    final first = await Device.generate('family');
    final restored = Device.fromJson(first.toJson());
    final key = SimplePublicKey(decodeBytes(first.address.id), type: KeyPairType.ed25519);
    final signature = Signature(decodeBytes(await restored.signChallenge('abc')), publicKey: key);
    expect(restored.address.id, first.address.id);
    expect(await Ed25519().verify('yorisoi.relay.v1:abc'.codeUnits, signature: signature), isTrue);
    expect(await Ed25519().verify('yorisoi.relay.v1:xyz'.codeUnits, signature: signature), isFalse);
  });
}
