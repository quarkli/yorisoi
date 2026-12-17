import 'package:flutter_test/flutter_test.dart';
import 'package:yorisoi/family_help.dart';

void main() {
  test('a help conversation keeps turn order and travels to the family intact', () {
    final record = VoiceConversationRecord()
      ..assistant('阿平你好！怎麼了？')
      ..userTurn('item_1')
      ..assistant('聽起來有點累，要不要先坐下來？')
      ..userTranscript('item_1', '我今天頭有點暈')
      ..userTurn('item_2')
      ..userTranscript('item_2', '好，謝謝');
    expect(record.heardUser, isTrue);
    expect(record.text('阿平'),
        '助理：阿平你好！怎麼了？\n阿平：我今天頭有點暈\n助理：聽起來有點累，要不要先坐下來？\n阿平：好，謝謝');
    expect(record.summary(), '語音對話紀錄：我今天頭有點暈');

    final message = FamilyHelpMessage('a' * 22, record.summary(), 1000,
        conversation: FamilyHelpMessage.conversationText(record.text('阿平')));
    final decoded = FamilyHelpMessage.decode(message.id, message.toJson(), 2000)!;
    expect(decoded.conversation, contains('阿平：好，謝謝'));
  });

  test('a long conversation drops its oldest turns to fit', () {
    final record = VoiceConversationRecord();
    for (var i = 0; i < 200; i++) {
      record.userTranscript('item_$i', '第 $i 句${'話' * 30}');
    }
    final text = record.text('阿平');
    expect(text.runes.length, lessThanOrEqualTo(FamilyHelpMessage.conversationLimit));
    expect(text, startsWith('…\n'));
    expect(text, endsWith('第 199 句${'話' * 30}'));
    expect(FamilyHelpMessage.conversationText(text), isNotNull);
  });

  test('nothing is sent when the speaker never said anything', () {
    final record = VoiceConversationRecord()..assistant('你好！在想什麼？');
    expect(record.heardUser, isFalse);
  });
}
