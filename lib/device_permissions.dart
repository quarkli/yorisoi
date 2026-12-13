import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

enum DevicePermission { familyNotifications, camera, microphone }

class DevicePermissions {
  static const _channel = MethodChannel('yorisoi/permissions');
  static const video = [DevicePermission.camera, DevicePermission.microphone];
  static const familyNotifications = [DevicePermission.familyNotifications];
  static const microphone = [DevicePermission.microphone];
  static const notificationExplanation =
      '開啟通知後，切換到其他應用或鎖屏時，也能收到陪伴端傳來的求助與 SOS。';

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<Set<DevicePermission>?> missing(List<DevicePermission> permissions) async {
    if (!supported) return {};
    try {
      final names = await _channel.invokeListMethod<String>(
        'missing', permissions.map((permission) => permission.name).toList(),
      );
      return names == null ? null :
          permissions.where((permission) => names.contains(permission.name)).toSet();
    } on PlatformException {
      return null;
    } on MissingPluginException {
      // The foreground Activity owns Android permission controls.
      return null;
    }
  }

  static Future<bool> open(List<DevicePermission> permissions) async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>(
        'open', permissions.map((permission) => permission.name).toList(),
      ) == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> explain(BuildContext context, String title, String explanation, {
    String action = '前往授權',
  }) async {
    return await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(explanation),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('稍後再說')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
        ],
      ),
    ) == true;
  }

  static Future<bool> guide(BuildContext context, List<DevicePermission> permissions, {
    required String title,
    required String explanation,
  }) async {
    final pending = await missing(permissions);
    if (pending == null || pending.isEmpty) return true;
    if (!context.mounted || !await explain(context, title, explanation)) return false;
    if (!context.mounted || !await open(pending.toList())) return false;
    return (await missing(permissions))?.isEmpty == true;
  }
}
