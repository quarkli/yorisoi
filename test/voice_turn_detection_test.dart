import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/realtime_voice_panel.dart';

void main() {
  test('while the assistant speaks, only clear speech interrupts it', () {
    final guarded = voiceTurnDetection(replies: true, assistantSpeaking: true)!;
    expect(guarded['type'], 'server_vad');
    expect(guarded['threshold'], greaterThanOrEqualTo(0.8));
    expect(guarded['interrupt_response'], true);
    expect(guarded['create_response'], true);
  });

  test('in an ordinary conversation, voices over the assistant are held for the app', () {
    final held = voiceTurnDetection(replies: true, assistantSpeaking: true, holdTurns: true)!;
    expect(held['type'], 'server_vad');
    expect(held['interrupt_response'], false);
    expect(held['create_response'], false);
  });

  test('otherwise the semantic detector listens as before', () {
    expect(voiceTurnDetection(replies: true, assistantSpeaking: false),
        {'type': 'semantic_vad', 'eagerness': 'low', 'create_response': true, 'interrupt_response': true});
    expect(voiceTurnDetection(replies: false, assistantSpeaking: false)!['type'], 'server_vad');
    expect(voiceTurnDetection(replies: false, assistantSpeaking: true)!['create_response'], false);
  });

  test('with local detection the server detector is off during playback, as it cuts playback', () {
    expect(voiceTurnDetection(replies: true, assistantSpeaking: true, holdTurns: true, localDetection: true),
        isNull);
    expect(voiceTurnDetection(replies: true, assistantSpeaking: false, holdTurns: true, localDetection: true),
        isNotNull);
    expect(voiceTurnDetection(replies: true, assistantSpeaking: true, localDetection: true), isNotNull);
  });

  test('the app answers ordinary turns itself when it names the speaker', () {
    expect(voiceTurnDetection(replies: true, assistantSpeaking: false, appReplies: true)?['create_response'], isFalse);
    expect(voiceTurnDetection(replies: true, assistantSpeaking: false)?['create_response'], isTrue);
    expect(voiceTurnDetection(replies: false, assistantSpeaking: false, appReplies: true)?['create_response'], isFalse);
  });
}
