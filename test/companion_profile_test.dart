import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_profile.dart';

void main() {
  test('profile round-trips and only shares filled fields when allowed', () {
    const profile = CompanionProfile(
      name: '王美玲', gender: ProfileGender.female,
      address: '台北市大安區和平東路一段 1 號', mobile: '0912-345-678',
      spouse: '王大明', spouseNickname: '老伴', interests: '園藝',
      contacts: [
        (name: '王小明', relation: '兒子', phone: '0911-111-111'),
        (name: '林醫師', relation: '', phone: ''),
      ],
      diet: '少鹽', health: '高血壓', medication: '早餐後一顆降血壓藥',
    );
    final restored = CompanionProfile.decode(profile.encode());
    expect(restored.forVoice, {
      'name': '王美玲', 'address': '台北市大安區和平東路一段 1 號', 'mobile': '0912-345-678',
      'spouse': '王大明', 'spouseNickname': '老伴', 'interests': '園藝',
      'diet': '少鹽', 'health': '高血壓', 'medication': '早餐後一顆降血壓藥',
      'gender': 'female',
      'contacts': [
        {'name': '王小明', 'relation': '兒子', 'phone': '0911-111-111'},
        {'name': '林醫師'},
      ],
    });
    expect(restored.summary, '王美玲・台北市大安區和平東路一段 1 號・0912-345-678・2 位聯絡人');
    expect(const CompanionProfile(phone: '0223456789').forVoice, {'phone': '0223456789'});
    expect(const CompanionProfile(name: '王美玲', shareWithVoice: false).forVoice, isNull);
    expect(const CompanionProfile().forVoice, isNull);
    expect(const CompanionProfile().summary, '尚未填寫');
  });

  test('invalid or damaged stored profiles fall back to empty', () {
    expect(CompanionProfile.decode(null).isEmpty, isTrue);
    expect(CompanionProfile.decode('not json').isEmpty, isTrue);
    expect(CompanionProfile.decode('{"phone":"call me"}').isEmpty, isTrue);
    expect(CompanionProfile.decode('{"contacts":"x"}').isEmpty, isTrue);
    expect(const CompanionProfile(mobile: '撥給我').problem, contains('手機'));
    expect(const CompanionProfile(name: '亂\n碼').problem, isNotNull);
    expect(const CompanionProfile(contacts: [(name: '', relation: '兒子', phone: '')]).problem,
        contains('姓名'));
    expect(CompanionProfile(health: '病' * 201).problem, contains('健康備註'));
    expect(const CompanionProfile(phone: '+886 2 2345-6789').problem, isNull);
  });

  testWidgets('profile page edits contacts and returns the saved profile', (tester) async {
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    CompanionProfile? saved;
    await tester.pumpWidget(MaterialApp(home: Builder(
      builder: (context) => TextButton(
        onPressed: () async => saved = await Navigator.push<CompanionProfile>(context,
            MaterialPageRoute(builder: (_) => const CompanionProfilePage(initial: CompanionProfile()))),
        child: const Text('open'),
      ),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '姓名'), '王美玲');
    await tester.tap(find.text('女'));
    await tester.enterText(find.widgetWithText(TextField, '手機'), '手機號碼');
    await tester.tap(find.text('新增聯絡人'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '姓名或稱呼'), '王小明');
    await tester.enterText(find.widgetWithText(TextField, '關係'), '兒子');
    await tester.tap(find.widgetWithText(FilledButton, '儲存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('手機只能包含'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '手機'), '0912-345-678');
    await tester.enterText(find.widgetWithText(TextField, '用藥備註'), '早餐後一顆');
    await tester.tap(find.widgetWithText(FilledButton, '儲存'));
    await tester.pumpAndSettle();
    expect(saved?.name, '王美玲');
    expect(saved?.gender, ProfileGender.female);
    expect(saved?.mobile, '0912-345-678');
    expect(saved?.medication, '早餐後一顆');
    expect(saved?.contacts, [(name: '王小明', relation: '兒子', phone: '')]);
    expect(saved?.shareWithVoice, isTrue);
  });

  testWidgets('leaving with unsaved changes asks first', (tester) async {
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Builder(
      builder: (context) => TextButton(
        onPressed: () => Navigator.push<CompanionProfile>(context,
            MaterialPageRoute(builder: (_) => const CompanionProfilePage(initial: CompanionProfile()))),
        child: const Text('open'),
      ),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '興趣'), '散步');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('要放棄這次的修改嗎？'), findsOneWidget);
    await tester.tap(find.text('繼續編輯'));
    await tester.pumpAndSettle();
    expect(find.text('個人資料'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('放棄'));
    await tester.pumpAndSettle();
    expect(find.text('open'), findsOneWidget);
  });
}
