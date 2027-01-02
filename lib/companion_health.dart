import 'package:flutter/material.dart';

/// The companion tablet's upkeep, as family sees it: its version, when it last
/// started, the last week's Wi-Fi outages, and which system settings still
/// need attention. Sent inside the encrypted device status.
class CompanionHealth {
  const CompanionHealth({
    this.version,
    this.bootAt = 0,
    this.nightlyAt = 0,
    this.outages = 0,
    this.outageMinutes = 0,
    this.longestMinutes = 0,
    this.lastOutageAt = 0,
    this.wifiNow = 'ok',
    this.wifiKeeper = true,
    this.dailyRestart = true,
    this.restartLocked = false,
    this.warnings = const [],
  });

  /// From the native maintenance status and the companion's own checks.
  factory CompanionHealth.fromMap(Map<Object?, Object?> map) {
    int number(String key, int max) => switch (map[key]) {
      final int value when value >= 0 && value <= max => value,
      _ => 0,
    };
    final version = map['version'];
    final wifi = map['wifiNow'];
    final warnings = map['warnings'];
    return CompanionHealth(
      version: version is String && version.length <= 32 ? version : null,
      bootAt: number('bootAt', _maxTime),
      nightlyAt: number('nightlyAt', _maxTime),
      outages: number('outages', 10000),
      outageMinutes: number('outageMinutes', 7 * 24 * 60),
      longestMinutes: number('longestMinutes', 7 * 24 * 60),
      lastOutageAt: number('lastOutageAt', _maxTime),
      wifiNow: wifi is String && _wifiStates.contains(wifi) ? wifi : 'ok',
      wifiKeeper: map['wifiKeeper'] != false,
      dailyRestart: map['dailyRestart'] != false,
      restartLocked: map['restartLocked'] == true,
      warnings: warnings is List
          ? [for (final item in warnings.take(12)) if (item is String && systemCheckLabels.containsKey(item)) item]
          : const [],
    );
  }

  static const _maxTime = 1 << 52;
  static const _wifiStates = {'ok', 'off', 'disconnected', 'no_internet'};

  final String? version;
  final int bootAt;
  final int nightlyAt;
  final int outages;
  final int outageMinutes;
  final int longestMinutes;
  final int lastOutageAt;
  final String wifiNow;
  final bool wifiKeeper;
  final bool dailyRestart;
  final bool restartLocked;
  final List<String> warnings;

  Map<String, Object?> toMap() => {
    if (version != null) 'version': version,
    'bootAt': bootAt,
    'nightlyAt': nightlyAt,
    'outages': outages,
    'outageMinutes': outageMinutes,
    'longestMinutes': longestMinutes,
    'lastOutageAt': lastOutageAt,
    'wifiNow': wifiNow,
    'wifiKeeper': wifiKeeper,
    'dailyRestart': dailyRestart,
    'restartLocked': restartLocked,
    'warnings': warnings,
  };

  CompanionHealth withChecks({String? version, required List<String> warnings}) => CompanionHealth(
    version: version ?? this.version,
    bootAt: bootAt, nightlyAt: nightlyAt, outages: outages, outageMinutes: outageMinutes,
    longestMinutes: longestMinutes, lastOutageAt: lastOutageAt, wifiNow: wifiNow,
    wifiKeeper: wifiKeeper, dailyRestart: dailyRestart, restartLocked: restartLocked,
    warnings: warnings,
  );
}

/// The system settings the companion needs, by key, as the check card and
/// family's status card name them.
const systemCheckLabels = {
  'permissions': '相機與麥克風權限',
  'home': '設為 Android 預設主畫面',
  'guard': '「我在照護模式」無障礙服務',
  'armed': '啟用照護模式',
  'standby': '背景接聽來電',
  'callPermissions': '背景來電權限',
  'battery': '電池最佳化豁免',
  'usage': '使用情況存取權',
};

/// When something happened, in words an elder's family reads at a glance.
String describeWhen(int epochMs, DateTime now) {
  if (epochMs <= 0) return '—';
  final time = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final clock = '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(time.year, time.month, time.day);
  final days = today.difference(day).inDays;
  return switch (days) {
    0 => '今天 $clock',
    1 => '昨天 $clock',
    _ when days > 1 && days < 7 => '$days 天前 $clock',
    _ => '${time.month}/${time.day} $clock',
  };
}

String describeMinutes(int minutes) => minutes < 60
    ? '$minutes 分鐘'
    : minutes % 60 == 0 ? '${minutes ~/ 60} 小時' : '${minutes ~/ 60} 小時 ${minutes % 60} 分鐘';

/// Family's card for the companion's upkeep.
class CompanionHealthCard extends StatelessWidget {
  const CompanionHealthCard({super.key, required this.health, required this.receivedAt, this.now});

