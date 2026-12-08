import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_portal.dart';
import 'package:yorisoi/companion_slideshow.dart';

void main() {
  const photos = (packageName: 'com.example.photos', label: '相簿', icon: null);

  test('slideshow schedule handles daytime, midnight, and all-day settings', () {
    const daytime = SlideshowSettings();
    final overnight = daytime.copyWith(start: daytime.end, end: daytime.start);
    final allDay = daytime.copyWith(end: daytime.start);
    DateTime at(int hour, [int minute = 0]) => DateTime(2026, 12, 8, hour, minute);

    expect(daytime.includes(at(8, 59)), isFalse);
    expect(daytime.includes(at(9)), isTrue);
    expect(daytime.includes(at(22)), isFalse);
    expect(overnight.includes(at(22)), isTrue);
    expect(overnight.includes(at(0)), isTrue);
    expect(overnight.includes(at(9)), isFalse);
    expect(allDay.includes(at(0)), isTrue);
    expect(allDay.includes(at(23, 59)), isTrue);
  });

  testWidgets('portal shows readiness and opens the selected shortcut', (tester) async {
    PortalApp? opened;
    Future<void> showPortal({required bool online, required bool paired}) {
      return tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: CompanionPortal(
            online: online,
            paired: paired,
            apps: const [photos],
            onLaunch: (app) => opened = app,
          ),
        ),
      ));
    }

    await showPortal(online: false, paired: false);
    expect(find.text('正在連線'), findsOneWidget);
    await showPortal(online: true, paired: false);
    expect(find.text('等待首次配對'), findsOneWidget);
    await showPortal(online: true, paired: true);
    expect(find.text('待接聽'), findsOneWidget);

    await tester.tap(find.text('相簿'));
    expect(opened, photos);
  });

  testWidgets('picker saves checked apps by package name', (tester) async {
    const clock = (packageName: 'com.example.clock', label: '時鐘', icon: null);
    List<String>? saved;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              saved = await showDialog<List<String>>(
                context: context,
                builder: (_) => const PortalAppPicker(
                  apps: [photos, clock],
                  selected: ['com.example.photos'],
                ),
              );
            },
            child: const Text('選擇'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('選擇'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('相簿'));
    await tester.tap(find.text('時鐘'));
    await tester.tap(find.text('儲存'));
    await tester.pumpAndSettle();
    expect(saved, [clock.packageName]);
  });
}
