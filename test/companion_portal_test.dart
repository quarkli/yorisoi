import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_portal.dart';

void main() {
  const photos = (packageName: 'com.example.photos', label: '相簿');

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
    const clock = (packageName: 'com.example.clock', label: '時鐘');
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