  final CompanionHealth? health;
  final DateTime? receivedAt;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final health = this.health;
    final now = this.now ?? DateTime.now();
    if (health == null) {
      return const Card(
        margin: EdgeInsets.zero,
        child: ListTile(
          leading: Icon(Icons.monitor_heart_outlined),
          title: Text('陪伴端狀態'),
          subtitle: Text('陪伴端上線後會顯示版本、Wi‑Fi 與重新開機紀錄。'),
        ),
      );
    }
    // The companion reports about every 12 seconds; older than this, it has stopped reporting.
    final stale = receivedAt != null && now.difference(receivedAt!) > const Duration(minutes: 2);
    final wifiNow = stale ? null : switch (health.wifiNow) {
      'off' => 'Wi‑Fi 已關閉',
      'disconnected' => 'Wi‑Fi 未連線',
      'no_internet' => 'Wi‑Fi 已連線但沒有網路',
      _ => null,
    };
    final rows = <(IconData, String, String, bool)>[
      (Icons.system_update_outlined, '版本', health.version ?? '—', false),
      (Icons.restart_alt, '最近開機', describeWhen(health.bootAt, now), false),
      (Icons.nightlight_outlined, '定時自動重開機',
        health.restartLocked ? '平板設有螢幕鎖定密碼，不會自動重開機'
            : !health.dailyRestart ? '已關閉'
            : health.nightlyAt > 0 ? '上次 ${describeWhen(health.nightlyAt, now)}' : '已開啟，尚未執行',
        health.restartLocked),
      (Icons.wifi, '近 7 天 Wi‑Fi 斷線',
        health.outages == 0 ? '沒有斷線'
            : '${health.outages} 次，共 ${describeMinutes(health.outageMinutes)}'
                '，最長 ${describeMinutes(health.longestMinutes)}',
        health.longestMinutes >= 15),
      if (health.outages > 0)
        (Icons.history, '最近一次斷線', describeWhen(health.lastOutageAt, now), false),
      if (wifiNow != null) (Icons.wifi_off, '目前', wifiNow, true),
    ];
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.monitor_heart_outlined),
                const SizedBox(width: 12),
                Expanded(child: Text('陪伴端狀態', style: theme.textTheme.titleMedium)),
                if (receivedAt case final at?)
                  Text('更新於 ${describeWhen(at.millisecondsSinceEpoch, now)}', style: theme.textTheme.bodySmall),
              ],
            ),
            const SizedBox(height: 8),
            if (stale)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text('陪伴端目前沒有回報，以下是最後一次收到的狀態。',
                    style: TextStyle(color: theme.colorScheme.error)),
              ),
            for (final (icon, label, value, warn) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, size: 20, color: warn ? theme.colorScheme.error : theme.colorScheme.onSurfaceVariant),
                    const SizedBox(width: 12),
                    SizedBox(width: 128, child: Text(label)),
                    Expanded(
                      child: Text(value, style: warn ? TextStyle(color: theme.colorScheme.error) : null),
                    ),
                  ],
                ),
              ),
            if (health.warnings.isNotEmpty) ...[
              const Divider(),
              Text('陪伴端還有設定未完成：', style: TextStyle(color: theme.colorScheme.error)),
              for (final key in health.warnings)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    children: [
                      Icon(Icons.warning_amber_rounded, size: 18, color: theme.colorScheme.error),
                      const SizedBox(width: 8),
                      Expanded(child: Text(systemCheckLabels[key]!)),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// One system setting on the companion's check card.
class SystemCheckItem {
  const SystemCheckItem(this.key, {required this.ok, this.onFix});

  final String key;
  final bool ok;
  final VoidCallback? onFix;
}

/// The companion's system settings at a glance: all fine in one line, or each
/// missing one with a tap to fix it.
class SystemCheckCard extends StatelessWidget {
  const SystemCheckCard({super.key, required this.items});

  final List<SystemCheckItem> items;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final missing = items.where((item) => !item.ok).toList();
    if (missing.isEmpty) {
      return Card(
        margin: EdgeInsets.zero,
        color: Colors.green.shade50,
        child: const ListTile(
          leading: Icon(Icons.verified_outlined, color: Colors.green),
          title: Text('系統檢查：全部正常'),
        ),
      );
    }
    return Card(
      margin: EdgeInsets.zero,
      color: colors.errorContainer,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: Icon(Icons.warning_amber_rounded, color: colors.onErrorContainer),
            title: Text('系統檢查：${missing.length} 項需要處理',
                style: TextStyle(color: colors.onErrorContainer, fontWeight: FontWeight.w600)),
          ),
          for (final item in missing)
            ListTile(
              dense: true,
              textColor: colors.onErrorContainer,
              iconColor: colors.onErrorContainer,
              leading: const Icon(Icons.radio_button_unchecked),
              title: Text(systemCheckLabels[item.key] ?? item.key),
              trailing: item.onFix == null ? null : const Icon(Icons.chevron_right),
              onTap: item.onFix,
            ),
        ],
      ),
    );
  }
}

/// The settings page's sections, as chips that wrap on narrow screens.
class SettingsTabs extends StatelessWidget {
  const SettingsTabs({super.key, required this.labels, required this.selected, required this.onSelected});

  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < labels.length; i++)
          ChoiceChip(
            label: Text(labels[i]),
            selected: i == selected,
            onSelected: (_) => onSelected(i),
          ),
      ],
    ),
  );
}

/// A setting's one-line description, with the details behind an info button.
class SettingInfo extends StatelessWidget {
  const SettingInfo(this.summary, {super.key, required this.title, required this.details});

  final String summary;
  final String title;
  final String details;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(child: Text(summary)),
      IconButton(
        tooltip: '說明',
        visualDensity: VisualDensity.compact,
        icon: const Icon(Icons.info_outline, size: 20),
        onPressed: () => showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            content: Text(details),
            actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('知道了'))],
          ),
        ),
      ),
    ],
  );
}
