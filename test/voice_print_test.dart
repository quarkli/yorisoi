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

  test('a speaker is named when the device matched them, or as unknown after long speech', () {
    final elder = speakerNote({'id': 'a', 'name': '爸爸', 'role': 'elder', 'similarity': 40, 'margin': 25,
        'speechMs': 900, 'matched': true});
    expect(elder?.key, 'a');
    expect(elder?.text, contains('長輩本人'));
    expect(elder?.text, contains('"爸爸"'));
    final family = speakerNote({'id': 'b', 'name': '小美', 'role': 'family', 'similarity': 30, 'margin': 5,
        'session': 72, 'speechMs': 2000, 'matched': true});
    expect(family?.text, contains('家人 "小美"'));
    // Not matched: unsure, the assistant keeps the last speaker.
    expect(speakerNote({'id': 'b', 'name': '小美', 'role': 'family', 'similarity': 60, 'margin': 4, 'speechMs': 3000}), isNull);
    // A family member's quieter 1.6 s turn scored 28 before: not a stranger.
    expect(speakerNote({'id': 'b', 'name': '小美', 'role': 'family', 'similarity': 28, 'margin': 8, 'speechMs': 1700}), isNull);
    // Sounds like someone heard earlier in this conversation: not a stranger.
    expect(speakerNote({'id': 'b', 'name': '小美', 'role': 'family', 'similarity': 20, 'margin': 4, 'session': 55,
        'speechMs': 4000}), isNull);
    expect(speakerNote({'id': 'b', 'name': '小美', 'role': 'family', 'similarity': 20, 'margin': 4, 'session': 30,
        'speechMs': 4000})?.key, 'unknown');
    expect(speakerNote({'speechMs': 400}), isNull);
    expect(speakerNote(null), isNull);
  });
}
