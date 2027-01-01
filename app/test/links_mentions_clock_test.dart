import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/services/clock_sync.dart';
import 'package:local_chat/services/deep_links.dart';
import 'package:local_chat/services/notifications.dart';
import 'package:local_chat/widgets/linked_text.dart';

void main() {
  group('room links', () {
    test('a link carries the host, the room id and the name', () {
      final link = roomDeepLink(
        host: 'ws://192.168.1.7:8080',
        roomId: 'room-1',
        name: 'Family room',
      );
      expect(link, startsWith('localchat://room?'));
      final parsed = parseRoomLink(link)!;
      expect(parsed.roomId, 'room-1');
      expect(parsed.host, 'ws://192.168.1.7:8080');
      expect(parsed.name, 'Family room');
    });

    test('the host is optional, so a link from a phone still works', () {
      final parsed = parseRoomLink(roomDeepLink(roomId: 'abc'))!;
      expect(parsed.roomId, 'abc');
      expect(parsed.host, isNull);
    });

    test('the id and name are escaped, so spaces and "&" survive', () {
      final parsed = parseRoomLink(roomDeepLink(roomId: 'a b', name: 'Tom & Jerry'))!;
      expect(parsed.roomId, 'a b');
      expect(parsed.name, 'Tom & Jerry');
    });

    test('text around the link is ignored, as is a broken link', () {
      final link = roomDeepLink(roomId: 'x9');
      expect(parseRoomLink('join here: $link have fun')!.roomId, 'x9');
      expect(parseRoomLink('localchat://room?name=nothing'), isNull);
      expect(parseRoomLink('https://example.com/room?id=1'), isNull);
      expect(parseRoomLink(''), isNull);
      expect(parseRoomLink('localchat://other?id=1'), isNull);
    });
  });

  group('clock skew', () {
    test('the host clock minus the local clock is the skew', () {
      expect(ClockSync.skewFrom(serverTimeMs: 1000, localTimeMs: 700), 300);
      expect(ClockSync.skewFrom(serverTimeMs: 700, localTimeMs: 1000), -300);
    });

    test('the reference clock is the local clock corrected by the skew', () {
      expect(ClockSync.referenceNow(5000, 250), 5250);
      expect(ClockSync.referenceNow(5000, -250), 4750);
    });

    test('a host stamp wins over a sender stamp, which is corrected', () {
      // The host stamped it: no correction needed.
      expect(ClockSync.referenceTime(timestamp: 900, receivedAt: 1234, skewMs: 500), 1234);
      // No host stamp: the sender clock is moved onto the host timeline.
      expect(ClockSync.referenceTime(timestamp: 900, skewMs: 500), 1400);
      expect(ClockSync.referenceTime(timestamp: 900), 900);
    });
  });

  group('mentions', () {
    test('a known name is found, an unknown one is not', () {
      expect(mentionsIn('hi @Sara!', {'Sara'}), {'Sara'});
      expect(mentionsIn('hi @Nobody!', {'Sara'}), isEmpty);
    });

    test('a mention must end at a word boundary', () {
      expect(mentionsIn('@SaraX is not Sara', {'Sara'}), isEmpty);
      expect(mentionsIn('@Sara, look', {'Sara'}), {'Sara'});
      expect(mentionsIn('(via @Sara)', {'Sara'}), {'Sara'});
    });

    test('Persian names are matched too', () {
      expect(mentionsIn('سلام @سارا جان', {'سارا'}), {'سارا'});
      expect(mentionsIn('سلام @ساراx', {'سارا'}), isEmpty);
    });

    test('several members can be mentioned at once', () {
      expect(mentionsIn('@Ali and @Sara and @Ali again', {'Ali', 'Sara'}), {'Ali', 'Sara'});
    });

    test('no @ means no work', () {
      expect(mentionsIn('plain text', {'Sara'}), isEmpty);
    });
  });

  group('message pieces', () {
    test('a mention is its own piece, and links stay links', () {
      final pieces = splitTextPieces('hey @Sara see https://a.example/x ok', {'Sara'});
      final mentions = pieces.where((p) => p.mention).toList();
      final links = pieces.where((p) => p.url != null).toList();
      expect(mentions.map((p) => p.text), ['@Sara']);
      expect(links.map((p) => p.url), ['https://a.example/x']);
      // Rebuilding the pieces gives the message back.
      expect(pieces.map((p) => p.text).join(), 'hey @Sara see https://a.example/x ok');
    });

    test('a mention inside a link is not a mention', () {
      final pieces = splitTextPieces('https://a.example/@Sara', {'Sara'});
      expect(pieces.any((p) => p.mention), isFalse);
    });

    test('a message with nothing special is one piece', () {
      final pieces = splitTextPieces('just words', const <String>{});
      expect(pieces.length, 1);
      expect(pieces.single.text, 'just words');
      expect(pieces.single.url, isNull);
      expect(pieces.single.mention, isFalse);
    });
  });
}
