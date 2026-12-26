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
  String _status = '';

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

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _splashTimer?.cancel();
    _launcherHealthTimer?.cancel();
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
    if (!_hasPortal || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    final eligible = !widget.doingSetup && !_loading && !_storageError && !_settingsOpen && !_photoPuzzleOpen &&
        _voiceAssistantMode == null && !_unlocking && !_busy && _callId == null &&
        _videoRelease == null && _wakeInvite == null;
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

  Future<void> _refreshPortalApps() async {
    try {
      final apps = await CompanionPortal.installedApps();
      if (mounted) setState(() => _portalApps = apps);
    } on PlatformException {
      // Keep the last list if Android is temporarily unavailable.
    } on MissingPluginException {
      // Only the Android build exposes installed apps.
    }
  }

  Future<void> _onPortalEvent(MethodCall call) async {
    if (!mounted) return;
    if (call.method == 'relayNetworkAvailable') {
      _relay?.checkConnection();
      return;
    }
    if (call.method == 'slideshowDockChanged') {
      setState(() => _slideshowDocked = call.arguments == true);
      return;
    }
    if (call.method != 'home' || _callId != null) return;
    if (_photoPuzzleOpen) setState(() => _photoPuzzleOpen = false);
    if (_settingsOpen) _closeSettings();
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  Future<void> _onFamilyEvent(MethodCall call) async {
    if (!mounted) return;
    if (call.method == 'openFamilyHelp') {
      await _openHelpFromNotification();
    } else if (call.method == 'familyNetworkAvailable') {
      _relay?.checkConnection();
      unawaited(_requestPendingHelp());
    } else if (call.method == 'pipChanged') {
      final active = call.arguments == true;
      if (active && _video != null) {
        Navigator.of(context).popUntil((route) => route is! PopupRoute);
      }
      if (active) _callHiddenGrace?.cancel();
      setState(() => _inCallPip = active);
    } else if (call.method == 'callNotVisible' && _callId != null) {
      // Switching apps can stop this screen just before the call window opens.
      final callId = _callId;
      _callHiddenGrace?.cancel();
      _callHiddenGrace = Timer(const Duration(milliseconds: 1500), () {
        if (mounted && _callId == callId && !_inCallPip &&
            WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
          _endCall();
        }
      });
    }
  }

  void _setCallPip(bool enabled) {
    if (!_hasFamilyAndroid || _callPipEnabled == enabled) return;
    _callPipEnabled = enabled;
    unawaited(_familyChannel.invokeMethod<void>('callPip', enabled).catchError((Object _) {}));
  }

  PortalApp _displayPortalApp(PortalApp app) => (
    packageName: app.packageName,
    label: _portalNames[app.packageName] ?? app.label,
    icon: app.icon,
  );

  Future<String?> _renamePortalApp(PortalApp app) async {
    var alias = _portalNames[app.packageName] ?? '';
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('修改捷徑顯示名稱'),
        content: TextFormField(
          initialValue: alias,
          maxLength: 32,
          decoration: InputDecoration(
            labelText: '顯示名稱',
            hintText: app.label,
            helperText: '留空會使用原本的應用名稱。',
          ),
          onChanged: (value) => alias = value,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, alias.trim()),
            child: const Text('儲存'),
          ),
        ],
      ),
    );
    if (name == null || !mounted || !_settingsOpen || _callId != null) return null;
    final names = Map<String, String>.of(_portalNames);
    if (name.isEmpty) {
      names.remove(app.packageName);
    } else {
      names[app.packageName] = name;
    }
    await _storage.write(key: _portalNamesKey, value: jsonEncode(names));
    if (mounted) setState(() => _portalNames = names);
    return null;
  }

  Future<String?> _choosePortalApps() async {
    final installed = await CompanionPortal.installedApps();
    final apps = <PortalApp>[
      (packageName: chatGptVoiceShortcut, label: 'ChatGPT 語音', icon: null),
      ...installed,
    ];
    if (!mounted || !_settingsOpen) return null;
    final selection = await showDialog<List<String>>(
      context: context,
      builder: (_) => PortalAppPicker(apps: apps, selected: _portalShortcuts),
    );
    if (selection == null || !mounted || !_settingsOpen || _callId != null) return null;
    await _storage.write(key: _portalShortcutsKey, value: jsonEncode(selection));
    if (mounted) setState(() {
      _portalApps = installed;
      _portalShortcuts = selection;
    });
    return '';
  }

  List<PortalApp> _homePortalApps() {
    final apps = <String, PortalApp>{
      if (_voiceQuestionEnabled)
        voiceQuestionShortcut: (packageName: voiceQuestionShortcut, label: '我有問題', icon: null),
      if (_voiceHelpEnabled)
        voiceHelpShortcut: (packageName: voiceHelpShortcut, label: '需要幫忙', icon: null),
      if (_photoPuzzleEnabled)
        photoPuzzleShortcut: (packageName: photoPuzzleShortcut, label: '照片拼圖', icon: null),
      if (_portalShortcuts.contains(chatGptVoiceShortcut))
        chatGptVoiceShortcut: (packageName: chatGptVoiceShortcut, label: 'ChatGPT 語音', icon: null),
      for (final app in _portalApps)
        if (_portalShortcuts.contains(app.packageName)) app.packageName: _displayPortalApp(app),
    };
    return [
      for (final id in _portalOrder)
        if (apps.remove(id) case final app?) app,
      ...apps.values,
    ];
  }

  Future<void> _reorderPortalApp(String source, String target) async {
    if (_savingPortalOrder || _callId != null || _settingsOpen) return;
    final visible = _homePortalApps().map((app) => app.packageName).toList();
    final from = visible.indexOf(source);
    final to = visible.indexOf(target);
    if (from < 0 || to < 0 || from == to) return;

    final slots = {..._portalOrder, ...visible};
    final shown = visible.toSet();
    visible.insert(to, visible.removeAt(from));
    final reordered = visible.iterator;
    final order = [
      for (final id in slots)
        if (shown.contains(id) && reordered.moveNext()) reordered.current else id,
    ];
    final previous = _portalOrder;
    setState(() {
      _savingPortalOrder = true;
      _portalOrder = order;
    });
    try {
      await _storage.write(key: _portalOrderKey, value: jsonEncode(order));
    } catch (_) {
      if (mounted) {
        setState(() => _portalOrder = previous);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('無法儲存首頁排序。')));
      }
    } finally {
      if (mounted) setState(() => _savingPortalOrder = false);
    }
  }

  Future<void> _launchPortalApp(PortalApp app) async {
    if (app.packageName == voiceQuestionShortcut || app.packageName == voiceHelpShortcut) {
      final help = app.packageName == voiceHelpShortcut;
      if (_callId == null && (help ? _voiceHelpEnabled : _voiceQuestionEnabled)) {
        await _run(() async {
          if (_realtimeVoiceEnabled && !await _guideVoicePermission()) return null;
          if (mounted && _callId == null) {
            setState(() => _voiceAssistantMode = help ? VoiceAssistantMode.help : VoiceAssistantMode.question);
          }
          return null;
        });
      }
      return;
    }
    if (app.packageName == photoPuzzleShortcut) {
      if (_photoPuzzleEnabled && _callId == null) setState(() => _photoPuzzleOpen = true);
      return;
    }
    if (_callId != null && _assist?.connected != true) return;
    if (!_portalShortcuts.contains(app.packageName)) return;
    try {
      if (_portalPackage(app.packageName) case final package?) {
        _lastPortalLaunch = (id: app.packageName, package: package);
      }
      final opened = await CompanionPortal.channel.invokeMethod<bool>('launch', app.packageName);
      if (opened == true) return;
    } catch (_) {
      // The app may have been removed since the shortcut list was loaded.
    }
    if (mounted) {
      setState(() => _status = '無法開啟 ${app.label}。');
      unawaited(_refreshPortalApps());
    }
  }

  Future<void> _disposeVideo(VideoCall video, {Future<void>? afterViewDetached}) async {
    try {
      await video.close(afterViewDetached: afterViewDetached);
    } catch (error) {
      debugPrint('Unable to release a video call resource: ${error.runtimeType}');
    }
  }

  void _finishCallTiming(String outcome) {
    _callTimingDeadline?.cancel();
    _callTimingDeadline = null;
    final timing = _callTiming;
    _callTiming = null;
    if (timing != null) unawaited(_relay?.sendSessionTiming(timing.finish(outcome)));
  }

  void _finish([String status = '', Future<void>? endSignal]) {
    _finishCallTiming(status.isEmpty ? 'ended' : 'failed');
    final endedCallId = _callId;
    final endedPeer = _callPeer;
    if (_hasPortal && endedCallId != null) {
      CompanionDiagnostics.instance.recordStage(_assistRequested ? 'assist_ended' : 'call_ended');
      if (status.isNotEmpty) {
        CompanionDiagnostics.instance.record(_assistRequested ? 'assist_error' : 'call_error');
      }
    }
    _callTimer?.cancel();
    _connectionTimer?.cancel();
    _volumeTimer?.cancel();
    if (_assistRequested) {
      _settingsOpen = false;
      _showQr = false;
    }
    _closeAssist();
    _volumeRequest = null;
    _companionVolume = 100;
    final video = _video;
    _video = null;
    _setCallPip(false);
    if (video != null) {
      final afterViewDetached = WidgetsBinding.instance.endOfFrame
          .timeout(const Duration(milliseconds: 750), onTimeout: () {});
      final release = _disposeVideo(video, afterViewDetached: afterViewDetached);
      _videoRelease = release;
      unawaited(release.whenComplete(() {
        if (_videoRelease != release) return;
        _videoRelease = null;
        if (_callId == null) {
          unawaited(UpdateSettings.setCallActive(false));
          if (_hasFamilyAndroid) {
            unawaited(_familyChannel.invokeMethod<void>('dismissCallPip').catchError((Object _) {}));
          }
        }
        if (mounted) setState(() {});
      }));
    }
    _callId = null;
    if (_familyInBackground && widget.role == 'family') _lockFamily();
    if (_hasPortal) unawaited(_incomingCallAction('end'));
    _callPeer = null;
    _messageId = null;
    _countdown = 0;
    _status = status;
    if (endedCallId != null && endedPeer != null && _online) {
      if (widget.role == 'family' && _peer == endedPeer && !_usingRelayStatus) {
        _postCallUsageId = endedCallId;
      }
      unawaited(_refreshUsageAfterCall(endedPeer, endedCallId, endSignal));
    }
  }

  /// Remote assistance runs over the relay's WSS link only.
  Future<String?> _chooseAssistTransport(Peer peer) async {
    if (_relay?.assistRelayAvailable != true) return '遠端協助服務暫時無法使用，請稍後再試。';
    return _call(peer, assist: true, overRelay: true);
  }

  AssistWebSocket? _warmAssist;
  static const _retryingInvite = '陪伴端連線不穩，正在重試…';

  Future<String?> _call(Peer peer, {bool assist = false, bool overRelay = false}) async {
    if (!_online || _companionOffline) return '陪伴端目前未連線。';
    if (_videoRelease != null) return '正在釋放上一次通話的設備，請稍候。';
    if (_callId != null || _companionCallBusy) return '陪伴端通話或遠端協助中。';
    if (_familyLocked || (assist && !_allowsRemoteAssist)) return '此裝置目前無法發起此操作。';
    if (!assist && !await _guideVideoPermissions()) return null;
    if (!mounted || _familyLocked || !_online || _companionOffline ||
        _callId != null || _videoRelease != null || _companionCallBusy || _peer != peer) return null;
    final callId = newToken(16);
    _usageRequest = null;
    _postCallUsageId = null;
    _callId = callId;
    _callPeer = peer;
    _assistRequested = assist;
    _assistOverRelay = assist && overRelay && _relay?.assistRelayAvailable == true;
    final timing = SessionTiming(callId, assist ? 'assist' : 'video', _assistOverRelay ? 'wss' : 'webrtc');
    _callTiming = timing;
    if (assist) {
      _assistSetupClock = Stopwatch()..start();
      if (!_assistOverRelay) _warmAssistIceServers();
    }
    _status = '';
    try {
      _messageId = await _relay!.send(peer, assist ? 'assist-invite' : 'video-invite', callId,
        data: {if (_assistOverRelay) 'assistRelay': 1});
      timing.mark('invite_sent');
      if (!mounted || _callId != callId) return null;
      if (_assistOverRelay) _warmAssistLink(peer, callId, family: true);
      _callTimer = Timer(const Duration(seconds: 20), () {
        if (mounted && _callId == callId) {
          _finishCallTiming('timeout');
          setState(() => _finish(assist ? '遠端協助未接通。' : '對方未接通。'));
        }
      });
      return null;
    } catch (_) {
      _finish('無法送出來電，請確認連線。');
      return _status;
    }
  }

  Future<void> _onFrame(Map<String, dynamic> frame) async {
    if (!mounted) return;
    if (frame['type'] == 'device-status' && widget.role == 'family') {
      await _receiveRelayUsage(frame);
      return;
    }
    final messageId = frame['messageId'];
    if (frame['type'] == 'delivery-pending' || frame['type'] == 'delivered') {
      // The relay keeps an unconfirmed invite and resends it once the companion is back.
      if (messageId is String && messageId == _messageId && _callId != null && _countdown == 0 &&
          _video == null && _assist == null) {
        setState(() => _status = frame['type'] == 'delivered'
            ? (_status == _retryingInvite ? '' : _status) : _retryingInvite);
      }
      return;
    }
    if (frame['type'] == 'delivery') {
      if (messageId is String && messageId == _messageId && frame['sent'] == false &&
          frame['queued'] == true && _callId != null) {
        setState(() => _status = _retryingInvite);
      } else if (messageId is String && messageId == _messageId && frame['sent'] == false) {
        setState(() {
          if (_callPeer == _peer && !_usingRelayStatus) {
            _clearUsageSnapshot();
            _companionOffline = true;
          }
          _finish('對方目前未連線。');
        });
      }
      if (messageId == _pairingMessageId && frame['sent'] == false) {
        setState(() => _clearPairing('陪伴端目前未連線。請開啟陪伴端 App 後再試。'));
      }
      if (messageId is String && messageId == _invitationMessageId && frame['sent'] == false) {
        _clearSentInvitation();
        await _reportInvitation('家人裝置目前未連線。請讓家人開啟 App 後再邀請。');
      }
      if (messageId == _pairingReplyMessageId) {
        _pairingReplyMessageId = null;
        if (frame['sent'] == false) {
          setState(() => _status = '家人端未收到回覆。請讓家人端重新送出請求。');
        }
      }
      return;
    }
    final expiry = frame['expiresAt'];
    if (messageId is! String || expiry is! int) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _seen.removeWhere((_, expiry) => expiry <= now);
    if (_seen.containsKey(messageId) || expiry > now + 60000) return;
    final pairing = await _relay!.openPairing(frame);
    if (!mounted) return;
    if (pairing != null) {
      _seen[messageId] = expiry;
      await _onPairing(pairing);
      return;
    }
    final from = frame['from'];
    final family = widget.role == 'family';
    final peer = family ? _peer : _care.members[from]?.peer;
    if (peer == null) return;
    final message = await _relay!.open(peer, frame);
    if (!mounted || message == null ||
        (family ? _peer != peer : _care.members[from]?.peer != peer)) return;
    final callId = message['callId'];
    if (callId is! String) return;
    _seen[messageId] = expiry;
    final kind = message['kind'];
    // An authenticated message from the paired companion confirms it is reachable.
    if (family && !_usingRelayStatus) {
      _usageDeliveryFailures = 0;
      if (_companionOffline) setState(() => _companionOffline = false);
    }
    if (kind == 'family-help-request' && family) {
      await _receiveFamilyHelp(peer, callId, message);
      return;
    }
    if (kind == 'family-help-saved' && !family) {
      await _acknowledgeFamilyHelp(peer, callId);
      return;
    }
    if (kind == 'family-help-sync' && !family) {
      unawaited(_flushHelpQueue(only: peer));
      return;
    }
    if (kind == 'companion-usage-query' && !family) {
      unawaited(_reportUsage(peer, callId));
      return;
    }
    if (kind == 'companion-usage-status' && family) {
      if (!_usingRelayStatus) _receiveUsageStatus(callId, message);
      return;
    }
    if (kind == 'companion-usage-history-query' && !family) {
      unawaited(_reportUsageHistory(peer, callId, message));
      return;
    }
    if (kind == 'companion-usage-history' && family) {
      final pending = _usageHistoryRequests[callId];
      if (pending != null && !pending.isCompleted) pending.complete(message);
      return;
    }
    if (kind == 'device-display-name') {
      await _receiveProfile(peer, message);
      return;
    }
    if (_hasPortal && kind == 'companion-note-entry') {
      final id = message['id'];
      final value = message['note'];
      if (id is String && _noteIdPattern.hasMatch(id) && message.containsKey('note')) {
        await _receiveFamilyNote(peer, callId, id, value == null ? '' : value);
      }
      return;
    }
    if ((kind == 'companion-note' || kind == 'companion-note-dated') && _hasPortal) {
      await _receiveFamilyNote(peer, callId, _legacyNoteId,
          kind == 'companion-note' ? message['text'] : message['note']);
      return;
    }
    if (kind == 'companion-note-saved' && family) {
      final delivery = _noticeDelivery;
      if (delivery != null && delivery.request == callId && !delivery.saved.isCompleted) {
        delivery.saved.complete(message['ok'] == true);
      }
      return;
    }
    if (kind is String && kind.startsWith('manage-')) {
      await _onManagement(peer, kind, callId, message);
      return;
    }
    if (!family && (kind == 'video-invite' || kind == 'assist-invite') && _callId == null) {
      final assist = kind == 'assist-invite';
      if (_videoRelease != null) {
        await _relay!.send(peer, assist ? 'assist-reject' : 'video-reject', callId);
        return;
      }
      if (_hasPortal) CompanionDiagnostics.instance.recordStage(
        assist ? 'assist_invite_received' : 'call_invite_received',
      );
      final overRelay = assist && message['assistRelay'] == 1 && _relay?.assistRelayAvailable == true;
      if (assist && !_canGrantAssist(peer)) {
        await _relay!.send(peer, 'assist-reject', callId);
        return;
      }
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _clearWakeInvite();
        _showIncomingCall(peer, callId, assist: assist, overRelay: overRelay);
      } else if (_hasPortal && _wakeInvite == null) {
        // The sender stops waiting after 20 seconds. Reserve five seconds
        // for the visible countdown within the 25-second envelope lifetime.
        final wakeUntil = expiry - 10000;
        final remaining = wakeUntil - DateTime.now().millisecondsSinceEpoch;
        if (remaining <= 0) return;
        final invite = (peer: peer, id: callId, wakeUntil: wakeUntil, assist: assist, overRelay: overRelay);
        _wakeInvite = invite;
        unawaited(UpdateSettings.setCallActive(true));
        _wakeExpiry = Timer(Duration(milliseconds: remaining), _discardWakeInvite);
        final shown = await _incomingCallAction(assist ? 'notifyAssist' : 'notify', wakeUntil);
        if (!shown && _wakeInvite == invite) _discardWakeInvite();
      }
      return;
    }
    if (!family && (kind == 'video-end' || kind == 'assist-end') &&
        _wakeInvite?.id == callId && _wakeInvite?.peer == peer) {
      _discardWakeInvite();
      return;
    }
    if (callId != _callId || _callPeer?.id != peer.id) return;
    if (_assistRequested) {
      if (kind == 'assist-end' || (family && kind == 'assist-reject')) {
        final status = kind == 'assist-reject' ? '對方未允許或無法接入遠端協助。'
            : family && _assistOverRelay && _assist?.image == null
              ? '遠端協助已結束，請再試一次。'
              : '';
        setState(() => _finish(status));
      } else if (family && kind == 'assist-accept' && _assist == null) {
        _assistOverRelay = _assistOverRelay && message['assistRelay'] == 1;
        _callTiming?.transport = _assistOverRelay ? 'wss' : 'webrtc';
        unawaited(_startAssistLink(peer, callId, family: true, trickleIce: message['trickleIce'] == true));
      } else if (_assistOverRelay) {
        return;
      } else if (kind == 'assist-ice') {
        final assist = _assist;
        final batch = message['candidates'];
        if (assist != null && batch is List && batch.length <= 6) {
          await _addCallCandidates(batch, assist.addRemoteIce);
        }
      } else if (kind == (family ? 'assist-answer' : 'assist-offer')) {
        final assist = _assist;
        if (assist != null) {
          try {
            final sdp = assist.parts.add(message);
            if (sdp != null) {
              if (!family) assist.trickleIce = message['trickleIce'] == true;
              unawaited(_receiveAssistDescription(peer, assist, sdp));
            }
          } catch (_) {
            _endCall('遠端協助連線資料不完整。');
          }
        }
      }
      return;
    }
    if (kind == 'video-end' || (family && kind == 'video-reject')) {
      setState(() => _finish(kind == 'video-end' ? '' : '陪伴端已拒絕來電。'));
      return;
    }
    if (family && kind == 'video-accept' && _video == null) {
      _callTiming?.mark('accepted');
      final video = _openVideo();
      video.trickleIce = message['trickleIce'] == true;
      unawaited(_createOffer(peer, callId, video));
      return;
    }
    final video = _video;
    if (video == null) return;
    if (kind == 'video-ice') {
      final batch = message['candidates'];
      if (batch is List && batch.length <= 2) {
        if (batch.any((candidate) => candidate is Map && '${candidate['candidate']}'.contains(' typ relay'))) {
          _callTiming?.mark('remote_relay');
        }
        await _addCallCandidates(batch, video.addRemoteIce);
      }
      return;
    }
    if (kind == 'video-volume' && !family) {
      await _applyVolume(peer, callId, video, message);
      return;
    }
    if (kind == 'video-volume-result' && family) {
      _receiveVolumeResult(message);
      return;
    }
    if (family ? kind != 'video-answer' : kind != 'video-offer') return;
    try {
      final sdp = video.descriptionParts.add(message);
      if (sdp != null) {
        if (!family) video.trickleIce = message['trickleIce'] == true;
        _callTiming?.mark('description_received');
        unawaited(_receiveDescription(peer, callId, video, sdp));
      }
    } catch (_) {
      _endCall('通話連線資料不完整。請再試一次。');
    }
  }

  Future<void> _addCallCandidates(List<dynamic> batch,
      Future<void> Function(Map<String, dynamic>) receive) async {
    for (final candidate in batch.whereType<Map<String, dynamic>>()) {
      try {
        await receive(candidate);
      } catch (_) {
        // A rejected candidate does not invalidate the other paths.
      }
    }
  }

  VideoCall _openVideo() {
    _callTimer?.cancel();
    var loggedConnected = false;
    var hasFirstFrame = false;
    final timing = _callTiming;
    late final VideoCall video;
    video = VideoCall(
      backgroundPreference: _backgroundBlur,
      iceServers: _relay?.iceServers,
      onPrepared: () => timing?.mark('media_ready'),
      onRemoteFirstFrame: () {
        hasFirstFrame = true;
        timing?.mark('first_frame');
        if (video.connected && identical(_callTiming, timing)) _finishCallTiming('connected');
      },
      onReleaseStage: _hasPortal ? CompanionDiagnostics.instance.recordStage : null,
      onReleaseDetail: _hasFamilyAndroid ? (stage) {
        unawaited(_familyChannel.invokeMethod<void>('callReleaseStage', stage).catchError((Object _) {}));
      } : null,
      onChanged: () {
        if (!mounted || _video != video) return;
        if (video.connected) {
          if (timing != null && timing.path == null && !loggedConnected) {
            unawaited(video.selectedPath().then((route) => timing.path ??= route));
          }
          timing?.mark('connected');
          if (timing != null && identical(_callTiming, timing)) {
            if (hasFirstFrame) {
              _finishCallTiming('connected');
            } else {
              // A caller can keep the camera off for the entire session.
              _callTimingDeadline ??= Timer(const Duration(seconds: 12), () {
                if (identical(_callTiming, timing)) _finishCallTiming('connected');
              });
            }
          }
          if (_hasPortal && !loggedConnected) {
            loggedConnected = true;
            CompanionDiagnostics.instance.recordStage('call_media_connected');
          }
          _connectionTimer?.cancel();
          _setCallPip(true);
        }
        setState(() {});
      },
      onFailure: () {
        if (_video == video) _endCall('媒體連線已中斷。請確認兩端的網路後再試。');
      },
    );
    setState(() {
      _video = video;
      _countdown = 0;
    });
    _connectionTimer = Timer(const Duration(seconds: 65), () {
      if (_video == video) {
        _finishCallTiming('timeout');
        _endCall('連線逾時。請確認兩端的權限與網路後再試。');
      }
    });
    return video;
  }

  Future<void> _saveBackgroundBlur(BackgroundBlurPreference preference) async {
    await _storage.write(key: _backgroundBlurKey, value: jsonEncode({
      'enabled': preference.enabled, 'level': preference.level,
    }));
    if (mounted) setState(() => _backgroundBlur = preference);
  }

  Future<bool> _incomingCallAction(String method, [int? expiry]) async {
    try {
      final value = await _incomingCallChannel.invokeMethod<Object?>(method, expiry);
      return !method.startsWith('notify') || value == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  void _clearWakeInvite() {
    _wakeExpiry?.cancel();
    _wakeExpiry = null;
    _wakeInvite = null;
  }

  void _discardWakeInvite() {
    if (_wakeInvite == null) return;
    _clearWakeInvite();
    if (_callId == null) unawaited(UpdateSettings.setCallActive(false));
    unawaited(_incomingCallAction('end'));
  }

  Future<void> _loadAssistPermissions() async {
    try {
      final access = await _readStartupSetting(_assistAllowedKey);
      if (access == null) return;
      final saved = jsonDecode(access);
      if (saved is List) {
        _assistAllowed = saved.whereType<String>().toSet();
      } else if (saved is Map<String, dynamic>) {
        _assistAllowed = (saved['allowed'] as List?)?.whereType<String>().toSet() ?? {};
        _fullDisplayAssistAllowed = ((saved['fullDisplay'] as List?)?.whereType<String>().toSet() ?? <String>{})
            .intersection(_assistAllowed);
      }
    } catch (_) {
      // These preferences must not prevent ordinary calls.
    }
  }

  bool _canGrantAssist(Peer peer) => _hasPortal &&
      _care.members[peer.id]?.peer == peer && _care.members[peer.id]?.memberOnly != true && _assistAllowed.contains(peer.id);

  Future<String?> _setAssistAllowed(Peer peer, bool allowed, {bool fullDisplay = false}) async {
    if (allowed && await RemoteAssist.platform.invokeMethod<bool>('available') != true) {
      if (mounted && _settingsOpen && _callId == null &&
          await DevicePermissions.explain(
            context, '開啟遠端協助權限',
            '請到 Android 無障礙設定開啟「我在遠端協助」，返回後即可授權已配對的家人。',
            action: '開啟無障礙設定',
          ) && mounted && _settingsOpen && _callId == null) {
        await RemoteAssist.platform.invokeMethod<void>('settings');
      }
      return null;
    }
    if (!mounted || !_settingsOpen || _callId != null) return null;
    if (_care.members[peer.id]?.peer != peer || _care.members[peer.id]?.memberOnly == true) return null;
    final next = _assistAllowed.intersection(_care.members.keys.toSet());
    final full = _fullDisplayAssistAllowed.intersection(next);
    if (fullDisplay) {
      if (!next.contains(peer.id)) return null;
      if (allowed) {
        full.add(peer.id);
      } else {
        full.remove(peer.id);
      }
    } else if (allowed) {
      next.add(peer.id);
    } else {
      next.remove(peer.id);
      full.remove(peer.id);
    }
    await _storage.write(key: _assistAllowedKey, value: jsonEncode({
      'allowed': next.toList(),
      'fullDisplay': full.toList(),
    }));
    if (mounted) setState(() {
      _assistAllowed = next;
      _fullDisplayAssistAllowed = full;
    });
    return null;
  }

  Future<void> _sendAssistRejected(Peer peer, String callId) async {
    try {
      await _relay?.send(peer, 'assist-reject', callId);
    } catch (_) {
      // The sender will time out if it cannot receive the rejection.
    }
  }

  /// Joins the assistance relay while the invite is answered, so the session is
  /// ready the moment the companion accepts.
  void _warmAssistLink(Peer peer, String callId, {required bool family}) {
    _warmAssist?.close();
    final link = AssistWebSocket(widget.device, peer, callId, family: family);
    _warmAssist = link;
    unawaited(link.open().catchError((Object _) {
      // Accepting opens a fresh link if this one could not join.
    }));
  }

  AssistWebSocket? _takeWarmAssist(String callId) {
    final link = _warmAssist;
    _warmAssist = null;
    if (link == null || link.closed || link.call != callId) {
      link?.close();
      return null;
    }
    return link;
  }

  void _closeAssist() {
    _warmAssist?.close();
    _warmAssist = null;
    final assist = _assist;
    _assist = null;
    _assistRequested = false;
    _assistOverRelay = false;
    _assistSetupClock?.stop();
    _assistSetupClock = null;
    _assistIceServers = null;
    _assistLimit?.cancel();
    _assistLimit = null;
    if (assist != null) unawaited(assist.close().catchError((Object _) {}));
  }

  void _warmAssistIceServers() {
    _assistIceServers = _relay?.iceServers().catchError((Object _) => fallbackIceServers);
  }

  Future<void> _startAssistLink(Peer peer, String callId, {
    required bool family,
    bool trickleIce = false,
  }) async {
    if (!mounted || _callId != callId) return;
    _callTimer?.cancel();
    final timing = _callTiming;
    timing?.mark('accepted');
    if (!family) {
      try {
        final started = await RemoteAssist.platform.invokeMethod<bool>('begin', {
          'session': callId,
          'name': _familyDisplayName(peer.id),
          'fullDisplay': _fullDisplayAssistAllowed.contains(peer.id),
          'packages': [
            ..._portalShortcuts,
          ],
        });
        if (started != true || !mounted || _callId != callId) {
          if (started == true) await RemoteAssist.platform.invokeMethod<void>('end', callId);
          if (mounted && _callId == callId) {
            setState(() => _finish('請確認平板已解鎖，且已啟用遠端協助無障礙服務。'));
            await _sendAssistRejected(peer, callId);
          }
          return;
        }
      } catch (_) {
        if (mounted && _callId == callId) setState(() => _finish('無法開啟遠端協助。'));
        await _sendAssistRejected(peer, callId);
        return;
      }
    }
    final warming = _assistIceServers;
    final overRelay = _assistOverRelay;
    const relayFailed = '遠端協助未能連線，請再試一次。';
    var loggedConnected = false;
    final assist = RemoteAssist(
      id: callId, family: family,
      relay: overRelay ? (device: widget.device, peer: peer) : null,
      warmed: overRelay ? _takeWarmAssist(callId) : null,
      setupClock: _assistSetupClock,
      onFirstFrameDelivered: _hasPortal ? () {
        CompanionDiagnostics.instance.recordStage('assist_first_frame');
        timing?.mark('first_frame');
        if (identical(_callTiming, timing)) _finishCallTiming('connected');
      } : null,
      iceServers: warming == null ? _relay?.iceServers : () => warming,
      onChanged: () {
        if (!mounted || _callId != callId) return;
        if (_assist?.connected == true) {
          timing?.mark('connected');
          if (_assist?.image != null) {
            timing?.mark('first_frame');
            if (identical(_callTiming, timing)) _finishCallTiming('connected');
          }
          _connectionTimer?.cancel();
          if (_hasPortal && !loggedConnected) {
            loggedConnected = true;
            CompanionDiagnostics.instance.recordStage(overRelay ? 'assist_wss_ready' : 'assist_webrtc_ready');
          }
        }
        setState(() {});
      },
      onFailure: () {
        if (_callId == callId) _endCall(overRelay
            ? '遠端協助已中斷，請再試一次。'
            : '遠端協助連線已中斷（診斷碼 A-PEER）。');
      },
    );
    assist.trickleIce = trickleIce;
    setState(() {
      _assist = assist;
      _status = '';
    });
    _assistLimit = Timer(const Duration(minutes: 10), () => _endCall('已達遠端協助的 10 分鐘上限。'));
    _connectionTimer = Timer(const Duration(seconds: 50), () {
      _finishCallTiming('timeout');
      _endCall('遠端協助連線逾時。');
    });
    try {
      if (overRelay && !family) {
        await _relay!.send(peer, 'assist-accept', callId, data: {'assistRelay': 1});
        if (!mounted || _assist != assist) return;
      }
      await assist.prepare();
      timing?.mark('transport_ready');
      if (!mounted || _assist != assist || overRelay) return;
      if (family) {
        await _sendAssistDescription(peer, assist, 'assist-offer', assist.offer);
      } else {
        await _relay!.send(peer, 'assist-accept', callId, data: {'trickleIce': true});
      }
    } catch (_) {
      if (mounted && _assist == assist) _endCall(overRelay
          ? relayFailed : '無法建立遠端協助（診斷碼 A-OFFER）。');
    }
  }

  Future<void> _receiveAssistDescription(Peer peer, RemoteAssist assist, String sdp) async {
    try {
      if (assist.family) {
        await assist.acceptAnswer(sdp);
      } else {
        await _sendAssistDescription(peer, assist, 'assist-answer', () => assist.answer(sdp));
      }
    } catch (_) {
      if (mounted && _assist == assist) _endCall('無法建立遠端協助（診斷碼 A-ANSWER）。');
    }
  }

  Future<void> _loadCompanionInfo() async {
    try {
      final raw = await _readStartupSetting(_noticeKey);
      if (raw != null) {
        final saved = Map<String, Object?>.from(jsonDecode(raw) as Map);
        _familyNotes = {
          for (final entry in saved.entries)
            entry.key: _decodeIncomingNotes(entry.value),
        };
      }
    } catch (_) {
      // Notes are optional. A damaged note file must not affect incoming calls.
    }
    try {
      final raw = await _readStartupSetting(_weatherPlaceKey);
      if (raw != null) _weatherPlace = WeatherPlace.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      // Leave weather unconfigured if the saved city is invalid.
    }
  }

  Future<void> _refreshUsagePermission() async {
    try {
      final allowed = await _usageChannel.invokeMethod<bool>('allowed') == true;
      if (mounted && allowed != _usageAllowed) setState(() => _usageAllowed = allowed);
    } on PlatformException {
      // The permission remains hidden if Android cannot report it.
    } on MissingPluginException {
      // Only the Android build exposes device status.
    }
  }

  void _clearUsageSnapshot() {
    _usageExpiry?.cancel();
    _usageRequest = null;
    _postCallUsageId = null;
    _usageDeliveryFailures = 0;
    _companionOffline = false;
    _relayCompanionOnline = false;
    _companionUsage = null;
  }

  void _observeUsage() {
    _usagePoll?.cancel();
    final peer = _peer;
    if (!_online || peer == null || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    if (_relay?.watchDeviceStatus(peer) == true) return;
    _startLegacyUsagePolling();
  }

  void _startLegacyUsagePolling() {
    _usagePoll?.cancel();
    if (!_online || _peer == null || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    unawaited(_queryUsage());
    _usagePoll = Timer.periodic(const Duration(seconds: 12), (_) => unawaited(_queryUsage()));
  }

  Future<void> _queryUsage() async {
    final peer = _peer;
    if (_usingRelayStatus || !_online || peer == null || _callId != null || _settingsOpen || _familyLocked ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    final request = newToken(16);
    _usageRequest = request;
    final relay = _relay;
    if (relay == null) return;
    try {
      final forwarded = await relay.sendConfirmed(peer, 'companion-usage-query', request);
      if (!mounted || !_online || _peer != peer || _relay != relay ||
          _usageRequest != request || _usingRelayStatus) return;
      if (forwarded) {
        _usageDeliveryFailures = 0;
        if (_companionOffline) setState(() => _companionOffline = false);
      } else if (++_usageDeliveryFailures >= 2 && !_companionOffline) {
        setState(() {
          _usageExpiry?.cancel();
          _companionUsage = null;
          _companionOffline = true;
        });
      }
    } catch (_) {
      // The local connection monitor handles failure to reach the relay itself.
    }
  }

  void _receiveUsageStatus(String callId, Map<String, dynamic> message) {
    final afterCall = message['afterCall'] == true;
    final expectedId = afterCall ? _postCallUsageId : _usageRequest;
    if (callId != expectedId || (afterCall && _callId != null)) return;
    _usageDeliveryFailures = 0;
    _postCallUsageId = null;
    if (!afterCall) _usageRequest = null;
    _setUsageSnapshot(message, const Duration(seconds: 30));
  }

  Future<void> _receiveRelayUsage(Map<String, dynamic> frame) async {
    final peer = _peer;
    final relay = _relay;
    if (!_online || peer == null || frame['companion'] != peer.id ||
        relay == null || !relay.deviceStatusAvailable) return;
    _usagePoll?.cancel();
    if (frame['state'] == 'legacy') {
      final switched = !_legacyCompanionStatus;
      setState(() {
        if (switched) _clearUsageSnapshot();
        _legacyCompanionStatus = true;
      });
      _startLegacyUsagePolling();
      return;
    }
    final online = frame['state'] == 'online';
    final validFor = frame['validFor'];
    final stopwatch = Stopwatch()..start();
    final message = online && validFor is int && validFor > 0 && validFor <= 35000
        ? await relay.openDeviceStatus(peer, frame) : null;
    if (!mounted || _peer != peer || _relay != relay || !_online) return;
    final remaining = validFor is int ? validFor - stopwatch.elapsedMilliseconds : 0;
    setState(() {
      _clearUsageSnapshot();
      _legacyCompanionStatus = false;
      _relayCompanionOnline = online;
      _companionOffline = !online;
    });
    if (message != null && remaining > 0) {
      _setUsageSnapshot(message, Duration(milliseconds: remaining));
    }
  }

  void _setUsageSnapshot(Map<String, dynamic> message, Duration lifetime) {
    final app = message['app'];
    final moving = message['moving'];
    setState(() {
      _companionUsage = {
        'sharing': message['sharing'] == true,
        'docked': message['docked'] == true,
        'interactive': message['interactive'] == true,
        'moving': moving is bool ? moving : null,
        'app': app is String && app.runes.length <= 64 ? app : null,
        'usageAllowed': message['usageAllowed'] == true,
        'otherApp': message['otherApp'] == true,
        'callBusy': message['callBusy'] == true,
        if (message['battery'] case final int battery when battery >= 0 && battery <= 100)
          'battery': battery,
        'powered': message['powered'] == true,
      };
      if (message['health'] case final Map<Object?, Object?> health) {
        _companionHealth = CompanionHealth.fromMap(health);
        _companionHealthAt = DateTime.now();
      }
    });
    unawaited(_syncPendingFamilyNotes());
    if (!_supervisorKnown) {
      unawaited(_fetchRoster(_familyMembersOpen ? _rosterOffset : 0));
    }
    _usageExpiry?.cancel();
    _usageExpiry = Timer(lifetime, () {
      if (mounted) setState(() => _companionUsage = null);
    });
  }

  Future<void> _refreshUsageAfterCall(Peer peer, String callId, Future<void>? endSignal) async {
    // Let the companion clear its busy state before sending or requesting a snapshot.
    if (endSignal != null) await endSignal;
    if (!mounted || !_online || _callId != null) return;
    if (widget.role == 'family') {
      if (_peer == peer && !_usingRelayStatus) _observeUsage();
    } else if (_care.members[peer.id]?.peer == peer &&
        (_relay?.deviceStatusAvailable != true || _lastUsageRequestByPeer.containsKey(peer.id))) {
      await _reportUsage(peer, callId, afterCall: true);
    }
  }

  Future<Map<String, Object?>?> _sampleUsage() async {
    if (!_hasPortal || !_shareUsage) return null;
    final pending = _usageSample ??= _usageChannel.invokeMapMethod<String, Object?>('sample')
        .timeout(const Duration(seconds: 3));
    try {
      final sample = await pending;
      return sample == null ? null : _describeCurrentUse(sample);
    } catch (_) {
      return null;
    } finally {
      if (identical(_usageSample, pending)) _usageSample = null;
    }
  }

  static const _builtInUsageLabels = {
    voiceQuestionShortcut: '我有問題（語音助手）',
    voiceHelpShortcut: '需要幫忙（語音助手）',
    photoPuzzleShortcut: '照片拼圖',
    chatGptVoiceShortcut: 'ChatGPT 語音',
    videoCallUsageKey: '視訊通話',
  };

  /// The Android package a home shortcut opens, or null for 我在's own features.
  String? _portalPackage(String id) => id == chatGptVoiceShortcut
      ? 'com.openai.chatgpt'
      : id.startsWith('brave-pwa:')
          ? 'com.brave.browser'
          : id.startsWith('builtin:') ? null : id;

  /// The name family set for a shortcut, else the name the home screen shows.
  String? _usageLabel(String key) {
    final alias = _portalNames[key]?.trim();
    if (alias != null && alias.isNotEmpty) return alias;
    if (_builtInUsageLabels[key] case final label?) return label;
    for (final app in _portalApps) {
      if (app.packageName == key) return app.label;
    }
    return null;
  }

  /// The 我在 feature open on the companion screen, as its home shortcut id.
  String? get _featureUsageKey => switch (_voiceAssistantMode) {
        VoiceAssistantMode.help => voiceHelpShortcut,
        VoiceAssistantMode.question => voiceQuestionShortcut,
        null => _photoPuzzleOpen ? photoPuzzleShortcut : null,
      };

  /// Names what the companion is doing the way family knows it: a shortcut's
  /// alias rather than its browser, and 我在's own features instead of idle.
  Map<String, Object?> _describeCurrentUse(Map<String, Object?> sample) {
    final described = Map<String, Object?>.of(sample)..remove('package');
    String limit(String value) => String.fromCharCodes(value.runes.take(64));
    final feature = _featureUsageKey;
    if (sample['interactive'] == true && sample['otherApp'] != true && feature != null &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      described['app'] = limit(_usageLabel(feature) ?? '我在');
      described['otherApp'] = true;
      described['builtIn'] = true;
      return described;
    }
    final package = sample['package'];
    if (sample['otherApp'] == true && package is String) {
      final launch = _lastPortalLaunch;
      final key = launch != null && launch.package == package ? launch.id : package;
      final label = _usageLabel(key);
      if (label != null && label.isNotEmpty) described['app'] = limit(label);
    }
    return described;
  }

  Future<void> _setUsageHistoryEnabled(bool enabled) async {
    if (!_hasPortal) return;
    try {
      await _usageChannel.invokeMethod<void>('historyEnabled', enabled);
      // A maintenance window left open by a restart must not hide later use.
      if (enabled && !_usageExcluded) await _usageChannel.invokeMethod<void>('endExclusion');
    } catch (_) {
      // History is optional; the live status keeps working without it.
    }
  }

  void _queueUsageHistorySync() {
    if (!_hasPortal || _usageHistorySyncQueued) return;
    _usageHistorySyncQueued = true;
    scheduleMicrotask(() {
      _usageHistorySyncQueued = false;
      if (mounted) _syncUsageHistory();
    });
  }

  /// Records feature and call time, and marks maintenance (settings, remote
  /// assistance) so it is not counted as the companion's own use.
  void _syncUsageHistory({bool ending = false}) {
    if (!_hasPortal || !_shareUsage) return;
    final now = DateTime.now();
    final visible = !ending && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    void record(String key, String kind, DateTime start) {
      unawaited(_usageChannel.invokeMethod<void>('recordSpan', {
        'key': key, 'kind': kind,
        'start': start.millisecondsSinceEpoch, 'end': now.millisecondsSinceEpoch,
      }).catchError((Object _) {}));
    }

    final feature = visible ? _featureUsageKey : null;
    if (feature != _usageFeature) {
      final previous = _usageFeature;
      final since = _usageFeatureSince;
      if (previous != null && since != null) record(previous, 'feature', since);
      _usageFeature = feature;
      _usageFeatureSince = feature == null ? null : now;
    }
    final inCall = !ending && _callId != null && !_assistRequested && _video?.connected == true;
    if (inCall && _usageCallSince == null) _usageCallSince = now;
    final callSince = _usageCallSince;
    if (!inCall && callSince != null) {
      record(videoCallUsageKey, 'call', callSince);
      _usageCallSince = null;
    }
    final excluded = !ending && (_settingsOpen || _assist != null || (_callId != null && _assistRequested));
    if (excluded != _usageExcluded) {
      _usageExcluded = excluded;
      unawaited(_usageChannel.invokeMethod<void>(excluded ? 'beginExclusion' : 'endExclusion')
          .catchError((Object _) {}));
    }
  }

  Future<void> _reportUsageHistory(Peer peer, String request, Map<String, dynamic> message) async {
    Future<void> reply(Map<String, Object?> data) async {
      try {
        // Every answer carries the companion's version, so the family sees it even without history.
        await _relay?.send(peer, 'companion-usage-history', request,
            data: {...data, if (_appVersion != null) 'version': _appVersion});
      } catch (_) {
        // The family page shows that the history is unavailable.
      }
    }

    final unit = UsagePeriodUnit.values.asNameMap()[message['unit']];
    final offset = message['offset'];
    if (!_shareUsage || unit == null || offset is! int || offset > 0 || offset < -400) {
      await reply({'ok': false});
      return;
    }
    final period = UsagePeriod.of(unit, offset, DateTime.now());
    Map<String, Object?>? raw;
    try {
      raw = await _usageChannel.invokeMapMethod<String, Object?>('history', {
        'from': period.fromDay, 'to': period.toDay,
      }).timeout(const Duration(seconds: 8));
    } catch (_) {
      raw = null;
    }
    if (!mounted || _care.members[peer.id]?.peer != peer) return;
    if (raw == null || raw['enabled'] != true) {
      await reply({'ok': false});
      return;
    }
    final totals = <String, ({String kind, int count, int ms})>{};
    for (final row in (raw['rows'] as List? ?? const []).whereType<Map>()) {
      final key = row['key'];
      final kind = row['kind'];
      final count = row['count'];
      final ms = row['ms'];
      if (key is! String || kind is! String || count is! int || ms is! int) continue;
      final native = row['label'];
      final label = _usageLabel(key) ?? (native is String && native.isNotEmpty ? native : key);
      final name = String.fromCharCodes(label.runes.take(64));
      final previous = totals[name];
      totals[name] = (
        kind: kind,
        count: (previous?.count ?? 0) + count,
        ms: (previous?.ms ?? 0) + ms,
      );
    }
    final since = raw['since'];
    final report = UsageReport(
      title: period.title,
      entries: [
        for (final entry in totals.entries)
          if (entry.value.count > 0 || entry.value.ms >= 1000)
            UsageEntry(entry.key, entry.value.kind, entry.value.count, entry.value.ms ~/ 1000),
      ],
      sinceDay: since is int ? since : null,
      usageAllowed: raw['usageAllowed'] != false,
    );
    await reply({'ok': true, ...report.toMessage()});
  }

  Future<UsageReport?> _loadUsageHistory(UsagePeriodUnit unit, int offset) async {
    final peer = _peer;
    final relay = _relay;
    if (peer == null || relay == null || !_online) return null;
    final request = newToken(16);
    final answer = Completer<Map<String, dynamic>>();
    _usageHistoryRequests[request] = answer;
    try {
      await relay.send(peer, 'companion-usage-history-query', request,
          data: {'unit': unit.name, 'offset': offset});
      final message = await answer.future.timeout(const Duration(seconds: 15));
      final version = message['version'];
      if (version is String && version.isNotEmpty && version.runes.length <= 40) {
        _companionAppVersion.value = version;
      }
      return message['ok'] == true ? UsageReport.fromMessage(message) : null;
    } catch (_) {
      return null;
    } finally {
      _usageHistoryRequests.remove(request);
    }
  }

  /// The companion's app version, as its latest usage-history answer gave it.
  final _companionAppVersion = ValueNotifier<String?>(null);

  /// A call or remote assistance is being set up or running: the usage page waits,
  /// so opening it cannot interrupt the session.
  bool get _sessionActive =>
      _busy || _callId != null || _videoRelease != null || _companionCallBusy;

  void _openUsageHistory() {
    if (_sessionActive) return;
    final name = _peerNames[_peer?.id];
    _companionAppVersion.value = null;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => FamilyUsageStatsPage(
        title: '${name == null || name.isEmpty ? '陪伴端' : name}的使用記錄',
        load: _loadUsageHistory,
        companionVersion: _companionAppVersion,
      ),
    ));
  }

  Future<void> _publishUsage() async {
    final relay = _relay;
    if (widget.role != 'companion' || !_online || relay == null ||
        !relay.deviceStatusAvailable) return;
    _statusDirty = true;
    if (_publishingStatus) return;
    _publishingStatus = true;
    try {
      while (_statusDirty && mounted && _online && _relay == relay && relay.deviceStatusAvailable) {
        _statusDirty = false;
        final members = _care.members.values.map((member) => member.peer).toList();
        final sample = await _sampleUsage();
        if (!mounted || !_online || _statusDirty) continue;
        final health = await _healthSample();
        if (!mounted || !_online || _statusDirty) continue;
        await relay.publishDeviceStatus(members, {
          if (health != null) 'health': health,
          if (_shareUsage && sample != null) ...sample,
          'sharing': _shareUsage && sample != null,
          'callBusy': _callId != null,
        }, () => mounted && _online && !_statusDirty);
      }
    } catch (_) {
      // The next report retries when the relay is reachable.
    } finally {
      _publishingStatus = false;
    }
  }

  Future<void> _reportUsage(Peer peer, String request, {bool afterCall = false}) async {
    final now = DateTime.now();
    _lastUsageRequestByPeer.removeWhere((_, time) => now.difference(time).inSeconds >= 5);
    if (afterCall) {
      _lastUsageRequestByPeer.remove(peer.id);
    } else {
      if (_lastUsageRequestByPeer.containsKey(peer.id)) return;
      _lastUsageRequestByPeer[peer.id] = now;
    }
    try {
      final sample = await _sampleUsage();
      if (!mounted || !_online || _care.members[peer.id]?.peer != peer ||
          (afterCall && _callId != null)) return;
      await _relay?.send(peer, 'companion-usage-status', request,
        data: {
          if (afterCall) 'afterCall': true,
          if (_shareUsage && sample != null) ...sample,
          'sharing': _shareUsage && sample != null,
          'callBusy': _callId != null,
        });
    } catch (_) {
      // Status is optional and must never interrupt call signaling.
    }
  }

  Widget _companionUsageCard() {
    final name = _peerNames[_peer?.id];
    final usage = _companionUsage;
    final details = switch ((usage?['docked'], usage?['interactive'], usage?['moving'])) {
      (true, _, _) => '已連接底座',
      (false, false, _) => '未連接底座 · 待機',
      (false, true, true) => '未連接底座 · 偵測到移動，可能手持',
      (false, true, false) => '未連接底座 · 未偵測到明顯移動',
      _ => '未連接底座 · 手持狀態未知',
    };
    final app = usage?['app'];
    final usingOtherApp = usage?['otherApp'] == true;
    final busy = _callId != null || _companionCallBusy;
    final colors = Theme.of(context).colorScheme;
    final background = !_online || _companionOffline || (usage == null && !busy)
        ? colors.surfaceContainerHighest
        : busy
          ? Colors.red.shade100
          : usage?['sharing'] != true
            ? colors.surfaceContainerHighest
            : usage?['docked'] != true || usingOtherApp
              ? Colors.yellow.shade100
              : Colors.green.shade100;
    final text = !_online ? '等待連線'
        : _companionOffline ? '陪伴端未連線'
        : busy ? '通話或遠端協助中'
        : usage == null ? (_relayCompanionOnline ? '陪伴端已連線' : '暫無裝置狀態')
        : usage['sharing'] != true ? '陪伴端未開啟使用狀態分享'
        : details;
    return Card(
      margin: EdgeInsets.zero,
      shape: _familyControlShape,
      color: background,
      child: ListTile(
        textColor: ThemeData.estimateBrightnessForColor(background) == Brightness.dark
            ? Colors.white : Colors.black87,
        iconColor: ThemeData.estimateBrightnessForColor(background) == Brightness.dark
            ? Colors.white : Colors.black87,
        contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        onTap: _online && !_sessionActive ? _openUsageHistory : null,
        trailing: _online && !_sessionActive
            // Shrinks rather than overflow when the tile is short or text is large.
            ? FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.bar_chart, size: 32),
                    if (usage?['sharing'] == true && usage?['battery'] is int)
                      CompanionBatteryLevel(
                        percent: usage!['battery'] as int,
                        powered: usage['powered'] == true,
                        width: 32,
                      ),
                  ],
                ),
              )
            : null,
        leading: const Icon(Icons.tablet_android, size: 36),
        title: Text(
          name == null || name.isEmpty ? '陪伴裝置狀態' : name,
          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          usingOtherApp && app is String && app.isNotEmpty
              ? '$text\n正在使用「$app」'
              : usage?['sharing'] == true && usage?['usageAllowed'] != true
                ? '$text\n請在陪伴端的「我在」設定開啟 Android 使用情況存取權，以查看正在使用的 App。'
                : text,
          style: const TextStyle(fontSize: 18),
        ),
      ),
    );
  }

  Map<String, HomeNote> _decodeIncomingNotes(Object? value) {
    final legacy = HomeNote.decode(value);
    if (legacy != null) return {_legacyNoteId: legacy};
    if (value is! Map) return {};
    return {
      for (final entry in value.entries)
        if (entry.key is String && _noteIdPattern.hasMatch(entry.key as String))
          if (HomeNote.decode(entry.value) case final note?) entry.key as String: note,
    };
  }

  Future<void> _writeNotes(Future<void> Function() write) {
    final result = _noteWrites.then((_) => write());
    _noteWrites = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Iterable<HomeNote> get _allHomeNotes sync* {
    for (final notes in _familyNotes.values) {
      yield* notes.values;
    }
    for (final entry in _outgoingNotes.values) {
      if (entry.sent != null) yield entry.sent!;
      if (entry.pending != null) yield entry.pending!;
    }
  }

  void _scheduleNoteRefresh() {
    _noteBoundary?.cancel();
    final now = DateTime.now();
    DateTime? next;
    var expired = false;
    for (final note in _allHomeNotes) {
      expired |= note.expiredAt(now);
      for (final date in [note.start, note.end].whereType<DateTime>()) {
        if (date.isAfter(now) && (next == null || date.isBefore(next))) next = date;
      }
    }
    if (next != null) {
      _noteBoundary = Timer(next.difference(now), () {
        if (!mounted) return;
        setState(() {});
        _scheduleNoteRefresh();
      });
    }
    if (expired) unawaited(_clearExpiredNotes());
  }

  Future<void> _clearExpiredNotes() async {
    try {
      await _writeNotes(() async {
        if (!mounted) return;
        final now = DateTime.now();
        if (_hasPortal) {
          final kept = <String, Map<String, HomeNote>>{};
          for (final author in _familyNotes.entries) {
            final notes = Map<String, HomeNote>.of(author.value)
              ..removeWhere((_, note) => note.expiredAt(now));
            if (notes.isNotEmpty) kept[author.key] = notes;
          }
          if (kept.values.fold(0, (n, notes) => n + notes.length) !=
              _familyNotes.values.fold(0, (n, notes) => n + notes.length)) {
            await _saveIncomingNotes(kept);
          }
        } else if (_peer case final peer?) {
          final kept = <String, ({HomeNote? sent, HomeNote? pending})>{};
          var changed = false;
          for (final entry in _outgoingNotes.entries) {
            final old = entry.value;
            final sentExpired = old.sent?.expiredAt(now) == true;
            final sent = sentExpired ? null : old.sent;
            final pendingExpired = old.pending?.expiredAt(now) == true ||
                (sentExpired && old.pending?.text.isEmpty == true);
            final pending = pendingExpired ? null : old.pending;
            changed |= sentExpired || pendingExpired;
            if (sent != null || pending != null) kept[entry.key] = (sent: sent, pending: pending);
          }
          if (changed) await _saveOutgoingNotes(peer, kept);
        }
      });
    } catch (_) {
      // Overdue notes remain hidden. Try storing the cleanup again on resume.
    }
  }

  Future<void> _saveIncomingNotes(Map<String, Map<String, HomeNote>> notes) async {
    await _storage.write(key: _noticeKey, value: jsonEncode({
      for (final author in notes.entries)
        author.key: {for (final entry in author.value.entries) entry.key: entry.value.toJson()},
    }));
    if (mounted) {
      setState(() => _familyNotes = notes);
      _scheduleNoteRefresh();
    }
  }

  Future<void> _receiveFamilyNote(Peer peer, String request, String id, Object? value) async {
    final note = HomeNote.decode(value);
    if (note == null || utf8.encode(note.text).length > 1500) return;
    var saved = false;
    try {
      await _writeNotes(() async {
        if (!mounted || _care.members[peer.id]?.peer != peer) return;
        final notes = Map<String, Map<String, HomeNote>>.of(_familyNotes)
          ..removeWhere((author, _) => !_care.members.containsKey(author));
        final authored = Map<String, HomeNote>.of(notes[peer.id] ?? {});
        if (note.text.isEmpty || note.expiredAt(DateTime.now())) {
          authored.remove(id);
        } else {
          authored[id] = note;
        }
        if (authored.isEmpty) {
          notes.remove(peer.id);
        } else {
          notes[peer.id] = authored;
        }
        await _saveIncomingNotes(notes);
        saved = true;
      });
    } catch (_) {
      // Acknowledge only after writing the note.
    }
    try {
      await _relay?.send(peer, 'companion-note-saved', request, data: {'ok': saved});
    } catch (_) {
      // The sender can retry after reconnecting.
    }
  }

  Future<void> _requestPendingHelp() async {
    final peer = _peer;
    final relay = _relay;
    if (!_online || peer == null || relay == null) return;
    try {
      await relay.send(peer, 'family-help-sync', newToken(16));
    } catch (_) {
      // A reconnect or the companion retry will check the outbox again.
    }
  }

  List<FamilyHelpMessage> _savedHelp(Map<String, dynamic> entries, int now) {
    final messages = [
      for (final entry in entries.entries)
        if (FamilyHelpMessage.decode(entry.key, entry.value, now) case final message?) message,
    ]..sort((a, b) => b.sentAt.compareTo(a.sentAt));
    final retained = messages.take(FamilyHelpMessage.limit).toList();
    final ids = retained.map((message) => message.id).toSet();
    entries.removeWhere((id, _) => !ids.contains(id));
    return retained;
  }

  List<FamilyHelpMessage> _pendingHelp(Map<String, dynamic> entries, int now) {
    return _savedHelp(entries, now).where((message) {
      final raw = entries[message.id];
      final targets = raw is Map ? raw['recipients'] : null;
      if (targets is List && !message.expiredAt(now)) {
        targets.removeWhere((id) => !_care.members.containsKey(id));
        if (targets.isNotEmpty) return true;
      }
      entries.remove(message.id);
      return false;
    }).toList();
  }

  Future<void> _openHelpFromNotification() async {
    final peer = _peer;
    if (!_hasFamilyAndroid || !mounted || _familyLocked || _familyInBackground ||
        _callId != null || peer == null || widget.doingSetup) return;
    try {
      final id = await _familyChannel.invokeMethod<String>('consumeFamilyHelpNotification');
      if (id != null && mounted && !_familyLocked && _peer == peer && _callId == null) {
        setState(() {
          _familyHelpOpen = true;
          _settingsOpen = false;
          _familyNotesOpen = false;
          _familyMembersOpen = false;
        });
        unawaited(_markFamilyHelpRead(peer, id));
        unawaited(_refreshSosReminderPermission());
      }
    } catch (_) {
      // The inbox is still accessible directly from the family home screen.
    }
  }

  Future<void> _loadHelpInbox(Peer peer) async {
    try {
      final messages = await _helpStorage.change(_helpInboxKey(peer), (entries) =>
        _savedHelp(entries, DateTime.now().millisecondsSinceEpoch),
      );
      if (mounted && _peer == peer) {
        setState(() => _familyInbox = messages.where((message) => !message.deleted).toList());
      }
    } catch (_) {
      // Failure to load the inbox must not block calls.
    }
  }

  Future<void> _receiveFamilyHelp(Peer peer, String id, Map<String, dynamic> data) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final message = FamilyHelpMessage.decode(id, {
      'text': data['text'],
      'sentAt': data['sentAt'],
      'emergency': data['emergency'],
      'conversation': data['conversation'],
    }, now);
    if (message == null || message.expiredAt(now)) return;
    if (!_postingFamilyHelp.add(id)) return;
    try {
      final (inbox, shouldNotify) = await _helpStorage.change(_helpInboxKey(peer), (entries) {
        _savedHelp(entries, now);
        final entry = entries.putIfAbsent(id, () => {
          ...message.toJson(), if (_hasFamilyAndroid) 'noticePending': true,
        });
        final shouldNotify = entry is Map && entry['noticePending'] == true &&
            entry['deleted'] != true && entry['unread'] != false;
        return (_savedHelp(entries, now), shouldNotify);
      });
      if (!mounted || _peer != peer || !inbox.any((item) => item.id == id)) return;
      setState(() => _familyInbox = inbox.where((item) => !item.deleted).toList());
      if (shouldNotify && _hasFamilyAndroid) {
        final stored = inbox.firstWhere((item) => item.id == id);
        final posted = await _familyChannel.invokeMethod<bool>('familyHelpNotification', {
          'id': id, 'text': stored.text, 'emergency': stored.emergency,
        });
        if (posted != true) return;
        await _helpStorage.change(_helpInboxKey(peer), (entries) {
          final entry = entries[id];
          if (entry is Map) entry.remove('noticePending');
        });
        if (!mounted || _peer != peer) return;
      }
      await _relay?.send(peer, 'family-help-saved', id);
    } catch (_) {
      // The companion retries if persistence, notification, or acknowledgement fails.
    } finally {
      _postingFamilyHelp.remove(id);
    }
  }

  /// The watchdog restarted this companion, or put the previous version back,
  /// while nobody could reach it: tell the family now that it is connected again.
  Future<void> _reportRecovery() async {
    if (!_hasPortal || _care.members.isEmpty) return;
    String? event;
    try {
      event = await CompanionPortal.channel.invokeMethod<String>('takeRecoveryNotice');
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
    final text = switch (event) {
      'restart' => '陪伴端剛才連不上伺服器，已自動重新啟動，現在恢復連線。',
      'rollback' => '陪伴端更新後無法連線，已自動改回上一版，現在恢復連線。',
      _ => null,
    };
    if (text != null) await _sendFamilyHelp(text, emergency: false);
  }

  /// How the assistant addresses the companion: the voice nickname if one is set,
  /// otherwise the companion's name the family sees, such as 李爺爺.
  String get _voiceSalutation => _voiceNickname.isNotEmpty ? _voiceNickname : _displayName.trim();

  static const _voiceDraftKey = 'voice.helpConversationDraft.v1';

  /// 0.9.3 to 0.9.11 saved the whole 需要幫忙 conversation to send to family.
  /// Family now get only the message the companion confirms: drop any leftover.
  Future<void> _sendLeftoverVoiceDraft() async {
    try {
      await _helpStorage.change(_voiceDraftKey, (entries) => entries.clear());
    } catch (_) {
      // Nothing is sent from it either way.
    }
  }

  Future<FamilyHelpResult> _sendFamilyHelp(String text, {
    required bool emergency, String? conversation, String? id,
  }) async {
    final recipients = _care.members.keys.toList();
    if (recipients.isEmpty) return FamilyHelpResult.noFamily;
    final now = DateTime.now().millisecondsSinceEpoch;
    final message = FamilyHelpMessage(id ?? newToken(16), text, now, emergency: emergency, conversation: conversation);
    try {
      final saved = await _helpStorage.change(_helpOutboxKey, (entries) {
        final pending = _pendingHelp(entries, now).length;
        if (pending >= (emergency ? FamilyHelpMessage.limit : 30)) return false;
        entries[message.id] = {...message.toJson(), 'recipients': recipients};
        return true;
      });
      if (!saved) {
        CompanionDiagnostics.instance.recordStage('help_queue_failed');
        return FamilyHelpResult.unavailable;
      }
    } catch (_) {
      CompanionDiagnostics.instance.recordStage('help_queue_failed');
      return FamilyHelpResult.unavailable;
    }
    CompanionDiagnostics.instance.recordStage('help_queued');
    if (!mounted || !_online) return FamilyHelpResult.queued;
    final receipt = Completer<bool>();
    _helpReceipts[message.id] = receipt;
    unawaited(_flushHelpQueue(priority: message.id));
    try {
      final delivered = await receipt.future.timeout(const Duration(seconds: 4), onTimeout: () => false);
      if (delivered) CompanionDiagnostics.instance.recordStage('help_delivery_confirmed');
      return delivered ? FamilyHelpResult.delivered : FamilyHelpResult.queued;
    } finally {
      _helpReceipts.remove(message.id);
    }
  }

  Future<void> _acknowledgeFamilyHelp(Peer peer, String id) async {
    try {
      final accepted = await _helpStorage.change(_helpOutboxKey, (entries) {
        final raw = entries[id];
        final targets = raw is Map ? raw['recipients'] : null;
        if (targets is! List || !targets.contains(peer.id)) return false;
        targets.remove(peer.id);
        if (targets.isEmpty) entries.remove(id);
        return true;
      });
      final receipt = _helpReceipts[id];
      if (accepted && receipt != null && !receipt.isCompleted) receipt.complete(true);
    } catch (_) {
      // Retrying an acknowledged request is safe because its message ID is stable.
    }
  }

  Future<void> _flushHelpQueue({String? priority, Peer? only}) async {
    final relay = _relay;
    if (!mounted || !_online || relay == null) return;
    if (_sendingHelpQueue) {
      if (priority != null) _pendingHelpPriority = priority;
      return;
    }
    _sendingHelpQueue = true;
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      final batch = await _helpStorage.change(_helpOutboxKey, (entries) {
        final messages = _pendingHelp(entries, now);
        return <(FamilyHelpMessage, String)>[
          for (final message in messages)
            for (final id in (entries[message.id]['recipients'] as List).whereType<String>())
              if (only == null || only.id == id) (message, id),
        ];
      });
      _helpAttempts.removeWhere((_, attemptedAt) => now - attemptedAt > FamilyHelpMessage.lifetime.inMilliseconds);
      batch.sort((a, b) {
        if (a.$1.emergency != b.$1.emergency) return a.$1.emergency ? -1 : 1;
        if (a.$1.id == priority && b.$1.id != priority) return -1;
        if (b.$1.id == priority && a.$1.id != priority) return 1;
        return (_helpAttempts[(a.$1.id, a.$2)] ?? 0)
            .compareTo(_helpAttempts[(b.$1.id, b.$2)] ?? 0);
      });
      var sent = 0;
      for (final (message, id) in batch) {
        if (!mounted || !_online || _relay != relay) break;
        final peer = _care.members[id]?.peer;
        if (peer == null) continue;
        final key = (message.id, id);
        if (now - (_helpAttempts[key] ?? 0) < 8000) continue;
        _helpAttempts[key] = now;
        await relay.send(peer, 'family-help-request', message.id,
          data: {
            'text': message.text, 'sentAt': message.sentAt, if (message.emergency) 'emergency': true,
            if (message.conversation != null) 'conversation': message.conversation!,
          },
        );
        if (!message.emergency && ++sent >= 6) break;
      }
    } catch (_) {
      // Keep the durable queue for the next reconnect or retry.
    } finally {
      _sendingHelpQueue = false;
      final next = _pendingHelpPriority;
      _pendingHelpPriority = null;
      if (next != null) unawaited(_flushHelpQueue(priority: next));
    }
  }

  Future<void> _markFamilyHelpRead(Peer peer, String id) async {
    try {
      await _helpStorage.change(_helpInboxKey(peer), (entries) {
        final raw = entries[id];
        if (raw is Map) {
          raw['unread'] = false;
          raw.remove('noticePending');
        }
      });
      _dismissFamilyHelpNotification(id);
      await _loadHelpInbox(peer);
    } catch (_) {
      // Keep the unread badge if the local write fails.
    }
  }

  Future<bool> _deleteHelpRecords(Peer peer, Set<String> ids) async {
    try {
      await _helpStorage.change(_helpInboxKey(peer), (entries) {
        for (final id in ids) {
          final raw = entries[id];
          if (raw is Map) {
            raw['deleted'] = true;
            raw['unread'] = false;
            raw.remove('noticePending');
            raw.remove('text');
          }
        }
      });
      ids.forEach(_dismissFamilyHelpNotification);
      await _loadHelpInbox(peer);
      return true;
    } catch (_) {
      return false;
    }
  }

  void _dismissFamilyHelpNotification(String id) {
    if (_hasFamilyAndroid) {
      unawaited(_familyChannel.invokeMethod<void>('dismissFamilyHelpNotification', id)
          .catchError((Object _) {}));
    }
  }

  void _openHelpInbox(Peer peer) {
    setState(() => _familyHelpOpen = true);
    if (_hasFamilyAndroid) unawaited(_refreshSosReminderPermission());
    unawaited(_requestPendingHelp());
    unawaited(_loadHelpInbox(peer));
  }

  Future<void> _refreshSosReminderPermission() async {
    try {
      final allowed = await _familyChannel.invokeMethod<bool>('canScheduleSosReminder');
      if (mounted) setState(() => _needsSosReminderPermission = allowed == false);
    } catch (_) {
      // The SOS inbox remains available if Android cannot query alarm settings.
    }
  }

  Future<void> _allowSosReminder() async {
    try {
      await _familyChannel.invokeMethod<void>('allowSosReminder');
    } catch (_) {
      // Inexact Android alarms still provide a fallback reminder.
    }
  }

  Widget _familyHelpButton(Peer peer) {
    final unread = _familyInbox.where((message) => message.unread).length;
    return _familyMessageButton(
      icon: Badge(
        isLabelVisible: unread > 0,
        backgroundColor: _helpNoticeColor,
        child: const Icon(Icons.notifications_active_outlined, size: 48),
      ),
      label: '求助訊息',
      count: unread > 0 ? '（$unread 則未讀）' : '（${_familyInbox.length} 則）',
      onPressed: _busy ? null : () => _openHelpInbox(peer),
    );
  }

  Future<void> _loadFamilyHomeNote(Peer? peer) async {
    final notes = <String, ({HomeNote? sent, HomeNote? pending})>{};
    if (peer != null) {
      try {
        final raw = await _storage.read(key: _homeNoteKey(peer));
        if (raw != null) {
          final state = jsonDecode(raw) as Map;
          final entries = state['entries'];
          if (entries is Map) {
            for (final entry in entries.entries) {
              final id = entry.key;
              final value = entry.value;
              if (id is String && _noteIdPattern.hasMatch(id) && value is Map) {
                notes[id] = (sent: HomeNote.decode(value['sent']), pending: HomeNote.decode(value['pending']));
              }
            }
          } else {
            final sent = HomeNote.decode(state['sent']);
            final pending = HomeNote.decode(state['pending']);
            if (sent != null || pending != null) notes[_legacyNoteId] = (sent: sent, pending: pending);
          }
        } else {
          final old = await _storage.read(key: 'family.note.draft.${peer.id}');
          if (old != null && old.isNotEmpty) notes[_legacyNoteId] = (sent: null, pending: HomeNote.decode(old));
        }
      } catch (_) {
        // An unreadable note must not prevent using the app.
      }
    }
    if (!mounted || _peer != peer) return;
    setState(() => _outgoingNotes = notes);
    _scheduleNoteRefresh();
  }

  Future<void> _saveOutgoingNotes(
    Peer peer, Map<String, ({HomeNote? sent, HomeNote? pending})> notes,
  ) async {
    await _storage.write(key: _homeNoteKey(peer), value: jsonEncode({
      'entries': {
        for (final entry in notes.entries) entry.key: {
          'sent': entry.value.sent?.toJson(), 'pending': entry.value.pending?.toJson(),
        },
      },
    }));
    if (!mounted || _peer != peer) return;
    setState(() => _outgoingNotes = notes);
    _scheduleNoteRefresh();
  }

  Future<String?> _editFamilyNote([String? id]) async {
    final peer = _peer;
    if (peer == null || _settingsOpen || _callId != null) return null;
    final entry = _outgoingNotes[id];
    final chosen = await editHomeNote(context, entry?.pending ?? entry?.sent);
    if (chosen == null || !mounted || _settingsOpen || _callId != null || _peer != peer) return null;
    return _sendFamilyNote(peer, id ?? newToken(16), chosen);
  }

  Future<void> _confirmDeleteFamilyNote(Peer peer, String id) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('刪除留言？'),
        content: const Text('這則留言會從陪伴端首頁移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('刪除'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted && _peer == peer && _outgoingNotes.containsKey(id)) {
      await _run(() => _sendFamilyNote(peer, id, const HomeNote('')));
    }
  }

  Future<String?> _sendFamilyNote(Peer peer, String id, HomeNote note) async {
    if (note.expiredAt(DateTime.now())) return '留言已到期，請選擇新的有效期間。';
    await _writeNotes(() async {
      if (!mounted || _peer != peer) return;
      await _saveOutgoingNotes(peer, {
        ..._outgoingNotes, id: (sent: _outgoingNotes[id]?.sent, pending: note),
      });
    });
    unawaited(_syncPendingFamilyNotes());
    return '';
  }

  Future<void> _syncPendingFamilyNotes() async {
    final peer = _peer;
    final relay = _relay;
    if (!mounted || !_online || peer == null || relay == null) return;
    if (_syncingFamilyNotes) {
      _familyNoteSyncRequested = true;
      return;
    }
    _familyNoteSyncRetry?.cancel();
    _familyNoteSyncRetry = null;
    _syncingFamilyNotes = true;
    try {
      while (mounted && _online && _peer == peer && _relay == relay) {
        final now = DateTime.now();
        final next = _outgoingNotes.entries.where((entry) {
          final pending = entry.value.pending;
          return pending != null && !pending.expiredAt(now);
        }).firstOrNull;
        if (next == null) break;
        final note = next.value.pending!;
        if (!await _deliverFamilyNote(relay, peer, next.key, note)) break;
      }
    } catch (_) {
      // The locally saved change remains pending and will be retried.
    } finally {
      _syncingFamilyNotes = false;
      final requested = _familyNoteSyncRequested;
      _familyNoteSyncRequested = false;
      if (mounted && _online && _peer != null) {
        if (requested) {
          unawaited(_syncPendingFamilyNotes());
        } else {
          final now = DateTime.now();
          if (_outgoingNotes.values.any((entry) =>
              entry.pending != null && !entry.pending!.expiredAt(now))) {
            _familyNoteSyncRetry = Timer(
              const Duration(seconds: 15), _syncPendingFamilyNotes,
            );
          }
        }
      }
    }
  }

  Future<bool> _deliverFamilyNote(LiveRelay relay, Peer peer, String id, HomeNote note) async {
    final request = newToken(16);
    final saved = Completer<bool>();
    _noticeDelivery = (request: request, saved: saved);
    try {
      final delivered = await relay.sendConfirmed(peer, 'companion-note-entry', request, data: {
        'id': id, 'note': note.text.isEmpty ? null : note.toJson(),
      });
      if (!delivered ||
          !await saved.future.timeout(const Duration(seconds: 8), onTimeout: () => false)) {
        return false;
      }
      await _writeNotes(() async {
        if (!mounted || _peer != peer) return;
        final current = _outgoingNotes[id];
        if (current == null) return;
        final notes = Map<String, ({HomeNote? sent, HomeNote? pending})>.of(_outgoingNotes);
        final pending = identical(current.pending, note) ? null : current.pending;
        final sent = note.text.isEmpty || note.expiredAt(DateTime.now()) ? null : note;
        if (sent == null && pending == null) {
          notes.remove(id);
        } else {
          notes[id] = (sent: sent, pending: pending);
        }
        await _saveOutgoingNotes(peer, notes);
      });
      return true;
    } finally {
      if (_noticeDelivery?.request == request) _noticeDelivery = null;
    }
  }

  bool _hasFamilyNote(({HomeNote? sent, HomeNote? pending}) entry, DateTime now) {
    final sent = entry.sent;
    final pending = entry.pending;
    return (sent != null && !sent.expiredAt(now)) ||
        (pending != null && !pending.expiredAt(now));
  }

  Widget _familyNoteButton() {
    final now = DateTime.now();
    final count = _outgoingNotes.values.where((entry) => _hasFamilyNote(entry, now)).length;
    return _familyMessageButton(
      icon: const Icon(Icons.chat_bubble_outline, size: 48),
      label: '陪伴留言',
      count: '（$count 則）',
      onPressed: _busy ? null : () => setState(() => _familyNotesOpen = true),
    );
  }

  Widget _familyMessageButton({
    required Widget icon,
    required String label,
    required String count,
    required VoidCallback? onPressed,
  }) => OutlinedButton(
    style: OutlinedButton.styleFrom(
      minimumSize: const Size(0, 84),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      shape: _familyControlShape,
    ),
    onPressed: onPressed,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        icon,
        const SizedBox(height: 8),
        Text(label, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 4),
        Text(count, style: Theme.of(context).textTheme.bodyMedium),
      ],
    ),
  );

  Widget _familyNoteCard(Peer peer) {
    final now = DateTime.now();
    final entries = _outgoingNotes.entries
        .where((entry) => _hasFamilyNote(entry.value, now)).toList().reversed;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (entries.isEmpty)
              const Text('目前沒有留言。')
            else
              Text('點留言可以編輯，左右滑動可以刪除。', style: Theme.of(context).textTheme.bodySmall),
            for (final entry in entries)
              _familyNoteRow(peer, entry.key, entry.value, now),
          ],
        ),
      ),
    );
  }

  Widget _familyNoteRow(Peer peer, String id, ({HomeNote? sent, HomeNote? pending}) entry, DateTime now) {
    final note = entry.sent?.expiredAt(now) == true ? null : entry.sent;
    final pending = entry.pending?.expiredAt(now) == true ? null : entry.pending;
    final deleting = pending?.text.isEmpty == true;
    final displayed = deleting ? note : pending ?? note;
    if (displayed == null && !deleting) return const SizedBox.shrink();
    final theme = Theme.of(context);
    Widget swipeBackground(Alignment alignment) => Container(
      color: theme.colorScheme.errorContainer,
      alignment: alignment,
      padding: const EdgeInsets.symmetric(horizontal: 22),
      child: Icon(Icons.delete_outline, color: theme.colorScheme.onErrorContainer),
    );
    // Like help messages: swipe either way to delete, tap to edit.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 1),
        Dismissible(
          key: ValueKey('family-note-$id'),
          direction: _busy || deleting ? DismissDirection.none : DismissDirection.horizontal,
          background: swipeBackground(Alignment.centerLeft),
          secondaryBackground: swipeBackground(Alignment.centerRight),
          confirmDismiss: (_) async {
            await _confirmDeleteFamilyNote(peer, id);
            return false;
          },
          child: InkWell(
            onTap: _busy || deleting ? null : () => _run(() => _editFamilyNote(id)),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _familyNoteDeliveryBadge(delivered: pending == null),
                      const Spacer(),
                      if (!deleting) Icon(Icons.chevron_right, color: theme.colorScheme.outline),
                    ],
                  ),
                  if (displayed != null) ...[
                    ..._familyNoteDetails(displayed),
                    if (!displayed.visibleAt(now)) const Text('尚未開始'),
                  ],
                  if (deleting) const Text('待同步刪除'),
                ],
              ),
            ),
          ),
        ),
        if (pending != null)
          TextButton(
            onPressed: _busy || !_online ? null : _syncPendingFamilyNotes,
            child: const Text('重新送出'),
          ),
      ],
    );
  }

  Widget _familyNoteDeliveryBadge({required bool delivered}) {
    final theme = Theme.of(context);
    final color = delivered ? theme.colorScheme.primary : theme.colorScheme.error;
    return DecoratedBox(
      decoration: ShapeDecoration(
        shape: StadiumBorder(side: BorderSide(color: color)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(9, 4, 10, 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(delivered ? Icons.check_circle_outline : Icons.schedule,
                color: color, size: 16),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                delivered ? '已送達' : '未送達',
                style: theme.textTheme.labelMedium?.copyWith(color: color),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _familyNoteDetails(HomeNote note) {
    final start = note.start?.toLocal();
    final end = note.lastDay;
    String date(DateTime value) => '${value.year}/${value.month}/${value.day}';
    return [
      Text(
        note.text,
        style: Theme.of(context).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
      ),
      if (start != null && end != null) ...[
        const SizedBox(height: 4),
        Text(date(start)),
        if (!DateUtils.isSameDay(start, end)) Text(date(end)),
      ],
    ];
  }

  Future<String?> _chooseWeatherPlace() async {
    var query = '';
    final search = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('搜尋天氣城市'),
        content: TextField(
          onChanged: (text) => query = text.trim(),
          onSubmitted: (text) => Navigator.pop(dialogContext, text.trim()),
          decoration: const InputDecoration(hintText: '輸入平板所在城市，例如東京'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, query), child: const Text('搜尋')),
        ],
      ),
    );
    if (!mounted || !_settingsOpen || search == null) return null;
    if (search.length < 2 || search.length > 80) return '請輸入 2 到 80 個字元的城市名稱。';
    final places = await findWeatherPlaces(search);
    if (!mounted || !_settingsOpen) return null;
    if (places.isEmpty) return '找不到這個城市，請試試附近城市或英文名稱。';
    final place = await showDialog<WeatherPlace>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('選擇天氣城市'),
        children: [
          for (final place in places)
            SimpleDialogOption(onPressed: () => Navigator.pop(context, place), child: Text(place.name)),
        ],
      ),
    );
    if (!mounted || !_settingsOpen || place == null) return null;
    await _storage.write(key: _weatherPlaceKey, value: jsonEncode(place.toJson()));
    if (mounted) setState(() => _weatherPlace = place);
    return '';
  }

  Future<void> _readSlideshow([String method = 'slideshowSettings', Object? arguments]) async {
    try {
      final raw = await CompanionPortal.channel.invokeMapMethod<Object?, Object?>(method, arguments);
      if (!mounted || raw == null) return;
      final photos = (raw['photos'] as List<Object?>).cast<String>();
      setState(() {
        _slideshow = SlideshowSettings.fromMap(raw);
        if (!listEquals(_slideshowPhotos, photos)) {
          _slideshowPhotos = photos;
        }
        _slideshowDocked = raw['docked'] == true;
        _slideshowCanWake = raw['canAutoWake'] == true;
        _slideshowExactAlarmAllowed = raw['exactAlarmAllowed'] == true;
      });
    } on MissingPluginException {
      if (method != 'slideshowSettings') rethrow;
    } on PlatformException {
      if (method != 'slideshowSettings') rethrow;
    }
  }

  Future<void> _reportSlideshow(String operation, [Object? value]) async {
    try {
      await CompanionPortal.channel.invokeMethod<void>(operation, value);
    } on PlatformException {
      // The activity can detach before reporting the slideshow change.
    } on MissingPluginException {
      // The background engine has no slideshow window.
    }
  }

  Future<String?> _pickSlideshowPhotos() async {
    Map<String, int>? result;
    try {
      result = await CompanionPortal.channel.invokeMapMethod<String, int>('pickSlideshowPhotos');
    } on PlatformException {
      return '無法匯入照片。請確認網路連線，或試試平板上的照片。';
    }
    if (result == null || !mounted) return null;
    await _readSlideshow();
    final saved = result['saved'];
    final selected = result['selected'];
    return saved == selected ? '' : '已匯入 $saved 張照片，共選取 $selected 張。';
  }

  Future<String?> _clearSlideshowPhotos() async {
    final clear = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清除幻燈片播放清單？'),
        content: const Text('會移除我在的播放副本，Google 相簿及原始照片會保留。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('清除')),
        ],
      ),
    );
    if (clear != true || !mounted || !_settingsOpen) return null;
    await _readSlideshow('clearSlideshowPhotos');
    return null;
  }

  Future<void> _showWakeDiagnostics() async {
    String? trace;
    try {
      trace = await _incomingCallChannel.invokeMethod<String>('wakeDiagnostics');
    } on PlatformException {
      trace = '無法讀取來電紀錄。';
    }
    if (!mounted || !_settingsOpen) return;
    String? recovery;
    try {
      recovery = await CompanionPortal.channel.invokeMethod<String>('recoveryTrace')
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // Older or unattached Android hosts may not expose the native trace.
    }
    if (!mounted || !_settingsOpen) return;
    final message = [
      if (trace?.isNotEmpty == true) trace!,
      if (recovery?.isNotEmpty == true) '最近啟動與更新紀錄\n$recovery',
    ].join('\n\n');
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('陪伴端診斷'),
        content: SingleChildScrollView(
          child: SelectableText(
            message.isEmpty ? '尚無背景來電紀錄。' : message,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('關閉')),
        ],
      ),
    );
  }

  Future<void> _showFamilyDiagnostics() async {
    var text = '尚無 Android 異常結束紀錄。';
    try {
      final snapshot = await CompanionPortal.channel.invokeMapMethod<String, dynamic>(
        'diagnosticSnapshot', {'afterAnr': 0},
      ).timeout(const Duration(seconds: 5));
      final exits = (snapshot?['exits'] as List? ?? const []).whereType<Map>();
      final anr = snapshot?['anr'];
      final lines = <String>[];
      for (final exit in exits) {
        final time = exit['time'];
        if (time is! int) continue;
        final kind = exit['kind'];
        final date = DateTime.fromMillisecondsSinceEpoch(time).toLocal();
        lines.add('${date.toString().split('.').first} · $kind');
        if (anr is Map && anr['time'] == time) lines.add('  分類 ${anr['stage']}');
      }
      if (lines.isNotEmpty) text = lines.join('\n');
      final trace = snapshot?['familyCallTrace'];
      if (trace is String && trace.isNotEmpty) {
        text = '$text\n\n最近掛斷紀錄\n$trace';
      }
    } catch (_) {
      text = '暫時無法讀取 Android 診斷，請稍後再試。';
    }
    if (!mounted || !_settingsOpen) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('家人端診斷'),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('關閉')),
        ],
      ),
    );
  }

  void _playCountdownTone() {
    if (_hasPortal) {
      unawaited(_incomingCallAction('playCountdownTone'));
    } else {
      unawaited(SystemSound.play(SystemSoundType.alert));
    }
  }

  void _showIncomingCall(Peer peer, String callId, {
    bool fromBackground = false, bool assist = false, bool overRelay = false,
  }) {
    if (assist && fromBackground) {
      unawaited(CompanionPortal.channel.invokeMethod<void>('assistDismissSwipe').catchError((Object _) {}));
    }
    Navigator.of(context).popUntil((route) => route is! PopupRoute);
    unawaited(_incomingCallAction('dismissNotification'));
    if (fromBackground) unawaited(_incomingCallAction('wakeCountdown'));
    setState(() {
      _settingsOpen = false;
      _voiceAssistantMode = null;
      _photoPuzzleOpen = false;
      _showQr = false;
      _callId = callId;
      _callPeer = peer;
      _assistRequested = assist;
      _assistOverRelay = overRelay;
      _callTiming = SessionTiming(callId, assist ? 'assist' : 'video', overRelay ? 'wss' : 'webrtc');
      _countdown = 5;
      _status = '';
    });
    if (assist && !overRelay) _warmAssistIceServers();
    if (assist && overRelay) _warmAssistLink(peer, callId, family: false);
    _playCountdownTone();
    // An invite brings 我在 to the front from another app; that can take a moment,
    // so the countdown waits for it and only gives up if it stays in the background.
    var away = 0;
    _callTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _callId != callId) {
        timer.cancel();
        return;
      }
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        if (++away >= 4) _endCall();
        return;
      }
      away = 0;
      if (_countdown <= 1) {
        unawaited(_reply(peer, true));
      } else {
        setState(() => _countdown--);
      }
    });
  }

  Future<void> _reply(Peer peer, bool accepted) async {
    final callId = _callId;
    if (callId == null || _countdown == 0) return;
    _callTimer?.cancel();
    if (_assistRequested) {
      unawaited(_incomingCallAction('stopCountdownTone'));
      setState(() => _countdown = 0);
      if (accepted && _canGrantAssist(peer)) {
        await _startAssistLink(peer, callId, family: false);
      } else {
        setState(() => _finish());
        await _sendAssistRejected(peer, callId);
      }
      return;
    }
    String? permissionError;
    if (accepted && _hasPortal) {
      final missing = await DevicePermissions.missing(DevicePermissions.video);
      if (!mounted || _callId != callId || _countdown == 0) return;
      if (missing?.isNotEmpty == true) {
        permissionError = '接聽視訊前，請開啟攝影機和麥克風權限。';
        accepted = false;
        unawaited(_refreshDevicePermissions());
      }
    }
    if (accepted) {
      _callTiming?.mark('accepted');
      setState(() => _countdown = 0);
      if (_hasPortal) {
        unawaited(_incomingCallAction('stopCountdownTone'));
        unawaited(_incomingCallAction('pauseMediaForAcceptedCall'));
      }
      final video = _openVideo(); unawaited(video.prepare().catchError((Object _) {}));
    } else {
      setState(() => _finish(permissionError ?? ''));
    }
    try {
      await _relay!.send(peer, accepted ? 'video-accept' : 'video-reject', callId,
        data: {if (accepted) 'trickleIce': true});
    } catch (_) {
      if (mounted && (accepted ? _callId == callId : _callId == null)) {
        setState(() => _finish('無法送出來電回覆。'));
      }
    }
  }

  Future<void> _createOffer(Peer peer, String callId, VideoCall video) async {
    try {
      await video.prepare();
      await _sendVideoDescription(peer, callId, video, 'video-offer', video.offer);
    } catch (_) {
      if (_video == video) _endCall('無法建立通話（診斷碼 V-OFFER）。請確認權限與網路。');
    }
  }

  Future<void> _receiveDescription(Peer peer, String callId, VideoCall video, String sdp) async {
    try {
      if (widget.role == 'family') {
        await video.acceptAnswer(sdp);
      } else {
        await video.prepare();
        await _sendVideoDescription(peer, callId, video, 'video-answer', () => video.answer(sdp));
      }
    } catch (_) {
      if (_video == video) _endCall('無法建立通話（診斷碼 V-ANSWER）。請確認權限與網路。');
    }
  }

  Future<void> _sendVideoDescription(Peer peer, String callId, VideoCall video,
      String kind, Future<String> Function() create) async {
    final timing = _callTiming;
    await _sendMediaDescription(
      peer, callId, kind, create,
      canSend: () => mounted && _video == video && _callId == callId,
      trickleIce: video.trickleIce,
      iceKind: 'video-ice',
      onLocalIce: (handler) => video.onLocalIce = handler,
      onCandidate: (candidate) {
        if ('${candidate['candidate']}'.contains(' typ relay')) timing?.mark('local_relay');
      },
    );
    timing?.mark('description_sent');
  }

  Future<void> _sendAssistDescription(Peer peer, RemoteAssist assist, String kind,
      Future<String> Function() create) async {
    await _sendMediaDescription(
      peer, assist.id, kind, create,
      canSend: () => mounted && _assist == assist && _callId == assist.id,
      trickleIce: assist.trickleIce,
      iceKind: 'assist-ice',
      onLocalIce: (handler) => assist.onLocalIce = handler,
      maxCandidates: 6,
    );
  }

  Future<void> _sendMediaDescription(Peer peer, String callId, String kind,
      Future<String> Function() create, {
    required bool Function() canSend,
    required bool trickleIce,
    required String iceKind,
    required void Function(void Function(Map<String, dynamic>)) onLocalIce,
    void Function(Map<String, dynamic> candidate)? onCandidate,
    int maxCandidates = 2,
  }) async {
    final pending = <Map<String, dynamic>>[];
    var descriptionSent = false;
    var sending = false;
    Future<void> flush() async {
      if (!descriptionSent || sending) return;
      sending = true;
      try {
        while (canSend() && pending.isNotEmpty) {
          // Most calls between two homes connect through the TURN relay: send those first.
          prioritizeCallIce(pending);
          final batch = takeCallIceBatch(pending, maxCandidates: maxCandidates);
          await _relay!.send(peer, iceKind, callId, data: {'candidates': batch});
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      } catch (_) {
        if (canSend()) _endCall('無法傳送連線資料。');
      } finally {
        sending = false;
      }
    }
    if (trickleIce) {
      onLocalIce((candidate) {
        if (!canSend()) return;
        onCandidate?.call(candidate);
        if (pending.length < 64) pending.add(candidate);
        unawaited(flush());
      });
    }
    await _sendDescription(peer, callId, kind, await create(), trickleIce: trickleIce);
    descriptionSent = true;
    unawaited(flush());
  }

  Future<void> _sendDescription(Peer peer, String callId, String kind, String sdp,
      {bool trickleIce = false}) async {
    for (final part in splitCallDescription(sdp)) {
      if (!mounted || _callId != callId) return;
      final delivered = await _relay!.sendConfirmed(peer, kind, callId,
        data: {...part, if (trickleIce) 'trickleIce': true});
      if (!delivered) throw StateError('SDP part was not delivered');
    }
  }

  Future<void> _chooseCompanionVolume(VideoCall video) async {
    var selected = _companionVolume;
    final percent = await showDialog<int>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('陪伴端播放音量'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('$selected%'),
              Slider(
                value: selected.toDouble(),
                min: callVolumes.first.toDouble(),
                max: callVolumes.last.toDouble(),
                divisions: callVolumes.length - 1,
                label: '$selected%',
                onChanged: (value) => setDialogState(() => selected = value.round()),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, selected),
              child: const Text('套用'),
            ),
          ],
        ),
      ),
    );
    final callId = _callId;
    final peer = _callPeer;
    if (!mounted || _video != video || !video.connected || _volumeRequest != null ||
        percent == null || callId == null || peer == null) return;
    final request = newToken(16);
    setState(() => _volumeRequest = request);
    _volumeTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _volumeRequest == request) _volumeFailed();
    });
    try {
      await _relay!.send(peer, 'video-volume', callId, data: {
        'volumeRequest': request, 'percent': percent,
      });
    } catch (_) {
      if (mounted && _volumeRequest == request) _volumeFailed();
    }
  }

  Future<void> _applyVolume(Peer peer, String callId, VideoCall video, Map<String, dynamic> message) async {
    final request = message['volumeRequest'];
    final percent = message['percent'];
    if (request is! String || request.length != 22 || percent is! int ||
        !callVolumes.contains(percent)) return;
    var applied = false;
    try {
      applied = await video.setPlaybackVolume(percent);
    } catch (_) {
      // Report that playback gain could not be changed.
    }
    if (!mounted || _video != video) return;
    try {
      await _relay!.send(peer, 'video-volume-result', callId, data: {
        'volumeRequest': request, 'applied': applied, 'percent': video.playbackVolume,
      });
    } catch (_) {
      // The family side will time out without a response.
    }
  }

  void _receiveVolumeResult(Map<String, dynamic> message) {
    final percent = message['percent'];
    if (_volumeRequest == null || message['volumeRequest'] != _volumeRequest ||
        percent is! int || !callVolumes.contains(percent)) return;
    if (message['applied'] != true) {
      _volumeFailed();
      return;
    }
    _volumeTimer?.cancel();
    setState(() {
      _volumeRequest = null;
      _companionVolume = percent;
    });
  }

  void _volumeFailed() {
    _volumeTimer?.cancel();
    setState(() => _volumeRequest = null);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('陪伴端未確認音量調整。請確認兩端版本後再試。')),
    );
  }

  void _endCall([String status = '']) {
    final callId = _callId;
    final peer = _callPeer;
    final relay = _relay;
    if (!mounted || callId == null) return;
    final endKind = _assistRequested ? 'assist-end' : 'video-end';
    final endSignal = peer != null && relay != null
        ? _notifyCallEnded(relay, peer, callId, endKind)
        : null;
    setState(() => _finish(status, endSignal));
  }

  Future<void> _notifyCallEnded(LiveRelay relay, Peer peer, String callId, String kind) async {
    try {
      final delivered = await relay.sendConfirmed(peer, kind, callId);
      if (!delivered && _hasPortal) CompanionDiagnostics.instance.recordStage('call_end_not_delivered');
    } catch (_) {
      // Capture and playback are already closed locally.
    }
  }

  Future<String?> _scan(Device device) async {
    final granted = await DevicePermissions.guide(context, const [DevicePermission.camera],
      title: '開啟掃描配對碼權限',
      explanation: '掃描 QR 碼需要攝影機，也可以選擇手動輸入裝置 ID。',
    );
    if (!mounted || !granted || !_canEditPairing) return null;
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _ScannerPage()),
    );
    if (!mounted || raw == null) return null;
    if (raw.length > 2048) throw const FormatException('配對資料格式錯誤。');
    final json = jsonDecode(raw);
    if (json is! Map<String, dynamic> || json['v'] != 2) {
      throw const FormatException('請掃描同版本 App 的配對碼。');
    }
    final peer = Peer.fromJson(json);
    if (peer.id == device.address.id || peer.role == device.address.role) {
      throw const FormatException('請掃描另一種角色的裝置。');
    }
    return _requestPairing(peer.id, expectedKey: peer.publicKey);
  }

  Future<String?> _enterId() async {
    String input = '';
    final target = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('輸入陪伴端裝置 ID'),
        content: TextField(
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (value) => input = value,
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, input), child: const Text('送出請求')),
        ],
      ),
    );
    if (target == null || !mounted) return null;
    return _requestPairing(target.trim());
  }

  Future<String?> _requestPairing(String target, {String? expectedKey}) async {
    if (!_canEditPairing) return null;
    if (!isDeviceId(target) || target == widget.device.address.id) {
      throw const FormatException('請輸入有效的陪伴端裝置 ID。');
    }
    await _sendFamilyPairing(target, PairingAction.request, newToken(16), expectedKey);
    return null;
  }

  Future<void> _sendFamilyPairing(
    String target, PairingAction action, String id, String? expectedKey,
  ) async {
    setState(() {
      _outgoing = (id: id, target: target, key: expectedKey);
      _status = '等待陪伴端接受或拒絕配對…';
    });
    _pairingTimer = Timer(pairingRequestLifetime + _approvalExtension, () {
      if (mounted && _outgoing?.id == id) {
        setState(() => _clearPairing('配對請求已逾時，請再試一次。'));
      }
    });
    try {
      final messageId = await _relay!.sendPairing(target, action, id,
          memberOnly: widget.familyAccess == FamilyAccess.member);
      if (_outgoing?.id == id) _pairingMessageId = messageId;
    } catch (_) {
      if (mounted && _outgoing?.id == id) {
        setState(() => _clearPairing('無法送出配對請求，請確認連線。'));
      }
    }
  }

  Future<void> _onPairing(PairingSignal signal) async {
    if (signal.action == PairingAction.invite) {
      if (_peer != null || _outgoing != null || _familyInvitation != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final duration = signal.expiry + _approvalExtension.inMilliseconds -
          DateTime.now().millisecondsSinceEpoch;
      if (duration <= 0) return;
      setState(() => _familyInvitation = signal);
      _invitationTimer = Timer(Duration(milliseconds: duration), () {
        if (mounted && _familyInvitation == signal) setState(() => _familyInvitation = null);
      });
      return;
    }
    if (signal.action == PairingAction.inviteAccept || signal.action == PairingAction.inviteReject) {
      await _finishInvitation(signal);
      return;
    }
    if (signal.action == PairingAction.request) {
      if (_callId != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final member = _care.members[signal.peer.id];
      if (member != null && member.peer.publicKey == signal.peer.publicKey) {
        try {
          if (signal.memberOnly && !member.memberOnly && _care.supervisorId != signal.peer.id) {
            await _updateCare((care) => care.approve(signal.peer, memberOnly: true));
          }
          await _relay!.sendPairing(signal.peer.id, PairingAction.accept, signal.requestId);
        } catch (_) {
          // A recognized family device can retry the pairing request.
        }
        return;
      }
      if (_incoming != null) return;
      final remaining = signal.expiry + _approvalExtension.inMilliseconds -
          DateTime.now().millisecondsSinceEpoch;
      if (remaining <= 0) return;
      setState(() => _incoming = signal);
      _pairingTimer = Timer(Duration(milliseconds: remaining), () {
        if (mounted && _incoming == signal) {
          setState(() => _clearPairing('配對請求已逾時。'));
        }
      });
      await _notifySupervisor();
      return;
    }
    if (signal.action != PairingAction.accept && signal.action != PairingAction.reject) return;
    final request = _outgoing;
    if (request == null || signal.requestId != request.id || signal.peer.id != request.target ||
        (request.key != null && request.key != signal.peer.publicKey)) return;
    _pairingTimer?.cancel();
    try {
      if (signal.action == PairingAction.accept) await _savePeer(signal.peer);
      if (mounted) setState(() => _clearPairing(signal.action == PairingAction.accept
          ? '配對完成。'
          : '陪伴端已拒絕配對。'));
    } catch (_) {
      if (mounted) setState(() => _clearPairing('無法儲存配對，請再試一次。'));
    }
  }

  Future<String?> _answerPairing(
    PairingSignal request,
    PairingAction action, {
    required bool assignSupervisor,
  }) async {
    if (_incoming != request || request.expiry + _approvalExtension.inMilliseconds <=
        DateTime.now().millisecondsSinceEpoch) {
      return '配對請求已逾時。';
    }
    _pairingTimer?.cancel();
    try {
      if (action == PairingAction.accept) {
        await widget.device.keyFor(request.peer);
        await _updateCare((care) => care.approve(
          request.peer, supervisor: assignSupervisor, memberOnly: request.memberOnly,
        ));
      }
      _pairingReplyMessageId =
          await _relay!.sendPairing(request.peer.id, action, request.requestId);
      if (action == PairingAction.accept) {
        unawaited(_sendProfile(request.peer, queryReply: true));
        await _completePairingSetup();
      }
      return '';
    } finally {
      if (mounted) setState(() => _clearPairing(''));
    }
  }

  Future<void> _savePeer(Peer peer) async {
    await widget.device.keyFor(peer);
    await _storage.write(key: 'family.peer.v1', value: jsonEncode(peer.toJson()));
    if (mounted) {
      _invitationTimer?.cancel();
      if (_peer != peer) {
        _familyNoteSyncRetry?.cancel();
        final delivery = _noticeDelivery;
        if (delivery != null && !delivery.saved.isCompleted) delivery.saved.complete(false);
      }
      setState(() {
        if (_peer != peer) {
          _outgoingNotes = {};
          _familyInbox = [];
          _familyHelpOpen = false;
          _clearUsageSnapshot();
        }
        _peer = peer;
        _legacyCompanionStatus = false;
        _familyInvitation = null;
        _isSupervisor = false;
        _supervisorKnown = false;
        _familyMembersOpen = false;
        _remoteRequest = null;
        _roster = [];
        _clearRosterRequest();
      });
      _peerNames.clear();
      await _loadPeerName(peer);
      await _loadFamilyHomeNote(peer);
      unawaited(_loadHelpInbox(peer));
      unawaited(_requestPendingHelp());
      if (!mounted || _peer != peer) return;
      unawaited(_syncPendingFamilyNotes());
      unawaited(_sendProfile(peer, queryReply: true));
      _observeUsage();
      await _fetchRoster(0);
      await _completePairingSetup();
    }
  }

  void _clearPairing(String status) {
    _pairingTimer?.cancel();
    _incoming = null;
    _outgoing = null;
    _pairingMessageId = null;
    _status = status;
  }

  Future<void> _updateCare(FutureOr<CareSettings> Function(CareSettings) edit) {
    final update = _settingsWrite.then((_) async {
      final next = await edit(_care);
      await _storage.write(key: 'companion.settings.v1', value: jsonEncode(next.toJson()));
      _care = next;
      if (mounted) setState(() {});
      unawaited(_publishUsage());
    });
    _settingsWrite = update.catchError((Object _) {});
    return update;
  }

  Map<String, dynamic>? _pendingApproval() {
    final pending = _incoming;
    if (pending == null) return null;
    final expires = pending.expiry + _approvalExtension.inMilliseconds;
    if (expires <= DateTime.now().millisecondsSinceEpoch) return null;
    return {'requestId': pending.requestId, 'deviceId': pending.peer.id, 'expiresAt': expires};
  }

  Future<void> _notifySupervisor() async {
    final supervisor = _care.members[_care.supervisorId]?.peer;
    final pending = _pendingApproval();
    if (supervisor == null || pending == null || !_online) return;
    try {
      await _relay!.send(supervisor, 'manage-pending', newToken(16), data: {'pending': pending});
    } catch (_) {
      // The pending request can also be fetched from the supervisor settings.
    }
  }

  bool get _canEditMembers => _familyMembersOpen && _managesCompanion &&
      !_familyLocked && _online && !_companionOffline && _callId == null;

  void _clearRosterRequest() {
    _rosterTimeout?.cancel();
    _rosterTimeout = null;
    _rosterRequest = null;
  }

  void _closeFamilyMembers() {
    setState(() {
      _familyMembersOpen = false;
      _status = '';
    });
  }

  Future<void> _fetchRoster(int offset) async {
    final peer = _peer;
    if (!_online || peer == null || !_allowsRemoteAssist || _familyLocked || _rosterRequest != null) return;
    await _requestManagement(peer, 'manage-read', {'offset': offset});
  }

  Future<String?> _sendManagement(String kind, Map<String, dynamic> data) async {
    final peer = _peer;
    if (!_canEditMembers || peer == null || _rosterRequest != null) return null;
    await _requestManagement(peer, kind, {...data, 'offset': _rosterOffset});
    return null;
  }

  Future<void> _requestManagement(Peer peer, String kind, Map<String, dynamic> data) async {
    final request = newToken(16);
    setState(() {
      _rosterRequest = request;
      if (_familyMembersOpen) {
        _status = kind == 'manage-read' ? '' : '等待陪伴端確認…';
      }
    });
    void failed(String message) {
      if (!mounted || _rosterRequest != request) return;
      setState(() {
        _clearRosterRequest();
        if (_familyMembersOpen) _status = message;
      });
    }

    _rosterTimeout = Timer(
      const Duration(seconds: 12),
      () => failed('陪伴端尚未回覆，請重新整理確認。'),
    );
    try {
      final delivered = await _relay!.sendConfirmed(peer, kind, request, data: data);
      if (!delivered) failed('陪伴端尚未確認收到，請檢查連線後重新整理。');
    } catch (_) {
      failed('暫時無法聯絡陪伴端，請重新整理。');
    }
  }

  Future<void> _onManagement(
    Peer peer, String kind, String transaction, Map<String, dynamic> message,
  ) async {
    if (widget.role == 'family') {
      if (kind == 'manage-invitation-status' && _managesCompanion) {
        if (_familyMembersOpen) {
          final status = message['status'];
          unawaited(_fetchRoster(_rosterOffset));
          if (mounted && _familyMembersOpen && status is String) {
            setState(() => _status = status);
          }
        }
      } else {
        _readManagement(kind, transaction, message);
      }
      return;
    }
    if (peer.id != _care.supervisorId || _care.members[peer.id]?.memberOnly == true) {
      if (kind == 'manage-read') {
        try {
          await _relay!.send(peer, 'manage-role', transaction, data: {'supervisor': false});
        } catch (_) {
          // The family app may have disconnected before the role reply.
        }
      }
      return;
    }
    if (kind == 'manage-settings-read' || kind == 'manage-settings') {
      final status = kind == 'manage-settings' ? await _applyRemoteSettings(message) : null;
      try {
        await _relay!.send(peer, 'manage-settings-state', transaction, data: await _remoteSettingsState(status));
      } catch (_) {
        // The supervisor can refresh after reconnecting.
      }
      return;
    }
    if (!const {'manage-read', 'manage-authorize', 'manage-invite', 'manage-remove'}.contains(kind)) return;
    String? status;
    if (kind == 'manage-authorize') {
      final pending = _incoming;
      final accepted = message['accepted'];
      if (pending == null || pending.requestId != message['requestId'] ||
          pending.peer.id != message['deviceId'] || accepted is! bool) {
        status = '配對請求已失效，請家人端重新提出。';
      } else {
        try {
          status = await _answerPairing(
            pending, accepted ? PairingAction.accept : PairingAction.reject,
            assignSupervisor: false,
          );
        } catch (_) {
          status = '無法回覆配對。請讓家人端重新送出請求。';
        }
      }
    } else if (kind == 'manage-invite') {
      status = await _inviteFamilyOnCompanion(message);
    } else if (kind == 'manage-remove') {
      try {
        status = await _removeFamilyOnCompanion(message['deviceId']);
      } catch (_) {
        status = '無法移除家人，請重新整理後再試。';
      }
    }
    final requestedOffset = message['offset'];
    final length = _care.members.length;
    final maxOffset = length == 0 ? 0 : ((length - 1) ~/ _pageSize) * _pageSize;
    final offset = requestedOffset is int ? requestedOffset.clamp(0, maxOffset).toInt() : 0;
    final members = _care.members.values.skip(offset).take(_pageSize);
    try {
      await _relay!.send(peer, 'manage-state', transaction, data: {
        'offset': offset, 'total': length, 'pending': _pendingApproval(),
        'members': [
          for (final member in members) {
            'id': member.peer.id,
            'name': _peerNames[member.peer.id] ?? '',
            'alias': _peerNames[member.peer.id] ?? '', // Older family clients read this field.
          },
        ],
        if (status != null) 'status': status,
      });
    } catch (_) {
      // The supervisor can refresh the page after reconnecting.
    }
  }

  /// What the supervisor may change from afar, as it stands on this companion.
  Future<Map<String, Object?>> _remoteSettingsState(String? status) async {
    Map<Object?, Object?>? upkeep;
    try {
      upkeep = await CompanionPortal.channel.invokeMapMethod<Object?, Object?>('maintenanceStatus')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      upkeep = null;
    }
    return {
      'nickname': _voiceNickname,
      'weather': _weatherPlace?.name,
      'wifiKeeper': upkeep?['wifiKeeper'] != false,
      'dailyRestart': upkeep?['dailyRestart'] != false,
      'restartLocked': upkeep?['restartLocked'] == true,
      'armed': _careMode['armed'] == true,
      'shortcuts': [
        for (final app in _portalApps.where((app) => _portalShortcuts.contains(app.packageName)).take(24))
          {'key': app.packageName, 'label': app.label, 'alias': _portalNames[app.packageName] ?? ''},
      ],
      if (status != null) 'status': status,
    };
  }

  /// Applies a change the supervisor sent; each field is checked as the local settings check it.
  Future<String> _applyRemoteSettings(Map<String, dynamic> message) async {
    if (!_hasPortal) return '這台陪伴端不支援遠端設定。';
    try {
      if (message['nickname'] case final String name) {
        final trimmed = name.trim();
        if (trimmed.isNotEmpty && !_validDisplayName(trimmed)) return '請輸入 24 字以內的暱稱。';
        await _storage.write(key: _voiceNicknameKey, value: trimmed);
        if (mounted) setState(() => _voiceNickname = trimmed);
      }
      final weather = message['weather'];
      if (weather == false) {
        await _storage.delete(key: _weatherPlaceKey);
        if (mounted) setState(() => _weatherPlace = null);
      } else if (weather is Map) {
        final name = weather['name'];
        final latitude = weather['latitude'];
        final longitude = weather['longitude'];
        if (name is! String || name.isEmpty || name.length > 160 || latitude is! num || longitude is! num ||
            latitude.abs() > 90 || longitude.abs() > 180) {
          return '天氣城市資料不正確。';
        }
        final place = WeatherPlace(name, latitude.toDouble(), longitude.toDouble());
        await _storage.write(key: _weatherPlaceKey, value: jsonEncode(place.toJson()));
        if (mounted) setState(() => _weatherPlace = place);
      }
      if (message['wifiKeeper'] case final bool enabled) {
        await CompanionPortal.channel.invokeMethod<void>('careModeWifiKeeper', enabled);
      }
      if (message['dailyRestart'] case final bool enabled) {
        await CompanionPortal.channel.invokeMethod<void>('careModeDailyRestart', enabled);
      }
      if (message['shortcut'] case {'key': final String key, 'alias': final String alias}) {
        final trimmed = alias.trim();
        if (!_portalShortcuts.contains(key) || trimmed.runes.length > 32) return '捷徑名稱不正確。';
        final names = Map<String, String>.of(_portalNames);
        if (trimmed.isEmpty) {
          names.remove(key);
        } else {
          names[key] = trimmed;
        }
        await _storage.write(key: _portalNamesKey, value: jsonEncode(names));
        if (mounted) setState(() => _portalNames = names);
      }
      unawaited(_refreshCareMode());
      return '陪伴端設定已更新。';
    } catch (_) {
      return '陪伴端無法儲存設定，請再試一次。';
    }
  }

  static final _invitationLifetime = pairingRequestLifetime + _approvalExtension;

  Future<String> _inviteFamilyOnCompanion(Map<String, dynamic> message) async {
    final target = message['deviceId'];
    if (target is! String || !isDeviceId(target) || target == widget.device.address.id) {
      return '家人裝置 ID 格式錯誤。';
    }
    if (_care.members.containsKey(target)) return '這台裝置已在家人名單中。';
    if (_sentInvitation != null) return '等待上一位家人回覆邀請。';
    final id = newToken(16);
    final expires = DateTime.now().add(_invitationLifetime).millisecondsSinceEpoch;
    _sentInvitation = (id: id, target: target, expires: expires);
    try {
      _invitationMessageId = await _relay!.sendPairing(target, PairingAction.invite, id);
    } catch (_) {
      _clearSentInvitation();
      return '無法送出邀請，請確認陪伴端連線。';
    }
    _invitationTimer = Timer(_invitationLifetime, () {
      if (!mounted || _sentInvitation?.id != id) return;
      _clearSentInvitation();
      unawaited(_reportInvitation('家人配對邀請已逾時。'));
    });
    return '已送出邀請，等待家人端確認。';
  }

  void _clearSentInvitation() {
    _invitationTimer?.cancel();
    _sentInvitation = null;
    _invitationMessageId = null;
  }

  Future<void> _finishInvitation(PairingSignal signal) async {
    final sent = _sentInvitation;
    if (sent == null || signal.requestId != sent.id || signal.peer.id != sent.target ||
        sent.expires <= DateTime.now().millisecondsSinceEpoch) return;
    _clearSentInvitation();
    if (signal.action == PairingAction.inviteReject) {
      await _reportInvitation('家人端已拒絕配對邀請。');
      return;
    }
    try {
      await widget.device.keyFor(signal.peer);
      await _updateCare((care) => care.approve(signal.peer, memberOnly: signal.memberOnly));
      _pairingReplyMessageId = await _relay!.sendPairing(
        signal.peer.id, PairingAction.accept, sent.id,
      );
      unawaited(_sendProfile(signal.peer, queryReply: true));
      await _reportInvitation('已將家人加入來電允許名單。');
    } catch (_) {
      await _reportInvitation('無法完成邀請，請確認連線後再試。');
    }
  }

  Future<void> _reportInvitation(String message) async {
    final supervisor = _care.members[_care.supervisorId]?.peer;
    if (supervisor == null || !_online) return;
    try {
      await _relay!.send(supervisor, 'manage-invitation-status', newToken(16), data: {'status': message});
    } catch (_) {
      // The supervisor can refresh the roster after reconnecting.
    }
  }

  Future<String?> _answerInvitation(PairingSignal invitation, bool accept) async {
    if (!_canEditPairing || _familyInvitation != invitation || _peer != null ||
        _outgoing != null) return null;
    _invitationTimer?.cancel();
    setState(() => _familyInvitation = null);
    if (!accept) {
      await _relay!.sendPairing(invitation.peer.id, PairingAction.inviteReject, invitation.requestId);
      return '';
    }
    await _sendFamilyPairing(
      invitation.peer.id, PairingAction.inviteAccept, invitation.requestId, invitation.peer.publicKey,
    );
    return null;
  }

  Future<String?> _chooseCompanionPairing(Device device) async {
    final scan = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('陪伴端配對'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('掃描陪伴端配對碼'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('輸入陪伴端 ID'),
          ),
        ],
      ),
    );
    if (!mounted || scan == null) return null;
    return scan ? _scan(device) : _enterId();
  }

  Future<String?> _removeFamilyOnCompanion(Object? target) async {
    if (target is! String || !isDeviceId(target) || target == _care.supervisorId) {
      return '無法移除此裝置。';
    }
    if (_callId != null) return '請在通話或遠端協助結束後再移除家人。';
    if (!_care.members.containsKey(target)) return null;
    await _updateCare((care) async {
      if (_callId != null || target == care.supervisorId) {
        throw const FormatException('目前無法移除此裝置。');
      }
      final allowed = _assistAllowed.difference({target});
      final fullDisplay = _fullDisplayAssistAllowed.difference({target});
      await _storage.write(key: _assistAllowedKey, value: jsonEncode({
        'allowed': allowed.toList(),
        'fullDisplay': fullDisplay.toList(),
      }));
      _assistAllowed = allowed;
      _fullDisplayAssistAllowed = fullDisplay;
      return CareSettings(
        members: Map<String, FamilyMember>.of(care.members)..remove(target),
        supervisorId: care.supervisorId,
      );
    });
    return null;
  }

  Future<String?> _confirmRemoveFamily(String id, String name) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('移除家人？'),
        content: Text('移除「$name」後，這台裝置需要重新配對才能聯絡陪伴端。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Theme.of(dialogContext).colorScheme.error),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || id == widget.device.address.id) return null;
    if (widget.role == 'family') return _sendManagement('manage-remove', {'deviceId': id});
    if (!_settingsOpen) return null;
    return _removeFamilyOnCompanion(id);
  }

  Widget _removeFamilyButton(String id, String name, bool enabled) => IconButton(
    tooltip: '移除家人',
    icon: const Icon(Icons.delete_outline),
    onPressed: enabled ? () => _run(() => _confirmRemoveFamily(id, name)) : null,
  );

  Future<String?> _chooseFamilyInvite() async {
    var id = '';
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('追加家人'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: '家人裝置 ID'),
              onChanged: (value) => id = value.trim(),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, id),
            child: const Text('發出邀請'),
          ),
        ],
      ),
    );
    if (!mounted || result == null) return null;
    if (!isDeviceId(result) || result == widget.device.address.id || result == _peer?.id) {
      throw const FormatException('請確認家人裝置 ID。');
    }
    final data = {'deviceId': result, 'alias': ''};
    if (widget.role == 'family') return _sendManagement('manage-invite', data);
    if (!_settingsOpen || !_online || _callId != null) return null;
    return _inviteFamilyOnCompanion(data);
  }

  Future<void> _startFamilyPresence() async {
    try {
      await _familyChannel.invokeMethod<void>('familyPresence');
      final exempt = await _familyChannel.invokeMethod<bool>('familyBatteryExempt');
      if (mounted && exempt != null) setState(() => _needsFamilyPowerSettings = !exempt);
    } on PlatformException {
      // The foreground relay still works if Android rejects the service.
    } on MissingPluginException {
      // Only a foreground Android Activity starts the service.
    }
  }

  Future<String?> _openFamilyPowerSettings() async {
    if (await DevicePermissions.explain(
      context,
      '允許背景接收求助',
      '請在 Android 電池最佳化設定允許「我在」在背景使用電量，讓鎖屏待機的家人端繼續接收求助與 SOS。',
      action: '開啟電池設定',
    ) && mounted && !_familyLocked && _callId == null) {
      await _familyChannel.invokeMethod<void>('familyPowerSettings');
    }
    return null;
  }

  Widget _deviceIdRow(String id, {Widget? action}) => Row(
    children: [
      Expanded(child: SelectableText(id)),
      if (CompanionPortal.supported)
        IconButton(
          tooltip: '分享裝置 ID',
          icon: const Icon(Icons.share_outlined),
          onPressed: () => _run(() async {
            await _familyChannel.invokeMethod<void>('shareDeviceId', id);
            return null;
          }),
        ),
      IconButton(
        tooltip: '複製裝置 ID',
        icon: const Icon(Icons.copy),
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: id));
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已複製裝置 ID。')),
          );
        },
      ),
      if (action != null) action,
    ],
  );

  bool _validDisplayName(String name) => name.runes.length <= 24 && !name.contains(RegExp(r'[\u0000-\u001F]'));

  void _readManagement(String kind, String transaction, Map<String, dynamic> message) {
    if (!_allowsRemoteAssist || _familyLocked) return;
    if (kind == 'manage-settings-state') {
      if (transaction != _settingsRequest) return;
      _settingsRequestTimeout?.cancel();
      final status = message['status'];
      setState(() {
        _settingsRequest = null;
        _remoteSettings = message;
        if (status is String && _settingsOpen) _status = status;
      });
      return;
    }
    if (kind == 'manage-role' && transaction == _rosterRequest && message['supervisor'] == false) {
      _remoteApprovalTimer?.cancel();
      setState(() {
        _clearRosterRequest();
        _isSupervisor = false;
        _supervisorKnown = true;
        _familyMembersOpen = false;
        _remoteRequest = null;
        _roster = [];
      });
      return;
    }
    if (kind != 'manage-pending' &&
        (kind != 'manage-state' || transaction != _rosterRequest)) return;
    final pending = message['pending'];
    final requestId = pending is Map ? pending['requestId'] : null;
    final id = pending is Map ? pending['deviceId'] : null;
    final expiry = pending is Map ? pending['expiresAt'] : null;
    final remaining = expiry is int ? expiry - DateTime.now().millisecondsSinceEpoch : 0;
    _remoteApprovalTimer?.cancel();
    setState(() {
      _isSupervisor = true;
      _supervisorKnown = true;
      _remoteRequest = requestId is String && id is String &&
              remaining > 0 && remaining <= (pairingRequestLifetime + _approvalExtension).inMilliseconds
          ? (requestId: requestId, deviceId: id) : null;
      if (kind != 'manage-state') return;
      _clearRosterRequest();
      final members = message['members'];
      if (members is List) {
        _roster = [
          for (final item in members)
            if (item is Map && item['id'] is String && isDeviceId(item['id'] as String))
              (id: item['id'] as String, name: item['name'] is String ? item['name'] as String : ''),
        ];
      }
      _rosterOffset = message['offset'] is int ? message['offset'] as int : 0;
      _rosterTotal = message['total'] is int ? message['total'] as int : 0;
      final status = message['status'];
      if (_familyMembersOpen && status is String) _status = status;
    });
    if (_remoteRequest != null) {
      _remoteApprovalTimer = Timer(Duration(milliseconds: remaining), () {
        if (mounted) setState(() => _remoteRequest = null);
      });
    }
  }

  Future<String?> _reviewRemote(bool accepted) async {
    final pending = _remoteRequest;
    if (pending == null) return null;
    return _sendManagement('manage-authorize', {
      'requestId': pending.requestId, 'deviceId': pending.deviceId,
      'accepted': accepted, 'alias': '',
    });
  }

  Future<void> _openSettings({bool manageMembers = false}) async {
    if (_unlocking || _settingsOpen || _familyMembersOpen ||
        (manageMembers && !_managesCompanion)) return;
    _settingsTab = 0;
    _remoteSettingsAsked = false;
    final actingPeer = _callPeer;
    if (_assist?.connected == true && actingPeer != null && _canGrantAssist(actingPeer) &&
        actingPeer.id == _care.supervisorId) {
      setState(() => _settingsOpen = true);
      return;
    }
    if (_callId != null) return;
    setState(() => _unlocking = true);
    try {
      final password = SettingsPassword(_storage);
      final create = !await password.exists;
      if (!mounted || _callId != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final result = await _requestSettingsAuthorization(
        password: password,
        create: create,
        canContinue: () => mounted && _callId == null && !_familyLocked &&
            (!manageMembers || _managesCompanion),
        useAppUnlockPage: widget.role == 'family',
      );
      if (!mounted) return;
      if (result == SettingsUnlockResult.incorrect) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('密碼不正確，請稍後再試。'),
          duration: Duration(milliseconds: 1500),
        ));
        return;
      }
      if (result != SettingsUnlockResult.unlocked || _callId != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      if (manageMembers) {
        if (!_managesCompanion) return;
        setState(() {
          _familyMembersOpen = true;
          _status = '';
        });
        await _fetchRoster(0);
        return;
      }
      setState(() => _settingsOpen = true);
      if (_hasPortal) {
        await _readStandby('wakeReadiness');
        await _readSlideshow();
        await _refreshCareMode();
      }
      if (CompanionPortal.supported) await _refreshFingerprintAvailability();
    } catch (_) {
      if (mounted) setState(() => _status = '無法讀取設定密碼。');
    } finally {
      if (mounted) setState(() => _unlocking = false);
    }
  }

  Future<String> _authenticateSettings() async {
    try {
      return await _familyChannel.invokeMethod<String>('authenticateSettings') ?? 'password';
    } on PlatformException {
      return 'password';
    } on MissingPluginException {
      return 'password';
    }
  }

  Future<SettingsUnlockResult?> _requestSettingsAuthorization({
    required SettingsPassword password,
    required bool create,
    required bool Function() canContinue,
    bool useAppUnlockPage = false,
  }) async {
    if (!canContinue()) return null;
    if (useAppUnlockPage && !create) {
      final verified = await Navigator.of(context).push<bool>(MaterialPageRoute(
        builder: (_) => AppPasswordPage.forSettings(
          password: password,
          onBiometric: _fingerprintEnabled
              ? () async => canContinue() && await _authenticateSettings() == 'unlocked' && canContinue()
              : null,
        ),
      ));
      if (verified == null || !canContinue()) return null;
      return verified ? SettingsUnlockResult.unlocked : SettingsUnlockResult.incorrect;
    }
    if (!create && _fingerprintEnabled) {
      final biometric = await _authenticateSettings();
      if (!await AppBiometrics.waitForFocus(canContinue) || !canContinue()) return null;
      if (biometric == 'unlocked') return SettingsUnlockResult.unlocked;
    }
    return showDialog<SettingsUnlockResult>(
      context: context,
      builder: (_) => SettingsUnlockDialog(password: password, create: create),
    );
  }

  Future<void> _refreshFingerprintAvailability() async {
    var available = false;
    try {
      available = await _familyChannel.invokeMethod<bool>('fingerprintAvailable') == true;
    } on PlatformException {
      // Keep password unlock available.
    } on MissingPluginException {
      // The platform biometric prompt is unavailable.
    }
    if (mounted) setState(() => _fingerprintAvailable = available);
  }

  Future<String?> _setFingerprintEnabled(bool enabled) async {
    if (enabled && await _authenticateSettings() != 'unlocked') return null;
    if (!mounted || !_settingsOpen || _callId != null || !await AppBiometrics.waitForFocus(() => mounted)) return null;
    if (!mounted || !_settingsOpen || _callId != null) return null;
    await _storage.write(key: _fingerprintKey, value: enabled ? 'true' : 'false');
    if (mounted) setState(() => _fingerprintEnabled = enabled);
    return null;
  }

  void _closeSettings() {
    setState(() {
      _settingsOpen = false;
      _showQr = false;
    });
  }

  Future<String?> _resetApplication() async {
    if (!_settingsOpen || _callId != null || _outgoing != null) return null;

    Future<bool> confirm(String title, String message, String action) async {
      return await showDialog<bool>(
        context: context,
        builder: (dialogContext) {
          final colors = Theme.of(dialogContext).colorScheme;
          return AlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: colors.error,
                  foregroundColor: colors.onError,
                ),
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(action),
              ),
            ],
          );
        },
      ) == true;
    }

    if (!await confirm(
      '重設「我在」？',
      '這會清除本機設定、配對、留言、匯入的照片和 PIN。再次開啟時需要重新設定並配對。',
      '繼續',
    ) || !mounted || !_settingsOpen || _callId != null || _outgoing != null) return null;
    if (!await confirm(
      '確定清除所有本機資料？',
      '清除後無法復原。',
      '清除並重設',
    ) || !mounted || !_settingsOpen || _callId != null || _outgoing != null) return null;

    await widget.onReset();
    return null;
  }

  Future<String?> _bootstrapSupervisor(Peer peer) async {
    if (!_settingsOpen || _care.supervisorId != null || _callId != null ||
        _care.members[peer.id]?.memberOnly == true) return null;
    await _updateCare((care) => care.approve(peer, supervisor: true));
    await _notifySupervisor();
    return '';
  }

  Future<void> _refreshCareMode() async {
    try {
      final status = await CompanionPortal.channel.invokeMapMethod<String, bool>('careModeStatus');
      if (!mounted || status == null) return;
      setState(() => _careMode = status);
      if (status['paused'] == true) {
        _careModeRefresh ??= Timer.periodic(const Duration(seconds: 10), (_) => unawaited(_refreshCareMode()));
      } else {
        _careModeRefresh?.cancel();
        _careModeRefresh = null;
      }
    } on MissingPluginException {
      // The Android activity is unavailable.
    } on PlatformException {
      // Refresh again when returning to the app.
    }
  }

  Future<bool> _authorizeCareMode() async {
    if (!_settingsOpen || _callId != null) return false;
    final result = await _requestSettingsAuthorization(
      password: SettingsPassword(_storage),
      create: false,
      canContinue: () => mounted && _settingsOpen && _callId == null,
    );
    if (mounted && result == SettingsUnlockResult.incorrect) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('密碼不正確。')));
    }
    return mounted && _settingsOpen && _callId == null && result == SettingsUnlockResult.unlocked;
  }

  Future<String?> _careModeAction(String method, [Object? argument]) async {
    if (!_settingsOpen || _callId != null) return null;
    if ((method == 'careModeExit' || (method == 'careModeMaintenance' && argument == true)) &&
        !await _authorizeCareMode()) return null;
    if (method == 'careModeEnable') {
      final enabled = await CompanionPortal.channel.invokeMethod<bool>(method);
      await _refreshCareMode();
      return enabled == true ? '' : '請先設為預設主畫面，並啟用「我在照護模式」無障礙服務。';
    }
    await CompanionPortal.channel.invokeMethod<void>(method, argument);
    await _refreshCareMode();
    return switch (method) {
      'careModeExit' => '照護模式已退出，可在 Android 設定中選回原本的主畫面。',
      'careModeMaintenance' => argument == true ? '已暫停攔截 5 分鐘。' : '已恢復照護模式。',
      _ => null,
    };
  }

  Future<String?> _restartNow() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('立即重新開機？'),
        content: const Text('平板會馬上重新開機，大約一分鐘後回到我在首頁。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('重新開機')),
        ],
      ),
    );
    if (confirmed != true) return null;
    final result = await CompanionPortal.channel.invokeMethod<String>('careModeRestartNow');
    return switch (result) {
      'restarting' => '正在重新開機…',
      'locked' => '平板設有螢幕鎖定密碼，重新開機後要輸入密碼我在才能啟動，所以不會重新開機。',
      'not_found' => '找不到「重新啟動」按鈕，這台平板可能不支援自動重新開機。',
      'menu_missing' => '無法開啟電源選單。',
      'no_restart' => '已按下「重新啟動」，但平板沒有重新開機。',
      'busy' => '正在處理中。',
      _ => '請先啟用照護模式。',
    };
  }

  Future<String?> _reconnectWifiNow() async {
    final result = await CompanionPortal.channel.invokeMethod<String>('careModeWifiNow');
    return switch (result) {
      'toggled' => '已將 Wi‑Fi 關閉再打開，平板正在重新連線。',
      'not_found' => '找不到 Wi‑Fi 開關，這台平板可能不支援自動重連。',
      'locked' => '螢幕已鎖定，無法操作 Wi‑Fi 設定。',
      'busy' => '正在處理中。',
      _ => '請先啟用照護模式。',
    };
  }

  Widget _careModePanel() {
    final home = _careMode['defaultHome'] == true;
    final service = _careMode['serviceEnabled'] == true && _careMode['connected'] == true;
    final armed = _careMode['armed'] == true;
    final paused = _careMode['paused'] == true;
    final canEdit = !_busy && _callId == null;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      leading: const Icon(Icons.admin_panel_settings_outlined),
      title: const Text('照護模式'),
      subtitle: Text(armed
          ? (paused ? '已暫停攔截' : home && service ? '防誤觸已啟用' : '請完成系統設定')
          : '可限制進入 Android 設定'),
      children: [
        const Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text('照護模式會收起通知欄，並將未允許的應用帶回我在。管理員可驗證 PIN 暫停攔截。'),
        ),
        if (!armed || !home || !service) ...[
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(home ? Icons.check_circle_outline : Icons.home_outlined),
            title: const Text('設為 Android 預設主畫面'),
            onTap: canEdit ? () => _run(() => _careModeAction('homeSettings')) : null,
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(service ? Icons.check_circle_outline : Icons.accessibility_new),
            title: const Text('開啟「我在照護模式」無障礙服務'),
            onTap: canEdit ? () => _run(() => _careModeAction('careModeAccessibility')) : null,
          ),
          if (!service)
            TextButton(
              onPressed: canEdit ? () => _run(() => _careModeAction('careModeAppInfo')) : null,
              child: const Text('開關反灰？前往應用程式資訊允許受限制的設定'),
            ),
          if (!armed)
            FilledButton(
              onPressed: canEdit && home && service ? () => _run(() => _careModeAction('careModeEnable')) : null,
              child: const Text('啟用照護模式'),
            ),
        ],
        if (armed) ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Wi‑Fi 斷線自動重連'),
            subtitle: const SettingInfo('斷線時，在沒人使用時自動重連', title: 'Wi‑Fi 斷線自動重連',
                details: 'Wi‑Fi 斷線或被關閉時，等沒人使用平板（螢幕關著，或停在我在首頁 5 分鐘沒碰），'
                    '再自動把 Wi‑Fi 關掉再打開。螢幕關著時會先亮起螢幕並滑開鎖定畫面，畫面會閃過 Wi‑Fi 設定幾秒。'),
            value: _careMode['wifiKeeper'] != false,
            onChanged: canEdit ? (enabled) => _run(() async {
              await CompanionPortal.channel.invokeMethod<void>('careModeWifiKeeper', enabled);
              await _refreshCareMode();
              return null;
            }) : null,
          ),
          TextButton(
            onPressed: canEdit ? () => _run(_reconnectWifiNow) : null,
            child: const Text('測試 Wi‑Fi 重連'),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('每日凌晨自動重新開機'),
            subtitle: _careMode['restartLocked'] == true
                ? const Text('平板設有螢幕鎖定密碼，不會自動重新開機。')
                : const SettingInfo('凌晨 3–5 點沒人使用時重開一次', title: '每日凌晨自動重新開機',
                    details: '每天凌晨 3 到 5 點，沒人使用平板時（螢幕關著，或停在我在首頁 5 分鐘沒碰，且沒有通話或播放）'
                        '重新開機一次，結束凍結或堆積的應用。電量低於 15% 且沒在充電時不會重新開機。'
                        '平板設有螢幕鎖定密碼時不會重新開機，因為重開後要輸入密碼我在才能啟動。'),
            value: _careMode['dailyRestart'] != false,
            onChanged: canEdit ? (enabled) => _run(() async {
              await CompanionPortal.channel.invokeMethod<void>('careModeDailyRestart', enabled);
              await _refreshCareMode();
              return null;
            }) : null,
          ),
          TextButton(
            onPressed: canEdit ? () => _run(_restartNow) : null,
            child: const Text('測試重新開機'),
          ),
          OutlinedButton(
            onPressed: canEdit ? () => _run(() => _careModeAction('careModeMaintenance', !paused)) : null,
            child: Text(paused ? '恢復照護模式' : '暫停攔截 5 分鐘'),
          ),
          OutlinedButton(
            onPressed: canEdit ? () => _run(() => _careModeAction('careModeExit', true)) : null,
            child: const Text('退出照護模式'),
          ),
        ],
      ],
    );
  }

  String _familyDisplayName(String id) {
    final member = _care.members[id];
    if (member == null) return '家人';
    return _peerNames[id] ?? member.displayName;
  }

  Future<void> _loadPeerName(Peer peer) async {
    try {
      final saved = await _readStartupSetting('profile.peerName.${peer.id}');
      if (saved != null && saved.isNotEmpty) _peerNames[peer.id] = saved;
    } catch (_) {
      // The peer remains available using the original label.
    }
  }

  Future<void> _sendProfile(Peer peer, {required bool queryReply}) async {
    try {
      await _relay?.send(peer, 'device-display-name', newToken(16), data: {
        'name': _displayName,
        'reply': queryReply,
      });
    } catch (_) {
      // Names will resync the next time the authenticated link is ready.
    }
  }

  Future<void> _broadcastProfile({required bool queryReply}) async {
    final peers = widget.role == 'family'
        ? [_peer].whereType<Peer>()
        : _care.members.values.map((member) => member.peer);
    await Future.wait([for (final peer in peers) _sendProfile(peer, queryReply: queryReply)]);
  }

  Future<void> _receiveProfile(Peer peer, Map<String, dynamic> message) async {
    final raw = message['name'];
    if (raw is! String || !_validDisplayName(raw)) return;
    final name = raw.trim();
    if (_peerNames[peer.id] != (name.isEmpty ? null : name)) {
      try {
        await _storage.write(key: 'profile.peerName.${peer.id}', value: name);
      } catch (_) {
        // Still show the authenticated name while this app instance is open.
      }
      if (!mounted) return;
      setState(() {
        if (name.isEmpty) {
          _peerNames.remove(peer.id);
        } else {
          _peerNames[peer.id] = name;
        }
      });
    }
    if (message['reply'] == true) unawaited(_sendProfile(peer, queryReply: false));
  }

  Future<String?> _askDisplayName(String title, String current) {
    var value = current;
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: current,
          maxLength: 24,
          onChanged: (text) => value = text,
          onFieldSubmitted: (text) => Navigator.pop(context, text.trim()),
          decoration: const InputDecoration(hintText: '可留空'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, value.trim()), child: const Text('儲存')),
        ],
      ),
    );
  }

  Widget _voiceNicknameSetting() => ListTile(
    contentPadding: EdgeInsets.zero,
    title: const Text('語音助理暱稱'),
    subtitle: Text(_voiceNickname.isEmpty ? '選填，未設定時使用「使用者名稱」' : _voiceNickname),
    trailing: const Icon(Icons.edit_outlined),
    onTap: _busy ? null : () => _run(() async {
      final name = await _askDisplayName('語音助理怎麼稱呼你？', _voiceNickname);
      if (name == null || !mounted || !_settingsOpen) return null;
      if (!_validDisplayName(name)) return '請輸入 24 字以內的暱稱。';
      await _storage.write(key: _voiceNicknameKey, value: name);
      if (mounted) setState(() => _voiceNickname = name);
      return null;
    }),
  );

  Widget _profileSetting() => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.badge_outlined),
    title: const Text('個人資料'),
    subtitle: Text(_profile.isEmpty
        ? '選填：姓名、住址、電話、家人聯絡方式、生活與健康備註'
        : _profile.summary + (_profile.shareWithVoice ? '\n語音助理可參考' : '\n語音助理不參考')),
    trailing: const Icon(Icons.chevron_right),
    onTap: _busy ? null : () => _run(() async {
      final profile = await Navigator.push<CompanionProfile>(context, MaterialPageRoute(
        builder: (_) => CompanionProfilePage(initial: _profile),
      ));
      if (profile == null || !mounted || !_settingsOpen) return null;
      await _storage.write(key: CompanionProfile.storageKey, value: profile.encode());
      if (mounted) setState(() => _profile = profile);
      return null;
    }),
  );

  Widget _displayNameField() => ListTile(
    contentPadding: EdgeInsets.zero,
    title: const Text('使用者名稱'),
    subtitle: Text(_displayName.isEmpty ? '尚未設定' : _displayName),
    trailing: const Icon(Icons.edit_outlined),
    onTap: _busy ? null : () => _run(() async {
      final name = await _askDisplayName('設定使用者名稱', _displayName);
      if (name == null || !mounted || !_canEditPairing) return null;
      if (!_validDisplayName(name)) return '使用者名稱格式不正確。';
      await _storage.write(key: 'profile.displayName.v1', value: name);
      if (mounted) setState(() => _displayName = name);
      unawaited(_broadcastProfile(queryReply: false));
      return null;
    }),
  );

  List<Widget> _initialPairingContent(Device device, bool canRequest) {
    final family = widget.role == 'family';
    final complete = family ? _peer != null : _care.members.isNotEmpty;
    return [
      Text(family ? (widget.familyAccess == FamilyAccess.member ? '家人（一般）' : '家人（管理者）') : '陪伴端',
          style: Theme.of(context).textTheme.titleLarge),
      _serviceConnectionStatus(),
      const Text('本機裝置 ID'),
      _deviceIdRow(device.address.id),
      _displayNameField(),
      if (!family)
        Center(child: QrImageView(data: device.pairingCode, size: 260, backgroundColor: Colors.white)),
      if (family && !complete) ...[
        FilledButton(
          onPressed: canRequest ? () => _run(() => _scan(device)) : null,
          child: const Text('掃描陪伴端配對碼'),
        ),
        OutlinedButton(onPressed: canRequest ? () => _run(_enterId) : null, child: const Text('輸入陪伴端 ID')),
        if (_familyInvitation case final invitation?) ...[
          const Text('收到陪伴端配對邀請'),
          SelectableText(invitation.peer.id),
          FilledButton(onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, true)) : null,
              child: const Text('接受邀請')),
          OutlinedButton(onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, false)) : null,
              child: const Text('拒絕邀請')),
        ],
      ],
      if (!family && !complete) ...[
        const Text('請家人掃描配對碼或輸入裝置 ID。可請管理者家人先配對。'),
        if (_incoming case final request?) ...[
          SelectableText(request.peer.id),
          FilledButton(
            onPressed: canRequest ? () => _run(() => _answerPairing(
              request, PairingAction.accept, assignSupervisor: !request.memberOnly,
            )) : null,
            child: Text(request.memberOnly ? '接受配對' : '接受並指定為主管'),
          ),
          OutlinedButton(onPressed: canRequest ? () => _run(() => _answerPairing(
            request, PairingAction.reject, assignSupervisor: false,
          )) : null, child: const Text('拒絕')),
        ],
      ],
      if (complete)
        FilledButton(onPressed: _finishingSetup ? null : _completePairingSetup, child: const Text('進入首頁')),
    ];
  }

  Widget _settingsSection(String title) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 8),
    child: Semantics(
      header: true,
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    ),
  );

  Widget _voiceShortcutSetting(VoiceAssistantMode mode) {
    final help = mode == VoiceAssistantMode.help;
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(help ? '需要幫忙' : '我有問題'),
      value: help ? _voiceHelpEnabled : _voiceQuestionEnabled,
      onChanged: _busy ? null : (enabled) => _run(() async {
        await _storage.write(key: help ? _voiceHelpKey : _voiceQuestionKey, value: enabled.toString());
        if (mounted) setState(() {
          if (help) {
            _voiceHelpEnabled = enabled;
          } else {
            _voiceQuestionEnabled = enabled;
          }
        });
        return null;
      }),
    );
  }

  List<Widget> _settingsContent(Device device, bool canRequest) {
    final family = widget.role == 'family';
    final pending = _incoming;
    final wakePermissionMessage = _wakePermissionMessage;
    final canEdit = !_busy && _online && _callId == null;
    final tabs = _settingsTabs;
    final tab = tabs[_settingsTab.clamp(0, tabs.length - 1)];
    return [
      if (!family && _hasPortal) _systemCheckCard(),
      SettingsTabs(
        labels: tabs,
        selected: _settingsTab.clamp(0, tabs.length - 1),
        onSelected: (index) => setState(() => _settingsTab = index),
      ),
      if (tab == '陪伴端') ...[
        _companionHealthSection(),
        Row(
          children: [
            Expanded(child: _settingsSection('陪伴端配對')),
            IconButton(
              tooltip: '編輯陪伴端配對',
              icon: const Icon(Icons.edit_outlined),
              onPressed: canRequest ? () => _run(() => _chooseCompanionPairing(device)) : null,
            ),
          ],
        ),
        if (_familyInvitation case final invitation?) ...[
          const SizedBox(height: 16),
          const Text('陪伴端配對邀請'),
          _deviceIdRow(invitation.peer.id),
          FilledButton(
            onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, true)) : null,
            child: const Text('接受邀請'),
          ),
          OutlinedButton(
            onPressed: canRequest ? () => _run(() => _answerInvitation(invitation, false)) : null,
            child: const Text('拒絕邀請'),
          ),
        ],
        if (_peer != null) ...[
          const Text('已配對陪伴端'),
          _deviceIdRow(_peer!.id),
        ],
      ],
      if (tab == '此裝置' || (tab == '首頁' && !family)) ...[
        _displayNameField(),
      ],
      if (tab == '此裝置' || tab == '進階') ...[
        _settingsSection('安全與解鎖'),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.lock_outline),
          title: const Text('變更 PIN'),
          onTap: _busy || _callId != null ? null : () => _run(_changeAppPassword),
        ),
        if (CompanionPortal.supported)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('生物識別解鎖'),
            subtitle: Text(_fingerprintAvailable
                ? '也可使用應用保護密碼。'
                : '請先在 Android 登錄支援的生物識別。'),
            value: _fingerprintEnabled,
            onChanged: _busy || (!_fingerprintAvailable && !_fingerprintEnabled)
                ? null : (enabled) => _run(() => _setFingerprintEnabled(enabled)),
          ),
        if (CompanionPortal.supported && !_fingerprintAvailable)
          TextButton(
            onPressed: _busy || _callId != null ? null : () => _run(() async {
              final opened = await _familyChannel.invokeMethod<bool>('biometricSettings');
              return opened == true ? null : '無法開啟 Android 生物識別設定。';
            }),
            child: const Text('開啟 Android 生物識別設定'),
          ),
      ],
      if (tab == '進階') ...[
        _settingsSection('裝置資訊'),
        const Text('本機裝置 ID'),
        _deviceIdRow(device.address.id),
      ],
      if (tab == '首頁') ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.apps_rounded),
          title: const Text('選擇首頁捷徑'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : () => _run(_choosePortalApps),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('照片拼圖'),
          subtitle: const Text('啟用後會在首頁顯示遊戲圖示，使用已匯入的幻燈片照片。'),
          value: _photoPuzzleEnabled,
          onChanged: _busy ? null : (value) => _run(() async {
            await _storage.write(key: _photoPuzzleKey, value: value.toString());
            if (mounted) setState(() => _photoPuzzleEnabled = value);
            return null;
          }),
        ),
        if (_portalShortcuts.isNotEmpty)
          ExpansionTile(
            title: const Text('捷徑顯示名稱'),
            tilePadding: EdgeInsets.zero,
            children: [
              for (final app in _portalApps)
                if (_portalShortcuts.contains(app.packageName))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: PortalAppIcon(app.icon),
                    title: Text(_displayPortalApp(app).label),
                    subtitle: _portalNames.containsKey(app.packageName) ? Text(app.label) : null,
                    trailing: const Icon(Icons.edit),
                    onTap: _busy ? null : () => _run(() => _renamePortalApp(app)),
                  ),
            ],
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('天氣城市'),
          subtitle: Text(_weatherPlace?.name ?? '請選擇平板所在城市'),
          onTap: _busy ? null : () => _run(_chooseWeatherPlace),
          trailing: _weatherPlace == null ? const Icon(Icons.chevron_right) : IconButton(
            tooltip: '移除天氣城市',
            icon: const Icon(Icons.clear),
            onPressed: _busy ? null : () => _run(() async {
              await _storage.delete(key: _weatherPlaceKey);
              if (mounted) setState(() => _weatherPlace = null);
              return null;
            }),
          ),
        ),
        SlideshowSettingsPanel(
          settings: _slideshow,
          photoCount: _slideshowPhotos.length,
          docked: _slideshowDocked,
          canAutoWake: _slideshowCanWake,
          exactAlarmAllowed: _slideshowExactAlarmAllowed,
          onHomeSettings: () => _run(() => _careModeAction('homeSettings')),
          onAlarmSettings: () => _run(() async {
            await CompanionPortal.channel.invokeMethod<void>('slideshowAlarmSettings');
            return null;
          }),
          busy: _busy,
          onChanged: (settings) {
            if (!_settingsOpen) return;
            _run(() async {
              final enabling = !_slideshow.enabled && settings.enabled;
              await _readSlideshow('setSlideshowSettings', settings.toMap());
              if (enabling && mounted && _settingsOpen && _slideshowCanWake &&
                  !_slideshowExactAlarmAllowed && await DevicePermissions.explain(
                    context, '允許相簿準時播放',
                    '開啟 Android 的鬧鐘與提醒權限，才能在預定時段準時喚醒裝置播放相簿。',
                  ) && mounted && _settingsOpen && _callId == null) {
                await CompanionPortal.channel.invokeMethod<void>('slideshowAlarmSettings');
              }
              return null;
            });
          },
          onPick: () => _run(_pickSlideshowPhotos),
          onClear: () => _run(_clearSlideshowPhotos),
        ),
      ],
      if (tab == '語音') ...[
        _voiceShortcutSetting(VoiceAssistantMode.question),
        _voiceShortcutSetting(VoiceAssistantMode.help),
        _voiceNicknameSetting(),
        _profileSetting(),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('即時語音助理'),
          subtitle: _relay?.realtimeVoiceAvailable == true
              ? const SettingInfo('對話會傳送至 OpenAI 語音服務', title: '即時語音助理',
                  details: '啟用後，對話音訊、語音暱稱及開放參考的個人資料會傳送至 OpenAI 語音服務。')
              : const Text('這台陪伴裝置的即時語音服務尚未開通。'),
          value: _realtimeVoiceEnabled,
          onChanged: _busy || (!_realtimeVoiceEnabled && _relay?.realtimeVoiceAvailable != true)
              ? null
              : (enabled) => _run(() async {
                  if (enabled && !await _guideVoicePermission()) return null;
                  if (!mounted || !_settingsOpen || _callId != null) return null;
                  await _storage.write(key: _realtimeVoiceKey, value: enabled.toString());
                  if (mounted) setState(() => _realtimeVoiceEnabled = enabled);
                  return null;
                }),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.mic_none),
          title: const Text('語音準備'),
          subtitle: const Text('下載本機語音資料並試說一次'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : () => showDialog<void>(
            context: context,
            builder: (_) => const VoicePreparationDialog(),
          ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.record_voice_over_outlined),
          title: const Text('聲紋管理'),
          subtitle: const Text('登錄家人的聲音，讓語音助理分辨是誰在說話'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : () => Navigator.of(context).push<void>(MaterialPageRoute(
            builder: (_) => VoicePrintSettingsPage(elderName: _voiceSalutation),
          )),
        ),
      ],
      if (tab == '照護') ...[
        _careModePanel(),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.home_outlined),
          title: const Text('Android 主畫面設定'),
          subtitle: const Text('可選擇我在，或切回原本的主畫面。'),
          trailing: const Icon(Icons.open_in_new, size: 20),
          onTap: _busy || (_careMode['armed'] == true && _careMode['paused'] != true)
              ? null : () => _run(() async {
            await CompanionPortal.channel.invokeMethod<void>('homeSettings');
            return null;
          }),
        ),
      ],
      if (tab == '來電') ...[
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('背景接聽來電'),
          subtitle: const Text('切換應用或熄屏時保持連線，接收家人來電。'),
          value: _standbyEnabled,
          onChanged: _busy ? null : (enabled) => _run(() => _changeWakeSetting('setStandby', enabled)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('熄屏來電時自動亮屏'),
          value: _standbyAutoWake,
          onChanged: _busy ? null : (enabled) => _run(() => _changeWakeSetting('setAutoWake', enabled)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('使用其他應用時自動返回'),
          subtitle: Text(_standbyAutoReturnAvailable
              ? '已配對家人來電或獲授權家人請求協助時，返回我在並倒數。'
              : '請將我在設為預設主畫面，並開啟「我在照護模式」無障礙服務。'),
          value: _standbyAutoReturn,
          onChanged: _busy || _callId != null || (!_standbyAutoReturnAvailable && !_standbyAutoReturn)
              ? null : (enabled) => _run(() async {
                  await _readStandby('setAutoReturn', enabled);
                  return null;
                }),
        ),
        if (wakePermissionMessage != null)
          Text(wakePermissionMessage, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.notifications_active_outlined),
          title: const Text('背景來電權限'),
          trailing: const Icon(Icons.open_in_new, size: 20),
          onTap: _busy ? null : () => _run(() async {
            final opened = await _incomingCallAction('permissions');
            return opened ? null : '無法開啟 Android 來電設定。';
          }),
        ),
        if (_standbyEnabled && !_standbyBatteryExempt)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.battery_saver),
            title: const Text('電池最佳化豁免'),
            trailing: const Icon(Icons.open_in_new, size: 20),
            onTap: _busy ? null : () => _run(() async {
              await CompanionPortal.channel.invokeMethod<void>('standbyPowerSettings');
              return null;
            }),
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.history),
          title: const Text('熄屏來電紀錄'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : _showWakeDiagnostics,
        ),
        const SizedBox(height: 12),
      ],
      if (tab == '家人') ...[
        _settingsSection('家人配對'),
        OutlinedButton(
          onPressed: _busy ? null : () => setState(() => _showQr = !_showQr),
          child: Text(_showQr ? '隱藏本機配對碼' : '顯示本機配對碼'),
        ),
        if (_showQr)
          Center(child: QrImageView(data: device.pairingCode, size: 260, backgroundColor: Colors.white)),
        if (_care.supervisorId == null) ...[
          const SizedBox(height: 12),
          const Text('首次設定：指定一台家人裝置為主管。'),
          if (pending != null) ...[
            const Text('新的家人端配對請求'),
            _deviceIdRow(pending.peer.id),
            FilledButton(
              onPressed: canEdit ? () => _run(() => _answerPairing(
                pending, PairingAction.accept, assignSupervisor: !pending.memberOnly,
              )) : null,
              child: Text(pending.memberOnly ? '接受配對' : '接受並指定為主管'),
            ),
            OutlinedButton(
              onPressed: canEdit ? () => _run(() => _answerPairing(
                pending, PairingAction.reject, assignSupervisor: false,
              )) : null,
              child: const Text('拒絕'),
            ),
          ],
        ] else ...[
          const SizedBox(height: 12),
          const Text('新的配對請求由主管家人端遠端核准。'),
        ],
        const SizedBox(height: 12),
        _familyRosterHeader(_care.members.length, canEdit && _care.supervisorId != null),
        for (final member in _care.members.values)
          _familyRosterTile(
            member.peer.id,
            _familyDisplayName(member.peer.id),
            !_busy && _callId == null,
            protected: _care.supervisorId == member.peer.id,
            trailing: _care.supervisorId == member.peer.id
                ? const Text('主管')
                : _care.supervisorId == null && !member.memberOnly
                    ? TextButton(
                        onPressed: !_busy ? () => _run(() => _bootstrapSupervisor(member.peer)) : null,
                        child: const Text('設為主管'),
                      )
                    : null,
          ),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('遠端協助允許名單'),
          subtitle: const Text('先開啟 Android 無障礙服務，再選擇可自動接入的家人。'),
          children: [
            if (_care.members.isEmpty) const Text('請先配對家人裝置。'),
            for (final member in _care.members.values)
              if (!member.memberOnly) ...[
                SwitchListTile(
                  title: Text(_familyDisplayName(member.peer.id)),
                  value: _assistAllowed.contains(member.peer.id),
                  onChanged: _busy || _callId != null ? null
                      : (allowed) => _run(() => _setAssistAllowed(member.peer, allowed)),
                ),
                if (_assistAllowed.contains(member.peer.id))
                  SwitchListTile(
                    contentPadding: const EdgeInsetsDirectional.only(start: 32, end: 12),
                    title: const Text('允許整屏協助'),
                    subtitle: const Text('這位家人可觀看及操作系統設定、通知和其他應用。'),
                    value: _fullDisplayAssistAllowed.contains(member.peer.id),
                    onChanged: _busy || _callId != null ? null
                        : (allowed) => _run(() => _setAssistAllowed(member.peer, allowed, fullDisplay: true)),
                  ),
              ],
          ],
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.accessibility_new),
          title: const Text('遠端協助的無障礙設定'),
          trailing: const Icon(Icons.open_in_new, size: 20),
          onTap: _busy || _assist != null ? null : () => _run(() async {
            await RemoteAssist.platform.invokeMethod<void>('settings');
            return null;
          }),
        ),
        _settingsSection('裝置狀態分享'),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('分享裝置使用狀態'),
          subtitle: const SettingInfo('讓家人看到平板的使用狀態', title: '分享裝置使用狀態',
              details: '讓已配對的家人查看底座狀態、裝置是否移動，以及目前使用的 App。'),
          value: _shareUsage,
          onChanged: _busy || _assist != null ? null : (enabled) => _run(() async {
            await _storage.write(key: _usageShareKey, value: enabled ? 'true' : 'false');
            if (mounted) {
              setState(() => _shareUsage = enabled);
              unawaited(_publishUsage());
              unawaited(_setUsageHistoryEnabled(enabled));
            }
            if (enabled && mounted && _settingsOpen && !_usageAllowed &&
                await DevicePermissions.explain(
                  context, '開啟使用情況存取權',
                  '若要讓已配對家人看見目前使用的 App，請在 Android 設定選擇「我在」並授權。',
                  action: '開啟使用情況設定',
                ) && mounted && _settingsOpen && _callId == null) {
              await _usageChannel.invokeMethod<void>('settings');
            }
            return null;
          }),
        ),
        if (_shareUsage && !_usageAllowed) ...[
          const Text('若要分享目前使用的 App，請在 Android 設定選擇「我在」，開啟使用情況存取權。'),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.query_stats),
            title: const Text('Android 使用情況存取設定'),
            trailing: const Icon(Icons.open_in_new, size: 20),
            onTap: _busy || _assist != null ? null : () => _run(() async {
              await _usageChannel.invokeMethod<void>('settings');
              return null;
            }),
          ),
        ],
      ],
    ];
  }

  /// The system settings this companion needs, and how to fix each.
  List<SystemCheckItem> _systemChecks() {
    final home = _careMode['defaultHome'] == true;
    final service = _careMode['serviceEnabled'] == true && _careMode['connected'] == true;
    VoidCallback? fix(Future<String?> Function() action) =>
        _busy || _callId != null ? null : () => _run(action);
    return [
      SystemCheckItem('permissions', ok: !_needsCompanionVideoPermissions, onFix: fix(() async {
        await _guideVideoPermissions();
        return null;
      })),
      SystemCheckItem('home', ok: home, onFix: fix(() => _careModeAction('homeSettings'))),
      SystemCheckItem('guard', ok: service, onFix: fix(() => _careModeAction('careModeAccessibility'))),
      SystemCheckItem('armed', ok: _careMode['armed'] == true, onFix: home && service
          ? fix(() => _careModeAction('careModeEnable')) : null),
      SystemCheckItem('standby', ok: _standbyEnabled,
          onFix: fix(() => _changeWakeSetting('setStandby', true))),
      SystemCheckItem('callPermissions', ok: !_standbyEnabled || _wakePermissionMessage == null,
          onFix: fix(() async {
            final opened = await _incomingCallAction('permissions');
            return opened ? null : '無法開啟 Android 來電設定。';
          })),
      SystemCheckItem('battery', ok: !_standbyEnabled || _standbyBatteryExempt, onFix: fix(() async {
        await CompanionPortal.channel.invokeMethod<void>('standbyPowerSettings');
        return null;
      })),
      SystemCheckItem('usage', ok: !_shareUsage || _usageAllowed, onFix: fix(() async {
        await _usageChannel.invokeMethod<void>('settings');
        return null;
      })),
    ];
  }

  Widget _systemCheckCard() => SystemCheckCard(items: _systemChecks());

  /// The companion's upkeep for family, sent with its device status.
  Future<Map<String, Object?>?> _healthSample() async {
    if (!_hasPortal) return null;
    try {
      final raw = await CompanionPortal.channel.invokeMapMethod<Object?, Object?>('maintenanceStatus')
          .timeout(const Duration(seconds: 2));
      if (raw == null) return null;
      return CompanionHealth.fromMap(raw).withChecks(
        version: _appVersion,
        warnings: [for (final item in _systemChecks()) if (!item.ok) item.key],
      ).toMap();
    } catch (_) {
      return null;
    }
  }

  /// Family's view of the companion: its upkeep, then what the supervisor may change.
  Widget _companionHealthSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      CompanionHealthCard(health: _companionHealth, receivedAt: _companionHealthAt),
      if (_managesCompanion) ..._remoteSettingsSection(),
      const SizedBox(height: 16),
    ],
  );

  bool get _canSendSettings => _managesCompanion && !_familyLocked && _online && !_companionOffline &&
      _callId == null && _peer != null;

  /// Asks the companion for its settings, or sends a change: the reply refreshes the section.
  Future<String?> _sendRemoteSettings([Map<String, Object?>? change]) async {
    final peer = _peer;
    if (!_canSendSettings || peer == null || _settingsRequest != null) return null;
    final request = newToken(16);
    setState(() {
      _settingsRequest = request;
      if (change != null) _status = '等待陪伴端確認…';
    });
    void failed(String message) {
      if (!mounted || _settingsRequest != request) return;
      setState(() {
        _settingsRequest = null;
        _status = message;
      });
    }
    _settingsRequestTimeout?.cancel();
    _settingsRequestTimeout = Timer(const Duration(seconds: 12), () => failed('陪伴端尚未回覆，請稍後重新整理。'));
    try {
      final delivered = await _relay!.sendConfirmed(
        peer, change == null ? 'manage-settings-read' : 'manage-settings', request, data: change ?? const {},
      );
      if (!delivered) failed('陪伴端尚未確認收到，請檢查連線。');
    } catch (_) {
      failed('暫時無法聯絡陪伴端。');
    }
    return null;
  }

  Future<String?> _remoteWeather() async {
    var query = '';
    final search = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('搜尋陪伴端所在城市'),
        content: TextField(
          onChanged: (text) => query = text.trim(),
          onSubmitted: (text) => Navigator.pop(dialogContext, text.trim()),
          decoration: const InputDecoration(hintText: '例如臺北'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, query), child: const Text('搜尋')),
        ],
      ),
    );
    if (!mounted || search == null) return null;
    if (search.length < 2 || search.length > 80) return '請輸入 2 到 80 個字元的城市名稱。';
    final places = await findWeatherPlaces(search);
    if (!mounted) return null;
    if (places.isEmpty) return '找不到這個城市，請試試附近城市或英文名稱。';
    final place = await showDialog<WeatherPlace>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('選擇天氣城市'),
        children: [
          for (final place in places)
            SimpleDialogOption(onPressed: () => Navigator.pop(context, place), child: Text(place.name)),
        ],
      ),
    );
    if (!mounted || place == null) return null;
    return _sendRemoteSettings({'weather': place.toJson()});
  }

  Future<String?> _remoteShortcutName(String key, String label, String alias) async {
    var value = alias;
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('修改捷徑顯示名稱'),
        content: TextFormField(
          initialValue: alias,
          maxLength: 32,
          decoration: InputDecoration(labelText: '顯示名稱', hintText: label, helperText: '留空會使用原本的應用名稱。'),
          onChanged: (text) => value = text,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, value.trim()), child: const Text('儲存')),
        ],
      ),
    );
    if (name == null || !mounted) return null;
    return _sendRemoteSettings({'shortcut': {'key': key, 'alias': name}});
  }

  List<Widget> _remoteSettingsSection() {
    final settings = _remoteSettings;
    if (settings == null && !_remoteSettingsAsked && _canSendSettings && _settingsRequest == null) {
      _remoteSettingsAsked = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _settingsOpen) unawaited(_sendRemoteSettings());
      });
    }
    final canEdit = _canSendSettings && !_busy && _settingsRequest == null;
    final shortcuts = settings?['shortcuts'];
    final nickname = settings?['nickname'];
    final weather = settings?['weather'];
    return [
      Row(
        children: [
          Expanded(child: _settingsSection('遠端設定陪伴端')),
          IconButton(
            tooltip: '重新整理',
            icon: const Icon(Icons.refresh),
            onPressed: canEdit ? () => _run(_sendRemoteSettings) : null,
          ),
        ],
      ),
      if (_settingsRequest != null) const LinearProgressIndicator(),
      if (settings == null)
        Text(_canSendSettings ? '按右上角重新整理，讀取陪伴端目前的設定。' : '陪伴端上線後才能遠端設定。')
      else ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.record_voice_over_outlined),
          title: const Text('語音助理暱稱'),
          subtitle: Text(nickname is String && nickname.isNotEmpty ? nickname : '未設定'),
          trailing: const Icon(Icons.edit_outlined),
          onTap: canEdit ? () => _run(() async {
            final name = await _askDisplayName('語音助理怎麼稱呼長輩？', nickname is String ? nickname : '');
            if (name == null || !mounted) return null;
            if (name.isNotEmpty && !_validDisplayName(name)) return '請輸入 24 字以內的暱稱。';
            return _sendRemoteSettings({'nickname': name});
          }) : null,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.wb_sunny_outlined),
          title: const Text('天氣城市'),
          subtitle: Text(weather is String ? weather : '未設定'),
          trailing: const Icon(Icons.edit_outlined),
          onTap: canEdit ? () => _run(_remoteWeather) : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.wifi_find),
          title: const Text('Wi‑Fi 斷線自動重連'),
          value: settings['wifiKeeper'] != false,
          onChanged: canEdit && settings['armed'] == true
              ? (enabled) => _run(() => _sendRemoteSettings({'wifiKeeper': enabled})) : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.nightlight_outlined),
          title: const Text('每日凌晨自動重新開機'),
          subtitle: settings['restartLocked'] == true ? const Text('陪伴端設有螢幕鎖定密碼，不會自動重開機。') : null,
          value: settings['dailyRestart'] != false,
          onChanged: canEdit && settings['armed'] == true
              ? (enabled) => _run(() => _sendRemoteSettings({'dailyRestart': enabled})) : null,
        ),
        if (settings['armed'] != true)
          const Text('陪伴端尚未啟用照護模式，Wi‑Fi 重連和凌晨重開機要在陪伴端啟用後才能設定。'),
        if (shortcuts is List && shortcuts.isNotEmpty)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            leading: const Icon(Icons.apps_rounded),
            title: const Text('捷徑顯示名稱'),
            children: [
              for (final item in shortcuts)
                if (item case {'key': final String key, 'label': final String label, 'alias': final String alias})
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(alias.isEmpty ? label : alias),
                    subtitle: alias.isEmpty ? null : Text(label),
                    trailing: const Icon(Icons.edit_outlined),
                    onTap: canEdit ? () => _run(() => _remoteShortcutName(key, label, alias)) : null,
                  ),
            ],
          ),
      ],
    ];
  }

  void _swipeSettings(DragEndDetails details) {
    final speed = details.primaryVelocity ?? 0;
    if (speed.abs() < 300) return;
    final next = (_settingsTab.clamp(0, _settingsTabs.length - 1) + (speed < 0 ? 1 : -1));
    if (next < 0 || next >= _settingsTabs.length) return;
    setState(() => _settingsTab = next);
  }

  /// The settings page's tabs for this role.
  List<String> get _settingsTabs => widget.role == 'family'
      ? const ['陪伴端', '此裝置', '進階']
      : _hasPortal ? const ['首頁', '語音', '照護', '來電', '家人', '進階'] : const ['家人', '進階'];

  bool get _settingsAdvanced => _settingsOpen && _settingsTabs[_settingsTab.clamp(0, _settingsTabs.length - 1)] == '進階';

  Widget _familyMemberButton() {
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 72),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        shape: _familyControlShape,
        textStyle: Theme.of(context).textTheme.titleLarge,
      ),
      onPressed: _busy || _unlocking ? null : () => _openSettings(manageMembers: true),
      icon: Badge(
        isLabelVisible: _remoteRequest != null,
        child: const Icon(Icons.groups_outlined, size: 32),
      ),
      label: const Text('管理成員'),
    );
  }

  List<Widget> _familyMembersContent() {
    final remote = _remoteRequest;
    final canEdit = _canEditMembers && !_busy && _rosterRequest == null;
    return [
      if (!_online || _companionOffline) const Text('陪伴端目前未連線。'),
      if (remote != null) ...[
        const Text('新家人配對請求'),
        _deviceIdRow(remote.deviceId),
        FilledButton(
          onPressed: canEdit ? () => _run(() => _reviewRemote(true)) : null,
          child: const Text('核准並加入名單'),
        ),
        OutlinedButton(
          onPressed: canEdit ? () => _run(() => _reviewRemote(false)) : null,
          child: const Text('拒絕'),
        ),
        const SizedBox(height: 16),
      ],
      _familyRosterHeader(_rosterTotal, canEdit),
      for (final member in _roster)
        _familyRosterTile(
          member.id,
          member.name.isEmpty ? '家人 ${member.id.substring(0, 6)}' : member.name,
          canEdit,
          protected: member.id == widget.device.address.id,
        ),
      Wrap(
        spacing: 8,
        children: [
          if (_rosterOffset > 0)
            TextButton(
              onPressed: canEdit ? () => _fetchRoster(_rosterOffset - _pageSize) : null,
              child: const Text('上一頁'),
            ),
          if (_rosterOffset + _pageSize < _rosterTotal)
            TextButton(
              onPressed: canEdit ? () => _fetchRoster(_rosterOffset + _pageSize) : null,
              child: const Text('下一頁'),
            ),
          TextButton(
            onPressed: canEdit ? () => _fetchRoster(_rosterOffset) : null,
            child: const Text('重新整理'),
          ),
        ],
      ),
    ];
  }

  Widget _familyRosterHeader(int count, bool canInvite) => Row(
    children: [
      Expanded(child: Text('來電允許名單（$count）')),
      IconButton(
        tooltip: '追加家人',
        icon: const Icon(Icons.person_add_outlined),
        onPressed: canInvite ? () => _run(_chooseFamilyInvite) : null,
      ),
    ],
  );

  Widget _familyRosterTile(String id, String name, bool canRemove, {
    required bool protected,
    Widget? trailing,
  }) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(name),
    subtitle: _deviceIdRow(id, action: protected ? null : _removeFamilyButton(id, name, canRemove)),
    trailing: trailing,
  );

  static const _familyControlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(12)),
  );

  Widget _familyCallActions(Peer peer, bool canRequest) {
    final style = FilledButton.styleFrom(
      minimumSize: const Size(0, 108),
      textStyle: Theme.of(context).textTheme.titleLarge,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
      shape: _familyControlShape,
    );
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(24, 8, 24, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.tonal(
                  style: style,
                  onPressed: canRequest ? () => _run(() => _call(peer)) : null,
                  child: _familyActionLabel(Icons.videocam_outlined, '視訊通話'),
                ),
              ),
              if (_hasFamilyAndroid) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.tonal(
                    style: style,
                    onPressed: canRequest && _allowsRemoteAssist
                        ? () => _run(() => _chooseAssistTransport(peer))
                        : null,
                    child: _familyActionLabel(Icons.screen_share_outlined, '遠端協助'),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _familyActionLabel(IconData icon, String label) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 44),
      const SizedBox(height: 6),
      Text(label, textAlign: TextAlign.center),
    ],
  );

  Widget _serviceConnectionStatus() => Text(
    _online ? '服務連線成功' : '服務連線中斷',
    textAlign: TextAlign.center,
    style: _online ? null : TextStyle(color: Theme.of(context).colorScheme.error),
  );

  List<Widget> _homeContent() {
    final peer = _peer;
    final caller = _callPeer;
    if (widget.role == 'family') {
      return [
        if (peer == null) ...[
          const Text('把這台裝置的 ID 傳給主管，請主管邀請你配對。'),
          const SizedBox(height: 8),
          _deviceIdRow(widget.device.address.id),
          FilledButton(
            onPressed: _unlocking ? null : _openSettings,
            child: const Text('直接配對陪伴端'),
          ),
          if (_familyInvitation != null)
            const Text('已收到陪伴端邀請，請開啟設定確認。'),
        ],
        if (peer != null) _companionUsageCard(),
        if (peer != null && _callId == null) ...[
          const SizedBox(height: 12),
          _familyNoteButton(),
          const SizedBox(height: 12),
          _familyHelpButton(peer),
          if (_managesCompanion) ...[
            const SizedBox(height: 12),
            _familyMemberButton(),
          ],
        ],
        if (_callId != null)
          OutlinedButton(
            onPressed: () => _endCall(),
            child: const Text('取消呼叫'),
          ),
      ];
    }
    final incoming = _countdown > 0 && caller != null
        ? (
            name: _familyDisplayName(caller.id),
            seconds: _countdown,
            onDecline: () { unawaited(_reply(caller, false)); },
          )
        : null;
    return [
      if (incoming == null && _hasPortal && _wakePermissionMessage != null)
        Card(
          child: ListTile(
            leading: const Icon(Icons.notifications_off_outlined),
            title: Text('背景來電尚未就緒：$_wakePermissionMessage'),
            trailing: TextButton(
              onPressed: _unlocking ? null : _openSettings,
              child: const Text('前往授權'),
            ),
          ),
        ),
      CompanionPortal(
        online: _online,
        paired: _care.members.isNotEmpty,
        incoming: incoming,
        incomingAssist: _assistRequested,
        onAdminUnlock: _careMode['armed'] == true ? _openSettings : null,
        information: _hasPortal ? (status) => CompanionInfo(
          status: status,
          data: _infoData,
          place: _weatherPlace,
          notes: _visibleHomeNotes(),
        ) : null,
        apps: _homePortalApps(),
        onReorder: _savingPortalOrder ? null : _reorderPortalApp,
        onLaunch: _launchPortalApp,
      ),
    ];
  }

  List<DisplayHomeNote> _visibleHomeNotes() {
    final now = DateTime.now();
    return [
      for (final author in _familyNotes.entries)
        if (_care.members[author.key] case final member?)
          for (final entry in author.value.entries)
            if (entry.value.visibleAt(now))
              (id: '${author.key}:${entry.key}', name: _familyDisplayName(member.peer.id), text: entry.value.text),
    ];
  }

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

