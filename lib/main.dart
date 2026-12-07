import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'app_version_label.dart';
import 'mailbox.dart';
import 'pairing_page.dart';

void main() => runApp(const YorisoiApp());

class YorisoiApp extends StatelessWidget {
  const YorisoiApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: '歲月同安',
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

class _DeviceHomeState extends State<DeviceHome> {
  final _storage = const FlutterSecureStorage();
  Device? _device;
  bool _loading = true;
  bool _loadFailed = false;
  bool _selecting = false;
  String? _selectionError;

  @override
  void initState() {
    super.initState();
    _loadDevice();
  }

  Future<void> _loadDevice() async {
    try {
      final raw = await _storage.read(key: 'device.v2');
      final device = raw == null ? null
          : Device.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (mounted) setState(() {
        _device = device;
        _loading = false;
        _loadFailed = false;
      });
    } catch (_) {
      if (mounted) setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  Future<void> _saveRole(String role) async {
    final current = _device;
    final next = current == null ? await Device.generate(role) : current.withRole(role);
    await _storage.write(key: 'device.v2', value: jsonEncode(next.toJson()));
    if (mounted) setState(() => _device = next);
  }

  Future<void> _selectFirstRole(String role) async {
    if (_selecting) return;
    setState(() {
      _selecting = true;
      _selectionError = null;
    });
    try {
      await _saveRole(role);
    } catch (_) {
      if (mounted) setState(() => _selectionError = '無法儲存角色，請再試一次。');
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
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
        onRoleChanged: _saveRole,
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
                  Text('歲月同安', style: Theme.of(context).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 6),
                  Text('Yorisoi', style: Theme.of(context).textTheme.titleLarge?.copyWith(color: Theme.of(context).colorScheme.primary, letterSpacing: 1.5)),
                  const SizedBox(height: 10),
                  const Text('相隔千里，願歲月同安'),
                  const SizedBox(height: 42),
                  RoleCard(
                    icon: Icons.people_alt_rounded,
                    title: '作為家人端使用',
                    description: '配對陪伴端並發起視訊通話',
                    onTap: onSelected == null ? null : () => onSelected!('family'),
                  ),
                  const SizedBox(height: 16),
                  RoleCard(
                    icon: Icons.home_rounded,
                    title: '作為陪伴端使用',
                    description: '接聽已獲授權家人的來電',
                    onTap: onSelected == null ? null : () => onSelected!('companion'),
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
