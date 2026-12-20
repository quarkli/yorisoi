import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/pairing_page.dart';

void main() {
  Future<void> pumpCard(WidgetTester tester, Widget battery, {String subtitle = '已連接底座'}) =>
      tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Card(
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              leading: const Icon(Icons.tablet_android, size: 36),
              title: const Text('李爺爺', style: TextStyle(fontSize: 24)),
              subtitle: Text(subtitle, style: const TextStyle(fontSize: 18)),
              trailing: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.bar_chart, size: 32),
                  battery,
                ]),
              ),
            ),
          ),
        ),
      ));

  testWidgets('battery sits under the icon at the same width', (tester) async {
    await pumpCard(tester, const CompanionBatteryLevel(percent: 85, powered: true, width: 32));
    expect(tester.takeException(), isNull);
    expect(find.text('85%'), findsOneWidget);
    expect(find.byIcon(Icons.bolt), findsOneWidget);
    // Same width as the icon, whatever scale the tile gives them.
    expect(tester.getSize(find.byType(CompanionBatteryLevel)).width,
        tester.getSize(find.byIcon(Icons.bar_chart)).width);
  });

  testWidgets('a low battery off power shows no bolt', (tester) async {
    await pumpCard(tester, const CompanionBatteryLevel(percent: 100, powered: false, width: 32),
        subtitle: '未連接底座 · 待機');
    expect(tester.takeException(), isNull);
    expect(find.byIcon(Icons.bolt), findsNothing);
    await pumpCard(tester, const CompanionBatteryLevel(percent: 12, powered: false, width: 32));
    expect(tester.takeException(), isNull);
    expect(find.text('12%'), findsOneWidget);
  });
}
