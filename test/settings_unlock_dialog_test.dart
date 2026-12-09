import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/app_access.dart';
import 'package:yorisoi/care_settings.dart';
import 'package:yorisoi/settings_unlock_dialog.dart';

class _TestPassword extends SettingsPassword {
  _TestPassword(this.check) : super(const FlutterSecureStorage());

  final Future<bool> Function(String) check;

  @override
  Future<bool> verify(String password) => check(password);
}

void main() {
  final field = find.byType(TextField);
  final dialog = find.byType(SettingsUnlockDialog);

  Future<void> openDialog(
    WidgetTester tester,
    SettingsPassword password,
    ValueChanged<SettingsUnlockResult?> onResult,
  ) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async => onResult(await showDialog<SettingsUnlockResult>(
              context: context,
              builder: (_) => SettingsUnlockDialog(password: password, create: false),
            )),
            child: const Text('設定'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('設定'));
    await tester.pumpAndSettle();
    expect(dialog, findsOneWidget);
  }

  Future<void> swipeToUnlock(WidgetTester tester, {bool complete = true}) async {
    final thumb = tester.getRect(find.byKey(const ValueKey('settings-unlock-handle')));
    await tester.dragFrom(
      thumb.center,
      Offset(thumb.width * (complete ? 2 : .35), 0),
    );
    await tester.pump();
  }

  testWidgets('app unlock starts biometrics before showing a password', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final biometric = Completer<bool>();
    var prompts = 0;
    var unlocks = 0;

    await tester.pumpWidget(MaterialApp(home: AppPasswordPage(
      password: _TestPassword((_) async => false),
      create: false,
      onVerified: () => unlocks++,
      onBiometric: () {
        prompts++;
        return biometric.future;
      },
    )));
    await tester.pump();
    expect(prompts, 1);
    expect(field, findsNothing);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    biometric.complete(true);
    await tester.pump();
    expect(unlocks, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 50));
    expect(prompts, 1);
    expect(unlocks, 1);
    expect(field, findsNothing);
  });

  testWidgets('cancelling biometrics reveals the app password fallback', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final biometric = Completer<bool>();
    var unlocks = 0;
    await tester.pumpWidget(MaterialApp(home: AppPasswordPage(
      password: _TestPassword((password) async => password == '123456'),
      create: false,
      onVerified: () => unlocks++,
      onBiometric: () => biometric.future,
    )));
    expect(field, findsNothing);

    biometric.complete(false);
    await tester.pumpAndSettle();
    expect(unlocks, 0);
    await tester.enterText(field, '123456');
    await tester.tap(find.text('驗證'));
    await tester.pumpAndSettle();
    expect(unlocks, 1);
  });

  testWidgets('a wrong password closes the dialog with an error result', (tester) async {
    SettingsUnlockResult? result;
    await openDialog(tester, _TestPassword((_) async => false), (value) => result = value);
    await tester.enterText(field, 'wrong-password');
    await swipeToUnlock(tester);
    await tester.pumpAndSettle();

    expect(dialog, findsNothing);
    expect(result, SettingsUnlockResult.incorrect);
  });

  testWidgets('a verified password returns an unlocked result', (tester) async {
    SettingsUnlockResult? result;
    await openDialog(tester, _TestPassword((_) async => true), (value) => result = value);
    await tester.enterText(field, 'valid-password');
    await swipeToUnlock(tester);
    await tester.pumpAndSettle();

    expect(dialog, findsNothing);
    expect(result, SettingsUnlockResult.unlocked);
  });

  testWidgets('a partial slide does not verify the password', (tester) async {
    var attempts = 0;
    await openDialog(tester, _TestPassword((_) async {
      attempts++;
      return true;
    }), (_) {});
    await tester.enterText(field, 'valid-password');
    await swipeToUnlock(tester, complete: false);
    expect(attempts, 0);
    expect(dialog, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('input resets the five-second idle timer', (tester) async {
    await openDialog(tester, _TestPassword((_) async => false), (_) {});
    await tester.pump(const Duration(seconds: 4));
    await tester.enterText(field, 'still typing');
    await tester.pump(const Duration(seconds: 4));
    expect(dialog, findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(dialog, findsNothing);
  });

  testWidgets('losing app focus closes the dialog during verification', (tester) async {
    final check = Completer<bool>();
    final results = <SettingsUnlockResult?>[];
    await openDialog(tester, _TestPassword((_) => check.future), results.add);
    await tester.enterText(field, 'valid-password');
    await swipeToUnlock(tester);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    check.complete(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(dialog, findsNothing);
    expect(results, [null]);
  });
}
