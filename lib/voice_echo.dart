/// Recognises the assistant's own words picked up again by the microphone.
///
/// A tablet speaker can leak the assistant's voice back into the microphone even
/// with echo cancellation. When that leak is transcribed as the user's turn, it
/// closely repeats what the assistant just said; real replies rarely do.
library;

final _ignored = RegExp(r'[\s\p{P}\p{S}]', unicode: true);

List<String> _characters(String text) =>
    text.replaceAll(_ignored, '').runes.map(String.fromCharCode).toList();

List<String> _pairs(List<String> characters) => [
  for (var index = 0; index + 1 < characters.length; index++)
    characters[index] + characters[index + 1],
];

/// Minimum length, in characters, for a heard turn to be judged at all.
const echoMinimumCharacters = 4;

/// Share of the heard turn's character pairs that must appear in something the
/// assistant said for it to count as echo.
const echoOverlap = 0.6;

bool looksLikeEcho(String heard, Iterable<String> spoken) {
  final characters = _characters(heard);
  if (characters.length < echoMinimumCharacters) return false;
  final pairs = _pairs(characters);
  for (final text in spoken) {
    final said = _pairs(_characters(text)).toSet();
    if (said.isEmpty) continue;
    final matched = pairs.where(said.contains).length;
    if (matched / pairs.length >= echoOverlap) return true;
  }
  return false;
}

/// The assistant's spoken transcript in a finished response, if any.
String? spokenTranscript(Object? response) {
  if (response is! Map || response['output'] is! List) return null;
  final parts = <String>[];
  for (final item in (response['output'] as List).whereType<Map>()) {
    if (item['type'] != 'message' || item['content'] is! List) continue;
    for (final content in (item['content'] as List).whereType<Map>()) {
      final transcript = content['transcript'];
      if (transcript is String && transcript.trim().isNotEmpty) parts.add(transcript.trim());
    }
  }
  return parts.isEmpty ? null : parts.join(' ');
}
