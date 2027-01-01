import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/services/outbox_store.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('localchat_outbox');
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  OutboxStore storeWith(List<int> key) => OutboxStore(directory: dir, deviceKey: key);

  test('the queued text is sealed on disk and reads back', () async {
    final store = storeWith(List<int>.filled(32, 7));
    await store.save('room-1', const [
      PendingMessage(id: 'm1', timestamp: 1700000000000, text: 'a secret message'),
    ]);

    final file = File(p.join(dir.path, 'outbox', 'room-1.bin'));
    expect(await file.exists(), isTrue);
    final raw = await file.readAsString();
    // Nothing readable at rest: not the text, not the id.
    expect(raw.contains('secret'), isFalse);
    expect(raw.contains('m1'), isFalse);
    expect(raw.contains('"text"'), isFalse);

    final back = await store.load('room-1');
    expect(back, hasLength(1));
    expect(back.single.id, 'm1');
    expect(back.single.text, 'a secret message');
    expect(back.single.timestamp, 1700000000000);
  });

  test('another device key cannot open the queue', () async {
    await storeWith(List<int>.filled(32, 1)).save('room-2', const [
      PendingMessage(id: 'm2', timestamp: 1, text: 'hidden'),
    ]);
    final other = await storeWith(List<int>.filled(32, 2)).load('room-2');
    expect(other, isEmpty);
  });

  test('an empty queue removes the file, and a broken file reads as empty', () async {
    final store = storeWith(List<int>.filled(32, 3));
    await store.save('room-3', const [PendingMessage(id: 'x', timestamp: 2, text: 't')]);
    final file = File(p.join(dir.path, 'outbox', 'room-3.bin'));
    expect(await file.exists(), isTrue);

    await store.save('room-3', const []);
    expect(await file.exists(), isFalse);

    await file.writeAsString('not a box');
    expect(await store.load('room-3'), isEmpty);
  });

  test('unsafe room ids never become file names', () async {
    final store = storeWith(List<int>.filled(32, 4));
    await store.save('../../etc/passwd', const [
      PendingMessage(id: 'x', timestamp: 3, text: 't'),
    ]);
    expect(await store.load('../../etc/passwd'), isEmpty);
    expect(Directory(p.join(dir.path, 'outbox')).existsSync(), isFalse);
  });
}
