import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/mailbox.dart';

Future<Device> device(String role) async {
  final seed = newToken(32);
  final pair = await X25519().newKeyPairFromSeed(decodeBytes(seed));
  final publicKey = await pair.extractPublicKey();
  return Device(
    mailboxOrigin('http://127.0.0.1:8080'),
    Peer(newToken(32), newToken(32), encodeBytes(publicKey.bytes), role),
    newToken(32),
    seed,
  );
}

void main() {
  test('paired devices derive the same key and an unrelated device cannot', () async {
    final family = await device('family');
    final companion = await device('companion');
    final other = await device('family');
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
    expect(family.pairingCode, isNot(contains(family.receiveToken)));
    expect(family.pairingCode, isNot(contains(family.seed)));
  });

  test('only the USB test loopback endpoint may use HTTP', () {
    expect(mailboxOrigin('https://example.org/').toString(), 'https://example.org');
    expect(mailboxOrigin('http://127.0.0.1:8080').port, 8080);
    expect(() => mailboxOrigin('http://192.168.0.1'), throwsFormatException);
    expect(() => mailboxOrigin('https://example.org/api'), throwsFormatException);
  });
}
