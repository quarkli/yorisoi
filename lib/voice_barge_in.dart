/// Decides what a voice heard while the assistant speaks was.
///
/// The tablet speaker leaks the assistant's voice back into the microphone. While
/// the assistant speaks, what the microphone hears is held, transcribed, and
/// compared with what the assistant said: its own words are ignored, anything
/// else is someone talking to it.
library;

import 'zh_variants.dart';

enum BargeInVerdict {
  /// The assistant's own voice picked up again: ignore it and keep talking.
  echo,

  /// Too little to judge, such as a short noise: ignore it and keep talking.
  ignore,

  /// Someone else is talking: stop and answer them.
  interrupt,

  /// Someone talked but too little was caught to answer: stop and ask again.
  repeat,

  /// A listener's acknowledgement such as 嗯, 好, 是的 or 哦: keep talking.
  backchannel,
}

// Acknowledgements that do not change the conversation, in Simplified characters
// (transcripts are compared in Simplified).
final _backchannel = RegExp(
    r'^(?:嗯哼|嗯|恩|啊|阿|呀|哦|喔|噢|欸|诶|哎|唉|呵|哈|嘿|好的|好|是的|是啊|是|对啊|对|没错|行|'
    r'了解|知道了|知道|明白|可以|的|ok|okay)+$');

/// Whether [heard] is only acknowledgements such as 嗯, 好, 是的 or 哦.
bool isBackchannel(String heard) {
  final text = _characters(heard).join().toLowerCase();
  return text.isNotEmpty && _backchannel.hasMatch(text);
}

// Short words that mean "stop" or "wait", in Simplified characters. Under
// [unclearSpeech] only these stop the assistant: noise and echo fragments
// transcribe as short words too.
final _stopWords = RegExp(
    r'^(?:停|等一下|等一等|等等|等下|不对|不是|不要|别说了|别讲了|暂停|够了|安静|喂|慢点|错了)+$');

/// Whether [heard] is only a short "stop" or "wait" such as 等一下 or 不對.
bool isStopWord(String heard) {
  final text = _characters(heard).join();
  return text.isNotEmpty && _stopWords.hasMatch(text);
}

final _ignored = RegExp(r'[\s\p{P}\p{S}]', unicode: true);

// Transcripts may come back in Simplified characters while the assistant
// speaks in Traditional ones: compare both in Simplified.
List<String> _characters(String text) =>
    toSimplified(text).replaceAll(_ignored, '').runes.map(String.fromCharCode).toList();

List<String> _pairs(List<String> characters) => [
      for (var index = 0; index + 1 < characters.length; index++)
        characters[index] + characters[index + 1],
    ];

/// Share of the heard text's character pairs that must appear in what the
/// assistant said for it to count as the assistant's own voice.
const echoOverlap = 0.6;

/// Speech this long that could not be transcribed was someone talking.
const unclearSpeech = Duration(milliseconds: 800);

/// Voices quieter than this peak level (dBFS, after echo cancellation) are echo
/// or room noise: someone talking to the tablet peaks around -5 to -12.
const quietVoice = -20;

/// Quiet voices shorter than this are not taken as someone talking.
const quietSpeech = Duration(milliseconds: 1500);

BargeInVerdict judgeBargeIn(String? heard, Iterable<String> spoken, {
  required Duration speech, int? level,
}) {
  final characters = _characters(heard ?? '');
  if (characters.isEmpty) {
    if (level != null && level <= quietVoice) return BargeInVerdict.ignore;
    return speech >= unclearSpeech ? BargeInVerdict.repeat : BargeInVerdict.ignore;
  }
  if (isBackchannel(heard!)) return BargeInVerdict.backchannel;
  if (!isStopWord(heard)) {
    // Transcription turns a burst of echo or noise into words, even whole
    // phrases: too short or too quiet, it is not someone talking.
    if (speech < unclearSpeech) {
      final all = spoken.map(_characters).expand((text) => text).toSet();
      return all.isNotEmpty && characters.every(all.contains) ? BargeInVerdict.echo : BargeInVerdict.ignore;
    }
    if (level != null && level <= quietVoice && speech < quietSpeech) return BargeInVerdict.ignore;
  }
  final said = spoken.map(_characters).where((text) => text.isNotEmpty).toList();
  if (characters.length < 4) {
    final all = said.expand((text) => text).toSet();
    if (all.isNotEmpty && characters.every(all.contains)) return BargeInVerdict.echo;
    return characters.length == 1 ? BargeInVerdict.repeat : BargeInVerdict.interrupt;
  }
  return echoScore(heard, spoken) >= echoOverlap ? BargeInVerdict.echo : BargeInVerdict.interrupt;
}

/// Share of the heard text's character pairs found in what the assistant said.
double echoScore(String heard, Iterable<String> spoken) {
  final pairs = _pairs(_characters(heard));
  if (pairs.isEmpty) return 0;
  final saidPairs = spoken.map(_characters).expand(_pairs).toSet();
  return pairs.where(saidPairs.contains).length / pairs.length;
}

/// What the assistant said recently: its finished replies of the last half
/// minute and the reply it is speaking now, as its transcript streams in.
class AssistantSpeech {
  AssistantSpeech({DateTime Function()? now}) : _now = now ?? DateTime.now;

  static const _keep = Duration(seconds: 30);
  final DateTime Function() _now;
  final _finished = <({String text, DateTime at})>[];
  final _current = <String, StringBuffer>{};

  void delta(Object? responseId, Object? text) {
    if (responseId is! String || text is! String) return;
    (_current[responseId] ??= StringBuffer()).write(text);
  }

  void finished(Object? responseId, String? text) {
    final streamed = responseId is String ? _current.remove(responseId)?.toString() : null;
    final spoken = (text ?? streamed)?.trim();
    if (spoken != null && spoken.isNotEmpty) _finished.add((text: spoken, at: _now()));
    if (_finished.length > 8) _finished.removeAt(0);
  }

  Iterable<String> get recent {
    final now = _now();
    _finished.removeWhere((speech) => now.difference(speech.at) > _keep);
    return [..._finished.map((speech) => speech.text), ..._current.values.map((text) => text.toString())];
  }

  void clear() {
    _finished.clear();
    _current.clear();
  }
}
