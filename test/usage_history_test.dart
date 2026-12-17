import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/usage_history.dart';

void main() {
  test('periods follow the companion calendar with Monday weeks', () {
    final now = DateTime(2026, 12, 14, 9); // Monday
    final day = UsagePeriod.of(UsagePeriodUnit.day, -1, now);
    expect((day.fromDay, day.toDay), (20261213, 20261213));
    expect(day.title, startsWith('昨天'));
    final week = UsagePeriod.of(UsagePeriodUnit.week, 0, DateTime(2026, 12, 20));
    expect((week.fromDay, week.toDay), (20261214, 20261220));
    final lastWeek = UsagePeriod.of(UsagePeriodUnit.week, -1, now);
    expect((lastWeek.fromDay, lastWeek.toDay), (20261207, 20261213));
    final month = UsagePeriod.of(UsagePeriodUnit.month, -10, now);
    expect((month.fromDay, month.toDay), (20260201, 20260228));
    final year = UsagePeriod.of(UsagePeriodUnit.year, -1, now);
    expect((year.fromDay, year.toDay, year.title), (20250101, 20251231, '2025 年'));
  });

  test('a report fits one relay message and keeps the longest use', () {
    final report = UsageReport(title: '2026 年', entries: [
      for (var i = 0; i < 80; i++) UsageEntry('應用名稱很長的第 $i 個應用程式', 'app', i, i * 60),
      const UsageEntry('視訊通話', 'call', 3, 1800),
    ]);
    final message = report.toMessage();
    expect(utf8.encode(jsonEncode(message)).length, lessThanOrEqualTo(2300));
    final decoded = UsageReport.fromMessage(jsonDecode(jsonEncode(message)) as Map<String, dynamic>)!;
    expect(decoded.entries.first.label, '視訊通話');
    expect(decoded.entries[1].seconds, 79 * 60);
    expect(decoded.hidden, 81 - decoded.entries.length);
    expect(decoded.hidden, greaterThan(0));
  });

  test('malformed reports are rejected', () {
    expect(UsageReport.fromMessage({'title': 't', 'rows': [['a', 'other', 1, 1]]}), isNull);
    expect(UsageReport.fromMessage({'title': 't', 'rows': [['a', 'app', -1, 1]]}), isNull);
    expect(UsageReport.fromMessage({'title': 't', 'rows': 'x'}), isNull);
  });

  test('durations read naturally', () {
    expect(formatUsageDuration(0), '0 分鐘');
    expect(formatUsageDuration(30), '不到 1 分鐘');
    expect(formatUsageDuration(45 * 60), '45 分鐘');
    expect(formatUsageDuration(2 * 3600 + 5 * 60), '2 小時 5 分鐘');
  });

  testWidgets('the family page shows calls and apps and switches periods', (tester) async {
    final requests = <(UsagePeriodUnit, int)>[];
    await tester.pumpWidget(MaterialApp(home: FamilyUsageStatsPage(
      title: '媽媽的使用記錄',
      load: (unit, offset) async {
        requests.add((unit, offset));
        return const UsageReport(title: '今天', sinceDay: 20261201, entries: [
          UsageEntry('YouTube', 'app', 4, 3600),
          UsageEntry('照片拼圖', 'feature', 2, 600),
          UsageEntry('視訊通話', 'call', 2, 900),
        ]);
      },
    )));
    await tester.pumpAndSettle();
    expect(find.text('YouTube'), findsOneWidget);
    expect(find.text('4 次 · 1 小時'), findsOneWidget);
    expect(find.text('2 次 · 15 分鐘'), findsOneWidget);
    expect(find.textContaining('記錄自 2026/12/1'), findsOneWidget);
    await tester.tap(find.text('週'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(requests, [(UsagePeriodUnit.day, 0), (UsagePeriodUnit.week, 0), (UsagePeriodUnit.week, -1)]);
  });

  testWidgets('the family page shows the companion version once it answers', (tester) async {
    final version = ValueNotifier<String?>(null);
    await tester.pumpWidget(MaterialApp(home: FamilyUsageStatsPage(
      title: '媽媽的使用記錄',
      companionVersion: version,
      load: (unit, offset) async {
        version.value = '0.9.4（129）';
        return const UsageReport(title: '今天', entries: []);
      },
    )));
    await tester.pumpAndSettle();
    expect(find.text('陪伴端版本：0.9.4（129）'), findsOneWidget);
  });
}
