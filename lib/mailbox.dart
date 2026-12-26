import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:cryptography/cryptography.dart';

const relayUrl = String.fromEnvironment('YORISOI_RELAY_URL', defaultValue: 'ws://127.0.0.1:8080/live');
final _random = Random.secure();
final _x25519 = X25519();
final _ed25519 = Ed25519();
final _aes = AesGcm.with256bits();
final _keyFormat = RegExp(r'^[a-zA-Z0-9_-]{43}$');
final _messageFormat = RegExp(r'^[a-zA-Z0-9_-]{22}$');
const fallbackIceServers = <Map<String, dynamic>>[
  {'urls': ['stun:stun.l.google.com:19302', 'stun:stun.cloudflare.com:3478', 'stun:stun.cloudflare.com:443']},
];

String encodeBytes(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
List<int> decodeBytes(String encoded) => base64Url.decode(base64Url.normalize(encoded));
String newToken(int length) =>
    encodeBytes(List.generate(length, (_) => _random.nextInt(256)));

bool isDeviceId(String id) =>
    _keyFormat.hasMatch(id) && encodeBytes(decodeBytes(id)) == id;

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

  Device withRole(String role) => Device(
    Peer.fromJson({...address.toJson(), 'role': role}), seed, identitySeed,
  );

  String get pairingCode => jsonEncode({'v': 2, ...address.toJson()});

  Future<String> signChallenge(String nonce) async {
    return _sign(utf8.encode('yorisoi.relay.v1:$nonce'));
  }

  Future<String> signAssistJoin(String nonce, Peer peer, String call, String role) =>
      _sign(utf8.encode(jsonEncode(['yorisoi.assist.v1', nonce, address.id, peer.id, call, role])));

  Future<String> _sign(List<int> message) async {
    final pair = await _ed25519.newKeyPairFromSeed(decodeBytes(identitySeed));
    final signature = await _ed25519.sign(message, keyPair: pair);
    return encodeBytes(signature.bytes);
  }

  Future<String> sealPairing(
    PairingAction action,
    String to,
    String requestId,
    String messageId,
    int expiry, {
    bool memberOnly = false,
  }) async {
    final pairing = PairingSignal(action, requestId, address, expiry);
    final signature = await _sign(pairing._signedPayload(to, messageId));
    return encodeBytes(utf8.encode(jsonEncode({
      'action': action.name, 'requestId': requestId,
      'peer': address.toJson(), 'signature': signature,
      if (memberOnly) 'memberSignature': await _sign(pairing._memberPayload(to, messageId)),
    })));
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

List<int> _statusAad(String from, String to, String batch) =>
    utf8.encode(jsonEncode(['yorisoi.device-status.v1', from, to, batch]));

enum PairingAction { request, accept, reject, invite, inviteAccept, inviteReject }

const pairingRequestLifetime = Duration(seconds: 45);

class PairingSignal {
  const PairingSignal(this.action, this.requestId, this.peer, this.expiry, {this.memberOnly = false});

  final PairingAction action;
  final String requestId;
  final Peer peer;
  final int expiry;
  final bool memberOnly;

  List<int> _memberPayload(String to, String messageId) => utf8.encode(
    jsonEncode(['yorisoi.pairing.member.v1', utf8.decode(_signedPayload(to, messageId))]),
  );

  List<int> _signedPayload(String to, String messageId) => utf8.encode(
    jsonEncode([
      'yorisoi.pairing.v1', action.name, requestId, peer.id, peer.role,
      peer.publicKey, to, messageId, expiry,
    ]),
  );
}

final _voiceToolsUnavailable = {'status': 'unavailable'};

typedef RealtimeVoiceAnswer = ({String sdp, String? greeting});

enum RealtimeVoiceFailure implements Exception {
  unavailable, disconnected, busy, rateLimited, invalidOffer, provider, timeout,
}

class LiveRelay {
  LiveRelay(this.device, this.onReady, this.onFrame, {this.onDiagnostic});
  final void Function(String)? onDiagnostic;
  bool _diagnosticsSupported = false;
  bool diagnosticStagesAvailable = false;
  bool _sessionTimingAvailable = false;
  bool voiceToolsAvailable = false;
  final _voiceSearches = <String, Completer<Map<String, dynamic>>>{};
  // The relay runs one search per voice session at a time.
  Future<void> _voiceSearchQueue = Future.value();
  static final _appVersion = PackageInfo.fromPlatform().then(
    (info) => '${info.version}+${info.buildNumber}',
  ).catchError((Object _) => 'unknown');
  bool realtimeVoiceAvailable = false;
  bool _voiceActivitySupported = false;
  DateTime? _lastVoiceActivity;
  ({String id, Completer<RealtimeVoiceAnswer> answer, Completer<void> ended})? _voiceRequest;
  Future<void>? get realtimeVoiceEnded => _voiceRequest?.ended.future;
  Completer<bool>? _diagnosticReceipt;
  String? _diagnosticBatch;
  final Device device;
  final void Function(bool) onReady;
  final Future<void> Function(Map<String, dynamic>) onFrame;
  WebSocket? _socket;
  Timer? _reconnect;
  Timer? _connectionCheck;
  Timer? _heartbeatDeadline;
  String? _heartbeatId;
  bool _heartbeatSupported = false;
  /// The relay keeps events until this device confirms them, and resends after a reconnect.
  bool _acksSupported = false;
  bool deviceStatusAvailable = false;
  bool assistRelayAvailable = false;
  HttpClient? _connectionClient;
  bool _connecting = false;
  bool _fastRetryUsed = false;
  bool _closed = false;
  bool _ready = false;
  final _turnRequests = <String, Completer<List<Map<String, dynamic>>>>{};
  final _deliveryRequests = <String, Completer<bool>>{};
  List<Map<String, dynamic>>? _cachedIceServers;
  DateTime? _iceServersExpiry;

  bool get _isCompanion => device.address.role == 'companion';

  void checkConnection() {
    if (_closed) return;
    final socket = _socket;
    if (!_connecting) {
      unawaited(connect());
      return;
    }
    if (!_ready || !_heartbeatSupported || socket == null || _heartbeatId != null) return;
    final id = newToken(16);
    _heartbeatId = id;
    final client = _connectionClient;
    _heartbeatDeadline = Timer(const Duration(seconds: 8), () {
      onDiagnostic?.call('relay_error');
      client?.close(force: true);
      unawaited(socket.close());
    });
    try {
      socket.add(jsonEncode({'type': 'heartbeat', 'requestId': id}));
    } catch (_) {
      client?.close(force: true);
      unawaited(socket.close());
    }
  }

  Future<void> connect() async {
    if (_closed || _connecting) return;
    _connecting = true;
    _reconnect?.cancel();
    final secureRelay = Uri.parse(relayUrl).scheme == 'wss';
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    _connectionClient = http;
    WebSocket? socket;
    Timer? registrationTimeout;
    try {
      final connected = await WebSocket.connect(relayUrl, customClient: http)
          .timeout(Duration(seconds: secureRelay ? 90 : 6));
      socket = connected;
      if (_closed) return;
      _socket = connected;
      connected.pingInterval = const Duration(seconds: 20);
      registrationTimeout = Timer(const Duration(seconds: 20), () {
        if (_closed || _ready) return;
        onDiagnostic?.call('relay_connect_failed');
        http.close(force: true);
        unawaited(connected.close());
      });
      await for (final raw in connected) {
        if (_closed) break;
        if (raw is! String) continue;
        final frame = jsonDecode(raw);
        if (frame is! Map<String, dynamic>) continue;
        final nonce = frame['nonce'];
        if (frame['type'] == 'challenge' && nonce is String && _keyFormat.hasMatch(nonce)) {
          connected.add(jsonEncode({
            'type': 'register', 'id': device.address.id,
            'signature': await device.signChallenge(nonce),
            'heartbeat': 1,
            'ack': 1,
            'deviceStatus': device.address.role,
            if (secureRelay) 'assistRelay': 1,
            if (secureRelay) 'sessionTiming': 1,
            if (onDiagnostic != null && secureRelay) 'diagnostics': 1,
          }));
        } else if (frame['type'] == 'ready') {
          registrationTimeout.cancel();
          _ready = true;
          _fastRetryUsed = false;
          _heartbeatSupported = frame['heartbeat'] == 1;
          _acksSupported = frame['ack'] == 1;
          deviceStatusAvailable = frame['deviceStatus'] == 1;
          assistRelayAvailable = secureRelay && frame['assistRelay'] == 1;
          if (_heartbeatSupported) {
            _connectionCheck ??= Timer.periodic(const Duration(seconds: 25), (_) => checkConnection());
          }
          _diagnosticsSupported = frame['diagnostics'] == 1;
          diagnosticStagesAvailable = _diagnosticsSupported && frame['diagnosticStages'] == 1;
          _sessionTimingAvailable = secureRelay && frame['sessionTiming'] == 1;
          realtimeVoiceAvailable = _isCompanion && secureRelay && frame['realtimeVoice'] == 1;
          _voiceActivitySupported = realtimeVoiceAvailable && frame['realtimeVoiceActivity'] == 1;
          voiceToolsAvailable = realtimeVoiceAvailable && frame['voiceTools'] == 1;
          onReady(true);
        } else if (_ready && frame['type'] == 'heartbeat-ack') {
          if (_heartbeatId != null && frame['requestId'] == _heartbeatId) {
            _heartbeatDeadline?.cancel();
            _heartbeatId = null;
          }
        } else if (_ready && frame['type'] == 'diagnostics-ack') {
          final receipt = _diagnosticReceipt;
          if (receipt != null && !receipt.isCompleted && frame['batch'] == _diagnosticBatch) {
            receipt.complete(frame['accepted'] == true);
          }
        } else if (_ready && frame['type'] == 'voice-search-result') {
          final query = _voiceSearches[frame['queryId']];
          final result = frame['result'];
          if (frame['requestId'] == _voiceRequest?.id && query != null &&
              !query.isCompleted && result is Map<String, dynamic>) {
            query.complete(result);
          }
        } else if (_ready && frame['type'] == 'voice-answer') {
          final request = _voiceRequest;
          final answer = frame['answer'];
          final greeting = frame['greeting'];
          if (request != null && frame['requestId'] == request.id && !request.answer.isCompleted) {
            if (answer is String && answer.startsWith('v=0')) {
              request.answer.complete((sdp: answer, greeting: greeting is String && greeting.runes.length <= 100 ? greeting : null));
            } else {
              request.answer.completeError(switch (frame['error']) {
                'unavailable' => RealtimeVoiceFailure.unavailable,
                'busy' => RealtimeVoiceFailure.busy,
                'rate_limited' => RealtimeVoiceFailure.rateLimited,
                'invalid_offer' => RealtimeVoiceFailure.invalidOffer,
                'timeout' => RealtimeVoiceFailure.timeout,
                _ => RealtimeVoiceFailure.provider,
              });
            }
          }
        } else if (_ready && frame['type'] == 'turn-credentials') {
          _receiveTurnCredentials(frame);
        } else if (_ready) {
          final messageId = frame['messageId'];
          if (frame['type'] == 'event' && _acksSupported &&
              messageId is String && _messageFormat.hasMatch(messageId)) {
            // Confirm at once: a resend after a reconnect is dropped as already seen.
            connected.add(jsonEncode({'type': 'ack', 'messageId': messageId}));
          }
          if (frame['type'] == 'delivery') _receiveDelivery(frame);
          await onFrame(frame);
        }
      }
    } catch (_) {
      if (!_closed) onDiagnostic?.call(_ready ? 'relay_error' : 'relay_connect_failed');
    } finally {
      registrationTimeout?.cancel();
      _connectionCheck?.cancel();
      _connectionCheck = null;
      _heartbeatDeadline?.cancel();
      _heartbeatId = null;
      _heartbeatSupported = false;
      _acksSupported = false;
      deviceStatusAvailable = false;
      assistRelayAvailable = false;
      _connectionClient = null;
      if (_ready && !_closed) onDiagnostic?.call('relay_disconnected');
      _diagnosticsSupported = false;
      diagnosticStagesAvailable = false;
      _sessionTimingAvailable = false;
      voiceToolsAvailable = false;
      realtimeVoiceAvailable = false;
      _voiceActivitySupported = false;
      endRealtimeVoice();
      final receipt = _diagnosticReceipt;
      if (receipt != null && !receipt.isCompleted) receipt.complete(false);
      _socket = null;
      _ready = false;
      for (final request in _turnRequests.values) {
        if (!request.isCompleted) request.complete(fallbackIceServers);
      }
      _turnRequests.clear();
      for (final request in _deliveryRequests.values) {
        if (!request.isCompleted) request.complete(false);
      }
      _deliveryRequests.clear();
      unawaited(socket?.close());
      http.close(force: true);
      _connecting = false;
      if (!_closed) {
        onReady(false);
        final delay = Duration(seconds: _isCompanion && _fastRetryUsed ? 15 : 3);
        _fastRetryUsed = true;
        _reconnect = Timer(delay, connect);
      }
    }
  }

  bool watchDeviceStatus(Peer companion) {
    final socket = _socket;
    if (!deviceStatusAvailable || socket == null) return false;
    try {
      socket.add(jsonEncode({'type': 'device-status-watch', 'companion': companion.id}));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The longest sealed status the relay accepts, in base64 characters.
  static const maxSealedStatusLength = 2048;

  Future<void> publishDeviceStatus(
    Iterable<Peer> members, Map<String, Object?> sample, bool Function() stillCurrent,
  ) async {
    final socket = _socket;
    if (!deviceStatusAvailable || socket == null) return;
    final batch = newToken(16);
    final plain = utf8.encode(jsonEncode(sample));
    final entries = await Future.wait(members.map((peer) async {
      try {
        final sealed = await _aes.encrypt(
          plain, secretKey: await device.keyFor(peer),
          aad: _statusAad(device.address.id, peer.id, batch),
        );
        final encoded = encodeBytes(sealed.concatenation());
        // The relay drops a whole batch with an oversized entry; send liveness alone instead.
        return [peer.id, encoded.length <= maxSealedStatusLength ? encoded : null];
      } catch (_) {
        return [peer.id, null]; // Liveness only when optional details cannot be encrypted.
      }
    }));
    if (_socket != socket || !stillCurrent()) return;
    const pageSize = 8;
    for (var offset = 0; ; offset += pageSize) {
      final last = offset + pageSize >= entries.length;
      socket.add(jsonEncode({
        'type': 'device-status-publish', 'batch': batch,
        'members': entries.skip(offset).take(pageSize).toList(),
        'first': offset == 0, 'last': last,
      }));
      if (last) break;
    }
  }

  Future<Map<String, dynamic>?> openDeviceStatus(Peer companion, Map<String, dynamic> frame) async {
    final batch = frame['batch'];
    final envelope = frame['envelope'];
    if (batch is! String || !_messageFormat.hasMatch(batch) ||
        envelope is! String || envelope.isEmpty || envelope.length > 2048) return null;
    try {
      final secret = await _aes.decrypt(
        SecretBox.fromConcatenation(decodeBytes(envelope), nonceLength: 12, macLength: 16),
        secretKey: await device.keyFor(companion),
        aad: _statusAad(companion.id, device.address.id, batch),
      );
      final sample = jsonDecode(utf8.decode(secret));
      return sample is Map<String, dynamic> ? sample : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> sendSessionTiming(Map<String, Object>? sample) async {
    if (sample == null || !_ready || !_sessionTimingAvailable) return;
    try {
      final version = await _appVersion;
      if (_ready && _sessionTimingAvailable) {
        _socket?.add(jsonEncode({'type': 'session-timing', 'version': version, ...sample}));
      }
    } catch (_) {
      // Performance measurement must not block a session.
    }
  }

  Future<Map<String, dynamic>> searchVoice(String query, {required bool phone}) {
    final previous = _voiceSearchQueue;
    final done = Completer<void>();
    _voiceSearchQueue = done.future;
    return previous.then((_) => _searchVoiceNow(query, phone: phone)).whenComplete(done.complete);
  }

  Future<Map<String, dynamic>> _searchVoiceNow(String query, {required bool phone}) async {
    final request = _voiceRequest;
    final socket = _socket;
    if (!voiceToolsAvailable || request == null || socket == null) return _voiceToolsUnavailable;
    final queryId = newToken(16);
    final result = Completer<Map<String, dynamic>>();
    _voiceSearches[queryId] = result;
    try {
      socket.add(jsonEncode({
        'type': 'voice-search', 'requestId': request.id, 'queryId': queryId,
        'query': query, if (phone) 'phone': true,
      }));
      return await result.future.timeout(
        const Duration(seconds: 26), onTimeout: () => {'status': 'timeout'},
      );
    } catch (_) {
      return _voiceToolsUnavailable;
    } finally {
      _voiceSearches.remove(queryId);
    }
  }

  Future<RealtimeVoiceAnswer> startRealtimeVoice(String mode, String offer, {
    required String nickname, required bool familyMessages, required String requestId,
    Map<String, Object>? profile, bool speakers = false,
  }) async {
    final socket = _socket;
    if (!_ready || socket == null) throw RealtimeVoiceFailure.disconnected;
    if (!realtimeVoiceAvailable) throw RealtimeVoiceFailure.unavailable;
    if (_voiceRequest != null) throw RealtimeVoiceFailure.busy;
    if (utf8.encode(offer).length > 16 * 1024) throw RealtimeVoiceFailure.invalidOffer;
    final id = requestId;
    final request = (id: id, answer: Completer<RealtimeVoiceAnswer>(), ended: Completer<void>());
    final frame = jsonEncode({
      'type': 'voice-start', 'requestId': id, 'mode': mode, 'offer': offer,
      'extendedErrors': true,
      if (voiceToolsAvailable) 'localTime': DateTime.now().toIso8601String(),
      if (nickname.isNotEmpty) 'nickname': nickname,
      if (familyMessages) 'familyMessages': true,
      if (profile != null && profile.isNotEmpty) 'profile': profile,
      // The app names the speaker by voiceprint before each reply.
      if (speakers) 'speakers': true,
      // This app shows names, places and numbers the assistant puts on screen.
      'showDetails': true,
    });
    _voiceRequest = request;
    try {
      socket.add(frame);
      return await request.answer.future.timeout(
        const Duration(seconds: 22),
        onTimeout: () => throw RealtimeVoiceFailure.timeout,
      );
    } on RealtimeVoiceFailure {
      if (_voiceRequest == request) endRealtimeVoice();
      rethrow;
    } on Object {
      // A synchronous socket write failure has no waiter for the completer.
      if (_voiceRequest == request) _voiceRequest = null;
      throw RealtimeVoiceFailure.disconnected;
    }
  }

  void endRealtimeVoice() {
    final request = _voiceRequest;
    if (request == null) return;
    _voiceRequest = null;
    for (final pending in _voiceSearches.values) {
      if (!pending.isCompleted) pending.complete(_voiceToolsUnavailable);
    }
    _voiceSearches.clear();
    _lastVoiceActivity = null;
    request.ended.complete();
    if (!request.answer.isCompleted) request.answer.completeError(RealtimeVoiceFailure.disconnected);
    try {
      _socket?.add(jsonEncode({'type': 'voice-end', 'requestId': request.id}));
    } catch (_) {
      // The relay closes the session when the socket is disconnected.
    }
  }

  void keepRealtimeVoiceActive() {
    final request = _voiceRequest;
    final socket = _socket;
    if (!_voiceActivitySupported || request == null || socket == null) return;
    final now = DateTime.now();
    final last = _lastVoiceActivity;
    if (last != null && now.difference(last) < const Duration(seconds: 25)) return;
    try {
      socket.add(jsonEncode({'type': 'voice-activity', 'requestId': request.id}));
      _lastVoiceActivity = now;
    } catch (_) {
      // The normal relay recovery path handles a closed socket.
    }
  }

  Future<bool> sendDiagnostics(List<Map<String, Object?>> events) async {
    final socket = _socket;
    if (!_diagnosticsSupported || !_ready || socket == null ||
        _diagnosticReceipt != null || Uri.parse(relayUrl).scheme != 'wss') return false;
    final receipt = Completer<bool>();
    final batch = newToken(16);
    _diagnosticReceipt = receipt;
    _diagnosticBatch = batch;
    try {
      socket.add(jsonEncode({'type': 'diagnostics', 'batch': batch, 'events': events}));
      return await receipt.future.timeout(const Duration(seconds: 8), onTimeout: () => false);
    } catch (_) {
      return false;
    } finally {
      _diagnosticReceipt = null;
      _diagnosticBatch = null;
    }
  }

  void close() {
    _closed = true;
    _connectionCheck?.cancel();
    _heartbeatDeadline?.cancel();
    _reconnect?.cancel();
    unawaited(_socket?.close());
  }

  Future<List<Map<String, dynamic>>> iceServers() async {
    final cached = _cachedIceServers;
    if (cached != null && DateTime.now().isBefore(_iceServersExpiry!)) return cached;
    final socket = _socket;
    if (!_ready || socket == null || socket.readyState != WebSocket.open) {
      return fallbackIceServers;
    }
    final requestId = newToken(16);
    final result = Completer<List<Map<String, dynamic>>>();
    _turnRequests[requestId] = result;
    socket.add(jsonEncode({'type': 'turn-request', 'requestId': requestId}));
    try {
      return await result.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () => fallbackIceServers,
      );
    } finally {
      _turnRequests.remove(requestId);
    }
  }

  void _receiveTurnCredentials(Map<String, dynamic> frame) {
    final requestId = frame['requestId'];
    final pending = requestId is String ? _turnRequests[requestId] : null;
    if (pending == null || pending.isCompleted) return;
    final validated = _validateIceServers(frame['iceServers']);
    final servers = validated.isEmpty ? fallbackIceServers : validated;
    final expiry = frame['expiresAt'];
    if (validated.isNotEmpty && expiry is int) {
      final safeExpiry = DateTime.fromMillisecondsSinceEpoch(expiry)
          .subtract(const Duration(minutes: 5));
      if (safeExpiry.isAfter(DateTime.now())) {
        _cachedIceServers = validated;
        _iceServersExpiry = safeExpiry;
      }
    }
    pending.complete(servers);
  }

  List<Map<String, dynamic>> _validateIceServers(Object? raw) {
    if (raw is! List || raw.length > 4) return const [];
    final result = <Map<String, dynamic>>[];
    for (final item in raw) {
      if (item is! Map) return const [];
      final rawUrls = item['urls'];
      final urls = rawUrls is String
          ? [rawUrls]
          : rawUrls is List ? rawUrls.whereType<String>().toList() : <String>[];
      if (urls.isEmpty || urls.length > 8 || urls.any((url) =>
          url.length > 256 || !(url.startsWith('stun:') ||
              url.startsWith('turn:') || url.startsWith('turns:')))) {
        return const [];
      }
      final username = item['username'];
      final credential = item['credential'];
      if (username != null && (username is! String || username.length > 512) ||
          credential != null && (credential is! String || credential.length > 512)) {
        return const [];
      }
      result.add({
        'urls': urls,
        if (username is String) 'username': username,
        if (credential is String) 'credential': credential,
      });
    }
    return result;
  }

  Future<String> send(Peer peer, String kind, String callId, {
    Map<String, dynamic> data = const {},
  }) => _send(peer, kind, callId, data: data);

  Future<bool> sendConfirmed(Peer peer, String kind, String callId, {
    Map<String, dynamic> data = const {},
  }) async {
    final delivered = Completer<bool>();
    final id = await _send(peer, kind, callId, data: data, delivered: delivered);
    try {
      return await delivered.future.timeout(const Duration(seconds: 8), onTimeout: () => false);
    } finally {
      _deliveryRequests.remove(id);
    }
  }

  Future<String> _send(Peer peer, String kind, String callId, {
    required Map<String, dynamic> data,
    Completer<bool>? delivered,
  }) async {
    final id = newToken(16);
    final expiry = DateTime.now().millisecondsSinceEpoch + 25000;
    final sealed = await _aes.encrypt(
      utf8.encode(jsonEncode({...data, 'kind': kind, 'callId': callId})),
      secretKey: await device.keyFor(peer),
      aad: _aad(device.address.id, peer.id, id, expiry),
    );
    if (delivered != null) _deliveryRequests[id] = delivered;
    try {
      _sendEnvelope(peer.id, id, expiry, encodeBytes(sealed.concatenation()));
    } catch (_) {
      _deliveryRequests.remove(id);
      if (delivered != null && !delivered.isCompleted) delivered.complete(false);
      rethrow;
    }
    return id;
  }

  void _receiveDelivery(Map<String, dynamic> frame) {
    final id = frame['messageId'];
    final pending = id is String ? _deliveryRequests[id] : null;
    if (pending == null || pending.isCompleted) return;
    pending.complete(frame['sent'] == true);
  }

  Future<String> sendPairing(String to, PairingAction action, String requestId, {bool memberOnly = false}) async {
    final id = newToken(16);
    final lifetime = action == PairingAction.request || action == PairingAction.invite
        ? pairingRequestLifetime
        : const Duration(seconds: 25);
    final expiry = DateTime.now().add(lifetime).millisecondsSinceEpoch;
    final envelope = await device.sealPairing(action, to, requestId, id, expiry, memberOnly: memberOnly);
    _sendEnvelope(to, id, expiry, envelope);
    return id;
  }

  Future<PairingSignal?> openPairing(Map<String, dynamic> frame) async {
    final id = frame['messageId'];
    final expiry = frame['expiresAt'];
    final envelope = frame['envelope'];
    final now = DateTime.now().millisecondsSinceEpoch;
    if (frame['type'] != 'event' ||
        id is! String || !_messageFormat.hasMatch(id) ||
        expiry is! int || expiry <= now || expiry > now + 60000 ||
        envelope is! String || envelope.length > 2048) return null;
    try {
      final data = jsonDecode(utf8.decode(decodeBytes(envelope)));
      if (data is! Map<String, dynamic>) return null;
      final action = switch (data['action']) {
        'request' => PairingAction.request,
        'accept' => PairingAction.accept,
        'reject' => PairingAction.reject,
        'invite' => PairingAction.invite,
        'inviteAccept' => PairingAction.inviteAccept,
        'inviteReject' => PairingAction.inviteReject,
        _ => null,
      };
      final peerData = data['peer'];
      final requestId = data['requestId'];
      final encodedSignature = data['signature'];
      if (action == null || requestId is! String || !_messageFormat.hasMatch(requestId) ||
          peerData is! Map<String, dynamic> || encodedSignature is! String ||
          encodedSignature.length != 86) return null;
      final peer = Peer.fromJson(peerData);
      final fromFamily = action == PairingAction.request ||
          action == PairingAction.inviteAccept || action == PairingAction.inviteReject;
      if (peer.id != frame['from'] || !isDeviceId(peer.id) ||
          peer.id == device.address.id ||
          peer.role != (fromFamily ? 'family' : 'companion') ||
          device.address.role != (fromFamily ? 'companion' : 'family')) return null;
      final pairing = PairingSignal(action, requestId, peer, expiry);
      final signature = Signature(
        decodeBytes(encodedSignature),
        publicKey: SimplePublicKey(decodeBytes(peer.id), type: KeyPairType.ed25519),
      );
      final valid = await _ed25519.verify(
        pairing._signedPayload(device.address.id, id), signature: signature,
      );
      if (!valid) return null;
      final member = data['memberSignature'];
      if (member == null) return pairing;
      if (!fromFamily || member is! String || member.length != 86) return null;
      final memberVerified = await _ed25519.verify(
        pairing._memberPayload(device.address.id, id),
        signature: Signature(decodeBytes(member), publicKey: signature.publicKey),
      );
      return memberVerified ? PairingSignal(action, requestId, peer, expiry, memberOnly: true) : null;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  void _sendEnvelope(String to, String id, int expiry, String envelope) {
    final socket = _socket;
    if (!_ready || socket == null || socket.readyState != WebSocket.open) {
      throw StateError('Relay disconnected');
    }
    socket.add(jsonEncode({
      'type': 'relay', 'to': to, 'messageId': id,
      'expiresAt': expiry, 'envelope': envelope,
    }));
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

/// Whether [status] fits in a sealed device status: AES-GCM adds 28 bytes, base64 a third.
bool fitsDeviceStatus(Map<String, Object?> status) =>
    ((utf8.encode(jsonEncode(status)).length + 28 + 2) ~/ 3) * 4 <= LiveRelay.maxSealedStatusLength;
