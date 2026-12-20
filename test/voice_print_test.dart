import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/voice_print.dart';
import 'package:yorisoi/voice_print_settings.dart';

void main() {
  test('enrollment status reads people and model state', () {
    final status = VoicePrintPeople.fromMap({
      'model': 'ready',
      'calibrate': false,
      'people': [
        {'id': 'a', 'name': '老爹', 'role': 'elder', 'adapted': ['docked']},
        {'id': 'b', 'name': '小平', 'role': 'family'},
      ],
    });
    expect(status.model, 'ready');
    expect(status.calibrate, isFalse);
    expect(status.people.map((person) => person.name), ['老爹', '小平']);
    expect(status.people.first.adapted, ['docked']);
    expect(status.people.last.adapted, isEmpty);
  });

  test('enrollment asks for four short sentences', () {
    expect(enrollmentSentences, hasLength(4));
    for (final sentence in enrollmentSentences) {
      expect(sentence.length, inInclusiveRange(10, 20));
    }
  });

  testWidgets('the page lists enrolled people from the tablet', (tester) async {
    const channel = MethodChannel('yorisoi/voiceprint');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => {
          'model': 'ready',
          'calibrate': true,
          'people': [
            {'id': 'a', 'name': '老爹', 'role': 'elder', 'adapted': ['handheld', 'docked'], 'trained': ['docked']},
          ],
        });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const MaterialApp(home: VoicePrintSettingsPage(elderName: '老爹')));
    await tester.pumpAndSettle();
    expect(find.text('老爹'), findsOneWidget);
    expect(find.text('長輩本人\n接底座：已訓練・手持：自動適應'), findsOneWidget);
    expect(find.text('加強訓練'), findsOneWidget);
    expect(find.text('新增聲紋'), findsOneWidget);
  });
}
