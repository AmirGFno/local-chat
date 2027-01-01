import 'package:flutter/foundation.dart';

import 'clock_sync.dart';
import 'local_store.dart';

/// Unread state of every room this device knows.
///
/// The client is only a member of the room it currently has open, so live
/// messages alone cannot tell whether another room has news. The host therefore
/// reports `lastActivity` (the server clock of the newest message) in its room
/// list, and this tracker compares it with the last message this device read.
///
/// The count comes from the local history (already stored, encrypted) when this
/// device has it; otherwise a room with news shows a dot instead of a number.
class UnreadTracker extends ChangeNotifier {
  UnreadTracker(this.store);

  final LocalStore store;

  final Map<String, int> _lastRead = {};
  final Map<String, int> _counts = {};
  final Set<String> _busy = {};

  /// Permanent code of this device (messages of other devices never count).
  String selfCode = '';

  /// per-connection id, used when a record has no permanent code.
  String? selfId;

  /// How many messages the store is scanned for per room (newest first).
  static const int scanLimit = 400;

  /// Highest badge shown as a number; anything above is "99+".
  static const int maxBadge = 99;

  int get totalUnread => _counts.values.fold(0, (sum, value) => sum + value);

  int countFor(String roomId) => _counts[roomId] ?? 0;

  /// True when the room has news this device has not read.
  bool hasUnread(String roomId) => countFor(roomId) > 0;

  /// Loads the saved read position of [roomIds].
  Future<void> load(Iterable<String> roomIds) async {
    for (final id in roomIds) {
      try {
        _lastRead[id] = await store.readLastRead(id);
      } catch (_) {
        // A broken read mark only means the room shows as unread once.
      }
    }
    notifyListeners();
  }

  /// Recomputes the badge of [roomId] from the host's room list.
  ///
  /// [lastActivity] is the server clock of the newest message (0 when the room
  /// is empty). Nothing is recomputed when the room is unchanged.
  Future<void> noteActivity(String roomId, int lastActivity) async {
    if (lastActivity <= 0) {
      if ((_counts[roomId] ?? 0) != 0) {
        _counts[roomId] = 0;
        notifyListeners();
      }
      return;
    }
    final lastRead = _lastRead[roomId] ?? await _readOnce(roomId);
    if (lastActivity <= lastRead) {
      if ((_counts[roomId] ?? 0) != 0) {
        _counts[roomId] = 0;
        notifyListeners();
      }
      return;
    }
    final count = await _countSince(roomId, lastRead);
    final value = count <= 0 ? 1 : (count > maxBadge ? maxBadge : count);
    if ((_counts[roomId] ?? 0) != value) {
      _counts[roomId] = value;
      notifyListeners();
    }
  }

  /// A live message arrived from another device in [roomId]: the badge grows
  /// immediately, without waiting for the next room-list refresh.
  void noteMessage(String roomId, {bool mentioned = false}) {
    final current = _counts[roomId] ?? 0;
    final next = current + 1 > maxBadge ? maxBadge : current + 1;
    _counts[roomId] = next;
    if (mentioned) _mentions.add(roomId);
    notifyListeners();
  }

  /// Rooms with a mention this device has not read yet.
  final Set<String> _mentions = {};

  bool hasMention(String roomId) => _mentions.contains(roomId);

  /// Everything up to [at] counts as read: used when a room is opened (and when
  /// its newest message scrolls into view).
  Future<void> markRead(String roomId, int at) async {
    final current = _lastRead[roomId] ?? 0;
    if (at > current) {
      _lastRead[roomId] = at;
      try {
        await store.writeLastRead(roomId, at);
      } catch (_) {
        // The badge is still cleared for this session.
      }
    }
    if ((_counts[roomId] ?? 0) != 0 || _mentions.remove(roomId)) {
      _counts[roomId] = 0;
      notifyListeners();
    }
  }

  /// Removes the state of a room this device no longer keeps.
  Future<void> forget(String roomId) async {
    _lastRead.remove(roomId);
    _counts.remove(roomId);
    await store.clearLastRead(roomId).catchError((_) {});
    notifyListeners();
  }

  Future<int> _readOnce(String roomId) async {
    try {
      final value = await store.readLastRead(roomId);
      _lastRead[roomId] = value;
      return value;
    } catch (_) {
      _lastRead[roomId] = 0;
      return 0;
    }
  }

  /// Counts the stored messages of [roomId] newer than [since] that came from
  /// another device. Only record headers are read: nothing is decrypted here.
  Future<int> _countSince(String roomId, int since) async {
    if (_busy.contains(roomId)) return _counts[roomId] ?? 0;
    _busy.add(roomId);
    try {
      final records = await store.readRecords(roomId);
      var count = 0;
      for (final record in records) {
        if (record['deleted'] == true) continue;
        if (_isMine(record)) continue;
        final time = ClockSync.referenceTime(
          timestamp: (record['timestamp'] as num?)?.toInt() ?? 0,
          receivedAt: (record['receivedAt'] as num?)?.toInt(),
        );
        if (time > since) count++;
      }
      return count;
    } catch (_) {
      return _counts[roomId] ?? 0;
    } finally {
      _busy.remove(roomId);
    }
  }

  /// True for a record this device wrote itself.
  bool _isMine(Map<String, dynamic> record) {
    final code = record['senderCode'];
    if (code is String && code.isNotEmpty && selfCode.isNotEmpty) {
      return code == selfCode;
    }
    final id = record['senderId'];
    final me = selfId;
    return me != null && id == me;
  }

  /// Badge text: empty when there is nothing unread, "99+" for a full room.
  String badgeText(String roomId) {
    final count = countFor(roomId);
    if (count <= 0) return '';
    return count > maxBadge ? '$maxBadge+' : '$count';
  }
}
