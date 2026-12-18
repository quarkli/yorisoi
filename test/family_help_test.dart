import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/family_help.dart';
import 'package:yorisoi/family_help_inbox.dart';
import 'package:yorisoi/realtime_responses.dart';
import 'package:yorisoi/realtime_voice_panel.dart';
import 'package:yorisoi/voice_assistant.dart';
import 'package:yorisoi/voice_inactivity.dart';
import 'package:yorisoi/voice_orb.dart';

void main() {
  testWidgets('family draft sends after the readback and pauses for any correction', (tester) async {
    var sends = 0;
    final review = FamilyMessageReview(() => sends++);
    await tester.pump(const Duration(seconds: 6));
    expect(sends, 0);

    review.heardDraft();
    await tester.pump(const Duration(seconds: 4));
    review.pause();
    await tester.pump(const Duration(seconds: 10));
    expect(sends, 0);

    review.heardDraft();
    await tester.pump(const Duration(seconds: 5));
    expect(sends, 1);
    await tester.pump(const Duration(seconds: 10));
    expect(sends, 1);
  });

  testWidgets('the realtime assistant shows the preparation icon while waiting for service', (tester) async {
    await tester.pumpWidget(MaterialApp(home: RealtimeVoicePanel(
      mode: VoiceAssistantMode.help,
      relay: null,
      nickname: '',
      onExit: () {},
      onFamilyHelp: null,
    )));
    expect(find.text('服務準備中'), findsOneWidget);
    expect(tester.widget<VoiceOrb>(find.byType(VoiceOrb)).motion, VoiceOrbMotion.preparing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('inactivity waits one minute and ten seconds after the reminder', (tester) async {
    var warnings = 0;
    var exits = 0;
    final timer = VoiceInactivity(onWarning: () => warnings++, onExit: () => exits++);
    timer.listen();
    await tester.pump(const Duration(seconds: 59));
    expect(warnings, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(warnings, 1);
    timer.warningStarted();
    await tester.pump(const Duration(seconds: 4));
    timer.warningFinished();
    await tester.pump(const Duration(seconds: 9));
    expect(exits, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(exits, 1);
    timer.activity();
  });

  testWidgets('speech during the grace period cancels exit and starts a new idle period', (tester) async {
    var warnings = 0;
    var exits = 0;
    final timer = VoiceInactivity(onWarning: () => warnings++, onExit: () => exits++);
    timer.listen();
    await tester.pump(const Duration(minutes: 1));
    await tester.pump(const Duration(seconds: 9));
    timer.activity();
    timer.listen();
    await tester.pump(const Duration(seconds: 59));
    expect(warnings, 1);
    expect(exits, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(warnings, 2);
    timer.activity();
  });

  test('a manual prompt retries after a conflicting response finishes', () async {
    final sent = <Map<String, Object?>>[];
    final responses = RealtimeResponses((event) async => sent.add(event));
    final requested = responses.request({'metadata': {'family_help_confirmation': '1'}});
    final originalId = sent.single['event_id'];
    responses.created({'id': 'auto'});
    responses.reject(originalId, conflict: true);
    await Future<void>.delayed(Duration.zero);
    expect(sent, hasLength(1));
    responses.done({'id': 'different'});
    expect(sent, hasLength(1));
    responses.done({'id': 'auto'});
    await Future<void>.delayed(Duration.zero);
    expect(sent, hasLength(2));
    final metadata = (sent.last['response'] as Map)['metadata'] as Map;
    expect(metadata['family_help_confirmation'], '1');
    expect(metadata['yorisoi_request'], isNot(originalId));
    responses.created({'id': 'manual', 'metadata': metadata});
    expect(await requested, isTrue);
    responses.close();
  });

  test('an unrelated error does not stop a manual prompt or the next turn', () async {
    final sent = <Map<String, Object?>>[];
    final responses = RealtimeResponses((event) async => sent.add(event));
    final first = responses.request({});
    responses.reject('unrelated', conflict: false);
    final metadata = (sent.single['response'] as Map)['metadata'];
    responses.created({'id': 'first', 'metadata': metadata});
    expect(await first, isTrue);
    final next = responses.request({});
    expect(sent, hasLength(1));
    responses.close();
    expect(await next, isFalse);
    expect(sent, hasLength(1));
  });

  test('only an explicit spoken instruction approves sending', () {
    expect(VoiceHelpConsent.fromTranscript('請送出。'), VoiceHelpConsent.send);
    expect(VoiceHelpConsent.fromTranscript('请发送。'), VoiceHelpConsent.send);
    expect(VoiceHelpConsent.fromTranscript('好，幫我發送給家人。'), VoiceHelpConsent.send);
    expect(VoiceHelpConsent.fromTranscript('好，確認發送。'), VoiceHelpConsent.send);
    expect(VoiceHelpConsent.fromTranscript('請發送嗎？'), VoiceHelpConsent.unclear);
    expect(VoiceHelpConsent.fromTranscript('取消。'), VoiceHelpConsent.cancel);
    expect(VoiceHelpConsent.fromTranscript('不要送出。'), VoiceHelpConsent.cancel);
    expect(VoiceHelpConsent.fromTranscript('你說要我說送出嗎？'), VoiceHelpConsent.unclear);
    expect(VoiceHelpConsent.fromTranscript('好'), VoiceHelpConsent.unclear);
    expect(FamilyHelpMessage.summary('請回撥\n下一行'), isNull);
  });

  test('concurrent inbox operations preserve both messages and deletion markers', () async {
    String? disk;
    final storage = FamilyHelpStorage((_) async => disk, (_, value) async {
      disk = value;
    });
    await Future.wait([
      storage.change('inbox', (entries) => entries['first'] = {'deleted': true}),
      storage.change('inbox', (entries) => entries['second'] = {'unread': true}),
    ]);
    expect(jsonDecode(disk!), {
      'first': {'deleted': true},
      'second': {'unread': true},
    });
  });

  test('a deleted record can suppress duplicates after its text is removed', () {
    const id = 'abcdefghijklmnopqrstuv';
    const now = 1780000000000;
    final removed = FamilyHelpMessage.decode(id, {'sentAt': now, 'deleted': true}, now);
    expect(removed?.deleted, isTrue);
    expect(removed?.text, isEmpty);
    expect(FamilyHelpMessage.decode(id, {'sentAt': now}, now), isNull);
  });

  test('SOS classification survives storage, and older records stay ordinary', () {
    const id = 'abcdefghijklmnopqrstuv';
    const now = 1780000000000;
    final sos = FamilyHelpMessage(id, '我摔倒了，無法站起來。', now, emergency: true);
    expect(FamilyHelpMessage.decode(id, sos.toJson(), now)?.emergency, isTrue);
    expect(FamilyHelpMessage.decode(id, {'text': '請回撥', 'sentAt': now}, now)?.emergency, isFalse);
  });

  testWidgets('swiping a record shows confirmation and cancellation keeps it', (tester) async {
    final messages = [FamilyHelpMessage('one', '請打給我', 1780000000000)];
    var called = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: FamilyHelpInbox(
      messages: messages,
      onRead: (_) {},
      onDelete: (_) async {
        called = true;
        return true;
      },
    ))));
    await tester.drag(find.text('請打給我'), const Offset(-550, 0));
    await tester.pumpAndSettle();
    expect(find.text('刪除這則求助紀錄？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(called, isFalse);
    expect(find.text('請打給我'), findsOneWidget);
  });

  testWidgets('long press selects records and bulk deletion requires confirmation', (tester) async {
    final messages = [
      FamilyHelpMessage('one', '請打給我', 1780000000000),
      FamilyHelpMessage('two', '請幫我買菜', 1780000000000),
    ];
    final deleted = <String>{};
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: FamilyHelpInbox(
      messages: messages,
      onRead: (_) {},
      onDelete: (ids) async {
        deleted.addAll(ids);
        return true;
      },
    ))));
    await tester.longPress(find.text('請打給我'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全選'));
    await tester.pumpAndSettle();
    expect(find.text('取消全選'), findsOneWidget);
    await tester.tap(find.byTooltip('刪除選取紀錄'));
    await tester.pumpAndSettle();
    expect(deleted, isEmpty);
    await tester.tap(find.text('刪除'));
    await tester.pumpAndSettle();
    expect(deleted, {'one', 'two'});
  });

  testWidgets('a message opens on its own page; swipe for the next, delete from the bar', (tester) async {
    final messages = [
      FamilyHelpMessage('one', '請打給我', 1780000000000, unread: true),
      FamilyHelpMessage('two', '語音對話紀錄：想買菜', 1780000000000, conversation: '我：想買菜'),
    ];
    final read = <String>[];
    final deleted = <String>{};
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: FamilyHelpInbox(
      messages: messages,
      onRead: read.add,
      onDelete: (ids) async {
        deleted.addAll(ids);
        return true;
      },
    ))));
    expect(find.byTooltip('視訊回撥'), findsNothing);
    await tester.tap(find.text('請打給我'));
    await tester.pumpAndSettle();
    expect(read, ['one']);
    expect(find.text('第 1 / 2 則・左右滑動看上下一則'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(read, ['one', 'two']);
    expect(find.text('我：想買菜'), findsOneWidget);
    await tester.tap(find.byTooltip('刪除這則訊息'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('刪除'));
    await tester.pumpAndSettle();
    expect(deleted, {'two'});
    expect(find.text('請打給我'), findsWidgets);
  });
}
