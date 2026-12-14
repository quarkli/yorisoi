import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_info.dart';
import 'package:yorisoi/session_timing.dart';
import 'package:yorisoi/realtime_responses.dart';
import 'package:yorisoi/voice_details.dart';
import 'package:yorisoi/voice_tools.dart';

void main() {
  test('weather response includes the result and an isolated readback input', () {
    const text = '台北今天多雲，氣溫 18 到 22 度。';
    final event = voiceToolOutput('weather', 'ok', text: text);
    final item = event['item'] as Map;
    expect(jsonDecode(item['output'] as String), {'status': 'ok', 'text': text});
    final readback = voiceReadback(text);
    expect(readback['conversation'], 'none');
    expect(readback['output_modalities'], ['audio']);
    expect(readback['tool_choice'], 'none');
    final input = (readback['input'] as List).single as Map;
    expect((input['content'] as List).single['text'], text);
  });

  test('readback distinguishes a response from audible playback', () async {
    final sent = <Map<String, Object?>>[];
    final replies = RealtimeResponses((event) async => sent.add(event));
    final outcome = replies.request(voiceReadback('天氣是晴天。'), waitForAudio: true);
    final id = sent.single['event_id'];
    replies.created({'id': 'weather-response', 'metadata': {'yorisoi_request': id}});
    replies.audioStarted('weather-response');
    expect(await outcome, isTrue);
    replies.done({'id': 'weather-response', 'status': 'completed'});
    final failure = replies.request(voiceReadback('這句沒有播放。'), waitForAudio: true);
    final nextId = sent.last['event_id'];
    replies.created({'id': 'failed-response', 'metadata': {'yorisoi_request': nextId}});
    replies.done({'id': 'failed-response', 'status': 'failed'});
    expect(await failure, isFalse);
  });

  test('reminder times use the device local date and reject invalid dates', () {
    final now = DateTime(2026, 12, 13, 23, 45);
    expect(parseReminderTime('2026-12-14T09:00', now), DateTime(2026, 12, 14, 9));
    expect(parseReminderTime('2026-12-13T09:00', now), isNull);
    expect(parseReminderTime('2026-12-14T25:00', now), isNull);
    expect(parseReminderTime('2027-02-30T09:00', now), isNull);
    expect(parseReminderTime('2026-12-14T09:00Z', now), isNull);
  });

  test('timing emits one sample with stages measured before completion', () {
    final timing = SessionTiming('one-attempt', 'voice', 'webrtc');
    timing.mark('ice_ready');
    final sample = timing.finish('connected')!;
    expect(sample['outcome'], 'connected');
    expect((sample['stages'] as Map)['ice_ready'], lessThanOrEqualTo(sample['elapsedMs'] as int));
    timing.mark('listening');
    expect((sample['stages'] as Map).keys, ['ice_ready']);
    expect(timing.finish('ended'), isNull);
  });

  test('weather gives the assistant facts and a short city name, not a script', () {
    const place = WeatherPlace('臺北市・臺灣省・臺灣', 25.05, 121.53);
    expect(place.shortName, '臺北市');
    final report = weatherReport(place.shortName, 'today', {
      'daily': {
        'weather_code': [53, 0], 'temperature_2m_min': [17.6, 15.0],
        'temperature_2m_max': [21.4, 25.0], 'precipitation_probability_max': [80, 0],
      },
    });
    expect(report.facts, {
      'city': '臺北市', 'when': '今天', 'condition': '毛毛雨',
      'lowC': 18, 'highC': 21, 'rainChancePercent': 80,
    });
    expect(report.spoken, isNot(contains('臺灣省')));
    final now = weatherReport('臺北市', 'now', {'current': {'weather_code': 0, 'temperature_2m': 20.6}});
    expect(now.facts['temperatureC'], 21);
  });

  test('tool facts are answered in the conversation instead of read back verbatim', () {
    final event = voiceToolOutput('call', 'ok', text: '畫面文字', facts: {'city': '臺北市'});
    final output = jsonDecode((event['item'] as Map)['output'] as String) as Map;
    expect(output['facts'], {'city': '臺北市'});
    expect(output.containsKey('text'), isFalse);
    expect(output['how_to_answer'], contains('不是要念的稿子'));
    final answer = voiceToolAnswer();
    expect(answer.containsKey('conversation'), isFalse);
    expect(answer.containsKey('input'), isFalse);
    expect(answer.containsKey('instructions'), isFalse);
    expect(answer['output_modalities'], ['audio']);
  });

  test('a reply that never becomes audible is cancelled and its audio cleared', () async {
    final sent = <Map<String, Object?>>[];
    final replies = RealtimeResponses((event) async => sent.add(event));
    final outcome = replies.request(voiceToolAnswer(),
        waitForAudio: true, audioTimeout: const Duration(milliseconds: 20));
    replies.created({'id': 'slow', 'metadata': {'yorisoi_request': sent.single['event_id']}});
    expect(await outcome, isFalse);
    expect(sent.map((event) => event['type']),
        ['response.create', 'response.cancel', 'output_audio_buffer.clear']);
  });

  test('a tool answer may show details but call no other tool', () {
    final answer = voiceToolAnswer(details: true);
    expect(answer['tool_choice'], 'auto');
    expect((answer['tools'] as List).single, same(voiceDetailsTool));
    expect(voiceToolAnswer()['tool_choice'], 'none');
    expect(voiceToolAnswer().containsKey('tools'), isFalse);
  });

  test('a completed reply without a message is reported silent at once', () async {
    final sent = <Map<String, Object?>>[];
    final replies = RealtimeResponses((event) async => sent.add(event));
    final outcome = replies.request(voiceToolAnswer(details: true), waitForAudio: true);
    replies.created({'id': 'tool-only', 'metadata': {'yorisoi_request': sent.single['event_id']}});
    replies.done({'id': 'tool-only', 'status': 'completed', 'output': [
      {'type': 'function_call', 'name': 'show_details', 'call_id': 'c', 'status': 'completed'},
    ]});
    expect(await outcome, isFalse);
    expect(replies.lastSilent, isTrue);
    expect(sent.map((event) => event['type']), ['response.create']);

    final spoken = replies.request(voiceToolAnswer(), waitForAudio: true);
    expect(replies.lastSilent, isFalse);
    replies.created({'id': 'spoken', 'metadata': {'yorisoi_request': sent.last['event_id']}});
    replies.done({'id': 'spoken', 'status': 'completed', 'output': [
      {'type': 'message', 'role': 'assistant', 'content': []},
    ]});
    replies.audioStarted('spoken');
    expect(await spoken, isTrue);
  });

  test('details keep short known items in order without repeats', () {
    final details = parseVoiceDetails(jsonEncode({'items': [
      {'kind': 'business', 'text': ' 臺大醫院 '},
      {'kind': 'phone', 'text': '02-2312-3456'},
      {'kind': 'phone', 'text': '02-2312-3456'},
      {'kind': 'address', 'text': '臺北市中正區中山南路 7 號'},
      {'kind': 'secret', 'text': '不明種類'},
      {'kind': 'person', 'text': '亂\n碼'},
      {'kind': 'place', 'text': 'x' * 81},
    ]}));
    expect(details, [
      (kind: VoiceDetailKind.business, text: '臺大醫院'),
      (kind: VoiceDetailKind.phone, text: '02-2312-3456'),
      (kind: VoiceDetailKind.address, text: '臺北市中正區中山南路 7 號'),
    ]);
    expect(parseVoiceDetails('not json'), isNull);
    expect(parseVoiceDetails(jsonEncode({'items': 'x'})), isNull);
    final many = parseVoiceDetails(jsonEncode({'items': [
      for (var i = 0; i < 9; i++) {'kind': 'place', 'text': '地點$i'},
    ]}));
    expect(many, hasLength(maxVoiceDetails));
  });

  test('a completed spoken reply counts as heard even without a start event', () async {
    final sent = <Map<String, Object?>>[];
    final replies = RealtimeResponses((event) async => sent.add(event));
    final outcome = replies.request(voiceReadback('我會跟家人說，請回電。'), waitForAudio: true);
    replies.created({'id': 'queued', 'metadata': {'yorisoi_request': sent.single['event_id']}});
    replies.done({'id': 'queued', 'status': 'completed', 'output': [
      {'type': 'message', 'role': 'assistant', 'content': [{'type': 'output_audio'}]},
    ]});
    expect(await outcome, isTrue);
    expect(replies.lastSilent, isFalse);
    expect(sent.map((event) => event['type']), ['response.create']);
  });

  test('weather can be asked for any Taiwan county by its spoken name', () {
    String? name(String query) => taiwanWeatherPlace(query)?.name;
    expect(name('宜蘭'), '宜蘭縣');
    expect(name('花蓮縣'), '花蓮縣');
    expect(name('花蓮市'), '花蓮縣');
    expect(name('台中'), '臺中市');
    expect(name('臺北市'), '臺北市');
    expect(name('新竹'), '新竹市');
    expect(name('新竹縣'), '新竹縣');
    expect(name('嘉義縣'), '嘉義縣');
    expect(name('台東天氣'), '臺東縣');
    expect(name('馬祖'), '連江縣');
    expect(name('東京'), isNull);
  });

  test('weather covers any day within the forecast, alone or as a range', () {
    final today = DateTime(2026, 12, 14);
    expect(weatherDayOffset('now', today), 0);
    expect(weatherDayOffset('tomorrow', today), 1);
    expect(weatherDayOffset('2026-12-16', today), 2);
    expect(weatherDayOffset('2026-12-29', today), 15);
    expect(weatherDayOffset('2026-12-30', today), isNull);
    expect(weatherDayOffset('2026-12-13', today), isNull);
    expect(weatherDayOffset('後天', today), isNull);
    final daily = {
      'time': ['2026-12-14', '2026-12-15', '2026-12-16', '2026-12-17'],
      'weather_code': [0, 3, 61, 0], 'temperature_2m_min': [15, 16, 17, 18],
      'temperature_2m_max': [20, 21, 22, 23], 'precipitation_probability_max': [0, 10, 70, 5],
    };
    final after = weatherReport('宜蘭縣', '2026-12-16', {'daily': daily}, today: today);
    expect(after.facts, {
      'city': '宜蘭縣', 'when': '後天', 'condition': '有雨',
      'lowC': 17, 'highC': 22, 'rainChancePercent': 70,
    });
    final range = weatherReport('宜蘭縣', '2026-12-16', {'daily': daily}, days: 2, today: today);
    final days = range.facts['days'] as List;
    expect(days.map((day) => (day as Map)['when']), ['後天', '12 月 17 日（星期四）']);
  });
}
