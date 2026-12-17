import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Key under which the companion records video calls in its usage history.
const videoCallUsageKey = 'call:video';

enum UsagePeriodUnit { day, week, month, year }

extension UsagePeriodUnitLabel on UsagePeriodUnit {
  String get label => switch (this) {
        UsagePeriodUnit.day => '日',
        UsagePeriodUnit.week => '週',
        UsagePeriodUnit.month => '月',
        UsagePeriodUnit.year => '年',
      };
}

/// A calendar period on the companion's own clock, as local days `yyyymmdd`.
class UsagePeriod {
  const UsagePeriod(this.first, this.last, this.title);

  final DateTime first;
  final DateTime last;
  final String title;

  int get fromDay => dayNumber(first);
  int get toDay => dayNumber(last);

  static int dayNumber(DateTime day) => day.year * 10000 + day.month * 100 + day.day;

  /// [offset] 0 is the current period, -1 the one before it. Weeks start on Monday.
  static UsagePeriod of(UsagePeriodUnit unit, int offset, DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    String date(DateTime d) => '${d.year}/${d.month}/${d.day}';
    switch (unit) {
      case UsagePeriodUnit.day:
        final day = DateTime(today.year, today.month, today.day + offset);
        return UsagePeriod(day, day, offset == 0 ? '今天 ${date(day)}' : offset == -1 ? '昨天 ${date(day)}' : date(day));
      case UsagePeriodUnit.week:
        final monday = DateTime(today.year, today.month, today.day - (today.weekday - 1) + offset * 7);
        final sunday = DateTime(monday.year, monday.month, monday.day + 6);
        final prefix = offset == 0 ? '本週 ' : offset == -1 ? '上週 ' : '';
        return UsagePeriod(monday, sunday, '$prefix${date(monday)}–${sunday.month}/${sunday.day}');
      case UsagePeriodUnit.month:
        final first = DateTime(today.year, today.month + offset, 1);
        final last = DateTime(first.year, first.month + 1, 0);
        return UsagePeriod(first, last, '${first.year} 年 ${first.month} 月');
      case UsagePeriodUnit.year:
        final year = today.year + offset;
        return UsagePeriod(DateTime(year, 1, 1), DateTime(year, 12, 31), '$year 年');
    }
  }
}

class UsageEntry {
  const UsageEntry(this.label, this.kind, this.count, this.seconds);

  final String label;

  /// `app` for Android apps, `feature` for 我在's own features, `call` for calls.
  final String kind;
  final int count;
  final int seconds;
}

class UsageReport {
  const UsageReport({
    required this.title,
    required this.entries,
    this.hidden = 0,
    this.sinceDay,
    this.usageAllowed = true,
  });

  final String title;
  final List<UsageEntry> entries;

  /// Entries left out to fit one relay message.
  final int hidden;
  final int? sinceDay;
  final bool usageAllowed;

  static const _maxBytes = 2300;

  /// Encodes a report for one relay message, keeping the longest-used entries.
  Map<String, Object?> toMessage() {
    // Calls come first so they are never left out; then the longest use.
    final sorted = [...entries]..sort((a, b) {
        final byKind = (b.kind == 'call' ? 1 : 0).compareTo(a.kind == 'call' ? 1 : 0);
        if (byKind != 0) return byKind;
        final byTime = b.seconds.compareTo(a.seconds);
        return byTime != 0 ? byTime : b.count.compareTo(a.count);
      });
    var kept = sorted.length;
    Map<String, Object?> message() => {
          'title': title,
          'rows': [
            for (final entry in sorted.take(kept))
              [entry.label, entry.kind, entry.count, entry.seconds],
          ],
          if (sorted.length - kept + hidden > 0) 'hidden': sorted.length - kept + hidden,
          if (sinceDay != null) 'since': sinceDay,
          if (!usageAllowed) 'usageAllowed': false,
        };
    while (kept > 0 && utf8.encode(jsonEncode(message())).length > _maxBytes) {
      kept--;
    }
    return message();
  }

  static UsageReport? fromMessage(Map<String, dynamic> message) {
    final title = message['title'];
    final rows = message['rows'];
    if (title is! String || title.length > 60 || rows is! List || rows.length > 200) return null;
    final entries = <UsageEntry>[];
    for (final row in rows) {
      if (row is! List || row.length != 4) return null;
      final [label, kind, count, seconds] = row;
      if (label is! String || label.isEmpty || label.runes.length > 64 ||
          (kind != 'app' && kind != 'feature' && kind != 'call') ||
          count is! int || count < 0 || seconds is! int || seconds < 0) {
        return null;
      }
      entries.add(UsageEntry(label, kind as String, count, seconds));
    }
    final hidden = message['hidden'];
    final since = message['since'];
    return UsageReport(
      title: title,
      entries: entries,
      hidden: hidden is int && hidden > 0 ? hidden : 0,
      sinceDay: since is int ? since : null,
      usageAllowed: message['usageAllowed'] != false,
    );
  }
}

String formatUsageDuration(int seconds) {
  if (seconds < 60) return seconds == 0 ? '0 分鐘' : '不到 1 分鐘';
  final minutes = seconds ~/ 60;
  final hours = minutes ~/ 60;
  if (hours == 0) return '$minutes 分鐘';
  final rest = minutes % 60;
  return rest == 0 ? '$hours 小時' : '$hours 小時 $rest 分鐘';
}

