import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

const relayUrl = String.fromEnvironment('YORISOI_RELAY_URL', defaultValue: 'ws://127.0.0.1:8080/live');
final _random = Random.secure();
final _x25519 = X25519();
final _ed25519 = Ed25519();
final _aes = AesGcm.with256bits();
final _keyFormat = RegExp(r'^[a-zA-Z0-9_-]{43}$');
final _messageFormat = RegExp(r'^[a-zA-Z0-9_-]{22}$');

String encodeBytes(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
List<int> decodeBytes(String encoded) => base64Url.decode(base64Url.normalize(encoded));
String newToken(int length) =>
    encodeBytes(List.generate(length, (_) => _random.nextInt(256)));

class Peer {
  Peer(this.id, this.publicKey, this.role);
  final String id;
  final String publicKey;
  final String role;

  factory Peer.fromJson(Map<String, dynamic> json) {
    final id = json['deviceId'];
    final publicKey = json['publicKey'];
    final role = json['role'];
    if (id is! String || !_keyFormat.hasMatch(id) ||
        publicKey is! String || !_keyFormat.hasMatch(publicKey) ||
        (role != 'family' && role != 'companion')) {
      throw const FormatException('配對資料格式錯誤。');
    }
    return Peer(id, publicKey, role as String);
  }

  Map<String, dynamic> toJson() =>
      {'deviceId': id, 'publicKey': publicKey, 'role': role};
}

class Device {
  Device(this.address, this.seed, this.identitySeed);
  final Peer address;
  final String seed;
  final String identitySeed;

  static Future<Device> generate(String role) async {
    final seed = newToken(32);
    final identitySeed = newToken(32);
    final agreementKey = await _x25519.newKeyPairFromSeed(decodeBytes(seed));
    final identityKey = await _ed25519.newKeyPairFromSeed(decodeBytes(identitySeed));
    return Device(
      Peer(
        encodeBytes((await identityKey.extractPublicKey()).bytes),
        encodeBytes((await agreementKey.extractPublicKey()).bytes),
        role,
      ), seed, identitySeed,
    );
  }

  factory Device.fromJson(Map<String, dynamic> json) =>
      Device(Peer.fromJson(json), json['seed'] as String, json['identitySeed'] as String);

  Map<String, dynamic> toJson() =>
      {...address.toJson(), 'seed': seed, 'identitySeed': identitySeed};

  String get pairingCode => jsonEncode({'v': 2, ...address.toJson()});

  Future<String> signChallenge(String nonce) async {
    final pair = await _ed25519.newKeyPairFromSeed(decodeBytes(identitySeed));
    final signature = await _ed25519.sign(
      utf8.encode('yorisoi.relay.v1:$nonce'), keyPair: pair,
    );
    return encodeBytes(signature.bytes);
  }

  Future<SecretKey> keyFor(Peer peer) async {
    final local = await _x25519.newKeyPairFromSeed(decodeBytes(seed));
    final shared = await _x25519.sharedSecretKey(
      keyPair: local,
      remotePublicKey: SimplePublicKey(decodeBytes(peer.publicKey), type: KeyPairType.x25519),
    );
    if ((await shared.extractBytes()).every((byte) => byte == 0)) {
      throw const FormatException('無效的對端公鑰。');
    }
    final ids = [address.id, peer.id]..sort();
    return Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared,
      nonce: utf8.encode('Yorisoi relay v1'),
      info: utf8.encode(ids.join('.')),
    );
  }
}

List<int> _aad(String from, String to, String id, int expiry) =>
    utf8.encode(jsonEncode(['yorisoi.relay.v1', from, to, id, expiry]));

class LiveRelay {
  LiveRelay(this.device, this.onReady, this.onFrame);
  final Device device;
  final void Function(bool) onReady;
  final Future<void> Function(Map<String, dynamic>) onFrame;
  WebSocket? _socket;
  Timer? _reconnect;
  bool _closed = false;
  bool _ready = false;

  Future<void> connect() async {
    if (_closed) return;
    final secureRelay = Uri.parse(relayUrl).scheme == 'wss';
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    WebSocket? socket;
    try {
      socket = await WebSocket.connect(relayUrl, customClient: http)
          .timeout(Duration(seconds: secureRelay ? 90 : 6));
      if (_closed) return;
      _socket = socket;
      socket.pingInterval = const Duration(seconds: 20);
      await for (final raw in socket) {
        if (_closed) break;
        if (raw is! String) continue;
        final frame = jsonDecode(raw);
        if (frame is! Map<String, dynamic>) continue;
        final nonce = frame['nonce'];
        if (frame['type'] == 'challenge' && nonce is String && _keyFormat.hasMatch(nonce)) {
          socket.add(jsonEncode({
            'type': 'register', 'id': device.address.id,
            'signature': await device.signChallenge(nonce),
          }));
        } else if (frame['type'] == 'ready') {
          _ready = true;
          onReady(true);
        } else if (_ready) {
          await onFrame(frame);
        }
      }
    } catch (_) {
      // Retry transient disconnects.
    } finally {
      _socket = null;
      _ready = false;
      unawaited(socket?.close());
      http.close(force: true);
      if (!_closed) {
        onReady(false);
        _reconnect = Timer(const Duration(seconds: 3), connect);
      }
    }
  }

  void close() {
    _closed = true;
    _reconnect?.cancel();
    unawaited(_socket?.close());
  }

  Future<String> send(Peer peer, String kind, String callId) async {
    final id = newToken(16);
    final expiry = DateTime.now().millisecondsSinceEpoch + 25000;
    final sealed = await _aes.encrypt(
      utf8.encode(jsonEncode({'kind': kind, 'callId': callId})),
      secretKey: await device.keyFor(peer),
      aad: _aad(device.address.id, peer.id, id, expiry),
    );
    final socket = _socket;
    if (!_ready || socket == null || socket.readyState != WebSocket.open) {
      throw StateError('Relay disconnected');
    }
    socket.add(jsonEncode({
      'type': 'relay', 'to': peer.id, 'messageId': id,
      'expiresAt': expiry, 'envelope': encodeBytes(sealed.concatenation()),
    }));
    return id;
  }

  Future<Map<String, dynamic>?> open(Peer peer, Map<String, dynamic> frame) async {
    final id = frame['messageId'];
    final expiry = frame['expiresAt'];
    final envelope = frame['envelope'];
    if (frame['type'] != 'event' || frame['from'] != peer.id ||
        id is! String || !_messageFormat.hasMatch(id) || expiry is! int ||
        expiry <= DateTime.now().millisecondsSinceEpoch || envelope is! String) return null;
    try {
      final plain = await _aes.decrypt(
        SecretBox.fromConcatenation(decodeBytes(envelope), nonceLength: 12, macLength: 16),
        secretKey: await device.keyFor(peer),
        aad: _aad(peer.id, device.address.id, id, expiry),
      );
      final json = jsonDecode(utf8.decode(plain));
      return json is Map<String, dynamic> ? json : null;
    } on FormatException {
      return null;
    } on SecretBoxAuthenticationError {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}
