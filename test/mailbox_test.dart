import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/mailbox.dart';

void main() {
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
