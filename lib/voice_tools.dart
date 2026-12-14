import 'dart:convert';

import 'package:flutter/services.dart';

import 'companion_info.dart';
import 'mailbox.dart';

const voiceOrganizer = MethodChannel('yorisoi/voice_organizer');

const assistantToolNames = {
  'voice_weather', 'voice_search', 'voice_public_phone',
  'voice_reminder', 'voice_save_memo', 'voice_list_memos',
};

/// [spoken] is shown on screen and used for the local fallback voice; [facts] is
/// what the assistant receives to compose its own answer.
typedef AssistantToolResult = ({
  String status, String spoken, Map<String, Object?>? facts,
  List<({String title, String url})> sources, String? settings,
});

AssistantToolResult _reply(String status, String spoken, {String? settings,
    Map<String, Object?>? facts, List<({String title, String url})> sources = const []}) =>
    (status: status, spoken: spoken, facts: facts, settings: settings, sources: sources);

DateTime? parseReminderTime(Object? raw, DateTime now) {
  if (raw is! String ||
      !RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}$').hasMatch(raw)) return null;
  final value = DateTime.tryParse(raw);
  if (value == null || !value.isAfter(now) ||
      value.difference(now) > const Duration(days: 366) ||
      !value.toIso8601String().startsWith(raw)) return null;
  return value;
}

String _sayTime(DateTime time) {
  final hour = time.hour % 12 == 0 ? 12 : time.hour % 12;
  final minute = time.minute == 0 ? '' : '${time.minute} 分';
  return '${time.month} 月 ${time.day} 日${time.hour < 12 ? '上午' : '下午'} $hour 點$minute';
}

Future<AssistantToolResult> runAssistantTool(
  String name, String id, Object? raw, LiveRelay? relay, WeatherPlace? place,
) async {
  try {
    final decoded = raw is String ? jsonDecode(raw) : null;
    if (decoded is! Map) return _reply('invalid', '我沒有聽清楚，請再說一次。');
    switch (name) {
      case 'voice_weather':
        final day = decoded['day'];
        if (day is! String || weatherDayOffset(day, DateTime.now()) == null) {
          return _reply('out_of_range', '天氣預報只能查今天起兩週內，請問要查哪一天？',
              facts: {'hint': '天氣預報涵蓋今天起 $weatherForecastReach 天內，day 用 YYYY-MM-DD。'});
        }
        final days = int.tryParse('${decoded['days'] ?? 1}') ?? 1;
        final named = decoded['place'];
        var target = place;
        if (named is String && named.trim().isNotEmpty) {
          if (named.length > 40) return _reply('invalid', '請再說一次要查哪裡的天氣。');
          target = await weatherPlaceFor(named);
          if (target == null) {
            return _reply('place_not_found', '我找不到$named的天氣資料。',
                facts: {'place': named, 'hint': '這個地點查不到天氣資料，可以改用 voice_search 查「$named 天氣」。'});
          }
        }
        if (target == null) return _reply('no_city', '請先在陪伴端設定裡選擇天氣城市。');
        final report = await voiceWeather(target, day, days: days.clamp(1, 7));
        return _reply('ok', report.spoken, facts: report.facts);
      case 'voice_search':
      case 'voice_public_phone':
        final query = decoded['query'];
        if (query is! String || query.trim().length < 2 || query.length > 180) {
          return _reply('invalid', '請再說一次你想查的名稱或問題。');
        }
        final result = await relay?.searchVoice(query, phone: name == 'voice_public_phone');
        final text = result?['text'];
        if (result?['status'] == 'ok' && text is String && text.isNotEmpty) {
          final sources = <({String title, String url})>[];
          for (final source in (result?['sources'] as List? ?? const []).whereType<Map>().take(3)) {
            final url = source['url'];
            final title = source['title'];
            if (url is String && title is String && Uri.tryParse(url)?.scheme == 'https') {
              sources.add((title: title, url: url));
            }
          }
          return _reply('ok', text, sources: sources, facts: {'question': query, 'findings': text});
        }
        final failure = result?['status'];
        return switch (failure) {
          'not_found' => _reply('not_found', '我暫時找不到能確認的資料。'),
          'timeout' => _reply('timeout', '這次查詢等得有點久，請再試一次。'),
          'busy' => _reply('busy', '查詢服務目前忙碌，請稍後再試。'),
          _ => _reply('unavailable', '現在查詢服務暫時無法使用，請稍後再試。'),
        };
      case 'voice_list_memos':
        final result = await voiceOrganizer.invokeMapMethod<String, dynamic>('listMemos', {});
        final memos = (result?['memos'] as List? ?? const []).whereType<String>().take(5).toList();
        if (result?['status'] != 'ok') return _reply('unavailable', '目前無法讀取備忘。');
        return _reply('ok', memos.isEmpty ? '目前沒有備忘。' : '最近的備忘是：${memos.join('。')}');
      case 'voice_save_memo':
      case 'voice_reminder':
        final text = decoded['text'];
        if (text is! String || text.trim().isEmpty || text.runes.length > 120) {
          return _reply('invalid', '請用一句話再告訴我你要記下的事。');
        }
        if (name == 'voice_save_memo') {
          final result = await voiceOrganizer.invokeMapMethod<String, dynamic>('saveMemo', {'text': text, 'id': id});
          return result?['status'] == 'ok'
              ? _reply('ok', '已記下：$text。')
              : _reply('unavailable', '這次沒有存下備忘，請稍後再試。');
        }
        final time = parseReminderTime(decoded['time'], DateTime.now());
        if (time == null) return _reply('invalid_time', '請再告訴我，要在哪一天的幾點提醒你？');
        final result = await voiceOrganizer.invokeMapMethod<String, dynamic>('setReminder', {
          'id': id, 'text': text, 'time': time.millisecondsSinceEpoch,
        });
        if (result?['status'] == 'notifications_disabled') {
          return _reply('notifications_disabled', '請先開啟通知權限，再重新設定提醒。',
              settings: 'notificationSettings');
        }
        if (result?['status'] != 'ok') return _reply('unavailable', '這次沒有設好提醒，請稍後再試。');
        final near = result?['exact'] == true ? '' : '左右';
        final at = _sayTime(time);
        return _reply('ok', '已設定提醒，$at$near，提醒你$text。',
            settings: near.isEmpty ? null : 'alarmSettings');
      default:
        return _reply('unavailable', '目前無法完成這個要求。');
    }
  } catch (_) {
    return _reply('unavailable', '現在無法完成這個要求，請稍後再試。');
  }
}
