// "Which messages are mine?" — the rule that used to make a reopened app show
// its own messages as somebody else's.
import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/services/identity_match.dart';

void main() {
  group('my messages after a restart', () {
    test('the permanent user code decides, not the connection id', () {
      // Before the restart the device was connection "id-1"; now it is "id-2",
      // but the user code never changes.
      expect(
        isMessageFromMe(
          senderCode: 'U-AAAAAA',
          myCode: 'U-AAAAAA',
          senderId: 'id-1',
          myId: 'id-2',
        ),
        isTrue,
      );
    });

    test('another device with a different code is not mine', () {
      expect(
        isMessageFromMe(
          senderCode: 'U-BBBBBB',
          myCode: 'U-AAAAAA',
          senderId: 'id-9',
          myId: 'id-9',
        ),
        isFalse,
      );
    });

    test('the connection id is only a fallback', () {
      // A browser guest sends no code: the connection id decides.
      expect(
        isMessageFromMe(senderCode: null, myCode: 'U-AAAAAA', senderId: 'id-3', myId: 'id-3'),
        isTrue,
      );
      expect(
        isMessageFromMe(senderCode: '', myCode: 'U-AAAAAA', senderId: 'id-3', myId: 'id-4'),
        isFalse,
      );
      // Same code but no connection id at all (history of a guest).
      expect(
        isMessageFromMe(senderCode: null, myCode: 'U-AAAAAA', senderId: 'id-3', myId: null),
        isFalse,
      );
    });

    test('an empty code falls back instead of matching everything', () {
      expect(
        isMessageFromMe(senderCode: '', myCode: '', senderId: 'same', myId: 'same'),
        isTrue,
      );
      expect(
        isMessageFromMe(senderCode: '', myCode: '', senderId: 'a', myId: 'b'),
        isFalse,
      );
      expect(isMessageFromMe(), isFalse);
    });

    test('whitespace never matches', () {
      expect(
        isMessageFromMe(senderCode: '  ', myCode: 'U-AAAAAA', senderId: 'x', myId: 'x'),
        isTrue,
        reason: 'a blank code falls back to the ids',
      );
      expect(
        isMessageFromMe(senderCode: 'U-AAAAAA ', myCode: ' U-AAAAAA', senderId: 'a', myId: 'b'),
        isTrue,
        reason: 'codes are trimmed before comparing',
      );
    });
  });
}
