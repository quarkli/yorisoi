import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'app_version_label.dart';
import 'app_access.dart';
import 'care_settings.dart';
import 'companion_diagnostics.dart';
import 'companion_portal.dart';
import 'device_permissions.dart';
import 'launch_splash.dart';
import 'mailbox.dart';
import 'pairing_page.dart';

void main() {
  final previousFlutterHandler = FlutterError.onError;
  FlutterError.onError = (details) {
    CompanionDiagnostics.instance.record('flutter_error');
    previousFlutterHandler?.call(details);
  };
  final dispatcher = PlatformDispatcher.instance;
  final previousPlatformHandler = dispatcher.onError;
  dispatcher.onError = (error, stack) {
    CompanionDiagnostics.instance.record('dart_error');
    return previousPlatformHandler?.call(error, stack) ?? false;
  };
  runApp(const YorisoiApp());
  BackgroundFrames.install();
}

/// After an update Android restarts the companion from its standby service, with
/// no screen attached. A release build then gets no frames from the engine, so
/// the widgets never move past the first one and the companion never reaches the
/// relay. While nothing is on screen, build each scheduled change ourselves.
class BackgroundFrames {
  static bool _pending = false;

  static void install() {
    final binding = WidgetsBinding.instance;
    final owner = binding.buildOwner;
    if (owner == null) return;
    final scheduled = owner.onBuildScheduled;
    owner.onBuildScheduled = () {
      scheduled?.call();
      _request();
    };
  }

  static bool get _offScreen {
    final binding = WidgetsBinding.instance;
    final state = binding.lifecycleState;
    if (state == AppLifecycleState.resumed || state == AppLifecycleState.inactive) return false;
    return true;
  }

  static void _request() {
    if (_pending || !_offScreen) return;
    _pending = true;
    Timer(const Duration(milliseconds: 16), _drive);
  }

  static void _drive() {
    _pending = false;
    if (!_offScreen) return;
    final binding = WidgetsBinding.instance;
    if (binding.schedulerPhase != SchedulerPhase.idle) {
      _request();
      return;
    }
    binding.scheduleWarmUpFrame();
  }
}

class YorisoiApp extends StatelessWidget {
  const YorisoiApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('en'), Locale('zh', 'TW')],
      debugShowCheckedModeBanner: false,
      title: '我在',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF496A5A)),
        useMaterial3: true,
      ),
      home: const DeviceHome(),
    );
  }
}

class DeviceHome extends StatefulWidget {
  const DeviceHome({this.deviceScreenBuilder, super.key});

  final Widget Function(Device device, Future<void> Function(String) saveRole)? deviceScreenBuilder;

  @override
  State<DeviceHome> createState() => _DeviceHomeState();
}