class _ScannerPage extends StatefulWidget {
  const _ScannerPage();

  @override
  State<_ScannerPage> createState() => _ScannerPageState();
}

class _ScannerPageState extends State<_ScannerPage> {
  bool _found = false;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('掃描對方配對碼')),
    body: MobileScanner(onDetect: (capture) {
      if (_found || !mounted) return;
      for (final barcode in capture.barcodes) {
        final value = barcode.rawValue;
        if (value == null || value.isEmpty) continue;
        _found = true;
        Navigator.pop(context, value);
        break;
      }
    }),
  );
}


/// The companion tablet's battery, as wide as the icon above it: a gauge with
/// the percentage under it (a bolt when on power, red when low).
class CompanionBatteryLevel extends StatelessWidget {
  const CompanionBatteryLevel({super.key, required this.percent, required this.powered, required this.width});

  final int percent;
  final bool powered;
  final double width;

  @override
  Widget build(BuildContext context) {
    final foreground = DefaultTextStyle.of(context).style.color ??
        IconTheme.of(context).color ?? Colors.black87;
    final low = percent <= 20 && !powered;
    final fill = low ? Colors.red.shade700 : foreground;
    return Semantics(
      label: '陪伴端電量 $percent%${powered ? '，已接上電源' : ''}',
      excludeSemantics: true,
      child: SizedBox(
        width: width,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 2),
            Container(
              height: 7,
              decoration: BoxDecoration(
                border: Border.all(color: foreground, width: 1.2),
                borderRadius: BorderRadius.circular(2),
              ),
              padding: const EdgeInsets.all(1),
              alignment: Alignment.centerLeft,
              child: FractionallySizedBox(
                widthFactor: (percent / 100).clamp(0.0, 1.0),
                child: Container(color: fill),
              ),
            ),
            const SizedBox(height: 1),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (powered) Icon(Icons.bolt, size: 12, color: foreground),
                  Text('$percent%', style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w600, color: low ? fill : foreground)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
