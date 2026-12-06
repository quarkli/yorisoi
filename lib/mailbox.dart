import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

final _random = Random.secure();
final _x25519 = X25519();
final _aes = AesGcm.with256bits();
final _token = RegExp(r'^[a-zA-Z0-9_-]{43}$');
final _messageId = RegExp(r'^[a-zA-Z0-9_-]{22}$');

String encodeBytes(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
List<int> decodeBytes(String encoded) => base64Url.decode(base64Url.normalize(encoded));
String newToken(int length) =>
    encodeBytes(List.generate(length, (_) => _random.nextInt(256)));

Uri mailboxOrigin(String value) {
  final uri = Uri.parse(value.trim());
  final loopback = uri.host == '127.0.0.1';
  if (uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasQuery ||
      uri.hasFragment || (uri.path.isNotEmpty && uri.path != '/') ||
      (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback))) {
    throw const FormatException('請輸入 HTTPS 網址，或使用本機 USB 測試網址。');
  }
  return Uri.parse(uri.origin);
}

class Peer {
  Peer(this.id, this.sendToken, this.publicKey, this.role);
  final String id;
  final String sendToken;
  final String publicKey;
  final String role;

  factory Peer.fromJson(Map<String, dynamic> json) {
    final id = json['deviceId'];
    final sendToken = json['sendToken'];
    final publicKey = json['publicKey'];
    final role = json['role'];
    if (id is! String || !_token.hasMatch(id) ||
        sendToken is! String || !_token.hasMatch(sendToken) ||
        publicKey is! String || !_token.hasMatch(publicKey) ||
        (role != 'family' && role != 'companion')) {
      throw const FormatException('配對資料格式錯誤。');
    }
    return Peer(id, sendToken, publicKey, role as String);
  }

  Map<String, dynamic> toJson() =>
      {'deviceId': id, 'sendToken': sendToken, 'publicKey': publicKey, 'role': role};
}

class Device {
  Device(this.origin, this.address, this.receiveToken, this.seed);
  final Uri origin;
  final Peer address;
  final String receiveToken;
  final String seed;

  factory Device.fromJson(Map<String, dynamic> json) => Device(
    mailboxOrigin(json['origin'] as String),
    Peer.fromJson(json),
    json['receiveToken'] as String,
    json['seed'] as String,
  );

  Map<String, dynamic> toJson() => {
    ...address.toJson(), 'origin': origin.toString(),
    'receiveToken': receiveToken, 'seed': seed,
  };

  String get pairingCode =>
      jsonEncode({'v': 1, 'origin': origin.toString(), ...address.toJson()});

  Future<SecretKey> keyFor(Peer peer) async {
    final local = await _x25519.newKeyPairFromSeed(decodeBytes(seed));
    final shared = await _x25519.sharedSecretKey(
      keyPair: local,
      remotePublicKey: SimplePublicKey(
        decodeBytes(peer.publicKey),
        type: KeyPairType.x25519,
      ),
    );
    if ((await shared.extractBytes()).every((byte) => byte == 0)) {
      throw const FormatException('無效的對端公鑰。');
    }
    final ids = [address.id, peer.id]..sort();
    return Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared,
      nonce: utf8.encode('Yorisoi mailbox v1'),
      info: utf8.encode(ids.join('.')),
    );
  }
}

List<int> _aad(String from, String to, String id, int expires) =>
    utf8.encode(jsonEncode(['yorisoi.test.v1', from, to, id, expires]));

class Mailbox {
  Mailbox(this.origin);
  final Uri origin;

  Future<Map<String, dynamic>> _request(
    String method, String path, String credential, [Map<String, dynamic>? body]
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.openUrl(method, origin.resolve(path));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $credential');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close().timeout(const Duration(seconds: 8));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('伺服器回應 ${response.statusCode}');
      }
      return jsonDecode(
        await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 8)),
      ) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  Future<Device> provision(String role, String setupToken) async {
    final seed = newToken(32);
    final keyPair = await _x25519.newKeyPairFromSeed(decodeBytes(seed));
    final publicKey = await keyPair.extractPublicKey();
    final result = await _request('POST', '/v1/devices', setupToken);
    final peer = Peer.fromJson({
      'deviceId': result['deviceId'], 'sendToken': result['sendToken'],
      'publicKey': encodeBytes(publicKey.bytes), 'role': role,
    });
    return Device(origin, peer, result['receiveToken'] as String, seed);
  }

  Future<void> sendTest(Device device, Peer peer) async {
    final id = newToken(16);
    final expires = DateTime.now().millisecondsSinceEpoch + 90000;
    final encrypted = await _aes.encrypt(
      utf8.encode('配對測試成功'),
      secretKey: await device.keyFor(peer),
      aad: _aad(device.address.id, peer.id, id, expires),
    );
    await _request('POST', '/v1/devices/${peer.id}/messages', peer.sendToken, {
      'id': id, 'envelope': encodeBytes(encrypted.concatenation()),
      'expiresAt': expires,
    });
  }

  Future<int> receiveTests(Device device, Peer peer, Set<String> seen) async {
    final path = '/v1/devices/${device.address.id}/messages';
    final result = await _request('GET', path, device.receiveToken);
    final key = await device.keyFor(peer);
    var received = 0;
    for (final message in result['messages'] as List<dynamic>) {
      if (message is! Map<String, dynamic>) continue;
      final id = message['id'];
      if (id is! String || !_messageId.hasMatch(id)) continue;
      final expires = message['expiresAt'];
      final envelope = message['envelope'];
      if (expires is int && envelope is String &&
          expires > DateTime.now().millisecondsSinceEpoch && !seen.contains(id)) {
        try {
          final plain = await _aes.decrypt(
            SecretBox.fromConcatenation(decodeBytes(envelope), nonceLength: 12, macLength: 16),
            secretKey: key,
            aad: _aad(peer.id, device.address.id, id, expires),
          );
          if (utf8.decode(plain) == '配對測試成功') {
            seen.add(id);
            received++;
          }
        } on FormatException {
          // Malformed ciphertext.
        } on SecretBoxAuthenticationError {
          // The sender did not authenticate as the paired peer.
        }
      }
      await _request('DELETE', '$path/$id', device.receiveToken);
    }
    return received;
  }
}
