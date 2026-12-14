import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/voice_echo.dart';

void main() {
  const said = ['今天台北會下毛毛雨，大約二十一度，出門記得帶傘。'];

  test('the assistant’s own words heard again count as echo', () {
    expect(looksLikeEcho('今天台北會下毛毛雨', said), isTrue);
    expect(looksLikeEcho('大約二十一度出門記得帶傘', said), isTrue);
    // A transcription that drifts a little still matches most character pairs.
    expect(looksLikeEcho('今天台北會下毛毛語，大約二十一度', said), isTrue);
  });

  test('real replies are not echo', () {
    expect(looksLikeEcho('那明天呢', said), isFalse);
    expect(looksLikeEcho('好', said), isFalse);
    expect(looksLikeEcho('對', said), isFalse);
    expect(looksLikeEcho('我想問附近有沒有藥局', said), isFalse);
    // Repeating one word of the answer back is a real question.
    expect(looksLikeEcho('毛毛雨要帶什麼傘比較好', said), isFalse);
    expect(looksLikeEcho('今天台北會下毛毛雨', const []), isFalse);
  });

  test('spoken transcripts are read from finished responses', () {
    expect(spokenTranscript({'output': [
      {'type': 'function_call', 'name': 'voice_weather'},
      {'type': 'message', 'content': [
        {'type': 'output_audio', 'transcript': ' 今天會下雨。 '},
      ]},
    ]}), '今天會下雨。');
    expect(spokenTranscript({'output': []}), isNull);
    expect(spokenTranscript('not a response'), isNull);
  });
}
