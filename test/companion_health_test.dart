import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_health.dart';
import 'package:yorisoi/mailbox.dart';

void main() {
  testWidgets('the health card says when the last report is old', (tester) async {
    final health = CompanionHealth.fromMap({'version': '0.9.57', 'wifiNow': 'disconnected'});
    final now = DateTime(2027, 1, 2, 12);
    Future<void> show(DateTime at) => tester.pumpWidget(MaterialApp(home: Scaffold(
        body: CompanionHealthCard(health: health, receivedAt: at, now: now))));
    await show(now.subtract(const Duration(seconds: 20)));
    expect(find.textContaining('沒有回報'), findsNothing);
    expect(find.text('Wi‑Fi 未連線'), findsOneWidget);
    await show(now.subtract(const Duration(minutes: 5)));
    expect(find.textContaining('沒有回報'), findsOneWidget);
    expect(find.text('Wi‑Fi 未連線'), findsNothing);
  });

  test('health from the companion keeps only sane values', () {
    final health = CompanionHealth.fromMap({
      'version': '0.9.42（205）',
      'bootAt': 1766700000000,
      'outages': 3,
      'outageMinutes': 70,
      'longestMinutes': 42,
      'wifiNow': 'no_internet',
      'dailyRestart': false,
      'warnings': ['home', 'not-a-check', 7, 'battery'],
      'lastOutageAt': -5,
    });
    expect(health.version, '0.9.42（205）');
    expect(health.outages, 3);
    expect(health.wifiNow, 'no_internet');
    expect(health.dailyRestart, isFalse);
    expect(health.wifiKeeper, isTrue);
    expect(health.lastOutageAt, 0);
    expect(health.warnings, ['home', 'battery']);
    expect(CompanionHealth.fromMap({'wifiNow': 'weird'}).wifiNow, 'ok');
    expect(CompanionHealth.fromMap(health.toMap()).toMap(), health.toMap());
  });

  test('times and lengths read naturally', () {
    final now = DateTime(2026, 12, 26, 20, 0);
    expect(describeWhen(DateTime(2026, 12, 26, 4, 41).millisecondsSinceEpoch, now), '今天 04:41');
    expect(describeWhen(DateTime(2026, 12, 25, 23, 5).millisecondsSinceEpoch, now), '昨天 23:05');
    expect(describeWhen(DateTime(2026, 12, 22, 9, 0).millisecondsSinceEpoch, now), '4 天前 09:00');
    expect(describeWhen(0, now), '—');
    expect(describeMinutes(42), '42 分鐘');
    expect(describeMinutes(120), '2 小時');
    expect(describeMinutes(70), '1 小時 10 分鐘');
  });

  testWidgets('family sees outages, restarts and unfinished settings', (tester) async {
    final now = DateTime(2026, 12, 26, 20, 0);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: CompanionHealthCard(
            now: now,
            receivedAt: now,
            health: CompanionHealth(
              version: '0.9.42（205）',
              bootAt: DateTime(2026, 12, 26, 4, 41).millisecondsSinceEpoch,
              nightlyAt: DateTime(2026, 12, 26, 4, 41).millisecondsSinceEpoch,
              outages: 4,
              outageMinutes: 71,
              longestMinutes: 42,
              lastOutageAt: DateTime(2026, 12, 26, 19, 51).millisecondsSinceEpoch,
              warnings: const ['battery'],
            ),
          ),
        ),
      ),
    ));
    expect(find.text('0.9.42（205）'), findsOneWidget);
    expect(find.text('上次 今天 04:41'), findsOneWidget);
    expect(find.text('4 次，共 1 小時 11 分鐘，最長 42 分鐘'), findsOneWidget);
    expect(find.text('今天 19:51'), findsOneWidget);
    expect(find.text('電池最佳化豁免'), findsOneWidget);
  });

  testWidgets('a locked tablet says it will not restart', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: CompanionHealthCard(health: CompanionHealth(restartLocked: true), receivedAt: null),
      ),
    ));
    expect(find.text('平板設有螢幕鎖定密碼，不會自動重開機'), findsOneWidget);
    expect(find.text('沒有斷線'), findsOneWidget);
  });

  testWidgets('the check card lists what is missing and fixes it on tap', (tester) async {
    var fixed = '';
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SystemCheckCard(items: [
          const SystemCheckItem('permissions', ok: true),
          SystemCheckItem('home', ok: false, onFix: () => fixed = 'home'),
          SystemCheckItem('battery', ok: false, onFix: () => fixed = 'battery'),
        ]),
      ),
    ));
    expect(find.text('系統檢查：2 項需要處理'), findsOneWidget);
    expect(find.text('相機與麥克風權限'), findsNothing);
    await tester.tap(find.text('電池最佳化豁免'));
    expect(fixed, 'battery');

    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SystemCheckCard(items: [SystemCheckItem('home', ok: true)])),
    ));
    expect(find.text('系統檢查：全部正常'), findsOneWidget);
  });

  testWidgets('settings tabs select by tap', (tester) async {
    var selected = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => SettingsTabs(
            labels: const ['首頁', '語音', '進階'],
            selected: selected,
            onSelected: (index) => setState(() => selected = index),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('進階'));
    await tester.pump();
    expect(selected, 2);
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '進階')).selected, isTrue);
  });

  test('a full status with upkeep still fits the relay limit', () {
    final health = CompanionHealth(
      version: '0.9.45（211）', bootAt: 1766700000000, nightlyAt: 1766700000000, outages: 200,
      outageMinutes: 10080, longestMinutes: 10080, lastOutageAt: 1766700000000, wifiNow: 'no_internet',
      restartLocked: true, warnings: systemCheckLabels.keys.toList(),
    ).toMap();
    final status = {
      'docked': false, 'interactive': true, 'moving': true, 'usageAllowed': true,
      'app': '長' * 64, 'otherApp': true, 'builtIn': true, 'battery': 100, 'powered': true,
      'sharing': true, 'callBusy': false, 'health': health,
    };
    expect(fitsDeviceStatus(status), isTrue);
    expect(fitsDeviceStatus({...status, 'app': '長' * 600}), isFalse);
  });
}
