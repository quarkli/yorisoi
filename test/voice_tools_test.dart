import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/session_timing.dart';
import 'package:yorisoi/voice_tools.dart';

void main() {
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
