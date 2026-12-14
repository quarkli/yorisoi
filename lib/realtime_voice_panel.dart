import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'companion_diagnostics.dart';
import 'companion_info.dart' show WeatherPlace;
import 'family_help.dart';
import 'mailbox.dart';
import 'realtime_responses.dart';
import 'session_timing.dart';
import 'video_call.dart' show gatherLocalDescription;
import 'voice_assistant.dart';
import 'voice_details.dart';
import 'voice_inactivity.dart';
import 'voice_orb.dart';
import 'voice_tools.dart';

class RealtimeVoicePanel extends StatefulWidget {
  const RealtimeVoicePanel({
    super.key,
    required this.mode,
    required this.relay,
    required this.nickname,
    required this.onExit,
    required this.onFamilyHelp,
    this.weatherPlace,
    this.profile,
  });

  final VoiceAssistantMode mode;
  final LiveRelay? relay;
  final String nickname;
  final WeatherPlace? weatherPlace;
  /// The companion's own details the assistant may refer to, if shared.
  final Map<String, Object>? profile;
  final VoidCallback onExit;
  final Future<FamilyHelpResult> Function(String, {required bool emergency})?
      onFamilyHelp;

  @override
  State<RealtimeVoicePanel> createState() => _RealtimeVoicePanelState();
}

class _VoiceConnection {
  final timing = SessionTiming(newToken(16), 'voice', 'webrtc');
  final ready = Completer<bool>();
  late final RealtimeResponses responses;
  LiveRelay? relay;
  RTCPeerConnection? peer;
  MediaStream? microphone;
  RTCDataChannel? channel;
  Timer? disconnectTimer;
  Timer? voiceActivityTimer;
  bool failed = false;
  bool channelOpen = false;
  bool requestedSession = false;
}

