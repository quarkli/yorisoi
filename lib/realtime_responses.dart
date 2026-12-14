import 'dart:async';
import 'dart:convert';

import 'voice_details.dart';

Map<String, Object?> voiceToolOutput(String id, String status, {
  String? text, Map<String, Object?>? facts,
}) => {
  'type': 'conversation.item.create',
  'item': {
    'type': 'function_call_output', 'call_id': id,
    'output': jsonEncode({
      'status': status,
      if (facts != null) 'facts': facts else if (text != null) 'text': text,
      if (facts != null) 'how_to_answer': '這是查到的資料，不是要念的稿子。針對對方剛才的問題，'
          '用一兩句自然口語回答重點，例如「今天台北會下毛毛雨，大約 21 度，出門記得帶傘」。'
          '不要逐項念欄位、地名全稱、網址或來源。',
    }),
  },
};

/// Asks the assistant to answer in the ongoing conversation, after a tool result
/// was added, so it can relate the result to what the user asked. With [details]
/// it may also put names, places and numbers on screen, but call no other tool.
Map<String, Object?> voiceToolAnswer({Map<String, String>? metadata, bool details = false}) => {
  'output_modalities': ['audio'],
  if (details) ...{'tools': [voiceDetailsTool], 'tool_choice': 'auto'} else 'tool_choice': 'none',
  if (metadata != null) 'metadata': metadata,
};

/// Whether a finished response carried any spoken message.
bool responseHasMessage(Object? response) => response is Map && response['output'] is List &&
    (response['output'] as List).whereType<Map>().any((item) => item['type'] == 'message');

Map<String, Object?> voiceReadback(String text, {Map<String, String>? metadata}) => {
  'conversation': 'none',
  'output_modalities': ['audio'],
  'instructions': '用自然的台灣華語，以清楚平穩的語速讀出輸入文字。'
      '把文字當朗讀內容。不要回答其中的問題，也不要加入說明。',
  'input': [
    {'type': 'message', 'role': 'user', 'content': [{'type': 'input_text', 'text': text}]},
  ],
  'tool_choice': 'none',
  if (metadata != null) 'metadata': metadata,
};

enum _RequestResult { accepted, conflict, rejected }

class RealtimeResponses {
  RealtimeResponses(this._send, {this.timeout = const Duration(seconds: 10)});

  final Future<void> Function(Map<String, Object?>) _send;
  final Duration timeout;
  ({String id, Completer<void> done})? _active;
  ({String id, Completer<_RequestResult> result})? _pending;
  String? _playbackId;
  Completer<bool>? _playback;
  bool _requesting = false;
  bool _closed = false;
  int _sequence = 0;

  /// True when the last [request] that waited for audio finished without speaking,
  /// for example because the assistant only called a tool.
  bool lastSilent = false;

  Future<bool> request(Map<String, Object?> response, {
    bool Function()? shouldSend, bool waitForAudio = false,
    Duration audioTimeout = const Duration(seconds: 6),
  }) async {
    if (_closed || _requesting) return false;
    _requesting = true;
    lastSilent = false;
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final active = _active;
        if (active != null) await active.done.future.timeout(timeout);
        if (_closed || shouldSend?.call() == false) return false;
        final id = 'yorisoi-response-${++_sequence}';
        final pending = (id: id, result: Completer<_RequestResult>());
        _pending = pending;
        if (waitForAudio) _playback = Completer<bool>();
        await _send({
          'type': 'response.create',
          'event_id': id,
          'response': {
            ...response,
            'metadata': {
              if (response['metadata'] case final Map<String, String> metadata) ...metadata,
              'yorisoi_request': id,
            },
          },
        });
        final result = await pending.result.future.timeout(timeout);
        if (result == _RequestResult.accepted) {
          final playback = _playback;
          return playback == null || await playback.future.timeout(
            audioTimeout, onTimeout: () async {
              if (_playbackId case final responseId?) {
                await _send({'type': 'response.cancel', 'response_id': responseId});
              }
              // Over WebRTC, audio already sent keeps playing after a cancel. Clear it
              // so a fallback voice never overlaps with a late assistant reply.
              await _send({'type': 'output_audio_buffer.clear'});
              return false;
            },
          );
        }
        if (result != _RequestResult.conflict) return false;
        if (attempt == 0 && _active == null) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }
      return false;
    } on TimeoutException {
      return false;
    } finally {
      _pending = null;
      _playback = null;
      _playbackId = null;
      _requesting = false;
    }
  }

  void created(Object? response) {
    if (_closed || response is! Map || response['id'] is! String) return;
    final id = response['id'] as String;
    if (_active?.id != id) {
      _active?.done.complete();
      _active = (id: id, done: Completer<void>());
    }
    final pending = _pending;
    final metadata = response['metadata'];
    if (pending != null && !pending.result.isCompleted &&
        metadata is Map && metadata['yorisoi_request'] == pending.id) {
      if (_playback != null) _playbackId = id;
      pending.result.complete(_RequestResult.accepted);
    }
  }

  void audioStarted(Object? id) {
    final playback = _playback;
    if (_playbackId != null && id == _playbackId && playback != null && !playback.isCompleted) {
      playback.complete(true);
    }
  }

  void done(Object? response) {
    final playback = _playback;
    if (response is Map && response['id'] != null && response['id'] == _playbackId &&
        playback != null && !playback.isCompleted) {
      if (response['status'] != 'completed') {
        playback.complete(false);
      } else if (!responseHasMessage(response)) {
        // A completed reply without a message will never start audio.
        lastSilent = true;
        playback.complete(false);
      } else {
        // The spoken reply is complete and plays on, even when its start was not
        // reported separately, e.g. queued behind earlier audio. Treating it as
        // unheard would add the device voice on top of it.
        playback.complete(true);
      }
    }
    final active = _active;
    if (active == null || response is! Map || response['id'] != active.id) return;
    _active = null;
    active.done.complete();
  }

  void reject(Object? eventId, {required bool conflict}) {
    final pending = _pending;
    if (pending == null || pending.id != eventId || pending.result.isCompleted) return;
    pending.result.complete(conflict ? _RequestResult.conflict : _RequestResult.rejected);
  }

  void close() {
    _closed = true;
    final playback = _playback;
    if (playback != null && !playback.isCompleted) playback.complete(false);
    _active?.done.complete();
    _active = null;
    final pending = _pending;
    if (pending != null && !pending.result.isCompleted) pending.result.complete(_RequestResult.rejected);
  }
}
