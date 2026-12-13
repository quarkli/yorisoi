import 'dart:async';
import 'dart:convert';

class FamilyHelpMessage {
  FamilyHelpMessage(this.id, this.text, this.sentAt, {
    this.unread = true, this.deleted = false, this.emergency = false,
  });

  static const lifetime = Duration(hours: 24);
  static const retention = Duration(days: 30);
  static const limit = 100;
  static final _token = RegExp(r'^[A-Za-z0-9_-]{22}$');
  static final _control = RegExp(r'[\x00-\x1f\x7f\u200b-\u200f\u202a-\u202e\u2066-\u2069]');
  final String id;
  final String text;
  final int sentAt;
  final bool unread;
  final bool deleted;
  final bool emergency;

  bool expiredAt(int now) => now - sentAt >= lifetime.inMilliseconds;

  static String? summary(Object? value) {
    if (value is! String) return null;
    final text = value.trim();
    if (text.isEmpty || text.runes.length > 120 || _control.hasMatch(text)) return null;
    return text;
  }

  static FamilyHelpMessage? decode(Object? id, Object? value, int now) {
    if (id is! String || !_token.hasMatch(id) || value is! Map) return null;
    final deleted = value['deleted'] == true;
    final text = summary(value['text']) ?? (deleted ? '' : null);
    final sentAt = value['sentAt'];
    if (text == null || sentAt is! int || sentAt <= 0 || sentAt > now + 60000) return null;
    final message = FamilyHelpMessage(
      id, text, sentAt, unread: value['unread'] != false,
      deleted: deleted,
      emergency: value['emergency'] == true,
    );
    return now - sentAt >= retention.inMilliseconds ? null : message;
  }

  Map<String, Object> toJson() => {
    'text': text, 'sentAt': sentAt, 'unread': unread, if (emergency) 'emergency': true,
  };
}

enum FamilyHelpResult { delivered, queued, noFamily, unavailable }

enum VoiceHelpConsent {
  send, cancel, unclear;

  static VoiceHelpConsent fromTranscript(Object? value) {
    if (value is! String || value.contains('？') || value.contains('?')) return unclear;
    final phrase = value
        .replaceAll(RegExp(r'[\s，。！？、,.!?]'), '')
        .replaceAll('发送', '發送')
        .replaceAll('发给', '發給')
        .replaceAll('请', '請')
        .replaceAll('确认', '確認')
        .replaceAll('帮', '幫');
    if (const {
      '不用改', '不用修改', '沒有要改', '沒要改', '就這樣', '這樣就好', '原本就好',
      '這樣可以', '對就這樣', '好就這樣', '對不用改', '沒有要補充',
    }.contains(phrase)) return send;
    if (const {
      '取消', '不要送', '不要送出', '不要發送', '不發送', '先不要送',
      '先不要發送', '不用了', '不必了', '取消發送', '取消送出', '不用送了', '不用傳了', '不要傳給家人',
    }.contains(phrase)) return cancel;
    final explicit = RegExp(
      r'^(?:(?:好|對|對的|可以|是|是的|確認)(?:的)?)?(?:請)?(?:幫我)?(?:確認)?'
      r'(?:發送|送出|發給家人|傳給家人|發給我的家人|送給家人)'
      r'(?:這則(?:訊息)?|這個(?:訊息)?|訊息)?(?:給(?:我的)?家人)?(?:吧|謝謝)?$',
    );
    return explicit.hasMatch(phrase) ? send : unclear;
  }
}

class FamilyMessageReview {
  FamilyMessageReview(this.onSilence, {this.correctionWindow = const Duration(seconds: 5)});

  final void Function() onSilence;
  final Duration correctionWindow;
  Timer? _timer;

  void heardDraft() {
    pause();
    _timer = Timer(correctionWindow, () {
      _timer = null;
      onSilence();
    });
  }

  void pause() {
    _timer?.cancel();
    _timer = null;
  }
}

class FamilyHelpStorage {
  FamilyHelpStorage(this.read, this.write);
  final Future<String?> Function(String key) read;
  final Future<void> Function(String key, String value) write;
  Future<void> _pending = Future<void>.value();

  Future<T> change<T>(String key, T Function(Map<String, dynamic>) operation) {
    final result = _pending.then((_) async {
      final raw = await read(key);
      final stored = raw == null ? null : jsonDecode(raw);
      final entries = stored is Map<String, dynamic> ? stored : <String, dynamic>{};
      final before = jsonEncode(entries);
      final value = operation(entries);
      final after = jsonEncode(entries);
      if (before != after) await write(key, after);
      return value;
    });
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }
}
