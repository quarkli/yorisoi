import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'mailbox.dart';

class AssistWebSocket {
  AssistWebSocket(
    this.device,
    this.peer,
    this.call, {
    required this.family,
  });

  final Device device;
  final Peer peer;
  final String call;
  final bool family;
  void Function()? _onReady;
  void Function(Uint8List, bool binary)? _onMessage;
  void Function()? _onLost;
  // What arrives before the assistance session takes over this link.
  final _backlog = <(Uint8List, bool)>[];
  Future<void>? _opening;
  final _aead = AesGcm.with256bits();
  final _joined = Completer<bool>();
  Future<void> _writes = Future.value();
  HttpClient? _http;
  WebSocket? _socket;
  SecretKey? _key;
  bool _ready = false;
  bool _closed = false;
  int _sendIndex = 0;
  int _receiveIndex = 0;

  List<int> _context(bool fromFamily, int index) => utf8.encode(
    jsonEncode(['yorisoi.assist.stream.v1', call, fromFamily, index]),
  );

  bool get closed => _closed;

  /// Hands the link to its session; a link opened early may already be ready.
  void bind({
    required void Function() onReady,
    required void Function(Uint8List, bool binary) onMessage,
    required void Function() onLost,
  }) {
    _onReady = onReady;
    _onMessage = onMessage;
    _onLost = onLost;
    if (_ready) onReady();
    for (final (bytes, binary) in _backlog) {
      onMessage(bytes, binary);
    }
    _backlog.clear();
  }

  /// Connects and joins once; later calls wait for the same attempt.
  Future<void> open() => _opening ??= _open();

  Future<void> _open() async {
    final uri = Uri.parse(relayUrl);
    if (uri.scheme != 'wss')
      throw StateError('Assistance requires a secure relay');
    final key = await device.keyFor(peer);
    if (_closed) throw StateError('Remote assistance already ended');
    _key = key;
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    _http = http;
    try {
      final socket = await WebSocket.connect(
        uri.replace(path: '/assist').toString(),
        customClient: http,
      ).timeout(const Duration(seconds: 8));
      if (_closed) {
        unawaited(socket.close());
        throw StateError('Remote assistance already ended');
      }
      _socket = socket;
      socket.pingInterval = const Duration(seconds: 12);
      unawaited(_receive(socket, key));
      if (!await _joined.future.timeout(const Duration(seconds: 30)) ||
          _closed) {
        throw StateError('Remote assistance relay could not join');
      }
    } catch (_) {
      close();
      rethrow;
    }
  }

  Future<void> _receive(WebSocket socket, SecretKey key) async {
    var requested = false;
    try {
      await for (final raw in socket) {
        if (_closed) break;
        if (!_ready && raw is String) {
          final message = jsonDecode(raw);
          final nonce = message['nonce'];
          if (!requested &&
              message['type'] == 'challenge' &&
              nonce is String &&
              isDeviceId(nonce)) {
            final role = family ? 'family' : 'companion';
            final signature = await device.signAssistJoin(
              nonce,
              peer,
              call,
              role,
            );
            if (_closed) return;
            socket.add(
              jsonEncode({
                'type': 'join',
                'id': device.address.id,
                'peer': peer.id,
                'call': call,
                'role': role,
                'signature': signature,
              }),
            );
            requested = true;
          } else if (requested && message['type'] == 'ready') {
            _ready = true;
            _joined.complete(true);
            _onReady?.call();
          } else {
            break;
          }
        } else if (_ready &&
            raw is List<int> &&
            raw.length >= 30 &&
            raw.length <= 16384) {
          final message = await _aead.decrypt(
            SecretBox.fromConcatenation(raw, nonceLength: 12, macLength: 16),
            secretKey: key,
            aad: _context(!family, _receiveIndex++),
          );
          if (_closed) break;
          if (message.length < 2 || message.first > 1) break;
          final bytes = Uint8List.fromList(message.sublist(1));
          final handler = _onMessage;
          if (handler != null) {
            handler(bytes, message.first == 1);
          } else if (_backlog.length < 64) {
            _backlog.add((bytes, message.first == 1));
          } else {
            break;
          }
        } else {
          break;
        }
      }
    } catch (_) {
      // A malformed or unauthenticated frame ends this assistance session.
    } finally {
      final lost = !_closed && _ready;
      close();
      if (lost) _onLost?.call();
    }
  }

  Future<void> send(List<int> bytes, {required bool binary}) {
    final sent = _writes.then((_) async {
      final socket = _socket;
      final key = _key;
      if (_closed || !_ready || socket == null || key == null) {
        throw StateError('Assistance relay is closed');
      }
      final sealed = await _aead.encrypt(
        [binary ? 1 : 0, ...bytes],
        secretKey: key,
        aad: _context(family, _sendIndex++),
      );
      if (_closed) return;
      socket.add(sealed.concatenation());
    });
    _writes = sent.catchError((Object _) {});
    return sent;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _ready = false;
    if (!_joined.isCompleted) _joined.complete(false);
    unawaited(_socket?.close());
    _http?.close(force: true);
  }
}