/// Family view of the companion's usage, one period at a time.
class FamilyUsageStatsPage extends StatefulWidget {
  const FamilyUsageStatsPage({
    super.key, required this.title, required this.load, this.companionVersion,
  });

  final String title;

  /// The companion's app version, known once it has answered.
  final ValueListenable<String?>? companionVersion;

  /// Asks the companion for one period; null when it cannot answer.
  final Future<UsageReport?> Function(UsagePeriodUnit unit, int offset) load;

  @override
  State<FamilyUsageStatsPage> createState() => _FamilyUsageStatsPageState();
}

class _FamilyUsageStatsPageState extends State<FamilyUsageStatsPage> {
  var _unit = UsagePeriodUnit.day;
  var _offset = 0;
  var _loading = true;
  UsageReport? _report;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _report = null;
    });
    UsageReport? report;
    try {
      report = await widget.load(_unit, _offset);
    } catch (_) {
      report = null;
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _loading = false;
      _report = report;
    });
  }

  void _select(UsagePeriodUnit unit) {
    if (unit == _unit) return;
    _unit = unit;
    _offset = 0;
    _load();
  }

  void _move(int delta) {
    final next = _offset + delta;
    if (next > 0) return;
    _offset = next;
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    final theme = Theme.of(context);
    final entries = report?.entries ?? const <UsageEntry>[];
    final calls = [for (final entry in entries) if (entry.kind == 'call') entry];
    final apps = [for (final entry in entries) if (entry.kind != 'call') entry]
      ..sort((a, b) => b.seconds.compareTo(a.seconds));
    final callCount = calls.fold<int>(0, (sum, entry) => sum + entry.count);
    final callSeconds = calls.fold<int>(0, (sum, entry) => sum + entry.seconds);
    final appSeconds = apps.fold<int>(0, (sum, entry) => sum + entry.seconds);
    final longest = apps.isEmpty ? 0 : apps.first.seconds;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (widget.companionVersion case final version?)
              ValueListenableBuilder<String?>(
                valueListenable: version,
                builder: (context, value, _) => Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    '陪伴端版本：${value ?? (_loading ? '讀取中…' : '未知')}',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
              ),
            SegmentedButton<UsagePeriodUnit>(
              segments: [
                for (final unit in UsagePeriodUnit.values)
                  ButtonSegment(value: unit, label: Text(unit.label, style: const TextStyle(fontSize: 18))),
              ],
              selected: {_unit},
              onSelectionChanged: (selection) => _select(selection.single),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                IconButton(
                  tooltip: '上一個${_unit.label}',
                  onPressed: _loading ? null : () => _move(-1),
                  icon: const Icon(Icons.chevron_left, size: 32),
                ),
                Expanded(
                  child: Text(
                    report?.title ?? UsagePeriod.of(_unit, _offset, DateTime.now()).title,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: '下一個${_unit.label}',
                  onPressed: _loading || _offset == 0 ? null : () => _move(1),
                  icon: const Icon(Icons.chevron_right, size: 32),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(32),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (report == null)
              const _Notice('暫時無法取得陪伴端的使用記錄。請確認陪伴端已連線，並已開啟「分享裝置使用狀態」。')
            else ...[
              Card(
                child: ListTile(
                  leading: const Icon(Icons.videocam, size: 32),
                  title: const Text('視訊通話', style: TextStyle(fontSize: 18)),
                  subtitle: Text('$callCount 次 · ${formatUsageDuration(callSeconds)}',
                      style: const TextStyle(fontSize: 16)),
                ),
              ),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.apps, size: 32),
                  title: const Text('使用應用', style: TextStyle(fontSize: 18)),
                  subtitle: Text('共 ${formatUsageDuration(appSeconds)}', style: const TextStyle(fontSize: 16)),
                ),
              ),
              if (!report.usageAllowed)
                const _Notice('陪伴端尚未開啟 Android 使用情況存取權，其他 App 的使用不會被記錄。'),
              if (apps.isEmpty)
                const _Notice('這段期間沒有應用使用記錄。')
              else
                for (final entry in apps)
                  _UsageRow(entry: entry, fraction: longest == 0 ? 0 : entry.seconds / longest),
              if (report.hidden > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('另有 ${report.hidden} 項使用時間較短的記錄未列出。', style: theme.textTheme.bodySmall),
                ),
              if (report.sinceDay case final since?)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Text(
                    '記錄自 ${since ~/ 10000}/${since ~/ 100 % 100}/${since % 100} 開始，最多保留一年。'
                    '不含遠端協助、家人設定與更新維護期間。',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _UsageRow extends StatelessWidget {
  const _UsageRow({required this.entry, required this.fraction});

  final UsageEntry entry;
  final double fraction;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: Text(entry.label, style: const TextStyle(fontSize: 18))),
                Text('${entry.count} 次 · ${formatUsageDuration(entry.seconds)}',
                    style: const TextStyle(fontSize: 16)),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(value: fraction.clamp(0.0, 1.0), minHeight: 8),
          ],
        ),
      );
}

class _Notice extends StatelessWidget {
  const _Notice(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(text, style: const TextStyle(fontSize: 16)),
      );
}
