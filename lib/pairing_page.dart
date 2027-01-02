import 'companion_health.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb, listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'launch_splash.dart';
import 'app_version_label.dart';
import 'app_access.dart';
import 'care_settings.dart';
import 'companion_portal.dart';
import 'companion_profile.dart';
import 'companion_info.dart';
import 'companion_slideshow.dart';
import 'companion_diagnostics.dart';
import 'device_permissions.dart';
import 'mailbox.dart';
import 'home_note.dart';
import 'family_help.dart';
import 'family_help_inbox.dart';
import 'assist_websocket.dart';
import 'remote_assist.dart';
import 'realtime_voice_panel.dart';
import 'session_timing.dart';
import 'settings_unlock_dialog.dart';
import 'sliding_puzzle.dart';
import 'update_settings.dart';
import 'usage_history.dart';
import 'video_call.dart';
import 'voice_print_settings.dart';
import 'voice_assistant.dart';

part 'pairing/assist.dart';
part 'pairing/calls.dart';
part 'pairing/companion_extras.dart';
part 'pairing/family.dart';
part 'pairing/help.dart';
part 'pairing/home_shortcuts.dart';
part 'pairing/home_view.dart';
part 'pairing/notes.dart';
part 'pairing/profile.dart';
part 'pairing/settings_actions.dart';
part 'pairing/settings_view.dart';
part 'pairing/usage.dart';
part 'pairing/widgets.dart';

/// How long a result or error message stays under the buttons before it clears itself.
const statusLinger = Duration(seconds: 20);

