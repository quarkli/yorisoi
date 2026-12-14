import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/app_access.dart';
import 'package:yorisoi/care_settings.dart';
import 'package:yorisoi/settings_unlock_dialog.dart';

class _TestPassword extends SettingsPassword {
  _TestPassword(this._verify, {this.wait = Duration.zero}) : super(const FlutterSecureStorage());

  final Future<bool> Function(String) _verify;
  final Duration wait;

  @override
  Future<Duration> retryDelay() async => wait;

  @override
  Future<PinCheck> check(String password) async => wait > Duration.zero
      ? PinCheck.retryLater
      : await _verify(password) ? PinCheck.verified : PinCheck.incorrect;

  @override
  Future<bool> verify(String password) async => await check(password) == PinCheck.verified;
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
    await tester.pumpAndSettle();
    expect(unlocks, 1);
  });

  testWidgets('the fingerprint button can reopen biometrics from the app PIN page', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final firstPrompt = Completer<bool>();
    final secondPrompt = Completer<bool>();
    var prompts = 0;
    var unlocks = 0;

    await tester.pumpWidget(MaterialApp(home: AppPasswordPage(
      password: _TestPassword((_) async => false),
      create: false,
      onVerified: () => unlocks++,
      onBiometric: () => ++prompts == 1 ? firstPrompt.future : secondPrompt.future,
    )));
    firstPrompt.complete(false);
    await tester.pumpAndSettle();
    expect(field, findsOneWidget);
    final fingerprint = find.byTooltip('使用指紋驗證');
    expect(fingerprint, findsOneWidget);
    expect(tester.getCenter(fingerprint).dy,
        greaterThan(tester.getBottomLeft(find.byType(Scaffold)).dy - 160));

    final buttonPosition = tester.getCenter(fingerprint);
    tester.view.viewInsets = const FakeViewPadding(bottom: 540);
    addTearDown(tester.view.resetViewInsets);
    await tester.pump();
    expect(tester.getCenter(fingerprint), buttonPosition);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();

    await tester.tap(fingerprint);
    await tester.pump();
    expect(prompts, 2);
    expect(field, findsNothing);
    expect(unlocks, 0);

    secondPrompt.complete(true);
    await tester.pump();
    expect(unlocks, 1);
  });

  testWidgets('a wrong password closes the dialog with an error result', (tester) async {
    SettingsUnlockResult? result;
    await openDialog(tester, _TestPassword((_) async => false), (value) => result = value);
    await tester.enterText(field, '000000');
    await tester.pumpAndSettle();

    expect(dialog, findsNothing);
    expect(result, SettingsUnlockResult.incorrect);
  });

  testWidgets('a PIN entered during the cooldown asks to wait instead of reporting it wrong',
      (tester) async {
    SettingsUnlockResult? result;
    var attempts = 0;
    await openDialog(tester, _TestPassword((_) async {
      attempts++;
      return true;
    }, wait: const Duration(milliseconds: 2100)), (value) => result = value);
    await tester.enterText(field, '123456');
    await tester.pumpAndSettle();

    expect(dialog, findsOneWidget);
    expect(result, isNull);
    expect(attempts, 0);
    expect(find.text('剛才的 PIN 不正確，請等 3 秒後再輸入。'), findsOneWidget);
  });

  testWidgets('a verified password returns an unlocked result', (tester) async {
    SettingsUnlockResult? result;
    await openDialog(tester, _TestPassword((_) async => true), (value) => result = value);
    await tester.enterText(field, '123456');
    await tester.pumpAndSettle();

    expect(dialog, findsNothing);
    expect(result, SettingsUnlockResult.unlocked);
  });

  testWidgets('fewer than six digits do not verify the PIN', (tester) async {
    var attempts = 0;
    await openDialog(tester, _TestPassword((_) async {
      attempts++;
      return true;
    }), (_) {});
    await tester.enterText(field, '12345');
    await tester.pump();
    expect(attempts, 0);
    expect(dialog, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('input resets the five-second idle timer', (tester) async {
    await openDialog(tester, _TestPassword((_) async => false), (_) {});
    await tester.pump(const Duration(seconds: 4));
    await tester.enterText(field, '1234');
    await tester.pump(const Duration(seconds: 4));
    expect(dialog, findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(dialog, findsNothing);
  });

  testWidgets('the settings unlock dialog only offers PIN input', (tester) async {
    await openDialog(tester, _TestPassword((_) async => false), (_) {});
    expect(field, findsOneWidget);
    final pinField = tester.widget<TextField>(field);
    expect(pinField.keyboardType, TextInputType.number);
    expect(pinField.focusNode?.hasFocus, isTrue);
    expect(tester.testTextInput.isVisible, isTrue);
    expect(find.descendant(of: dialog, matching: find.byType(TextButton)), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('settings opens the shared full-screen unlock and supports fingerprint retry', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final fallback = Completer<bool>();
    final retry = Completer<bool>();
    final results = <bool?>[];
    var prompts = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: Builder(builder: (context) => TextButton(
        onPressed: () async => results.add(await Navigator.of(context).push<bool>(
          MaterialPageRoute(builder: (_) => AppPasswordPage.forSettings(
            password: _TestPassword((_) async => false),
            onBiometric: () => ++prompts == 1 ? fallback.future : retry.future,
          )),
        )),
        child: const Text('設定'),
      )),
    )));
    await tester.tap(find.text('設定'));
    await tester.pump();
    fallback.complete(false);
    await tester.pumpAndSettle();

    expect(find.byType(AppPasswordPage), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('解鎖設定'), findsOneWidget);
    final fingerprint = find.byTooltip('使用指紋驗證');
    final position = tester.getCenter(fingerprint);
    tester.view.viewInsets = const FakeViewPadding(bottom: 540);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    expect(tester.getCenter(fingerprint), position);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();

    await tester.tap(fingerprint);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(seconds: 6));
    expect(prompts, 2);
    expect(results, isEmpty);
    retry.complete(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(results, [true]);
  });

  testWidgets('tapping outside the PIN fields dismisses the dialog', (tester) async {
    final results = <SettingsUnlockResult?>[];
    await openDialog(tester, _TestPassword((_) async => false), results.add);
    await tester.enterText(field, '123');
    await tester.tap(find.text('解鎖設定'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(results, [null]);
  });

  testWidgets('losing app focus closes the dialog during verification', (tester) async {
    final check = Completer<bool>();
    final results = <SettingsUnlockResult?>[];
    await openDialog(tester, _TestPassword((_) => check.future), results.add);
    await tester.enterText(field, '123456');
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