class _RealtimeVoicePanelState extends State<RealtimeVoicePanel>
    with WidgetsBindingObserver {
  static const _unavailable = '暫時無法提供服務，請稍候再試。';
  static const _localVoice = MethodChannel('yorisoi/local_voice');
  static const _idleMessage = '如果沒有其他的事，我就先退出了。';
  _VoiceConnection? _connection;
  bool _starting = false;
  bool _preparingAgain = false;
  bool _keepScreenOn = false;
  bool _userSpeaking = false;
  int _speechSequence = 0;
  bool _localReadback = false;
  String? _generatingResponse;
  String? _idleResponse;
  late final _inactivity =
      VoiceInactivity(onWarning: _warnBeforeExit, onExit: _exit);
  bool _stopped = false;
  bool _speaking = false;
  bool _connected = false;
  bool _greetingPending = true;
  bool _ending = false;
  String? _message;
  String? _turnNotice;
  String? _familyDraft;
  String? _confirmationResponse;
  String? _confirmationItem;
  bool _confirmationPromptFinished = false;
  bool _revisingFamilyDraft = false;
  late final _familyReview = FamilyMessageReview(_sendReviewedDraft);
  bool _sendingFamilyHelp = false;
  bool _sosSent = false;
  final _handledCalls = <String>{};
  AssistantToolResult? _toolResult;
  // The microphone stays closed while the assistant speaks and briefly after, so a
  // tablet speaker's echo is not heard as the user and answered.
  bool _listening = false;
  Timer? _echoTail;
  static const _echoTailDuration = Duration(milliseconds: 600);
  List<VoiceDetail> _details = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_connect());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _exit();
    }
  }

  bool _owns(_VoiceConnection connection) =>
      mounted && !_stopped && identical(_connection, connection);

  bool _usable(_VoiceConnection connection) =>
      _owns(connection) && !connection.failed;

  Future<void> _connect({bool recovering = false}) async {
    if (_stopped || _starting) return;
    _starting = true;
    try {
      await _releaseConnection();
      for (var attempt = 0; attempt < 2 && mounted && !_stopped; attempt++) {
        setState(() {
          _preparingAgain = recovering || attempt > 0;
          _connected = false;
          _greetingPending = !recovering;
          _speaking = false;
          _userSpeaking = false;
          _generatingResponse = null;
          _turnNotice = null;
          _familyDraft = null;
          _confirmationItem = null;
          _confirmationResponse = null;
          _confirmationPromptFinished = false;
          _revisingFamilyDraft = false;
        });
        _handledCalls.clear();
        final connection = _VoiceConnection();
        connection.responses =
            RealtimeResponses((event) => _sendOn(connection, event));
        _connection = connection;
        try {
          await _open(connection).timeout(const Duration(seconds: 34));
          if (!_usable(connection)) throw RealtimeVoiceFailure.disconnected;
          _keepDisplayAwake();
          return;
        } on RealtimeVoiceFailure catch (failure) {
          if (!_owns(connection)) return;
          _finishTiming(connection, failure.name);
          await _releaseConnection();
          if (failure == RealtimeVoiceFailure.rateLimited ||
              failure == RealtimeVoiceFailure.invalidOffer) break;
        } catch (error) {
          if (!_owns(connection)) return;
          _finishTiming(connection, error is TimeoutException ? 'timeout' : 'failed');
          await _releaseConnection();
        }
        if (attempt == 0 && mounted && !_stopped) {
          setState(() => _preparingAgain = true);
          await Future<void>.delayed(const Duration(milliseconds: 600));
        }
      }
      _failed(_unavailable);
    } finally {
      _starting = false;
    }
  }

  Future<void> _open(_VoiceConnection connection) async {
    CompanionDiagnostics.instance.recordStage('voice_prepare');
    widget.relay?.checkConnection();
    while (
        _usable(connection) && widget.relay?.realtimeVoiceAvailable != true) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    if (!_usable(connection)) return;
    final relay = widget.relay!;
    connection.relay = relay;
    connection.timing.mark('relay_ready');
    final microphone = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true},
      'video': false,
    });
    if (!_usable(connection)) {
      await _disposeMicrophone(microphone);
      return;
    }
    connection.microphone = microphone;
    connection.timing.mark('microphone_ready');
    final peer = await createPeerConnection({
      'sdpSemantics': 'unified-plan',
      'iceServers': fallbackIceServers,
    });
    if (!_usable(connection)) {
      await peer.close();
      await peer.dispose();
      return;
    }
    connection.peer = peer;
    peer.onConnectionState = (state) => _onConnectionState(connection, state);
    for (final track in microphone.getAudioTracks()) {
      track.enabled = false;
      await peer.addTrack(track, microphone);
      if (!_usable(connection)) return;
    }
    final channel =
        await peer.createDataChannel('oai-events', RTCDataChannelInit());
    if (!_usable(connection)) {
      await channel.close();
      return;
    }
    connection.channel = channel;
    channel.onMessage = (message) {
      if (_usable(connection) && !message.isBinary) _onEvent(message.text);
    };
    String? greeting;
    channel.onDataChannelState = (state) {
      if (!_usable(connection)) return;
      if (state == RTCDataChannelState.RTCDataChannelClosed) {
        _connectionLost(connection);
      } else if (state == RTCDataChannelState.RTCDataChannelOpen &&
          !connection.channelOpen) {
        connection.channelOpen = true;
        connection.timing.mark('channel_ready');
        if (!_greetingPending) {
          _beginListening(connection);
        } else {
          final opening = greeting;
          unawaited(connection.responses.request({
            if (opening != null)
              'instructions': '請用台灣中文慢慢說出這段開場白，說完等待對方：${jsonEncode(opening)}',
          }));
        }
      }
    };
    // An empty map avoids the plugin's default receive-video constraint.
    final offer = await peer.createOffer(const {});
    if (!_usable(connection)) return;
    final sdp = await gatherLocalDescription(
      peer,
      offer,
      isClosed: () => !_usable(connection),
      requireRelay: false,
    );
    if (!_usable(connection)) return;
    connection.timing.mark('ice_ready');
    connection.requestedSession = true;
    CompanionDiagnostics.instance.recordStage('voice_offer_ready');
    final answer = await relay.startRealtimeVoice(
      widget.mode.name,
      sdp,
      nickname: widget.nickname,
      familyMessages: widget.onFamilyHelp != null,
      requestId: connection.timing.id,
      profile: widget.profile,
    );
    if (!_usable(connection)) return;
    connection.timing.mark('answer_received');
    CompanionDiagnostics.instance.recordStage('voice_answer_received');
    final ended = relay.realtimeVoiceEnded;
    if (ended == null) throw RealtimeVoiceFailure.disconnected;
    unawaited(ended.then((_) => _connectionLost(connection)));
    greeting = answer.greeting;
    await peer
        .setRemoteDescription(RTCSessionDescription(answer.sdp, 'answer'));
    if (!await connection.ready.future) throw RealtimeVoiceFailure.disconnected;
  }

  void _finishTiming(_VoiceConnection connection, String outcome) {
    final sample = connection.timing.finish(outcome);
    unawaited((connection.relay ?? widget.relay)?.sendSessionTiming(sample));
  }

  void _beginListening(_VoiceConnection connection) {
    if (!_usable(connection)) return;
    connection.timing.mark('listening');
    _finishTiming(connection, 'connected');
    CompanionDiagnostics.instance.recordStage('voice_listening');
    _listening = true;
    setState(() {
      _connected = true;
      _preparingAgain = false;
      _greetingPending = false;
    });
    _updateMicrophone(connection);
    if (!connection.ready.isCompleted) connection.ready.complete(true);
    connection.voiceActivityTimer ??=
        Timer.periodic(const Duration(seconds: 45), (_) {
      if (_usable(connection) &&
          (_userSpeaking || _speaking || _generatingResponse != null)) {
        connection.relay?.keepRealtimeVoiceActive();
      }
    });
    _armIdleTimer();
  }

  void _onConnectionState(
      _VoiceConnection connection, RTCPeerConnectionState state) {
    if (!_usable(connection)) return;
    switch (state) {
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        _inactivity.activity();
        setState(() => _preparingAgain = true);
        connection.disconnectTimer ??= Timer(
            const Duration(seconds: 3), () => _connectionLost(connection));
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        connection.disconnectTimer?.cancel();
        connection.disconnectTimer = null;
        if (_connected && _preparingAgain) {
          setState(() => _preparingAgain = false);
          _armIdleTimer();
        }
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
      case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        _connectionLost(connection);
      default:
        break;
    }
  }

  void _connectionLost(_VoiceConnection connection) {
    if (!_usable(connection)) return;
    if (_ending) {
      _exit();
      return;
    }
    CompanionDiagnostics.instance.recordStage('voice_disconnected');
    connection.failed = true;
    _inactivity.activity();
    if (!connection.ready.isCompleted) connection.ready.complete(false);
    setState(() => _preparingAgain = true);
    if (!_starting) unawaited(_connect(recovering: true));
  }

  void _keepDisplayAwake() {
    if (_keepScreenOn) return;
    _keepScreenOn = true;
    unawaited(WakelockPlus.enable().then((_) async {
      if (_stopped) await WakelockPlus.disable();
    }).catchError((Object _) {}));
  }

  void _onEvent(String raw) {
    if (!mounted || _stopped) return;
    final Object? payload;
    try {
      payload = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (payload is! Map) return;
    final connection = _connection!;
    switch (payload['type']) {
      case 'output_audio_buffer.started':
        connection.responses.audioStarted(payload['response_id']);
        if (_greetingPending) {
          _beginListening(connection);
        }
        if (_idleResponse != null && payload['response_id'] == _idleResponse) {
          _inactivity.warningStarted();
        } else {
          _activity();
        }
        _echoTail?.cancel();
        _echoTail = null;
        setState(() => _speaking = true);
        _updateMicrophone(connection);
      case 'input_audio_buffer.speech_started':
        _speechSequence++;
        _activity();
        // Realtime cancels and truncates playback for WebRTC interruptions.
        setState(() {
          _userSpeaking = true;
          _speaking = false;
          _turnNotice = null;
        });
        _captureConfirmation(payload['item_id']);
      case 'input_audio_buffer.committed':
        _captureConfirmation(payload['item_id']);
      case 'input_audio_buffer.speech_stopped':
        _userSpeaking = false;
        connection.relay?.keepRealtimeVoiceActive();
        _armIdleTimer();
      case 'output_audio_buffer.stopped':
      case 'output_audio_buffer.cleared':
        if (_familyDraft != null && _confirmationResponse != null &&
            payload['response_id'] == _confirmationResponse) {
          _confirmationPromptFinished = true;
          if (payload['type'] == 'output_audio_buffer.stopped' && _confirmationItem == null &&
              !_userSpeaking && !_localReadback) {
            _familyReview.heardDraft();
          }
        }
        _onPlaybackFinished(payload['response_id']);
      case 'response.created':
        final response = payload['response'];
        connection.responses.created(response);
        if (response is Map && response['id'] is String) {
          final responseId = response['id'] as String;
          final metadata = response['metadata'];
          if (metadata is Map && metadata['idle_reminder'] == '1') {
            if (_inactivity.warning) _idleResponse = responseId;
          } else {
            _activity();
            _generatingResponse = responseId;
          }
          if (metadata is Map && metadata['family_help_confirmation'] == '1') {
            _confirmationResponse = responseId;
          }
        }
      case 'response.done':
        final response = payload['response'];
        connection.responses.done(response);
        if (response is Map && response['id'] == _generatingResponse) {
          _generatingResponse = null;
          connection.relay?.keepRealtimeVoiceActive();
        }
        if (response is Map && response['status'] == 'failed') {
          final details = response['status_details'];
          _onRealtimeError(details is Map ? details['error'] : null);
        } else {
          unawaited(_handleCompletedResponse(connection, response));
        }
        if (response is Map && response['metadata'] is Map &&
            response['metadata']['family_message_revision'] == '1' && !_hasFamilyReviewTool(response)) {
          _revisingFamilyDraft = false;
          if (_familyDraft != null) setState(() => _turnNotice = '這則訊息先留著。');
        }
        _armIdleTimer();
      case 'conversation.item.input_audio_transcription.completed':
      case 'conversation.item.input_audio_transcription.failed':
        if (_confirmationItem != null &&
            payload['item_id'] == _confirmationItem) {
          _confirmationItem = null;
          unawaited(_reviewFamilyCorrection(connection, payload['transcript']));
        }
      case 'error':
        _onRealtimeError(payload['error']);
    }
  }

  void _captureConfirmation(Object? itemId) {
    if (itemId is String && _familyDraft != null &&
        (_confirmationPromptFinished || _confirmationResponse != null)) {
      _familyReview.pause();
      _confirmationItem ??= itemId;
    }
  }

  bool _hasFamilyReviewTool(Map response) => response['status'] == 'completed' &&
      response['output'] is List && (response['output'] as List).whereType<Map>().any(
          (item) => item['type'] == 'function_call' && item['status'] == 'completed' &&
              (item['name'] == 'prepare_family_message' || item['name'] == 'cancel_family_message'));

  void _activity() {
    _inactivity.activity();
    _idleResponse = null;
    _connection?.relay?.keepRealtimeVoiceActive();
  }

  void _armIdleTimer() {
    if (!_stopped &&
        _connected &&
        !_preparingAgain &&
        !_speaking &&
        !_localReadback &&
        !_userSpeaking &&
        _generatingResponse == null &&
        !_sendingFamilyHelp) {
      _inactivity.listen();
    }
  }

  void _warnBeforeExit() {
    if (!mounted || _stopped) return;
    final connection = _connection;
    if (connection == null || !_usable(connection)) return;
    setState(() {});
    unawaited(_say(
      _idleMessage,
      idleReminder: true,
      shouldSend: () => _usable(connection) && _inactivity.warning,
    ));
  }

  void _onRealtimeError(Object? error) {
    final code = error is Map ? error['code'] : null;
    final type = error is Map ? error['type'] : null;
    final diagnostic = switch (code) {
      'conversation_already_has_active_response' => 'response_conflict',
      'response_cancel_not_active' => 'response_cancel_not_active',
      'rate_limit_exceeded' => 'rate_limited',
      'session_expired' => 'session_expired',
      'insufficient_quota' => 'insufficient_quota',
      _ => switch (type) {
          'invalid_request_error' => 'invalid_request',
          'server_error' => 'provider_error',
          _ => 'unknown_error',
        },
    };
    if (error is Map) {
      _connection?.responses.reject(error['event_id'],
          conflict: diagnostic == 'response_conflict');
    }
    final diagnostics = CompanionDiagnostics.instance;
    diagnostics.record('call_error', voiceCode: diagnostic);
    diagnostics.flush(widget.relay);
    switch (diagnostic) {
      case 'session_expired':
        if (_connection case final connection?) _connectionLost(connection);
      case 'insufficient_quota':
        _failed(_unavailable);
      case 'response_conflict':
      case 'response_cancel_not_active':
        break;
      default:
        if (!_greetingPending)
          setState(() {
            _turnNotice = '剛才沒能回答，請慢慢再說一次。';
          });
    }
  }

  void _onPlaybackFinished(Object? responseId) {
    if (_idleResponse != null && responseId == _idleResponse) {
      _inactivity.warningFinished();
      _idleResponse = null;
    }
    setState(() => _speaking = false);
    _closeMicrophoneBriefly();
    if (_ending) {
      _exit();
    } else {
      _armIdleTimer();
    }
  }

  Future<void> _handleCompletedResponse(
      _VoiceConnection connection, Object? value) async {
    if (value is! Map ||
        value['status'] != 'completed' ||
        value['output'] is! List) return;
    for (final item in value['output'] as List) {
      if (!_usable(connection) ||
          item is! Map ||
          item['type'] != 'function_call' ||
          item['status'] != 'completed') continue;
      final id = item['call_id'];
      if (id is! String || !_handledCalls.add(id)) continue;
      if (item['name'] == 'end_conversation') {
        if (_speaking) {
          _ending = true;
        } else {
          _exit();
        }
        return;
      }
      final tool = item['name'];
      if (tool == 'show_details') {
        await _showDetails(connection, id, item['arguments'], value);
        continue;
      }
      if (tool == 'cancel_family_message' && _revisingFamilyDraft) {
        await _replyToTool(id, 'cancelled');
        if (_usable(connection)) await _finishFamilyReview(connection, send: false);
        return;
      }
      if (tool is String && assistantToolNames.contains(tool)) {
        await _handleAssistantTool(connection, tool, id, item['arguments']);
        continue;
      }
      final emergency = tool == 'send_family_sos';
      if ((!emergency && item['name'] != 'prepare_family_message') ||
          widget.onFamilyHelp == null) continue;
      String? draft;
      try {
        final raw = item['arguments'];
        final arguments = raw is String ? jsonDecode(raw) : null;
        if (arguments is Map)
          draft = FamilyHelpMessage.summary(arguments['summary']);
      } on FormatException {
        // Ask for a shorter message if the model returned invalid arguments.
      }
      if (emergency) {
        await _sendSos(connection, id, draft);
        return;
      }
      final revising = _revisingFamilyDraft;
      _revisingFamilyDraft = false;
      if (draft == null) {
        await _replyToTool(id, 'invalid_summary');
        if (_usable(connection)) await _say('剛剛沒聽清楚，想請我轉達什麼？');
        return;
      }
      if (_sendingFamilyHelp || (_familyDraft != null && !revising)) {
        await _replyToTool(id, 'draft_in_review');
        return;
      }
      setState(() => _familyDraft = draft);
      await _setAutomaticReplies(false);
      await _sendOn(connection, voiceToolOutput(id, 'reviewing', text: draft));
      CompanionDiagnostics.instance.recordStage('help_voice_draft');
      if (_usable(connection) && _familyDraft == draft) await _readFamilyDraft(connection, draft);
      return;
    }
  }

  Future<void> _handleAssistantTool(
    _VoiceConnection connection, String name, String id, Object? arguments,
  ) async {
    _activity();
    setState(() {
      _toolResult = null;
      _details = const [];
      _turnNotice = name == 'voice_search' || name == 'voice_public_phone' || name == 'voice_weather'
          ? '正在查詢，請稍候。' : '正在處理，請稍候。';
    });
    final turn = _speechSequence;
    final result = await runAssistantTool(name, id, arguments, connection.relay, widget.weatherPlace);
    if (!_usable(connection)) return;
    await _sendOn(connection,
        voiceToolOutput(id, result.status, text: result.spoken, facts: result.facts));
    if (!_usable(connection) || turn != _speechSequence) return;
    _activity();
    setState(() {
      _toolResult = result;
      _turnNotice = null;
    });
    // The assistant answers in the conversation, so it can relate the result to the
    // question instead of reading the raw data. A digested answer can take a moment
    // longer to start than a plain readback.
    var heard = await connection.responses.request(voiceToolAnswer(details: true),
        waitForAudio: true, audioTimeout: const Duration(seconds: 12),
        shouldSend: () => turn == _speechSequence);
    // The assistant may have only put the details on screen; ask it to say the answer.
    if (!heard && connection.responses.lastSilent && _usable(connection)) {
      heard = await connection.responses.request(voiceToolAnswer(),
          waitForAudio: true, audioTimeout: const Duration(seconds: 12),
          shouldSend: () => turn == _speechSequence);
    }
    // Only fall back to the device voice when the assistant produced no audio at all;
    // the request clears any late assistant audio before returning false.
    if (!heard && _usable(connection) && turn == _speechSequence &&
        !_userSpeaking && !_speaking) {
      await _readLocally(connection, result.spoken);
    }
    _armIdleTimer();
  }

  Future<void> _showDetails(
    _VoiceConnection connection, String id, Object? arguments, Map response,
  ) async {
    final details = parseVoiceDetails(arguments);
    if (details != null && details.isNotEmpty) {
      _activity();
      setState(() => _details = details);
    }
    await _replyToTool(id, details == null || details.isEmpty ? 'invalid_items' : 'shown');
    // Replies the app asked for handle their own silence; a turn the assistant
    // started with only this tool still owes the user a spoken answer.
    final metadata = response['metadata'];
    final requested = metadata is Map && metadata['yorisoi_request'] != null;
    if (!requested && !responseHasMessage(response) && _usable(connection)) {
      await connection.responses.request(voiceToolAnswer());
    }
  }

  void _updateMicrophone(_VoiceConnection connection) {
    final open = _listening && !_speaking && !_localReadback && _echoTail == null;
    for (final track in connection.microphone?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      if (track.enabled != open) track.enabled = open;
    }
  }

  void _closeMicrophoneBriefly() {
    final connection = _connection;
    if (connection == null) return;
    _echoTail?.cancel();
    _echoTail = Timer(_echoTailDuration, () {
      _echoTail = null;
      if (_usable(connection)) _updateMicrophone(connection);
    });
    _updateMicrophone(connection);
  }

  /// Stops the assistant mid-answer when the orb is tapped, since the microphone
  /// is closed while it speaks.
  void _interrupt() {
    final connection = _connection;
    if (connection == null || !_usable(connection) || !_speaking) return;
    _activity();
    if (_generatingResponse case final id?) {
      unawaited(_sendOn(connection, {'type': 'response.cancel', 'response_id': id}));
    }
    unawaited(_sendOn(connection, {'type': 'output_audio_buffer.clear'}));
    _echoTail?.cancel();
    _echoTail = null;
    setState(() => _speaking = false);
    _updateMicrophone(connection);
  }

  Future<void> _organizerAction(String method, [String? url]) async {
    try {
      final result = await voiceOrganizer.invokeMethod<Object?>(method, url);
      if (result == false && mounted) {
        setState(() => _turnNotice = '暫時無法開啟來源。');
      }
    } catch (_) {
      if (mounted) setState(() => _turnNotice = '暫時無法開啟，請稍後再試。');
    }
  }

  Future<void> _replyToTool(String id, String status) => _sendEvent(voiceToolOutput(id, status));

  Future<bool> _readLocally(_VoiceConnection connection, String text) async {
    if (_localReadback || !_usable(connection)) return false;
    setState(() => _localReadback = true);
    _updateMicrophone(connection);
    CompanionDiagnostics.instance.recordStage('voice_tool_readback_fallback');
    try {
      await _localVoice.invokeMethod<void>('speak', {'text': text});
      return true;
    } catch (_) {
      if (_usable(connection)) setState(() => _turnNotice = '內容已顯示在畫面上。');
      return false;
    } finally {
      if (_usable(connection)) {
        setState(() => _localReadback = false);
        _closeMicrophoneBriefly();
      }
    }
  }

  Future<void> _sendSos(
      _VoiceConnection connection, String id, String? summary) async {
    final notify = widget.onFamilyHelp;
    if (_sosSent || _sendingFamilyHelp || notify == null) {
      await _replyToTool(id, _sosSent ? 'already_sent_or_queued' : 'busy');
      return;
    }
    if (summary == null) {
      await _replyToTool(id, 'invalid_summary');
      await _say('請用一句話告訴我你現在遇到的危險。');
      return;
    }
    _sendingFamilyHelp = true;
    _activity();
    await _setAutomaticReplies(false);
    FamilyHelpResult result;
    try {
      result = await notify(summary, emergency: true);
    } catch (_) {
      result = FamilyHelpResult.unavailable;
    }
    _sendingFamilyHelp = false;
    _sosSent = result == FamilyHelpResult.delivered ||
        result == FamilyHelpResult.queued;
    if (!_usable(connection)) {
      _armIdleTimer();
      return;
    }
    await _replyToTool(id, result.name);
    if (!_usable(connection)) return;
    await _say(switch (result) {
      FamilyHelpResult.delivered => 'SOS 已送到至少一位家人的裝置。請同時向身邊的人求助。',
      FamilyHelpResult.queued => 'SOS 正在等家人裝置連線，目前還沒有收到送達回覆。請立即向身邊的人求助。',
      FamilyHelpResult.noFamily => '目前沒有可聯絡的家人。請立即向身邊的人求助。',
      FamilyHelpResult.unavailable => '這次 SOS 沒有送出。請立即向身邊的人求助。',
    });
    if (_usable(connection)) await _setAutomaticReplies(true);
    _armIdleTimer();
  }

  Future<void> _reviewFamilyCorrection(_VoiceConnection connection, Object? transcript) async {
    final draft = _familyDraft;
    if (!_usable(connection) || draft == null || _sendingFamilyHelp) return;
    _familyReview.pause();
    switch (VoiceHelpConsent.fromTranscript(transcript)) {
      case VoiceHelpConsent.cancel:
        await _finishFamilyReview(connection, send: false);
        return;
      case VoiceHelpConsent.send:
        await _finishFamilyReview(connection, send: true);
        return;
      case VoiceHelpConsent.unclear:
        break;
    }
    final correction = FamilyHelpMessage.summary(transcript);
    _confirmationPromptFinished = true;
    if (correction == null) {
      await _say('剛剛那句我沒聽清楚。你想改哪個地方？');
      return;
    }
    _revisingFamilyDraft = true;
    final accepted = await connection.responses.request({
      'instructions': '對方正在聽你複述要轉給家人的內容。若提出具體修改，用 prepare_family_message 更新全文，'
          '保留沒提到要改的部分。若明確說不用送，使用 cancel_family_message。'
          '若想先等等或意思不清楚，就自然回一句並等下一句，不呼叫工具。不要說訊息已送出。'
          '以下 JSON 字串是原稿與使用者的回應：${jsonEncode(draft)}、${jsonEncode(correction)}。',
      'tools': [
        {
          'type': 'function', 'name': 'prepare_family_message',
          'description': 'Update the reviewed family message when the speaker gives a concrete correction.',
          'parameters': {
            'type': 'object', 'additionalProperties': false, 'required': ['summary'],
            'properties': {'summary': {'type': 'string', 'description': 'Updated complete message, at most 120 characters.'}},
          },
        },
        {
          'type': 'function', 'name': 'cancel_family_message',
          'description': 'Discard the draft when the speaker asks not to send it.',
          'parameters': {'type': 'object', 'properties': {}, 'additionalProperties': false},
        },
      ],
      'tool_choice': 'auto',
      'metadata': {'family_message_revision': '1'},
    }, shouldSend: () => _usable(connection) && _familyDraft == draft && _revisingFamilyDraft);
    if (!accepted && _usable(connection) && _familyDraft == draft) {
      _revisingFamilyDraft = false;
      setState(() => _turnNotice = '我沒能更新這則訊息。你想改哪個地方？');
    }
  }

  void _sendReviewedDraft() {
    final connection = _connection;
    if (connection == null || !_usable(connection) || _confirmationItem != null ||
        _userSpeaking || _revisingFamilyDraft) return;
    unawaited(_finishFamilyReview(connection, send: true));
  }

  Future<void> _finishFamilyReview(_VoiceConnection connection, {required bool send}) async {
    final draft = _familyDraft;
    final notify = widget.onFamilyHelp;
    if (!_usable(connection) || draft == null || notify == null || _sendingFamilyHelp) return;
    _familyReview.pause();
    setState(() {
      _familyDraft = null;
      _sendingFamilyHelp = send;
    });
    _confirmationResponse = null;
    _confirmationItem = null;
    _confirmationPromptFinished = false;
    _revisingFamilyDraft = false;
    if (!send) {
      const cancelled = '好，這則訊息不送了。';
      setState(() => _turnNotice = cancelled);
      await _say(cancelled);
    } else {
      _activity();
      CompanionDiagnostics.instance.recordStage('help_voice_confirmed');
      FamilyHelpResult result;
      try {
        result = await notify(draft, emergency: false);
      } catch (_) {
        result = FamilyHelpResult.unavailable;
      }
      _sendingFamilyHelp = false;
      if (!_usable(connection)) return;
      final receipt = switch (result) {
        FamilyHelpResult.delivered => '訊息已經送到家人那邊了。',
        FamilyHelpResult.queued => '訊息先存好了。家人一連線，我會再試著送出。',
        FamilyHelpResult.noFamily => '目前還沒有可以通知的家人。',
        FamilyHelpResult.unavailable => '這次訊息沒送出去，你可以再跟我說一次。',
      };
      setState(() => _turnNotice = receipt);
      await _say(receipt);
    }
    if (_usable(connection)) await _setAutomaticReplies(true);
    _armIdleTimer();
  }

  Future<void> _setAutomaticReplies(bool enabled) => _sendEvent({
        'type': 'session.update',
        'session': {
          'type': 'realtime',
          'audio': {
            'input': {
              if (widget.onFamilyHelp != null)
                'transcription': {
                  'model': 'gpt-4o-mini-transcribe', 'language': 'zh',
                  'prompt': '台灣繁體中文。可能出現的詞：送出、發送、取消、家人。',
                },
              'turn_detection': {
                'type': enabled ? 'semantic_vad' : 'server_vad',
                if (enabled) 'eagerness': 'low',
                if (!enabled) 'silence_duration_ms': 900,
                'create_response': enabled,
                'interrupt_response': true,
              },
            },
          },
        },
      });

  Future<void> _readFamilyDraft(_VoiceConnection connection, String draft) async {
    _familyReview.pause();
    _confirmationResponse = null;
    _confirmationItem = null;
    _confirmationPromptFinished = false;
    final text = '我會跟家人說，$draft。哪裡想改，直接跟我說就好。';
    final turn = _speechSequence;
    final heard = await _say(text, confirmation: true, waitForAudio: true,
        shouldSend: () => _familyDraft == draft && turn == _speechSequence);
    if (!_usable(connection) || _familyDraft != draft || heard ||
        turn != _speechSequence || _revisingFamilyDraft) return;
    _confirmationResponse = null;
    final local = await _readLocally(connection, text);
    if (!_usable(connection) || _familyDraft != draft) return;
    setState(() => _confirmationPromptFinished = true);
    if (local && _confirmationItem == null && !_userSpeaking) {
      _familyReview.heardDraft();
    } else {
      setState(() => _turnNotice = '這則訊息還在這裡，請再告訴我想轉達的內容。');
    }
  }

  Future<bool> _say(
    String text, {
    bool confirmation = false,
    bool idleReminder = false,
    bool waitForAudio = false,
    bool Function()? shouldSend,
  }) async {
    final connection = _connection;
    if (connection == null || !_usable(connection)) return false;
    return connection.responses.request(voiceReadback(text, metadata: {
      if (confirmation) 'family_help_confirmation': '1',
      if (idleReminder) 'idle_reminder': '1',
    }), shouldSend: shouldSend, waitForAudio: waitForAudio,
        audioTimeout: const Duration(seconds: 12));
  }

  Future<void> _sendEvent(Map<String, Object?> event) async {
    if (_connection case final connection?) await _sendOn(connection, event);
  }

  Future<void> _sendOn(
      _VoiceConnection connection, Map<String, Object?> event) async {
    if (!_usable(connection)) return;
    try {
      await connection.channel?.send(RTCDataChannelMessage(jsonEncode(event)));
    } catch (_) {
      _connectionLost(connection);
    }
  }

  void _failed(String message) {
    if (!mounted || _stopped) return;
    _stop();
    setState(() => _message = message);
  }

  Future<void> _disposeMicrophone(MediaStream stream) async {
    for (final track in stream.getTracks()) {
      await track.stop();
    }
    await stream.dispose();
  }

  void _stop() {
    if (_stopped) return;
    _stopped = true;
    _echoTail?.cancel();
    _inactivity.activity();
    unawaited(_releaseConnection());
    if (_keepScreenOn)
      unawaited(WakelockPlus.disable().catchError((Object _) {}));
  }

  void _exit() {
    if (!mounted) return;
    _stop();
    widget.onExit();
  }

  Future<void> _releaseConnection() async {
    final connection = _connection;
    if (connection == null) return;
    _connection = null;
    _familyReview.pause();
    if (_localReadback) {
      _localReadback = false;
      unawaited(_localVoice.invokeMethod<void>('stop').catchError((Object _) {}));
    }
    _finishTiming(connection, connection.failed ? 'disconnected' : 'cancelled');
    _inactivity.activity();
    _idleResponse = null;
    connection.disconnectTimer?.cancel();
    connection.voiceActivityTimer?.cancel();
    connection.responses.close();
    if (!connection.ready.isCompleted) connection.ready.complete(false);
    if (connection.requestedSession) connection.relay?.endRealtimeVoice();
    final microphone = connection.microphone;
    try {
      await Future.wait([
        if (microphone != null)
          _disposeMicrophone(microphone).catchError((Object _) {}),
        _closePeer(connection).catchError((Object _) {}),
      ]).timeout(const Duration(seconds: 3));
    } on TimeoutException {
      // Let a native cleanup finish even if its callback is delayed.
    }
  }

  Future<void> _closePeer(_VoiceConnection connection) async {
    try {
      await connection.channel?.close();
    } catch (_) {
      // The data channel may already have disconnected.
    }
    final peer = connection.peer;
    if (peer == null) return;
    try {
      await peer.close();
    } finally {
      await peer.dispose();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.mode == VoiceAssistantMode.help ? '需要幫忙' : '我有問題';
    final status = _message ??
        (_preparingAgain
            ? '準備中，請稍候。'
            : !_connected
                ? '服務準備中'
                : _inactivity.warning
                    ? _idleMessage
                    : _turnNotice ?? (_speaking
                        ? '我正在回答。想插話請點一下圓圈。'
                        : _localReadback
                            ? '我正在回答。'
                            : '請慢慢說，我正在聽。'));
    final motion = _message != null
        ? VoiceOrbMotion.idle
        : !_connected || _preparingAgain
            ? VoiceOrbMotion.preparing
            : _speaking || _localReadback
                ? VoiceOrbMotion.speaking
                : VoiceOrbMotion.listening;
    return Center(
      child: Card(
        margin: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, style: Theme.of(context).textTheme.headlineMedium),
                const SizedBox(height: 16),
                Semantics(
                  button: _speaking,
                  label: _speaking ? '打斷回答' : null,
                  child: GestureDetector(
                    onTap: _speaking ? _interrupt : null,
                    child: VoiceOrb(
                      size: 112,
                      motion: motion,
                      warm: widget.mode == VoiceAssistantMode.help,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Semantics(
                    liveRegion: true,
                    child: Text(status, textAlign: TextAlign.center)),
                if (_toolResult case final result?) ...[
                  const SizedBox(height: 12),
                  Text(result.spoken, textAlign: TextAlign.center),
                  for (final source in result.sources)
                    TextButton(
                      onPressed: () => _organizerAction('openSource', source.url),
                      child: Text(source.title, textAlign: TextAlign.center),
                    ),
                  if (result.settings case final settings?)
                    TextButton(
                      onPressed: () => _organizerAction(settings),
                      child: Text(settings == 'alarmSettings' ? '開啟精確提醒權限' : '開啟通知權限'),
                    ),
                ],
                if (_details.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  VoiceDetailList(details: _details),
                ],
                if (_familyDraft case final draft?) ...[
                  const SizedBox(height: 12),
                  Text(draft, textAlign: TextAlign.center),
                ],
                const SizedBox(height: 24),
                FilledButton(onPressed: _exit, child: const Text('結束語音')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
