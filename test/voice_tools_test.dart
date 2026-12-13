import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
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
}
