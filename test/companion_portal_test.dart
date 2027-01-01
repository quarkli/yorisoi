import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/companion_portal.dart';
import 'package:yorisoi/companion_info.dart';
import 'package:yorisoi/companion_slideshow.dart';
import 'package:yorisoi/home_note.dart';
import 'package:yorisoi/sliding_puzzle.dart';
import 'package:yorisoi/remote_assist.dart';
import 'package:yorisoi/update_settings.dart';
import 'package:yorisoi/video_call.dart';
import 'package:yorisoi/voice_assistant.dart';
import 'package:yorisoi/voice_orb.dart';

class _TestRemoteAssist extends RemoteAssist {
  _TestRemoteAssist() : super(id: 'test', family: true, onChanged: () {}, onFailure: () {});
  final gestures = <({int token, Offset start, Offset end, bool swipe})>[];
  final strokes = <List<List<AssistTouch>>>[];

  @override
  Future<void> sendStrokes(int token, List<List<AssistTouch>> sent) async {
    strokes.add(sent);
    final first = sent.first;
    gestures.add((token: token, start: first.first.at, end: first.last.at,
        swipe: (first.last.at - first.first.at).distance > .01));
  }
}

void main() {
  test('video teardown waits for the view and cannot restart while closing', () async {
    final viewDetached = Completer<void>();
    final stages = <String>[];
    final call = VideoCall(
      onChanged: () {},
      onFailure: () {},
      onReleaseStage: stages.add,
    );
    final closed = call.close(afterViewDetached: viewDetached.future);
    expect(identical(call.close(), closed), isTrue);
    expect(stages, ['call_teardown_started']);
    await expectLater(call.prepare(), throwsStateError);
    viewDetached.complete();
    await closed;
    expect(stages, ['call_teardown_started', 'call_teardown_finished']);
  });

  testWidgets('an expired status read does not block checking again', (tester) async {
    const channel = MethodChannel('yorisoi/update');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final delayedRead = Completer<Map<String, Object>>();
    var reads = 0;
    var checks = 0;
    const status = {'stage': 'error', 'canInstall': true, 'automatic': true};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'check') {
        checks++;
        return null;
      }
      if (call.method == 'status') {
        if (++reads == 1) return delayedRead.future;
        return status;
      }
      throw MissingPluginException();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: UpdateSettings())));
    expect(reads, 1);
    await tester.pump(const Duration(seconds: 6));
    expect(reads, 1);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(reads, greaterThan(1));
    await tester.tap(find.widgetWithText(OutlinedButton, '檢查更新'));
    await tester.pumpAndSettle();
    expect(checks, 1);

    delayedRead.complete(status);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  const photos = (packageName: 'com.example.photos', label: '相簿', icon: null);


  const voice = MethodChannel('yorisoi/local_voice');
  const permissions = MethodChannel('yorisoi/permissions');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissions, (_) async => <String>[]);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissions, null);
  });


  testWidgets('voice shortcut listens once and reads the recognized phrase back', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(voice, (call) async {
      calls.add(call);
      if (call.method == 'listen') return '早安';
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(voice, null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: VoiceAssistantPanel(
        mode: VoiceAssistantMode.question,
        onExit: () {},
      )),
    ));
    await tester.pumpAndSettle();

    expect(calls.map((call) => call.method), ['listen', 'speak']);
    expect(calls.first.arguments, {'test': false});
    expect(calls.last.arguments, {'text': '我聽到你說，早安。', 'test': false});
  });

  testWidgets('unprepared voice shortcut prompts for family without downloading', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(voice, (call) async {
      calls.add(call.method);
      if (call.method == 'listen') throw PlatformException(code: 'not_ready');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(voice, null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: VoiceAssistantPanel(
        mode: VoiceAssistantMode.help,
        onExit: () {},
      )),
    ));
    await tester.pumpAndSettle();

    expect(calls, ['listen']);
    expect(find.text('語音暫時無法使用，請聯絡家人。'), findsOneWidget);
    expect(find.byType(VoiceOrb), findsNothing);
  });

  testWidgets('voice setup downloads only on request and verifies with a spoken echo', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    var downloaded = false;
    var verified = false;
    messenger.setMockMethodCallHandler(voice, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'check':
          if (verified) return 'ready';
          return downloaded ? 'test' : 'needs_download';
        case 'download':
          downloaded = true;
        case 'listen':
          return '你好，我在';
        case 'speak':
          verified = call.arguments['test'] == true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(voice, null));
    await tester.pumpWidget(const MaterialApp(home: VoicePreparationDialog()));
    await tester.pumpAndSettle();
    expect(calls, ['check']);
    await tester.tap(find.text('下載語音資料'));
    await tester.pumpAndSettle();
    expect(calls, ['check', 'download', 'check']);
    await tester.tap(find.text('開始試說'));
    await tester.pumpAndSettle();
    expect(find.text('試說完成，語音已就緒。'), findsOneWidget);
    await tester.tap(find.text('返回語音準備'));
    await tester.pumpAndSettle();
    expect(find.text('語音已就緒，現在可以從首頁使用。'), findsOneWidget);
  });

  test('picture puzzles can swap any two cells and each shuffle is solvable', () {
    for (final size in PuzzleSize.values) {
      final board = PuzzleBoard(size)..shuffle(Random(42));
      final tiles = List.generate(size.count, board.tileAt);
      expect(tiles.toSet(), List.generate(size.count, (index) => index).toSet());
      expect(board.solved, isFalse);
      expect(board.swap(-1, 0), isFalse);
      expect(board.swap(0, size.count), isFalse);
      expect(board.swap(0, 0), isFalse);
      expect(board.swap(0, size.count - 1), isTrue);
      expect(board.tileAt(0), tiles.last);
      expect(board.tileAt(size.count - 1), tiles.first);

      for (var index = 0; index < size.count; index++) {
        if (board.tileAt(index) == index) continue;
        final current = List.generate(size.count, board.tileAt).indexOf(index);
        expect(board.swap(current, index), isTrue);
      }
      expect(board.solved, isTrue);
    }
  });

  testWidgets('assistance pinches locally and sends a normalized tap after zooming', (tester) async {
    final assist = _TestRemoteAssist()
      ..connected = true
      ..frame = 4
      ..image = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwH4QBEfcD/ePF9e8AAAAASUVORK5CYII=');
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: RemoteAssistPanel(
      assist: assist,
      onEnd: () {},
    ))));
    final imageWidget = find.byType(Image);
    final context = tester.element(imageWidget);
    await tester.runAsync(() => precacheImage(MemoryImage(assist.image!), context));
    await tester.pumpAndSettle();
    final center = tester.getCenter(imageWidget);
    final left = await tester.startGesture(center - const Offset(30, 0), pointer: 1);
    final right = await tester.startGesture(center + const Offset(30, 0), pointer: 2);
    await right.moveBy(const Offset(60, 0));
    await left.moveBy(const Offset(-60, 0));
    await tester.pump();
    await left.up();
    await right.up();
    expect(assist.gestures, isEmpty);
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.fit_screen_outlined)).onPressed,
        isNotNull);
    await tester.tapAt(tester.getCenter(imageWidget));
    expect(assist.gestures.single.token, 4);
    expect(assist.gestures.single.swipe, isFalse);
    expect(assist.gestures.single.start.dx, closeTo(.5, .01));
    expect(assist.gestures.single.start.dy, closeTo(.5, .01));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('assistance sends a long press, a drag and a two-finger pinch as performed', (tester) async {
    final assist = _TestRemoteAssist()
      ..connected = true
      ..frame = 7
      ..image = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwH4QBEfcD/ePF9e8AAAAASUVORK5CYII=');
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: RemoteAssistPanel(assist: assist, onEnd: () {}))));
    final imageWidget = find.byType(Image);
    await tester.runAsync(() => precacheImage(MemoryImage(assist.image!), tester.element(imageWidget)));
    await tester.pumpAndSettle();
    final center = tester.getCenter(imageWidget);

    // Held still: the finger stays down until it lifts.
    await tester.runAsync(() async {
      final press = await tester.startGesture(center);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await press.up();
    });
    final held = assist.strokes.last.single;
    expect(held.last.ms - held.first.ms, greaterThanOrEqualTo(550));
    expect((held.last.at - held.first.at).distance, lessThan(.01));

    // A drag keeps its path, not just its ends.
    final before = assist.strokes.length;
    // Positions inside the picture, however large it is drawn.
    final rect = tester.getRect(imageWidget);
    final drag = await tester.startGesture(rect.center, pointer: 5);
    for (var step = 0; step < 4; step++) {
      await drag.moveBy(Offset(rect.width / 10, rect.height / 10));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await drag.up();
    expect(assist.strokes, hasLength(before + 1));
    expect(assist.strokes.last.single.length, greaterThan(2));

    // With tablet fingers on, two fingers go to the tablet and this view does not zoom.
    await tester.tap(find.byIcon(Icons.pinch_outlined));
    await tester.pump();
    final left = await tester.startGesture(rect.center - Offset(rect.width / 10, 0), pointer: 11);
    final right = await tester.startGesture(rect.center + Offset(rect.width / 10, 0), pointer: 12);
    await right.moveBy(Offset(rect.width / 5, 0));
    await left.moveBy(Offset(-rect.width / 5, 0));
    await tester.pump();
    await left.up();
    await right.up();
    expect(assist.strokes.last, hasLength(2));
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.fit_screen_outlined)).onPressed, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('stroke samples are bounded and keep times rising', () {
    final long = [for (var i = 0; i < 100; i++) AssistTouch(Offset(i / 100, .5), i * 10)];
    final kept = assistStrokeSamples(long);
    expect(kept, hasLength(40));
    expect(kept.first.ms, 0);
    expect(kept.last.ms, 990);
    expect(assistStrokeSamples([const AssistTouch(Offset.zero, 50), const AssistTouch(Offset.zero, 20)]).last.ms, 50);
  });

  testWidgets('the notification panel command is visible only in full display assistance', (tester) async {
    final assist = _TestRemoteAssist()..connected = true;
    Future<void> showPanel() => tester.pumpWidget(MaterialApp(home: Scaffold(body: RemoteAssistPanel(
      assist: assist,
      onEnd: () {},
    ))));
    await showPanel();
    final command = find.byTooltip('開啟平板通知欄');
    expect(command, findsNothing);

    assist.fullDisplay = true;
    await showPanel();
    expect(command, findsOneWidget);
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.notifications_outlined)).onPressed, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('puzzle difficulty is a single row above and to the left of the board', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PhotoPuzzle(
      photos: const [],
      onExit: () {},
    ))));
    expect(tester.getCenter(find.text('難度')).dy,
        closeTo(tester.getCenter(find.text('初級 2×2')).dy, 1));
    expect(tester.getCenter(find.text('難度')).dx,
        lessThan(tester.getCenter(find.byType(PhotoPuzzleIcon)).dx));
  });

  test('calendar names the active solar term and lunar phase', () {
    expect(solarTermForDay(DateTime(2026, 6, 25)), '夏至時節');
    expect(solarTermForDay(DateTime(2026, 12, 25)), '冬至時節');
    expect(moonPhase(DateTime.utc(2000, 1, 6, 18, 14)), '新月');
    expect(moonPhase(DateTime.utc(2000, 1, 21, 18, 14)), '滿月');
  });

  test('home note is visible from the first day through the selected last day', () {
    final first = DateTime(2026, 12, 9);
    final nextDay = DateTime(2026, 12, 12);
    final note = HomeNote.decode(HomeNote('留言', start: first, end: nextDay).toJson())!;
    expect(note.visibleAt(first.subtract(const Duration(seconds: 1))), isFalse);
    expect(note.visibleAt(first), isTrue);
    expect(note.visibleAt(DateTime(2026, 12, 11, 23, 59)), isTrue);
    expect(note.visibleAt(nextDay), isFalse);
    expect(note.expiredAt(nextDay), isTrue);
    expect(note.validity, '2026/12/9 ～ 2026/12/11');
    expect(HomeNote.decode('舊留言')?.visibleAt(first), isTrue);
    expect(HomeNote.decode({'text': '留言', 'start': 1, 'end': 1}), isNull);
  });

  testWidgets('companion rotates one active note at a time and drops removed notes', (tester) async {
    const first = (id: 'first', name: '家人甲', text: '第一則留言');
    const second = (id: 'second', name: '家人乙', text: '第二則留言');
    const third = (id: 'third', name: '家人甲', text: '第三則留言');
    final data = CompanionInfoData();

    Future<void> show(List<({String id, String name, String text})> notes) =>
        tester.pumpWidget(MaterialApp(home: Scaffold(
          body: CompanionInfo(data: data, place: null, notes: notes),
        )));

    await show([first, second, third]);
    expect(find.text(first.text), findsOneWidget);
    expect(find.text(second.text), findsNothing);
    await tester.pump(const Duration(seconds: 29));
    expect(find.text(first.text), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(first.text), findsNothing);
    expect(find.text(second.text), findsOneWidget);
    await tester.pump(const Duration(seconds: 30));
    expect(find.text(third.text), findsOneWidget);
    await show([second]);
    expect(find.text(third.text), findsNothing);
    expect(find.text(second.text), findsOneWidget);
  });

  testWidgets('companion places lunar year and date to the left of the moon', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(CompanionPortal.channel, (call) async {
      expect(call.method, 'lunarDate');
      return {'year': '丙午年', 'monthDay': '冬月初一'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(CompanionPortal.channel, null));

    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CompanionInfo(
      data: CompanionInfoData(),
      place: null,
      notes: const [],
      status: const SizedBox(height: 170, child: Center(child: Text('待接聽'))),
    ))));
    await tester.pump();
    final year = tester.getTopLeft(find.text('丙午年'));
    final monthDay = tester.getTopLeft(find.text('冬月初一'));
    final status = tester.getTopLeft(find.text('待接聽'));
    final moon = tester.getTopLeft(find.textContaining('（約）'));
    expect(year.dx, lessThan(status.dx));
    expect(moon.dx, greaterThan(status.dx));
    expect(monthDay.dy, greaterThan(year.dy));
    final lunarYear = find.text('丙午年');
    expect(tester.getCenter(lunarYear).dx,
        closeTo(tester.getCenter(find.text('冬月初一')).dx, 1));
    expect(tester.widget<Text>(lunarYear).style?.fontSize, 21);
    expect(tester.getCenter(find.textContaining('（約）')).dy,
        closeTo(tester.getCenter(find.text('待接聽')).dy, 1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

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

  testWidgets('slideshow rotates notes with sender names and stops when undocked', (tester) async {
    var ready = false;
    final changes = <bool>[];

    Future<void> show({required bool docked}) => tester.pumpWidget(MaterialApp(
      home: CompanionSlideshow(
        eligible: true,
        settings: const SlideshowSettings(enabled: true, start: 0, end: 0),
        photos: const ['/missing-photo.jpg'],
        notes: const [
          (id: 'one', name: '美玲', text: '記得喝水'),
          (id: 'two', name: '小明', text: '午安'),
        ],
        docked: docked,
        isReady: () async => ready,
        onInteraction: () {},
        onPlaying: changes.add,
        child: const SizedBox.expand(),
      ),
    ));

    await show(docked: true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 1));
    expect(changes, isEmpty);

    ready = true;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(changes, [true]);
    expect(find.byType(Image), findsOneWidget);
    final sender = find.text('美玲');
    expect(sender, findsOneWidget);
    final senderBaseSize = Theme.of(tester.element(sender)).textTheme.titleLarge!.fontSize!;
    expect(tester.widget<Text>(sender).style?.fontSize, senderBaseSize * 2);
    expect(find.text('記得喝水'), findsOneWidget);
    expect(find.text('小明'), findsNothing);

    await tester.pump(const Duration(seconds: 30));
    expect(find.text('美玲'), findsNothing);
    expect(find.text('記得喝水'), findsNothing);
    expect(find.text('小明'), findsOneWidget);
    expect(find.text('午安'), findsOneWidget);

    await show(docked: false);
    expect(changes, [true, false]);
    expect(find.byType(Image), findsNothing);
    expect(find.text('小明'), findsNothing);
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

    // The connection shows in the app bar title, not in the card.
    await showPortal(online: false, paired: false);
    expect(find.text('服務未連線'), findsNothing);
    expect(find.byIcon(Icons.wifi_off_rounded), findsNothing);
    await showPortal(online: true, paired: false);
    expect(find.text('等待首次配對'), findsOneWidget);
    await showPortal(online: true, paired: true);
    expect(find.text('待接聽'), findsNothing);
    expect(find.byIcon(Icons.wifi_rounded), findsNothing);
    final backdrop = tester.widget<Image>(find.byType(Image));
    expect((backdrop.image as AssetImage).assetName, startsWith('lib/season_'));

    await tester.tap(find.text('相簿'));
    expect(opened, photos);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('voice shortcuts show individual orbs and keep their launch actions', (tester) async {
    const question = (packageName: voiceQuestionShortcut, label: '我有問題', icon: null);
    const help = (packageName: voiceHelpShortcut, label: '需要幫忙', icon: null);
    final opened = <String>[];
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CompanionPortal(
      online: true,
      paired: true,
      apps: const [question, help],
      onLaunch: (app) => opened.add(app.packageName),
    ))));
    expect(
      tester.widgetList<VoiceOrb>(find.byType(VoiceOrb)).map((orb) => orb.warm),
      [false, true],
    );
    await tester.tap(find.text('我有問題'));
    await tester.tap(find.text('需要幫忙'));
    expect(opened, [voiceQuestionShortcut, voiceHelpShortcut]);
  });

  testWidgets('long pressing an app and dropping on another reports their IDs', (tester) async {
    const clock = (packageName: 'com.example.clock', label: '時鐘', icon: null);
    (String, String)? moved;
    var launches = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CompanionPortal(
      online: true,
      paired: true,
      apps: const [photos, clock],
      onLaunch: (_) => launches++,
      onReorder: (source, target) => moved = (source, target),
    ))));
    final start = tester.getCenter(find.text('相簿'));
    final target = tester.getCenter(find.text('時鐘'));
    final drag = await tester.startGesture(start);
    await tester.pump(const Duration(milliseconds: 600));
    await drag.moveTo(target);
    await tester.pump();
    await drag.up();
    await tester.pump();
    expect(moved, (photos.packageName, clock.packageName));
    expect(launches, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('incoming caller and countdown replace only the readiness card', (tester) async {
    var declined = false;
    var launchCount = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CompanionPortal(
          online: true,
          paired: true,
          apps: const [photos],
          onLaunch: (_) => launchCount++,
          incoming: (name: '小美', seconds: 4, onDecline: () => declined = true),
          information: (_) => const Text('日期資訊'),
        ),
      ),
    ));

    final card = find.byType(Card);
    expect(find.descendant(of: card, matching: find.text('小美')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('4 秒後自動接聽')), findsOneWidget);
    expect(find.text('待接聽'), findsNothing);
    expect(find.text('日期資訊'), findsNothing);
    await tester.tap(find.text('相簿'));
    expect(launchCount, 0);
    await tester.tap(find.text('拒絕來電'));
    expect(declined, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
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

  testWidgets('the clear middle of the card still opens settings on a long press', (tester) async {
    var unlocked = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: CompanionPortal(
          online: true,
          paired: true,
          apps: const [],
          onLaunch: (_) {},
          onAdminUnlock: () => unlocked++,
        ),
      ),
    ));
    await tester.longPress(find.byType(Card));
    expect(unlocked, 1);
  });

  testWidgets('with no status the date sits between the lunar and moon columns', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CompanionInfo(
      data: CompanionInfoData(),
      place: null,
      notes: const [(id: 'n', name: '家人甲', text: '記得喝水')],
    ))));
    await tester.pump();
    final date = find.textContaining(' 月 ');
    expect(date, findsOneWidget);
    expect(find.textContaining('星期'), findsOneWidget);
    expect(find.textContaining(RegExp(r'星期.　　[0-2][0-9]:[0-5][0-9]')), findsOneWidget);
    final moon = find.textContaining('（約）');
    expect(tester.getCenter(date).dx, lessThan(tester.getTopLeft(moon).dx));
    expect(tester.getTopLeft(date).dy, lessThan(tester.getBottomLeft(moon).dy));
    expect(tester.getTopLeft(find.text('家人甲')).dy,
        greaterThan(tester.getBottomLeft(moon).dy));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
