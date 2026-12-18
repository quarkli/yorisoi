import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/voice_barge_in.dart';
import 'package:yorisoi/zh_variants.dart';

void main() {
  const said = ['今天台北會下毛毛雨，大約二十一度，出門記得帶傘。'];
  const short = Duration(milliseconds: 300);
  const long = Duration(seconds: 2);

  test('the assistant hearing its own words keeps talking', () {
    expect(judgeBargeIn('台北會下毛毛雨大約二十一度', said, speech: long), BargeInVerdict.echo);
    // Echo comes back blurred: a few wrong characters still count as echo.
    expect(judgeBargeIn('今天台北會下毛雨，大約二十度', said, speech: long), BargeInVerdict.echo);
    expect(judgeBargeIn('帶傘', said, speech: short), BargeInVerdict.echo);
  });

  test('someone saying something else stops it', () {
    expect(judgeBargeIn('那明天高雄呢', said, speech: long), BargeInVerdict.interrupt);
    expect(judgeBargeIn('等一下', said, speech: short), BargeInVerdict.interrupt);
    // Its words with more said after them: someone is talking.
    expect(judgeBargeIn('出門記得帶傘，那我要不要穿外套比較好呢', said, speech: long),
        BargeInVerdict.interrupt);
  });

  test('too little caught: noise is ignored, speech is asked again', () {
    expect(judgeBargeIn(null, said, speech: short), BargeInVerdict.ignore);
    expect(judgeBargeIn('', said, speech: long), BargeInVerdict.repeat);
    expect(judgeBargeIn('喂', said, speech: short), BargeInVerdict.repeat);
  });

  test('recent speech covers finished replies and the one being spoken', () {
    var now = DateTime(2026, 12, 18, 12);
    final speech = AssistantSpeech(now: () => now);
    speech.finished('a', '第一句話');
    speech.delta('b', '正在說');
    speech.delta('b', '的第二句');
    expect(speech.recent, ['第一句話', '正在說的第二句']);
    now = now.add(const Duration(seconds: 31));
    expect(speech.recent, ['正在說的第二句']);
    speech.finished('b', null);
    expect(speech.recent, ['正在說的第二句']);
  });

  test('a transcript in Simplified characters still matches the Traditional words', () {
    expect(judgeBargeIn('李爷爷你好，有什么事', ['李爺爺你好！有什麼事？'], speech: long), BargeInVerdict.echo);
    expect(echoScore('记得带伞', said), 1.0);
  });

  test('the script map converts common Traditional words', () {
    expect(toSimplified('今天天氣怎麼樣？記得帶傘，後來裡面發現'), '今天天气怎么样？记得带伞，后来里面发现');
  });
}