class PairingPage extends StatefulWidget {
  const PairingPage({
    required this.device,
    required this.onReset,
    this.familyAccess,
    this.doingSetup = false,
    this.initiallyUnlocked = false,
    this.onSetupComplete,
    super.key,
  });
  final Device device;
  final Future<void> Function() onReset;
  final FamilyAccess? familyAccess;
  final bool doingSetup;
  final bool initiallyUnlocked;
  final Future<void> Function()? onSetupComplete;
  String get role => device.address.role;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> with WidgetsBindingObserver {
  final _storage = const FlutterSecureStorage();
  static const _approvalExtension = Duration(seconds: 75);
  static const _pageSize = 8;
  static const _backgroundBlurKey = 'family.backgroundBlur.v1';
  static const _fingerprintKey = AppBiometrics.enabledKey;
  static const _familyChannel = MethodChannel('yorisoi/family');
  bool _fingerprintEnabled = false;
  bool _hasAppPassword = false;
  late bool _familyUnlocked;
  bool _familyInBackground = false;
  bool _finishingSetup = false;
  bool get _familyLocked => widget.role == 'family' && !_familyUnlocked;
  bool get _activeFamilyCall => _video?.connected == true || _assist?.connected == true;
  Future<void>? _videoRelease;
  bool get _canEditPairing => !_familyLocked && (_settingsOpen || widget.doingSetup);
  bool get _managesCompanion => widget.familyAccess != FamilyAccess.member && _isSupervisor;
  bool get _allowsRemoteAssist => widget.familyAccess != FamilyAccess.member;
  String _displayName = '';
  Uint8List? _applicationIcon;
  final _peerNames = <String, String>{};
  bool _fingerprintAvailable = false;
  bool _callPipEnabled = false;
  bool _inCallPip = false;
  Timer? _callHiddenGrace;
  bool get _hasFamilyAndroid => widget.role == 'family' && CompanionPortal.supported;
  static const _incomingCallChannel = MethodChannel('yorisoi/incoming-call');
  ({Peer peer, String id, int wakeUntil, bool assist, bool overRelay})? _wakeInvite;
  Timer? _wakeExpiry;
  static const _photoPuzzleKey = 'companion.slidingPuzzle.enabled';
  bool _photoPuzzleEnabled = false;
  bool _photoPuzzleOpen = false;
  VoiceAssistantMode? _voiceAssistantMode;
  static const _voiceQuestionKey = 'companion.voiceQuestion.enabled';
  static const _voiceHelpKey = 'companion.voiceHelp.enabled';
  static const _realtimeVoiceKey = 'companion.realtimeVoice.enabled';
  bool _realtimeVoiceEnabled = false;
  static const _voiceNicknameKey = 'companion.voiceNickname.v1';
  String _voiceNickname = '';
  CompanionProfile _profile = const CompanionProfile();
  bool _voiceQuestionEnabled = true;
  bool _voiceHelpEnabled = true;
  Map<String, bool> _careMode = const {};
  Timer? _careModeRefresh;
  static const _portalShortcutsKey = 'companion.portal.shortcuts.v1';
  static const _portalOrderKey = 'companion.portal.order.v1';
  static const _portalNamesKey = 'companion.portal.names.v1';
  Map<String, String> _portalNames = {};
  List<String> _portalShortcuts = [];
  List<String> _portalOrder = [];
  bool _savingPortalOrder = false;
  List<PortalApp> _portalApps = [];
  bool get _hasPortal => widget.role == 'companion' && CompanionPortal.supported;
  SlideshowSettings _slideshow = const SlideshowSettings();
  List<String> _slideshowPhotos = const [];
  bool _slideshowDocked = false;
  bool _slideshowCanWake = false;
  bool _slideshowExactAlarmAllowed = true;
  static const _helpOutboxKey = 'companion.helpOutbox.v1';
  late final _helpStorage = FamilyHelpStorage(
    (key) => _storage.read(key: key).timeout(const Duration(seconds: 4)),
    (key, value) => _storage.write(key: key, value: value).timeout(const Duration(seconds: 4)),
  );
  final _helpReceipts = <String, Completer<bool>>{};
  final _helpAttempts = <(String, String), int>{};
  bool _sendingHelpQueue = false;
  String? _pendingHelpPriority;
  bool _familyHelpOpen = false;
  bool _needsSosReminderPermission = false;
  bool _needsFamilyNotifications = false;
  bool _needsFamilyPowerSettings = false;
  final _postingFamilyHelp = <String>{};
  bool _needsCompanionVideoPermissions = false;
  int _settingsTab = 0;
  List<FamilyHelpMessage> _familyInbox = [];
  static const _helpNoticeColor = Color(0xFFC62828);
  Timer? _helpRetry;
  String _helpInboxKey(Peer peer) => 'family.helpInbox.${peer.id}';
  static const _noticeKey = 'companion.familyNotes.v1';
  static const _usageShareKey = 'companion.usage.sharing.v1';
  static const _usageChannel = MethodChannel('yorisoi/companion-usage');
  bool _shareUsage = false;
  bool _usageAllowed = false;
  // Usage history on the companion: what is open now and since when.
  String? _usageFeature;
  DateTime? _usageFeatureSince;
  DateTime? _usageCallSince;
  bool _usageExcluded = false;
  bool _usageHistorySyncQueued = false;
  ({String id, String package})? _lastPortalLaunch;
  // Family side: usage history requests waiting for the companion's answer.
  final _usageHistoryRequests = <String, Completer<Map<String, dynamic>>>{};
  Timer? _usagePoll;
  Timer? _statusReports;
  bool _statusDirty = false;
  bool _publishingStatus = false;
  bool _legacyCompanionStatus = false;
  bool _relayCompanionOnline = false;
  bool get _usingRelayStatus =>
      _relay?.deviceStatusAvailable == true && !_legacyCompanionStatus;
  Timer? _usageExpiry;
  String? _usageRequest;
  String? _postCallUsageId;
  int _usageDeliveryFailures = 0;
  bool _companionOffline = false;
  Map<String, Object?>? _companionUsage;
  // The companion's upkeep as last reported; kept after its status expires.
  CompanionHealth? _companionHealth;
  // The supervisor's view of the companion's remote settings, and the request in flight.
  Map<String, dynamic>? _remoteSettings;
  String? _settingsRequest;
  bool _remoteSettingsAsked = false;
  // Watching a remote restart: its message clears once the companion has come back.
  Timer? _restartWatch;
  bool _restartSawOffline = false;
  Timer? _settingsRequestTimeout;
  DateTime? _companionHealthAt;
  bool get _companionCallBusy => _online && !_companionOffline &&
      _companionUsage?['callBusy'] == true;
  final _lastUsageRequestByPeer = <String, DateTime>{};
  Future<Map<String, Object?>?>? _usageSample;
  static const _weatherPlaceKey = 'companion.weatherPlace.v1';
  final _infoData = CompanionInfoData();
  static const _legacyNoteId = 'legacy';
  static final _noteIdPattern = RegExp(r'^(legacy|[A-Za-z0-9_-]{22})$');
  Map<String, Map<String, HomeNote>> _familyNotes = {};
  Map<String, ({HomeNote? sent, HomeNote? pending})> _outgoingNotes = {};
  Future<void> _noteWrites = Future<void>.value();
  Timer? _noteBoundary;
  String _homeNoteKey(Peer peer) => 'family.note.state.${peer.id}';
  WeatherPlace? _weatherPlace;
  ({String request, Completer<bool> saved})? _noticeDelivery;
  bool _syncingFamilyNotes = false;
  bool _familyNoteSyncRequested = false;
  Timer? _familyNoteSyncRetry;
  static const _assistAllowedKey = 'companion.assist.allowed.v1';
  Set<String> _assistAllowed = {};
  Set<String> _fullDisplayAssistAllowed = {};
  bool _assistRequested = false;
  bool _assistOverRelay = false;
  Stopwatch? _assistSetupClock;
  Future<List<Map<String, dynamic>>>? _assistIceServers;
  RemoteAssist? _assist;
  Timer? _assistLimit;
  final _seen = <String, int>{};
  Peer? _peer;
  Peer? _callPeer;
  SessionTiming? _callTiming;
  Timer? _callTimingDeadline;
  CareSettings _care = const CareSettings();
  Future<void> _settingsWrite = Future<void>.value();
  bool _settingsOpen = false;
  bool _familyNotesOpen = false;
  bool _familyMembersOpen = false;
  BackgroundBlurPreference _backgroundBlur = defaultBackgroundBlur;
  bool _unlocking = false;
  bool _isSupervisor = false;
  bool _supervisorKnown = false;
  ({String requestId, String deviceId})? _remoteRequest;
  List<({String id, String name})> _roster = [];
  int _rosterOffset = 0;
  int _rosterTotal = 0;
  String? _rosterRequest;
  Timer? _rosterTimeout;
  Timer? _remoteApprovalTimer;
  LiveRelay? _relay;
  Timer? _callTimer;
  VideoCall? _video;
  Timer? _connectionTimer;
  Timer? _volumeTimer;
  String? _volumeRequest;
  int _companionVolume = 100;
  Timer? _pairingTimer;
  Timer? _invitationTimer;
  PairingSignal? _familyInvitation;
  ({String id, String target, int expires})? _sentInvitation;
  String? _invitationMessageId;
  PairingSignal? _incoming;
  ({String id, String target, String? key})? _outgoing;
  String? _pairingMessageId;
  String? _pairingReplyMessageId;
  String? _activeCallId;
  String? get _callId => _activeCallId;
  set _callId(String? value) {
    final wasActive = _activeCallId != null;
    _activeCallId = value;
    if (wasActive != (value != null)) {
      unawaited(UpdateSettings.setCallActive(value != null || _videoRelease != null));
      unawaited(_publishUsage());
    }
  }
  String? _messageId;
  int _countdown = 0;
  bool _online = false;
  /// Shown once per app start, while the relay connects in the background.
  static bool _launchSplashUsed = false;
  bool _splash = false;
  final _splashWatch = Stopwatch();
  Timer? _splashTimer;
  String? _appVersion;

  void _showVersion() {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('版本 ${_appVersion ?? '未知'}・${_online ? '已連線' : '未連線'}'),
        duration: const Duration(seconds: 3),
      ));
  }
  bool? _reportedCompanionHome;
  bool? _reportedSlideshowHome;
  bool _standbyEnabled = false;
  bool _standbyAutoWake = false;
  bool _standbyAutoReturn = false;
  bool _standbyAutoReturnAvailable = false;
  bool _standbyNotificationsAllowed = false;
  bool _standbyFullScreenAllowed = false;
  bool _standbyChannelAllowsFullScreen = false;
  bool _standbyBatteryExempt = false;
  bool _loading = true;
  bool _busy = false;
  bool _showQr = false;
  bool _storageError = false;
  Timer? _launcherHealthTimer;
  String _statusText = '';
  Timer? _statusClear;

  /// The one-line message under the buttons. A result or error clears itself after
  /// [statusLinger] so it does not stay on the home for hours; a message for something
  /// still in progress stays until that finishes and sets the next one.
  String get _status => _statusText;
  set _status(String value) {
    _statusText = value;
    _statusClear?.cancel();
    _statusClear = null;
    if (value.isEmpty || _lastingStatus(value)) return;
    _statusClear = Timer(statusLinger, () {
      _statusClear = null;
      if (mounted && _statusText == value) setState(() => _statusText = '');
    });
  }

  static bool _lastingStatus(String value) => const {
    _retryingInvite,
    _Family._waitingForCompanion,
    _Family._remoteRestarting,
    _Family._awaitingPairing,
    '無法讀取裝置設定。',
  }.contains(value);

  void _startSplash() {
    if (_launchSplashUsed || widget.doingSetup || kIsWeb || !Platform.isAndroid) return;
    _launchSplashUsed = true;
    _splash = true;
    _splashWatch.start();
    // Never hold the user on the splash for long when the network is slow.
    _splashTimer = Timer(const Duration(seconds: 4), _endSplash);
  }

  void _splashReady() {
    if (!_splash) return;
    final wait = const Duration(milliseconds: 900) - _splashWatch.elapsed;
    _splashTimer?.cancel();
    _splashTimer = Timer(wait.isNegative ? Duration.zero : wait, _endSplash);
  }

  void _endSplash() {
    _splashTimer?.cancel();
    if (mounted && _splash) setState(() => _splash = false);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(PackageInfo.fromPlatform().then((info) {
      _appVersion = '${info.version}（${info.buildNumber}）';
    }, onError: (_) {}));
    _familyUnlocked = widget.initiallyUnlocked;
    _startSplash();
    _familyInBackground = _hasFamilyAndroid &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;
    if (_hasPortal) CompanionDiagnostics.instance.start();
    unawaited(_setPrivateTask());
    unawaited(_loadApplicationIcon());
    if (_hasPortal) {
      CompanionPortal.channel.setMethodCallHandler(_onPortalEvent);
      _launcherHealthTimer = Timer.periodic(
        const Duration(seconds: 5), (_) => unawaited(_reportLauncherHealth()),
      );
      unawaited(_readSlideshow());
      unawaited(_refreshCareMode());
      RemoteAssist.platform.setMethodCallHandler((event) async {
        if (mounted && event.method == 'stopped' && event.arguments == _callId && _assistRequested) {
          _endCall();
        }
      });
    }
    if (_hasFamilyAndroid) _familyChannel.setMethodCallHandler(_onFamilyEvent);
    _load();
  }

  Future<void> _reportLauncherHealth() async {
    if (!_hasPortal || !mounted || _loading || _storageError) return;
    try {
      await CompanionPortal.channel.invokeMethod<void>('launcherHealthy')
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // Android lets the previous health report expire if the host is unavailable.
    }
  }

  Future<String?> _readStartupSetting(String key) =>
      _storage.read(key: key).timeout(const Duration(seconds: 5));

  Future<void> _load() async {
    try {
      _hasAppPassword = await SettingsPassword(_storage).exists.timeout(const Duration(seconds: 5));
      _fingerprintEnabled = await _readStartupSetting(_fingerprintKey) == 'true';
      _displayName = await _readStartupSetting('profile.displayName.v1') ?? '';
      if (widget.role == 'family') {
        final raw = await _readStartupSetting('family.peer.v1');
        _peer = raw == null ? await _legacyPeer('companion')
            : Peer.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        await _loadFamilyPreferences();
        await _loadFamilyHomeNote(_peer);
        if (_peer case final peer?) unawaited(_loadHelpInbox(peer));
        if (_peer case final peer?) await _loadPeerName(peer);
      } else {
        final raw = await _readStartupSetting('companion.settings.v1');
        if (raw != null) {
          _care = CareSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        } else {
          final oldPeer = await _legacyPeer('family');
          if (oldPeer != null) _care = _care.approve(oldPeer);
        }
      }
      if (_hasPortal) {
        for (final member in _care.members.values) {
          await _loadPeerName(member.peer);
        }
        await _loadCompanionInfo();
        try {
          _shareUsage = await _readStartupSetting(_usageShareKey) == 'true';
        } catch (_) {
          // Keep usage sharing disabled if its preference cannot be read.
        }
        unawaited(_setUsageHistoryEnabled(_shareUsage));
        unawaited(_refreshUsagePermission());
        await _loadAssistPermissions();
        try {
          _photoPuzzleEnabled = await _readStartupSetting(_photoPuzzleKey) == 'true';
          _voiceQuestionEnabled = await _readStartupSetting(_voiceQuestionKey) != 'false';
          _voiceHelpEnabled = await _readStartupSetting(_voiceHelpKey) != 'false';
          _realtimeVoiceEnabled = await _readStartupSetting(_realtimeVoiceKey) == 'true';
          _voiceNickname = (await _readStartupSetting(_voiceNicknameKey) ?? '').trim();
          _profile = CompanionProfile.decode(await _readStartupSetting(CompanionProfile.storageKey));
          final saved = await _readStartupSetting(_portalShortcutsKey);
          if (saved != null) _portalShortcuts = (jsonDecode(saved) as List).cast<String>();
          final names = await _readStartupSetting(_portalNamesKey);
          if (names != null) _portalNames = Map<String, String>.from(jsonDecode(names) as Map);
          final order = await _readStartupSetting(_portalOrderKey);
          if (order != null) _portalOrder = (jsonDecode(order) as List).whereType<String>().toSet().toList();
        } catch (_) {
          // A shortcut setting must not prevent pairing or incoming calls.
        }
        if (mounted) unawaited(_refreshPortalApps());
      }
      if (!mounted) return;
      _relay = LiveRelay(widget.device, (ready) {
        if (!mounted) return;
        if (ready) _splashReady();
        setState(() {
          _online = ready;
          if (!ready) {
            _statusReports?.cancel();
            _usagePoll?.cancel();
            _legacyCompanionStatus = false;
            _clearUsageSnapshot();
            _clearRosterRequest();
            final delivery = _noticeDelivery;
            if (delivery != null && !delivery.saved.isCompleted) delivery.saved.complete(false);
          }
          if (!ready && _wakeInvite != null) _discardWakeInvite();
          if (!ready && _callId != null) _finish('服務連線中斷，請重新連線後再試。');
        });
        if (_hasPortal && ready) {
          CompanionDiagnostics.instance.recordStage('relay_ready');
          CompanionDiagnostics.instance.flush(_relay);
        }
        if (ready && widget.role == 'family') {
          _observeUsage();
          unawaited(_syncPendingFamilyNotes());
          unawaited(_requestPendingHelp());
          unawaited(_fetchRoster(_familyMembersOpen ? _rosterOffset : 0));
        }
        if (ready) unawaited(_broadcastProfile(queryReply: true));
        if (_hasPortal) unawaited(_reportStandbyConnection(ready));
        if (ready && widget.role == 'companion') {
          if (_relay?.deviceStatusAvailable == true) {
            _statusReports = Timer.periodic(const Duration(seconds: 12), (_) => unawaited(_publishUsage()));
            unawaited(_publishUsage());
          }
          unawaited(_notifySupervisor());
          unawaited(_flushHelpQueue());
          unawaited(_reportRecovery());
          unawaited(_sendLeftoverVoiceDraft());
        }
      }, _onFrame, onDiagnostic: _hasPortal ? CompanionDiagnostics.instance.record : null);
      unawaited(_relay!.connect());
      _scheduleNoteRefresh();
      unawaited(_refreshDevicePermissions());
      if (widget.role == 'companion') {
        _helpRetry ??= Timer.periodic(const Duration(seconds: 45), (_) {
          unawaited(_flushHelpQueue());
        });
      }
      if (_hasFamilyAndroid && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(_startFamilyPresence());
        unawaited(_openHelpFromNotification());
      }
      if (_hasPortal && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(_restoreStandby());
      }
    } catch (_) {
      if (_hasPortal) CompanionDiagnostics.instance.record('settings_error');
      _storageError = true;
      _status = '無法讀取裝置設定。';
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        if (!_storageError) {
          if (_hasPortal) CompanionDiagnostics.instance.recordStage('settings_loaded');
          unawaited(_completePairingSetup());
          unawaited(_reportLauncherHealth());
        }
      }
    }
  }

  Future<void> _loadFamilyPreferences() async {
    try {
      final saved = await _storage.read(key: _backgroundBlurKey);
      if (saved != null) {
        final data = jsonDecode(saved) as Map<String, dynamic>;
        final enabled = data['enabled'];
        final level = data['level'];
        if (enabled is bool && level is int && level >= 1 && level <= 3) {
          _backgroundBlur = (enabled: enabled, level: level);
        }
      }
    } catch (_) {
      // An unreadable visual preference must not stop the family app from opening.
    }
    if (_hasFamilyAndroid) {
      try {
        _fingerprintEnabled = await _storage.read(key: _fingerprintKey) == 'true';
      } catch (_) {
        // Continue requiring the settings password when the opt-in cannot be read.
      }
    }
  }

  Future<Peer?> _legacyPeer(String expectedRole) async {
    final raw = await _readStartupSetting('peer.v2');
    if (raw == null) return null;
    final peer = Peer.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    return peer.role == expectedRole ? peer : null;
  }

  // Lets the feature extensions in lib/pairing/ rebuild the page.
  void _setState(VoidCallback update) => setState(update);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _splashTimer?.cancel();
    _launcherHealthTimer?.cancel();
    _restartWatch?.cancel();
    _statusClear?.cancel();
    _companionAppVersion.dispose();
    _callHiddenGrace?.cancel();
    _finishCallTiming('cancelled');
    if (_hasPortal) {
      _syncUsageHistory(ending: true);
      CompanionDiagnostics.instance.stop();
      unawaited(UpdateSettings.setCompanionHome(false));
      unawaited(_incomingCallAction('stopCountdownTone'));
      RemoteAssist.platform.setMethodCallHandler(null);
    }
    _discardWakeInvite();
    if (_hasPortal) CompanionPortal.channel.setMethodCallHandler(null);
    if (_hasFamilyAndroid) {
      _setCallPip(false);
      _familyChannel.setMethodCallHandler(null);
    }
    _online = false;
    _callId = null;
    _closeAssist();
    _callTimer?.cancel();
    _connectionTimer?.cancel();
    _volumeTimer?.cancel();
    final video = _video;
    if (video != null) unawaited(_disposeVideo(video));
    _pairingTimer?.cancel();
    _invitationTimer?.cancel();
    _remoteApprovalTimer?.cancel();
    _rosterTimeout?.cancel();
    _noteBoundary?.cancel();
    _familyNoteSyncRetry?.cancel();
    _helpRetry?.cancel();
    _careModeRefresh?.cancel();
    _usagePoll?.cancel();
    _statusReports?.cancel();
    _usageExpiry?.cancel();
    _relay?.close();
    super.dispose();
  }

  Future<void> _run(Future<String?> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final status = await action();
      if (mounted && status != null) _status = status;
    } on FormatException catch (error) {
      if (mounted) _status = error.message;
    } catch (_) {
      if (mounted) _status = '操作未完成。請確認網路或裝置設定後再試。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_hasPortal) _syncUsageHistory();
    if (state == AppLifecycleState.resumed) {
      _relay?.checkConnection();
      unawaited(_refreshDevicePermissions());
      if (_settingsOpen && CompanionPortal.supported) unawaited(_refreshFingerprintAvailability());
      if (_applicationIcon == null) unawaited(_loadApplicationIcon());
      _familyInBackground = false;
      if (_familyLocked) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
      setState(() {});
      _scheduleNoteRefresh();
      if (_hasFamilyAndroid && !_loading) {
        unawaited(_startFamilyPresence());
        unawaited(_openHelpFromNotification());
        if (_familyHelpOpen) unawaited(_refreshSosReminderPermission());
      }
      if (widget.role == 'family') {
        _observeUsage();
        unawaited(_syncPendingFamilyNotes());
        if (!_supervisorKnown) unawaited(_fetchRoster(0));
        if (_peer case final peer?) unawaited(_loadHelpInbox(peer));
        unawaited(_requestPendingHelp());
      }
      if (_hasPortal) {
        unawaited(_publishUsage());
        unawaited(_refreshUsagePermission());
        unawaited(_readSlideshow());
        unawaited(_refreshCareMode());
      }
    }
    if (state == AppLifecycleState.resumed && _hasPortal) {
      _reportedCompanionHome = null;
      _reportCompanionHomeForUpdates();
      unawaited(_reportLauncherHealth());
      unawaited(_refreshPortalApps());
      if (!_loading) unawaited(_restoreStandby());
      final invite = _wakeInvite;
      if (invite != null) {
        _clearWakeInvite();
        if (_online && _callId == null &&
            _care.members[invite.peer.id]?.peer == invite.peer &&
            DateTime.now().millisecondsSinceEpoch < invite.wakeUntil) {
          if (!invite.assist || _canGrantAssist(invite.peer)) {
            _showIncomingCall(invite.peer, invite.id, fromBackground: true,
              assist: invite.assist, overRelay: invite.overRelay);
          } else {
            unawaited(UpdateSettings.setCallActive(false));
            unawaited(_incomingCallAction('end'));
          }
        } else {
          unawaited(UpdateSettings.setCallActive(false));
          unawaited(_incomingCallAction('end'));
        }
      }
    }
    if ((state == AppLifecycleState.hidden || state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) && widget.role == 'family') {
      _familyInBackground = true;
      if (state == AppLifecycleState.detached && _callId != null) _endCall();
      if (!_activeFamilyCall) _lockFamily();
    }
    if (state == AppLifecycleState.paused) {
      _usagePoll?.cancel();
      // Dismissing the swipe lock pauses the app for a moment while an invite
      // counts down; the countdown itself ends the call if it stays hidden.
      final countingDown = _hasPortal && _countdown > 0;
      if (_callId != null && _assist == null && !countingDown &&
          (!_hasFamilyAndroid || _video == null)) {
        _endCall();
      }
    }
  }

  Future<void> _refreshDevicePermissions() async {
    final permissions = _hasFamilyAndroid ? DevicePermissions.familyNotifications :
        _hasPortal ? DevicePermissions.video : null;
    if (permissions == null) return;
    final pending = await DevicePermissions.missing(permissions);
    if (!mounted || pending == null) return;
    setState(() {
      _needsFamilyNotifications = pending.contains(DevicePermission.familyNotifications);
      _needsCompanionVideoPermissions = pending.contains(DevicePermission.camera) ||
          pending.contains(DevicePermission.microphone);
    });
  }

  Future<void> _guideFamilyNotifications() async {
    await DevicePermissions.guide(context, DevicePermissions.familyNotifications,
      title: '開啟家人端通知',
      explanation: DevicePermissions.notificationExplanation,
    );
    await _refreshDevicePermissions();
  }

  Future<bool> _guideVideoPermissions() async {
    final granted = await DevicePermissions.guide(context, DevicePermissions.video,
      title: '開啟視訊通話權限',
      explanation: '允許使用攝影機和麥克風，家人才能在視訊通話中看見並聽見彼此。',
    );
    await _refreshDevicePermissions();
    return granted;
  }

  Future<bool> _guideVoicePermission() => DevicePermissions.guide(
    context, DevicePermissions.microphone,
    title: '開啟語音助理的麥克風',
    explanation: '允許使用麥克風後，語音助理才能聽見你說的話。',
  );

  Widget _permissionButton({required bool family}) => OutlinedButton.icon(
    onPressed: _busy || _callId != null ? null : () => _run(() async {
      if (family) {
        await _guideFamilyNotifications();
      } else {
        await _guideVideoPermissions();
      }
      return null;
    }),
    icon: Icon(family ? Icons.notifications_outlined : Icons.videocam_outlined),
    label: Text(family ? '開啟求助與 SOS 通知' : '開啟陪伴端視訊權限'),
  );

  Future<String?> _changeWakeSetting(String method, bool enabled) async {
    await _readStandby(method, enabled);
    final missing = _wakePermissionMessage;
    if (mounted && _settingsOpen && enabled && missing != null &&
        await DevicePermissions.explain(
          context, '完成背景來電設定',
          '目前$missing。補齊權限後，熄屏時才能依設定提醒家人來電。',
        ) && mounted && _settingsOpen && _callId == null) {
      final opened = await _incomingCallAction('permissions');
      if (!opened) return '無法開啟 Android 來電設定。';
    }
    return null;
  }

  Future<void> _loadApplicationIcon() async {
    if (!CompanionPortal.supported) return;
    try {
      final icon = await _familyChannel.invokeMethod<Uint8List>('applicationIcon');
      if (mounted && icon != null) setState(() => _applicationIcon = icon);
    } on PlatformException {
      // The label remains available if Android cannot render the launcher icon.
    } on MissingPluginException {
      // The standby engine may be running without an activity attached.
    }
  }

  Future<String?> _changeAppPassword() async {
    if (!_settingsOpen || _familyLocked || _callId != null) return null;
    final updated = await showDialog<bool>(
      context: context,
      builder: (context) => Dialog.fullscreen(
        child: AppPasswordPage(
          password: SettingsPassword(_storage),
          create: false,
          change: true,
          onVerified: () => Navigator.pop(context, true),
        ),
      ),
    );
    if (updated != true || !mounted) return null;
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('應用保護 PIN 已更新。')));
    return null;
  }

  Future<void> _setPrivateTask() async {
    if (!CompanionPortal.supported) return;
    try {
      await _familyChannel.invokeMethod<void>('familyPrivateTask', widget.role == 'family');
    } on PlatformException {
      // The secure unlock screen still applies if the system task preview cannot be controlled.
    } on MissingPluginException {
      // There is no Android task preview outside the native build.
    }
  }

  void _lockFamily() {
    if (!_familyUnlocked) return;
    setState(() {
      _familyUnlocked = false;
      _settingsOpen = false;
      _familyNotesOpen = false;
      _familyHelpOpen = false;
      _familyMembersOpen = false;
      _showQr = false;
      _roster = [];
      _clearRosterRequest();
    });
  }

  void _unlockFamily() {
    if (_familyInBackground) return;
    setState(() {
      _hasAppPassword = true;
      _familyUnlocked = true;
    });
    _observeUsage();
    unawaited(_openHelpFromNotification());
    unawaited(_fetchRoster(0));
    unawaited(_completePairingSetup());
  }

  Future<void> _completePairingSetup() async {
    if (!widget.doingSetup || _finishingSetup || _loading || _familyLocked) return;
    if (widget.role == 'family' ? _peer == null : _care.members.isEmpty) return;
    _finishingSetup = true;
    try {
      await widget.onSetupComplete?.call();
    } catch (_) {
      if (mounted) setState(() => _status = '無法完成初始設定，請再試一次。');
    } finally {
      _finishingSetup = false;
    }
  }

  void _reportCompanionHomeForUpdates() {
    if (!_hasPortal) return;
    final eligible = !widget.doingSetup && !_loading && !_storageError && !_settingsOpen && !_photoPuzzleOpen &&
        _voiceAssistantMode == null && !_unlocking && !_busy && _callId == null &&
        _videoRelease == null && _wakeInvite == null;
    // The slideshow goes by the page alone: after a restart the home sits behind the lock
    // screen, never resumed, and must still be able to start the slideshow.
    if (_reportedSlideshowHome != eligible) {
      _reportedSlideshowHome = eligible;
      unawaited(UpdateSettings.setSlideshowHome(eligible));
    }
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    if (_reportedCompanionHome == eligible) return;
    _reportedCompanionHome = eligible;
    unawaited(UpdateSettings.setCompanionHome(eligible));
  }

  Future<void> _readStandby(String operation, [bool? enabled]) async {
    final result = await CompanionPortal.channel.invokeMapMethod<String, bool>(
      operation, enabled,
    );
    if (!mounted || result == null) return;
    setState(() {
      _standbyEnabled = result['enabled'] == true;
      _standbyAutoWake = result['autoWake'] == true;
      _standbyAutoReturn = result['autoReturn'] == true;
      _standbyAutoReturnAvailable = result['autoReturnAvailable'] == true;
      _standbyNotificationsAllowed = result['notificationsAllowed'] == true;
      _standbyFullScreenAllowed = result['fullScreenAllowed'] == true;
      _standbyChannelAllowsFullScreen = result['channelAllowsFullScreen'] == true;
      _standbyBatteryExempt = result['batteryExempt'] == true;
    });
  }

  String? get _wakePermissionMessage {
    if (!_standbyEnabled && !_standbyAutoWake) return null;
    if (!_standbyNotificationsAllowed) return '缺少通知權限';
    if (!_standbyAutoWake) return null;
    if (!_standbyFullScreenAllowed) return '缺少全螢幕來電權限';
    if (!_standbyChannelAllowsFullScreen) return '視訊來電通知的優先程度不足';
    return null;
  }

  Future<void> _reportStandbyConnection(bool online) async {
    try {
      await CompanionPortal.channel.invokeMethod<void>('relayOnline', {'online': online, 'relay': relayUrl});
    } on PlatformException {
      // Relay delivery remains available even if Android hides the status notification.
    } on MissingPluginException {
      // No standby notification outside Android.
    }
  }

  Future<void> _restoreStandby() async {
    try {
      await _readStandby('resumeStandby');
    } on PlatformException {
      if (mounted) setState(() => _status = '無法啟動常駐待接聽，請到設定再試。');
    } on MissingPluginException {
      // The Android standby service is unavailable in non-Android builds.
    }
  }

  AssistWebSocket? _warmAssist;
  static const _retryingInvite = '陪伴端連線不穩，正在重試…';

  static const _builtInUsageLabels = {
    voiceQuestionShortcut: '我有問題（語音助手）',
    voiceHelpShortcut: '需要幫忙（語音助手）',
    photoPuzzleShortcut: '照片拼圖',
    chatGptVoiceShortcut: 'ChatGPT 語音',
    videoCallUsageKey: '視訊通話',
  };

  /// The companion's app version, as its latest usage-history answer gave it.
  final _companionAppVersion = ValueNotifier<String?>(null);

  static const _voiceDraftKey = 'voice.helpConversationDraft.v1';

  static final _invitationLifetime = pairingRequestLifetime + _approvalExtension;

  static const _familyControlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(12)),
  );

  @override
  Widget build(BuildContext context) {
    if (_splash && !_storageError && _callId == null && _countdown == 0) {
      return const LaunchSplash(message: '連線中…');
    }
    final device = widget.device;
    _queueUsageHistorySync();
    if (_familyLocked && !_loading && !_storageError) {
      return AppPasswordPage(
        password: SettingsPassword(_storage),
        create: !_hasAppPassword,
        onVerified: _unlockFamily,
        onBiometric: _hasAppPassword && _fingerprintEnabled ? AppBiometrics.authenticate : null,
      );
    }
    final family = widget.role == 'family';
    final role = family ? '家人端' : '陪伴端';
    _reportCompanionHomeForUpdates();
    final canRequest = !_familyLocked && _online && !_busy && _callId == null && _outgoing == null;
    final video = _video;
    final assist = _assist;
    final peer = _peer;
    final showingHelp = family && peer != null && _familyHelpOpen &&
        _callId == null && !widget.doingSetup;
    final managingNotes = family && _familyNotesOpen && peer != null;
    final managingMembers = family && _familyMembersOpen && _managesCompanion && peer != null;
    final showFamilyActions = family && peer != null && video == null && assist == null &&
        !showingHelp && !managingNotes && !managingMembers && !widget.doingSetup && !_settingsOpen &&
        !_loading && !_storageError && !_inCallPip;
    final pending = family ? _familyInvitation != null : _care.supervisorId == null && _incoming != null;
    final keepCompanionHome = _hasPortal &&
        _careMode['defaultHome'] == true &&
        _careMode['connected'] == true &&
        _careMode['armed'] == true &&
        _careMode['paused'] != true;
    final page = PopScope(
      canPop: !keepCompanionHome && _callId == null && !showingHelp && !managingNotes && !managingMembers &&
          !_settingsOpen && !_photoPuzzleOpen && _voiceAssistantMode == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (showingHelp) {
          setState(() => _familyHelpOpen = false);
        } else if (managingNotes) {
          setState(() => _familyNotesOpen = false);
        } else if (managingMembers) {
          _closeFamilyMembers();
        } else if (_voiceAssistantMode != null) {
          setState(() => _voiceAssistantMode = null);
        } else if (_photoPuzzleOpen) {
          setState(() => _photoPuzzleOpen = false);
        } else if (_settingsOpen) {
          _closeSettings();
        } else if (_callId != null) {
          _endCall();
        }
      },
      child: Scaffold(
        floatingActionButton: managingNotes
            ? FloatingActionButton.large(
                shape: const CircleBorder(),
                tooltip: '新增留言',
                onPressed: _busy ? null : () => _run(() => _editFamilyNote()),
                child: const Icon(Icons.add, size: 40),
              )
            : null,
        bottomNavigationBar: showFamilyActions
            ? _familyCallActions(peer, canRequest && _videoRelease == null && !_companionOffline && !_companionCallBusy)
            : null,
        appBar: _inCallPip ? null : AppBar(
          title: showingHelp ? const Text('求助訊息') : managingNotes
              ? const Text('留言管理')
              : managingMembers ? const Text('管理成員') : switch ((widget.doingSetup, _photoPuzzleOpen, assist != null && family, video != null, _settingsOpen)) {
            (true, _, _, _, _) => const Text('配對設定'),
            (_, true, _, _, _) => const Text('照片拼圖'),
            (_, _, true, _, _) => const Text('遠端協助'),
            (_, _, _, true, _) => const Text('視訊通話'),
            (_, _, _, _, true) => Text('$role設定'),
            _ => Row(
              children: [
                GestureDetector(
                  key: const ValueKey('title-icon'),
                  onLongPress: _showVersion,
                  child: PortalAppIcon(_applicationIcon),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                      '${_displayName.isEmpty ? '我在' : '$_displayName - 我在'}'
                      '${_hasPortal && !_online ? '（未連線）' : ''}',
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ],
            ),
          },
          leading: showingHelp
              ? BackButton(onPressed: () => setState(() => _familyHelpOpen = false))
              : managingNotes
              ? BackButton(onPressed: () => setState(() => _familyNotesOpen = false))
              : managingMembers ? BackButton(onPressed: _closeFamilyMembers)
              : _voiceAssistantMode != null
              ? BackButton(onPressed: () => setState(() => _voiceAssistantMode = null))
              : _photoPuzzleOpen
              ? BackButton(onPressed: () => setState(() => _photoPuzzleOpen = false))
              : _settingsOpen ? BackButton(onPressed: _closeSettings) : null,
          actions: [
            if (!showingHelp && !managingNotes && !managingMembers && video == null && !_loading && !_storageError && !_settingsOpen && !_photoPuzzleOpen && _voiceAssistantMode == null && !widget.doingSetup)
              IconButton(
                onPressed: _unlocking || (_callId != null && (family || assist?.connected != true || _callPeer?.id != _care.supervisorId)) ? null : _openSettings,
                icon: Badge(isLabelVisible: pending, child: const Icon(Icons.settings)),
                tooltip: '設定',
              ),
          ],
        ),
        body: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              assist != null && family
              ? RemoteAssistPanel(assist: assist, onEnd: () => _endCall())
              : video != null
              ? VideoCallPanel(
                  call: video,
                  pictureInPicture: _inCallPip,
                  onBackgroundBlurChanged: family ? _saveBackgroundBlur : null,
                  hangUp: () => _endCall(),
                  audioControl: family
                      ? OutlinedButton(
                          onPressed: !video.connected || _volumeRequest != null
                              ? null : () => _chooseCompanionVolume(video),
                          child: Text('陪伴音量 $_companionVolume%'),
                        )
                      : Text('播放音量 ${video.playbackVolume}%'),
                )
              : _photoPuzzleOpen
              ? PhotoPuzzle(photos: _slideshowPhotos, onExit: () => setState(() => _photoPuzzleOpen = false))
              : _loading
              ? const Center(child: CircularProgressIndicator())
              : showingHelp
              ? FamilyHelpInbox(
                  messages: _familyInbox,
                  onRead: (id) => unawaited(_markFamilyHelpRead(peer, id)),
                  onDelete: (ids) => _deleteHelpRecords(peer, ids),
                  onEnableNotifications: _needsFamilyNotifications && !_busy
                      ? () => _run(() async {
                          await _guideFamilyNotifications();
                          return null;
                        }) : null,
                  onEnableBackground: _needsFamilyPowerSettings && !_needsFamilyNotifications && !_busy
                      ? () => _run(_openFamilyPowerSettings) : null,
                  onEnableExactReminder: _needsSosReminderPermission
                      ? () => unawaited(_allowSosReminder()) : null,
                )
              : GestureDetector(
                // Swiping sideways across the settings moves to the next or previous tab.
                onHorizontalDragEnd: _settingsOpen && !widget.doingSetup ? _swipeSettings : null,
                child: ListView(
                  key: ValueKey((_settingsOpen, _settingsTab, showingHelp, managingNotes, managingMembers, !family && _countdown > 0)),
                  padding: EdgeInsets.fromLTRB(24, 24, 24, managingNotes ? 120 : 24),
                  children: [
                    if (_storageError) ...[
                      const Text('無法載入裝置設定。'),
                      if (_relay == null)
                        TextButton(
                          onPressed: () {
                            setState(() {
                              _loading = true;
                              _storageError = false;
                              _status = '';
                            });
                            unawaited(_load());
                          },
                          child: const Text('重試'),
                        ),
                    ] else ...[
                      if ((family && _needsFamilyNotifications || !family && _needsCompanionVideoPermissions) &&
                          _callId == null && !managingNotes && !managingMembers)
                        _permissionButton(family: family),
                      if (family && _needsFamilyPowerSettings && !_needsFamilyNotifications &&
                          (widget.doingSetup || _settingsOpen) && _callId == null)
                        OutlinedButton.icon(
                          onPressed: _busy ? null : () => _run(_openFamilyPowerSettings),
                          icon: const Icon(Icons.battery_saver),
                          label: const Text('允許背景接收求助'),
                        ),
                      if (widget.doingSetup) ..._initialPairingContent(device, canRequest)
                      else if (_settingsOpen) ..._settingsContent(device, canRequest)
                      else if (managingNotes) _familyNoteCard(peer)
                      else if (managingMembers) ..._familyMembersContent()
                      else ..._homeContent(),
                    ],
                    if (_busy || (managingMembers && _rosterRequest != null))
                      const LinearProgressIndicator(),
                    if (!family && assist != null) ...[
                      const SizedBox(height: 16),
                      if (assist.connected)
                        const Center(child: Text('家人正在遠端協助'))
                      else
                        const Center(
                          child: CircularProgressIndicator(semanticsLabel: '正在建立遠端協助'),
                        ),
                    ],
                    if (_status.isNotEmpty && (_settingsOpen || _countdown == 0)) ...[
                      const SizedBox(height: 16),
                      Semantics(liveRegion: true, child: Text(_status)),
                    ],
                    if (_settingsAdvanced) ...[
                      if (_hasFamilyAndroid)
                        OutlinedButton(
                          onPressed: _busy ? null : _showFamilyDiagnostics,
                          child: const Text('查看家人端診斷'),
                        ),
                      if (relayUrl == 'wss://yorisoi-relay.onrender.com/live') ...[
                        const SizedBox(height: 20),
                        UpdateSettings(installBlocked: _callId != null || _videoRelease != null),
                      ],
                      const SizedBox(height: 24),
                      const Center(child: AppVersionLabel()),
                      const SizedBox(height: 20),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: Theme.of(context).colorScheme.error,
                          foregroundColor: Theme.of(context).colorScheme.onError,
                        ),
                        onPressed: _busy || _callId != null || _outgoing != null
                            ? null : () => _run(_resetApplication),
                        child: const Text('重設'),
                      ),
                    ],
                  ],
                ),
              ),
              if (_voiceAssistantMode != null) ...[
                const ModalBarrier(dismissible: false, color: Colors.black54),
                if (_realtimeVoiceEnabled)
                  RealtimeVoicePanel(
                    mode: _voiceAssistantMode!,
                    relay: _relay,
                    nickname: _voiceSalutation,
                    weatherPlace: _weatherPlace,
                    profile: _profile.forVoice,
                    onFamilyHelp: _care.members.isEmpty ? null : _sendFamilyHelp,
                    onExit: () => setState(() => _voiceAssistantMode = null),
                  )
                else
                  VoiceAssistantPanel(
                    mode: _voiceAssistantMode!,
                    onExit: () => setState(() => _voiceAssistantMode = null),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
    if (!_hasPortal) return page;
    return CompanionSlideshow(
      eligible: !showingHelp && !widget.doingSetup && !_loading && !_storageError && !_settingsOpen && !_photoPuzzleOpen && _voiceAssistantMode == null && !_unlocking && !_busy &&
          _callId == null && _wakeInvite == null,
      settings: _slideshow,
      photos: _slideshowPhotos,
      notes: _visibleHomeNotes(),
      docked: _slideshowDocked,
      isReady: () async => await CompanionPortal.channel.invokeMethod<bool>('slideshowReady') ?? false,
      onPlaying: (playing) => unawaited(_reportSlideshow('slideshowPlaying', playing)),
      onInteraction: () => unawaited(_reportSlideshow('slideshowInteraction')),
      child: page,
    );
  }
}
