import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../models/chat_item.dart';
import 'crypto_service.dart';
import 'local_store.dart';

/// One search result.
class SearchHit {
  const SearchHit({
    required this.roomId,
    required this.roomName,
    required this.messageId,
    required this.text,
    required this.timeMs,
    required this.senderName,
    required this.mine,
  });

  final String roomId;
  final String roomName;
  final String messageId;

  /// The decrypted text around the match (in memory only).
  final String text;
  final int timeMs;
  final String senderName;
  final bool mine;
}

/// A room whose name matched.
class RoomHit {
  const RoomHit({required this.roomId, required this.name});

  final String roomId;
  final String name;
}

/// A person whose display name matched.
class PersonHit {
  const PersonHit({required this.name, required this.roomId, required this.roomName});

  final String name;
  final String roomId;
  final String roomName;
}

/// Global search over this device.
///
/// Only what this device already holds is searched: the room index and the
/// stored (encrypted) history. Every message is decrypted in memory for the
/// duration of the query and the plaintext is never written anywhere - the
/// results live in the widget state and disappear when the screen closes.
class SearchService {
  SearchService({
    required this.store,
    required this.crypto,
    this.selfCode = '',
    this.selfId,
  });

  final LocalStore store;
  final CryptoService crypto;
  final String selfCode;
  final String? selfId;

  /// How many of the newest records are looked at per room.
  static const int perRoomScan = 300;

  /// How many rooms are scanned at most (newest first by name order).
  static const int maxRooms = 40;

  Future<({List<RoomHit> rooms, List<PersonHit> people, List<SearchHit> messages})> search(
    String query, {
    int limit = 80,
  }) async {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) {
      return (rooms: <RoomHit>[], people: <PersonHit>[], messages: <SearchHit>[]);
    }

    final known = await store.knownRooms().catchError((_) => <String, String>{});
    final rooms = <RoomHit>[
      for (final entry in known.entries)
        if (entry.value.toLowerCase().contains(needle))
          RoomHit(roomId: entry.key, name: entry.value),
    ];

    final people = <PersonHit>[];
    final seenPeople = <String>{};
    final messages = <SearchHit>[];

    final ids = known.keys.take(maxRooms).toList();
    for (final roomId in ids) {
      final roomName = known[roomId] ?? '';
      final keys = await _keysFor(roomId);
      if (keys.isEmpty) continue;
      final records = await store.readRecords(roomId).catchError((_) => <Map<String, dynamic>>[]);
      if (records.isEmpty) continue;
      records.sort((a, b) => ((b['timestamp'] as num?)?.toInt() ?? 0)
          .compareTo((a['timestamp'] as num?)?.toInt() ?? 0));
      for (final record in records.take(perRoomScan)) {
        if (record['deleted'] == true) continue;
        final senderName = record['senderName']?.toString() ?? '';
        final personKey = '$senderName@$roomId';
        if (senderName.toLowerCase().contains(needle) && seenPeople.add(personKey)) {
          people.add(PersonHit(name: senderName, roomId: roomId, roomName: roomName));
        }
        final text = await _plainOf(roomId, record, keys);
        if (text == null || !text.toLowerCase().contains(needle)) continue;
        messages.add(SearchHit(
          roomId: roomId,
          roomName: roomName,
          messageId: record['id']?.toString() ?? '',
          text: _snippet(text, needle),
          timeMs: (record['receivedAt'] as num?)?.toInt() ??
              (record['timestamp'] as num?)?.toInt() ??
              0,
          senderName: senderName,
          mine: _isMine(record),
        ));
        if (messages.length >= limit) break;
      }
      if (messages.length >= limit) break;
    }
    messages.sort((a, b) => b.timeMs.compareTo(a.timeMs));
    return (rooms: rooms, people: people, messages: messages);
  }

  /// Searches the messages already decrypted in an open room, so a room the
  /// user is looking at is searched instantly and exactly.
  List<SearchHit> searchInRoom(
    String roomId,
    String roomName,
    Iterable<ChatItem> items,
    String query, {
    int limit = 40,
  }) {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) return <SearchHit>[];
    final hits = <SearchHit>[];
    for (final item in items) {
      final text = item.text;
      if (text == null || !text.toLowerCase().contains(needle)) continue;
      hits.add(SearchHit(
        roomId: roomId,
        roomName: roomName,
        messageId: item.id,
        text: _snippet(text, needle),
        timeMs: item.referenceTime,
        senderName: item.senderName,
        mine: _isMineItem(item),
      ));
      if (hits.length >= limit) break;
    }
    return hits;
  }

  Future<List<SecretKey>> _keysFor(String roomId) async {
    final keys = <SecretKey>[];
    try {
      for (final raw in await store.readRoomKeys(roomId)) {
        keys.add(SecretKey(base64Decode(raw)));
      }
    } catch (_) {
      // No keys: the room cannot be searched, but the rest still can.
    }
    return keys;
  }

  Future<String?> _plainOf(String roomId, Map<String, dynamic> record, List<SecretKey> keys) async {
    final ciphertext = record['ciphertext'];
    if (ciphertext is! String || ciphertext.isEmpty) return null;
    final iv = record['iv'];
    final mac = record['mac'];
    final senderId = record['senderId'];
    final timestamp = record['timestamp'];
    if (iv is! String || mac is! String || senderId is! String || timestamp is! int) return null;
    for (final key in keys) {
      try {
        final plain = await crypto.decryptMessage(
          roomKey: key,
          roomId: roomId,
          senderId: senderId,
          timestamp: timestamp,
          iv: iv,
          ciphertext: ciphertext,
          mac: mac,
        );
        return _textOf(plain);
      } catch (_) {
        // Try the next key.
      }
    }
    return null;
  }

  /// Text (or caption) of a decrypted envelope. The plaintext is used here and
  /// dropped at once: only the snippet of a hit is kept.
  static String? _textOf(String plain) {
    try {
      final obj = jsonDecode(plain);
      if (obj is Map && obj['v'] == 1) {
        final text = obj['text'];
        if (text is String && text.isNotEmpty) return text;
        final file = obj['file'];
        if (file is Map) {
          final name = file['name']?.toString() ?? '';
          final caption = obj['caption']?.toString() ?? '';
          return [name, caption].where((e) => e.isNotEmpty).join(' — ');
        }
        final caption = obj['caption'];
        if (caption is String && caption.isNotEmpty) return caption;
        return null;
      }
    } catch (_) {
      // Not an envelope: legacy plain text.
    }
    return plain;
  }

  bool _isMine(Map<String, dynamic> record) {
    final code = record['senderCode'];
    if (code is String && code.isNotEmpty && selfCode.isNotEmpty) return code == selfCode;
    final id = record['senderId'];
    final me = selfId;
    return me != null && id == me;
  }

  bool _isMineItem(ChatItem item) {
    final code = item.senderCode;
    if (code != null && code.isNotEmpty && selfCode.isNotEmpty) return code == selfCode;
    final me = selfId;
    return me != null && item.senderId == me;
  }

  /// A short window around the first match, so the result list stays readable.
  static String _snippet(String text, String needle) {
    const window = 60;
    final at = text.toLowerCase().indexOf(needle);
    if (at < 0) return text.length <= window * 2 ? text : '${text.substring(0, window * 2)}…';
    final start = at - window < 0 ? 0 : at - window;
    final end = at + needle.length + window > text.length ? text.length : at + needle.length + window;
    final prefix = start > 0 ? '…' : '';
    final suffix = end < text.length ? '…' : '';
    return '$prefix${text.substring(start, end)}$suffix';
  }
}
