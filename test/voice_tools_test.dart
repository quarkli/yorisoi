import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_info.dart';
import 'package:yorisoi/session_timing.dart';
import 'package:yorisoi/realtime_responses.dart';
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
}
