import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_profile.dart';

void main() {
  test('profile round-trips and only shares filled fields when allowed', () {
    const profile = CompanionProfile(
      name: '王美玲', gender: ProfileGender.female,
      address: '台北市大安區和平東路一段 1 號', phone: '02-2345-6789',
    );
    final restored = CompanionProfile.decode(profile.encode());
    expect(restored.forVoice, {
      'name': '王美玲', 'gender': 'female',
      'address': '台北市大安區和平東路一段 1 號', 'phone': '02-2345-6789',
    });
    expect(const CompanionProfile(phone: '0912345678').forVoice, {'phone': '0912345678'});
    expect(const CompanionProfile(name: '王美玲', shareWithVoice: false).forVoice, isNull);
    expect(const CompanionProfile().forVoice, isNull);
    expect(const CompanionProfile().summary, '尚未填寫');
  });

  test('invalid or damaged stored profiles fall back to empty', () {
    expect(CompanionProfile.decode(null).isEmpty, isTrue);
    expect(CompanionProfile.decode('not json').isEmpty, isTrue);
    expect(CompanionProfile.decode('{"phone":"call me"}').isEmpty, isTrue);
    expect(CompanionProfile.problem(name: '王', address: '', phone: '撥給我'), isNotNull);
    expect(CompanionProfile.problem(name: '亂\n碼', address: '', phone: ''), isNotNull);
    expect(CompanionProfile.problem(name: '王', address: '台北', phone: '+886 2 2345-6789'), isNull);
  });

  testWidgets('profile dialog returns the edited profile', (tester) async {
    CompanionProfile? saved;
    await tester.pumpWidget(MaterialApp(home: Builder(
      builder: (context) => TextButton(
        onPressed: () async => saved = await showDialog<CompanionProfile>(
          context: context,
          builder: (_) => const CompanionProfileDialog(initial: CompanionProfile()),
        ),
        child: const Text('open'),
      ),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '姓名'), '王美玲');
    await tester.tap(find.text('女'));
    await tester.enterText(find.widgetWithText(TextField, '電話'), '電話號碼');
    await tester.tap(find.text('儲存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('電話只能包含'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '電話'), '0912-345-678');
    await tester.tap(find.text('儲存'));
    await tester.pumpAndSettle();
    expect(saved?.name, '王美玲');
    expect(saved?.gender, ProfileGender.female);
    expect(saved?.phone, '0912-345-678');
    expect(saved?.shareWithVoice, isTrue);
  });
}