class _DeviceHomeState extends State<DeviceHome> with WidgetsBindingObserver {
  static const _launcherRecovery = MethodChannel('yorisoi/launcher-recovery');
  final _storage = const FlutterSecureStorage();
  int _loadGeneration = 0;
  Device? _device;
  FamilyAccess? _familyAccess;
  bool _setupPending = false;
  bool _freshlySelected = false;
  int _foregroundGeneration = 0;
  bool _hasPassword = false;
  bool _askBiometrics = false;
  bool _loading = true;
  bool _loadFailed = false;
  bool _selecting = false;
  String? _selectionError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (CompanionPortal.supported) {
      _launcherRecovery.setMethodCallHandler((call) async {
        if (call.method != 'reload' || !mounted || _device?.address.role == 'family') return;
        setState(() => _loading = true);
        // Unmount the old page before binding the replacement's platform handlers.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_loadDevice());
        });
      });
    }
    _loadDevice();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      _foregroundGeneration++;
      _freshlySelected = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (CompanionPortal.supported) _launcherRecovery.setMethodCallHandler(null);
    super.dispose();
  }

  Future<void> _loadDevice() async {
    final generation = ++_loadGeneration;
    try {
      const deadline = Duration(seconds: 5);
      final raw = await _storage.read(key: 'device.v2').timeout(deadline);
      final config = raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
      final device = config == null ? null : Device.fromJson(config);
      final hasPassword = await SettingsPassword(_storage).exists.timeout(deadline);
      final askBiometrics = device == null && hasPassword &&
          await _storage.read(key: AppBiometrics.enabledKey).timeout(deadline) == null &&
          await AppBiometrics.available().timeout(deadline);
      if (mounted && generation == _loadGeneration) setState(() {
        _device = device;
        _familyAccess = switch (config?['familyAccess']) {
          'manager' => FamilyAccess.manager,
          'member' => FamilyAccess.member,
          _ => null,
        };
        _setupPending = config?['setupPending'] == true;
        _hasPassword = hasPassword;
        _askBiometrics = askBiometrics;
        _loading = false;
        _loadFailed = false;
      });
    } catch (_) {
      if (mounted && generation == _loadGeneration) setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  Future<void> _saveRole(String role) async {
    final current = _device;
    final access = switch (role) {
      'familyManager' => FamilyAccess.manager,
      'familyMember' => FamilyAccess.member,
      _ => _familyAccess,
    };
    final generation = _foregroundGeneration;
    final wireRole = role == 'companion' ? 'companion' : 'family';
    final next = current == null ? await Device.generate(wireRole) : current.withRole(wireRole);
    final pending = current == null || _setupPending;
    _freshlySelected = current == null && generation == _foregroundGeneration &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    await _saveDevice(next, access, pending);
  }

  Future<void> _saveDevice(Device device, FamilyAccess? access, bool pending) async {
    await _storage.write(key: 'device.v2', value: jsonEncode({
      ...device.toJson(),
      if (access != null) 'familyAccess': access.name,
      'setupPending': pending,
    }));
    if (mounted) setState(() {
      _device = device;
      _familyAccess = access;
      _setupPending = pending;
    });
  }

  Future<void> _resetApplication() async {
    if (CompanionPortal.supported) {
      const channel = MethodChannel('yorisoi/reset');
      if (await channel.invokeMethod<bool>('clearAppData') != true) {
        throw StateError('Android did not accept the app reset');
      }
      return;
    }

    await _storage.deleteAll();
    if (!mounted) return;
    setState(() {
      _device = null;
      _familyAccess = null;
      _setupPending = false;
      _freshlySelected = false;
      _hasPassword = false;
      _askBiometrics = false;
      _selectionError = null;
    });
  }

  Future<void> _passwordCreated() async {
    final supported = await AppBiometrics.available();
    if (mounted) setState(() {
      _hasPassword = true;
      _askBiometrics = supported;
    });
  }

  Future<void> _chooseBiometrics(bool enable) async {
    if (_selecting) return;
    setState(() { _selecting = true; _selectionError = null; });
    try {
      if (enable && !await AppBiometrics.authenticate()) return;
      await _storage.write(key: AppBiometrics.enabledKey, value: enable.toString());
      if (mounted) setState(() => _askBiometrics = false);
    } catch (_) {
      if (mounted) setState(() => _selectionError = '無法儲存生物識別設定。');
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  Future<void> _selectFirstRole(String role) async {
    if (_selecting) return;
    setState(() {
      _selecting = true;
      _selectionError = null;
    });
    try {
      final companion = role == 'companion';
      await DevicePermissions.guide(
        context,
        companion ? DevicePermissions.video : DevicePermissions.familyNotifications,
        title: companion ? '準備陪伴端視訊權限' : '開啟家人端通知',
        explanation: companion
            ? '開啟攝影機和麥克風權限後，陪伴端才能自動接聽家人的視訊通話。'
            : DevicePermissions.notificationExplanation,
      );
      if (!mounted) return;
      await _saveRole(role);
    } catch (_) {
      if (mounted) setState(() => _selectionError = '無法儲存角色，請再試一次。');
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const LaunchSplash();
    if (_loadFailed) {
      return Scaffold(
        body: SafeArea(
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('無法讀取裝置角色。'),
                TextButton(
                  onPressed: () {
                    setState(() => _loading = true);
                    _loadDevice();
                  },
                  child: const Text('重試'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final device = _device;
    if (device != null) {
      final screenBuilder = widget.deviceScreenBuilder;
      if (screenBuilder != null) return screenBuilder(device, _saveRole);
      return PairingPage(
        key: ValueKey(device.address.role),
        device: device,
        onReset: _resetApplication,
        familyAccess: _familyAccess,
        doingSetup: _setupPending,
        initiallyUnlocked: _freshlySelected,
        onSetupComplete: () => _saveDevice(device, _familyAccess, false),
      );
    }
    if (!_hasPassword) {
      return AppPasswordPage(
        password: SettingsPassword(_storage),
        create: true,
        onVerified: _passwordCreated,
      );
    }
    if (_askBiometrics) {
      return Scaffold(
        appBar: AppBar(title: const Text('生物識別')),
        body: Center(child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('要使用裝置的生物識別解鎖「我在」嗎？'),
            const SizedBox(height: 16),
            FilledButton(onPressed: _selecting ? null : () => _chooseBiometrics(true),
                child: const Text('啟用生物識別')),
            TextButton(onPressed: _selecting ? null : () => _chooseBiometrics(false),
                child: const Text('暫不啟用')),
            if (_selectionError != null) Text(_selectionError!),
          ]),
        )),
      );
    }
    return RoleSelectionPage(
      onSelected: _selecting ? null : _selectFirstRole,
      error: _selectionError,
    );
  }
}

class RoleSelectionPage extends StatelessWidget {
  const RoleSelectionPage({required this.onSelected, this.error, super.key});

  final ValueChanged<String>? onSelected;
  final String? error;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Column(
                children: [
                  const Icon(Icons.favorite_rounded, size: 68, color: Color(0xFF496A5A)),
                  const SizedBox(height: 18),
                  Text('我在', style: Theme.of(context).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 6),
                  Text('Yorisoi', style: Theme.of(context).textTheme.titleLarge?.copyWith(color: Theme.of(context).colorScheme.primary, letterSpacing: 1.5)),
                  const SizedBox(height: 10),
                  const Text('相隔千里，我在這裡'),
                  const SizedBox(height: 42),
                  RoleCard(
                    icon: Icons.home_rounded,
                    title: '陪伴端',
                    description: '接聽已獲授權家人的來電',
                    onTap: onSelected == null ? null : () => onSelected!('companion'),
                  ),
                  const SizedBox(height: 16),
                  RoleCard(
                    icon: Icons.admin_panel_settings_rounded,
                    title: '家人（管理者）',
                    description: '配對陪伴端，由陪伴端授予主管權限',
                    onTap: onSelected == null ? null : () => onSelected!('familyManager'),
                  ),
                  const SizedBox(height: 16),
                  RoleCard(
                    icon: Icons.people_alt_rounded,
                    title: '家人（一般）',
                    description: '配對陪伴端並發起視訊通話',
                    onTap: onSelected == null ? null : () => onSelected!('familyMember'),
                  ),
                  if (onSelected == null) const LinearProgressIndicator(),
                  if (error != null) Text(error!),
                  const SizedBox(height: 28),
                  const AppVersionLabel(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class RoleCard extends StatelessWidget {
  const RoleCard({super.key, required this.icon, required this.title, required this.description, required this.onTap});

  final IconData icon;
  final String title;
  final String description;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Row(
            children: [
              Icon(icon, size: 42, color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 5),
                    Text(description),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded),
            ],
          ),
        ),
      ),
    );
  }
}
