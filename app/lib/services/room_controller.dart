import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../i18n/strings.dart';
import '../models/chat_item.dart';
import '../models/room_icons.dart';
import 'clock_sync.dart';
import 'crypto_service.dart';
import 'file_crypto.dart';
import 'identity_match.dart';
import 'local_store.dart';
import 'notifications.dart';
import 'outbox_store.dart';
import 'ws_service.dart';

/// Whether this device has the room key yet.
enum KeyState { exchanging, ready, failed }

/// Whether this device has been accepted into the room by the host.
enum JoinState { joining, joined, failed }

/// Seconds to wait for the host to answer join_room.
const Duration kJoinTimeout = Duration(seconds: 8);

/// Seconds to wait for a wrapped key before the UI offers a retry.
const Duration kKeyTimeout = Duration(seconds: 15);

/// Seconds to wait for the host to echo our own message back.
const Duration kSendTimeout = Duration(seconds: 10);

/// Seconds to wait for another member to start sending the history.
const Duration kHistoryTimeout = Duration(seconds: 20);

/// Target size of one history chunk (encrypted characters, before JSON framing).
const int kHistoryChunkChars = 512 * 1024;

/// Largest file that can be sent (before encryption).
const int kMaxFileBytes = 10 * 1024 * 1024;

/// Longest caption (in characters) that can be sent with a file or image.
const int kMaxCaptionChars = 500;

class RoomMember {
  const RoomMember({
    required this.clientId,
    required this.name,
    required this.publicKey,
    this.isOwner = false,
    this.userCode,
    this.avatarId,
    this.colorIndex = 0,
    this.isGuest = false,
  });

  factory RoomMember.fromJson(Map<String, dynamic> json) {
    return RoomMember(
      clientId: json['clientId'] as String,
      name: json['name']?.toString() ?? '',
      publicKey: json['publicKey'] as String,
      isOwner: json['isOwner'] == true,
      userCode: json['userCode'] as String?,
      avatarId: json['avatarId'] as String?,
      colorIndex: (json['colorIndex'] as num?)?.toInt() ?? 0,
      isGuest: json['isGuest'] == true,
    );
  }

  final String clientId;
  final String name;
  final String publicKey;
  final bool isOwner;
  /// Permanent user code of this member (null for older apps).
  final String? userCode;
  /// The member's bundled avatar id (null means identity-colour circle).
  final String? avatarId;
  /// The member's stable identity colour index.
  final int colorIndex;

  /// A browser guest: may chat and send files, nothing else.
  final bool isGuest;
}

/// A one-off notice for the chat screen (snackbar), optionally closing the room.
/// A chunked file this device is sending: how many chunks the host has acknowledged.
class _Outgoing {
  _Outgoing(this.id, this.chunks);

  final String id;
  final int chunks;
  int acked = 0;
  bool cancelled = false;
  Completer<void>? _waiter;

  void onAck(int index) {
    if (index + 1 > acked) acked = index + 1;
    _release();
  }

  void cancel() {
    cancelled = true;
    _release();
  }

  void _release() {
    _waiter?.complete();
    _waiter = null;
  }

  /// Waits for the next ack or cancel. Throws TimeoutException after [timeout].
  Future<void> wait(Duration timeout) {
    final waiter = _waiter ??= Completer<void>();
    return waiter.future.timeout(timeout);
  }
}

/// A chunked file this device is receiving: sealed chunks so far, in order.
class _Incoming {
  _Incoming({required this.size, required this.chunkSize, required this.chunks});

  final int size;
  final int chunkSize;
  final int chunks;
  final List<Uint8List> parts = [];
}

/// Outcome of [RoomController.restore].
enum RestoreResult { restored, joinExisting, deleted, failed }

class RoomEvent {
  const RoomEvent(this.message, {this.roomClosed = false, this.historyPrompt = false});

  final String message;
  final bool roomClosed;

  /// Asks the user whether to fetch older messages from another member.
  final bool historyPrompt;
}

/// One room key this device holds. [b64] is the saved form.
class _KeyEntry {
  _KeyEntry(this.key, this.b64);

  final SecretKey key;
  final String b64;
}

/// State of a history download that has started.
class _IncomingHistory {
  _IncomingHistory(this.expectedChunks);

  final int expectedChunks;
  final Set<int> seen = {};
}

/// Chat state and end-to-end encryption logic for one open room.
///
/// Flow: load saved keys and history -> join_room -> room_joined. If nobody
/// else holds the key (keyHolderId is null) this device creates it, unless a
/// saved key exists. Otherwise it waits for a wrapped_key from a holder, and
/// can ask again with key_request.
///
/// Keys and history are kept on this device (see LocalStore). Leaving the
/// screen only drops the keys from memory; they stay saved. Keys are removed
/// only when the room is deleted or this device is removed from it.
class RoomController extends ChangeNotifier {
  RoomController({
    required this.ws,
    required this.crypto,
    required this.store,
    required this.roomId,
    required this.saveFilesLocally,
    this.avatarId,
    String? password,
    OutboxStore? outbox,
  })  : _password = password,
        outbox = outbox ?? OutboxStore() {
    _sub = ws.messages.listen(_onMessage);
    _init();
  }

  final WsService ws;
  final CryptoService crypto;
  final LocalStore store;
  final String roomId;
  /// Read at save time: when false, file contents are not written to disk.
  final bool Function() saveFilesLocally;
  /// This device's bundled avatar id (sent on join). Null means identity circle.
  final String? avatarId;

  /// Where the offline queue waits while there is no host: encrypted on disk.
  final OutboxStore outbox;

  final Map<String, RoomMember> members = {};
  final List<ChatItem> messages = [];
  /// Current room name (the host can rename the room). Empty until joined.
  String name = '';
  /// True when this room's owner connection is the one talking to the host.
  bool isOwner = false;

  /// How members see deleted messages in this room: 'placeholder' or 'hide'.
  /// Only the owner changes it; it applies to everyone in the room.
  String deletedMessageMode = 'placeholder';

  /// Room logo id (see room_icons.dart). Only the owner changes it.
  String roomIcon = kDefaultRoomIcon;

  /// True when this room has a password (the host keeps a salted hash only).
  bool hasPassword = false;

  /// End-to-end encryption for this room. On unless the owner turned it off;
  /// when it is off new messages travel and are saved as plain text.
  bool encryptionEnabled = true;

  /// The password typed for this room, kept in memory for this session only
  /// (a reconnect must not ask again). Never written to disk.
  String? _password;

  /// Set when the host refuses the join because a password is needed or wrong.
  bool needsPassword = false;

  String? passwordError;

  /// Ids of pinned messages in this room (synced by the server).
  final Set<String> pinned = {};

  /// Clock skew: server clock minus local clock, in milliseconds. Updated from
  /// the welcome's serverTime, so timestamps can be displayed and ordered with
  /// the server's clock. Recomputed on every (re)connect.
  int clockSkew = 0;

  /// This device's stable identity colour index (from the welcome).
  int colorIndex = 0;

  JoinState joinState = JoinState.joining;
  KeyState keyState = KeyState.exchanging;
  String? joinError;
  bool closed = false;

  /// Set when the host does not know this room (restart, or the last member left).
  bool roomMissing = false;

  /// Current unread count for this room (messages from others since last read).
  int unread = 0;

  /// Called for every message that arrives from another device, once it is
  /// decrypted. The app uses it for the unread badge and for notifications.
  void Function(ChatItem item)? onMessageFromOther;

  /// Called with the reference time of the newest message the user has read.
  void Function(int readAt)? onRead;

  /// Newest reference time counted as read in this room.
  int lastReadAt = 0;

  /// Name of a member who is typing right now, or null. Never stored.
  String? typingName;
  Timer? _typingTimer;

  /// Sets (or clears) the "is typing" label and hides it again after a while,
  /// so a member who closes the app never stays "typing" forever.
  void _setTyping(String? name) {
    _typingTimer?.cancel();
    typingName = name;
    if (name != null) {
      _typingTimer = Timer(const Duration(seconds: 4), () {
        if (_disposed) return;
        typingName = null;
        _changed();
      });
    }
    _changed();
  }

  /// Tells the host that this device is typing. Cheap and never stored.
  void notifyTyping() {
    if (!canSend) return;
    ws.send({'type': 'typing', 'roomId': roomId});
  }

  final StreamController<RoomEvent> _events = StreamController<RoomEvent>.broadcast();
  final Random _random = Random.secure();
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _joinTimer;
  Timer? _keyTimeout;
  Timer? _historyTimer;
  final Map<String, Timer> _sendTimers = {};
  /// Every room key this device holds. The first one is used for sending;
  /// all of them are tried when decrypting, so older messages still open.
  final List<_KeyEntry> _keys = [];
  /// Ids of messages already known (in memory or saved), to avoid duplicates.
  final Set<String> _ids = {};
  /// Messages waiting to be saved until they decrypt (file storage is off).
  final Set<String> _deferredSave = {};
  final Map<String, _Outgoing> _outgoing = {};
  final Map<String, _Incoming> _incomingFiles = {};
  bool _historyRequested = false;
  int _historyRetries = 0;
  _IncomingHistory? _incoming;
  bool _disposed = false;

  Stream<RoomEvent> get events => _events.stream;

  String? get selfId => ws.clientId;


  bool get joined => joinState == JoinState.joined;

  bool get hasKey => _keys.isNotEmpty;

  /// Rooms without end-to-end encryption need no key, so they can send as soon
  /// as the host accepts the join.
  bool get canSend => joined &&
      !closed &&
      (encryptionEnabled ? keyState == KeyState.ready && hasKey : true);

  /// Member count including this device; never below one once joined.
  int get memberCount => members.isEmpty ? (joined ? 1 : 0) : members.length;

  SecretKey? get _primary => _keys.isEmpty ? null : _keys.first.key;

  // -------------------------------------------------------------- startup

  /// Loads saved keys and history, then joins. Runs before join_room, so a
  /// device with stored messages shows them at once and never loses its key.
  Future<void> _init() async {
    try {
      for (final raw in await store.readRoomKeys(roomId)) {
        _keys.add(_KeyEntry(SecretKey(base64Decode(raw)), raw));
      }
      lastReadAt = await store.readLastRead(roomId);
      final saved = await store.readRecords(roomId);
      if (_disposed) return;
      await _merge(_parseRecords(saved), persist: false);
      _recountUnread();
    } catch (_) {
      // Storage problems must not block joining: the chat starts empty.
    }
    if (_disposed) return;
    if (hasKey) keyState = KeyState.ready;
    await _restoreOutbox();
    if (_disposed) return;
    _sendJoin();
  }

  // ---------------------------------------------------------------- join

  void _sendJoin() {
    joinState = JoinState.joining;
    joinError = null;
    roomMissing = false;
    _joinTimer?.cancel();
    _joinTimer = Timer(kJoinTimeout, () {
      if (joinState == JoinState.joining) _failJoin(S.t('joinTimeout'));
    });
    final token = ws.ownerTokens[roomId];
    final sent = ws.send({
      'type': 'join_room',
      'roomId': roomId,
      'publicKey': crypto.publicKeyB64,
      'ownerToken': ?token,
      'password': ?_password,
    });
    if (!sent) _failJoin(S.t('notConnected'));
    _changed();
  }

  /// Sends join_room again after a failed or timed-out join.
  void retryJoin() {
    if (closed) return;
    _sendJoin();
  }

  /// Tries the password the user typed. It is kept in memory for this session
  /// only, so a reconnect does not ask again; leaving the room drops it.
  void submitPassword(String password) {
    _password = password;
    needsPassword = false;
    passwordError = null;
    retryJoin();
  }

  /// Asks the host to set (or change) this room's password. Owner only.
  bool setRoomPassword(String password) {
    final token = ws.ownerTokens[roomId];
    if (token == null) {
      _emit(RoomEvent(S.t('passwordOnlyOwner')));
      return false;
    }
    return ws.send({
      'type': 'set_room_password',
      'roomId': roomId,
      'ownerToken': token,
      'password': password,
    });
  }

  /// Asks the host to remove this room's password. Owner only.
  bool clearRoomPassword() {
    final token = ws.ownerTokens[roomId];
    if (token == null) return false;
    return ws.send({'type': 'clear_room_password', 'roomId': roomId, 'ownerToken': token});
  }

  /// Turns end-to-end encryption for this room on or off. Owner only.
  bool setEncryption(bool enabled) {
    final token = ws.ownerTokens[roomId];
    if (token == null) return false;
    return ws.send({
      'type': 'set_room_settings',
      'roomId': roomId,
      'ownerToken': token,
      'encryptionEnabled': enabled,
    });
  }

  void _failJoin(String reason) {
    _joinTimer?.cancel();
    joinState = JoinState.failed;
    joinError = reason;
    _changed();
  }

  // ------------------------------------------------------------ messages

  void _onMessage(Map<String, dynamic> msg) {
    if (_disposed) return;
    final type = msg['type'];
    if (type == 'welcome') {
      // Clock sync (see WsService.clockSkew): the host clock minus ours, used
      // for display and ordering. Recomputed on every (re)connect.
      clockSkew = ws.clockSkew.value;
      final ci = msg['colorIndex'];
      if (ci is int) colorIndex = ci;
      _changed();
      return;
    }
    if (type == 'error') {
      final text = msg['message']?.toString() ?? S.t('connectFailed');
      final code = msg['code'];
      final needsSecret = code == 'ROOM_PASSWORD_REQUIRED' || code == 'ROOM_PASSWORD_INVALID';
      if (needsSecret && !joined) {
        // Ask for the password instead of showing a plain failure.
        _joinTimer?.cancel();
        needsPassword = true;
        passwordError = code == 'ROOM_PASSWORD_INVALID'
            ? S.t('wrongRoomPassword')
            : S.t('roomPasswordRequired');
        _password = null;
        _failJoin(S.t('roomPasswordRequired'));
        return;
      }
      if (joinState == JoinState.joining) {
        roomMissing = text == 'Room not found';
        _failJoin(text);
      } else {
        _emit(RoomEvent(text));
      }
      return;
    }
    // File chunks and acks are tied to a transfer, not a room message.
    if (type == '__binary') {
      final data = msg['data'];
      if (data is Uint8List) _onFrame(data);
      return;
    }
    if (type == 'file_ack') {
      _onFileAck(msg);
      return;
    }
    if (msg['roomId'] != roomId) return;

    switch (type) {
      case 'room_joined':
        _onJoined(msg);
        // The host is back: anything written while it was away goes out now.
        unawaited(flushOutbox());
      case 'member_joined':
        _onMemberJoined(msg);
      case 'member_left':
        _onMemberLeft(msg);
      case 'wrapped_key':
        _onWrappedKey(msg);
      case 'key_request':
        _onKeyRequest(msg);
      case 'message':
        _onIncoming(msg);
      case 'message_edited':
        _onMessageEdited(msg);
      case 'reaction':
        _onReaction(msg);
      case 'read_receipt':
        _onReadReceipt(msg);
      case 'pin_updated':
        _onPinUpdated(msg);
      case 'typing':
        if (msg['byId'] != selfId) _setTyping(msg['name']?.toString() ?? S.t('someoneTyping'));
      case 'room_deleted':
        _close();
      case 'room_renamed':
        name = msg['name']?.toString() ?? name;
        _changed();
      case 'room_settings_updated':
        deletedMessageMode = normalizeDeletedMode(msg['deletedMessageMode']);
        if (msg['roomIcon'] != null) roomIcon = normalizeRoomIcon(msg['roomIcon']);
        if (msg['encryptionEnabled'] is bool) {
          encryptionEnabled = msg['encryptionEnabled'] as bool;
        }
        _changed();
      case 'room_password_changed':
        hasPassword = msg['hasPassword'] == true;
        _changed();
      case 'member_kicked':
        _onKicked(msg);
      case 'message_deleted':
        _onMessageDeleted(msg);
      case 'file_start':
        _onFileStart(msg);
      case 'file_cancel':
        _onFileCancel(msg);
      case 'history_request':
        _serveHistory(msg);
      case 'history_unavailable':
        _onHistoryUnavailable();
      case 'history_start':
        _onHistoryStart(msg);
      case 'history_chunk':
        _onHistoryChunk(msg);
      case 'history_end':
        _onHistoryEnd(msg);
    }
  }

  Future<void> _onJoined(Map<String, dynamic> msg) async {
    try {
      _joinTimer?.cancel();
      members.clear();
      final rawMembers = msg['members'];
      if (rawMembers is List) {
        for (final raw in rawMembers) {
          if (raw is Map) {
            final member = RoomMember.fromJson(raw.cast<String, dynamic>());
            members[member.clientId] = member;
          }
        }
      }
      // The host always lists us. Still, never show a room with no members.
      final me = selfId;
      if (me != null && !members.containsKey(me)) {
        members[me] = RoomMember(clientId: me, name: '', publicKey: crypto.publicKeyB64);
      }

      // Messages deleted for everyone while this device was away.
      _applyDeletedIds(_stringList(msg['deletedMessageIds']));

      final history = _parseRecords(msg['history']);
      // Messages the host still holds that this device has never seen: they
      // arrived while we were away. That is the signal to offer a sync.
      final missing = history.any((item) => !_ids.contains(item.id));
      await _merge(history, persist: true);

      final roomName = msg['name'];
      if (roomName is String && roomName.isNotEmpty) name = roomName;
      store.rememberRoom(roomId, name).catchError((_) {});
      isOwner = msg['isOwner'] == true;
      hasPassword = msg['hasPassword'] == true;
      encryptionEnabled = msg['encryptionEnabled'] != false;
      needsPassword = false;
      passwordError = null;
      deletedMessageMode = normalizeDeletedMode(msg['deletedMessageMode']);
      roomIcon = normalizeRoomIcon(msg['roomIcon']);
      // Pinned ids and reactions synced by the host.
      pinned.clear();
      pinned.addAll(_stringList(msg['pinned']));
      _applyReactions(msg['reactions']);

      joinState = JoinState.joined;
      joinError = null;

      final keyHolderId = msg['keyHolderId'] as String?;
      if (!encryptionEnabled) {
        // Plaintext room: no key exchange at all. An old key may still be saved
        // for messages that were encrypted before the owner turned it off.
        keyState = KeyState.ready;
      } else if (keyHolderId == null) {
        // Nobody else holds the key. Use the saved one, or create a new one.
        await _createKey();
      } else if (!hasKey) {
        _awaitKey();
      }

      if (missing && members.length > 1) {
        _emit(const RoomEvent('', historyPrompt: true));
      }
    } catch (_) {
      _failJoin(S.t('joinFailed'));
      return;
    }
    _changed();
  }

  void _onMessageDeleted(Map<String, dynamic> msg) {
    final id = msg['messageId'];
    if (id is! String) return;
    _applyDeletedIds([id]);
    pinned.remove(id);
    _changed();
  }

  void _onMessageEdited(Map<String, dynamic> msg) {
    final id = msg['messageId'];
    if (id is! String) return;
    final raw = msg['message'];
    if (raw is! Map) return;
    final index = messages.indexWhere((item) => item.id == id);
    if (index < 0) return;
    final parsed = _parseRecords([raw.cast<String, dynamic>()]);
    if (parsed.isEmpty) return;
    final updated = parsed.first;
    final previous = messages[index];
    updated.edited = true;
    updated.transferProgress = previous.transferProgress;
    updated.caption = previous.caption;
    updated.reactions.addAll(previous.reactions);
    updated.mentions.addAll(previous.mentions);
    messages[index] = updated;
    _save([updated]);
    _changed();
  }

  void _onReaction(Map<String, dynamic> msg) {
    final id = msg['messageId'];
    if (id is! String) return;
    final reactions = msg['reactions'];
    if (reactions is! List) return;
    final index = messages.indexWhere((item) => item.id == id);
    if (index < 0) return;
    final item = messages[index];
    item.reactions.clear();
    for (final raw in reactions) {
      if (raw is Map) {
        final glyph = raw['glyph'];
        final sender = raw['senderId']?.toString() ?? '';
        if (glyph is String && sender.isNotEmpty) {
          item.reactions.putIfAbsent(glyph, () => []).add(sender);
        }
      }
    }
    _changed();
  }

  void _onReadReceipt(Map<String, dynamic> msg) {
    final id = msg['messageId'];
    if (id is! String) return;
    final index = messages.indexWhere((item) => item.id == id);
    if (index < 0) return;
    if (!messages[index].seenByMe) {
      messages[index].seenByMe = true;
      _changed();
    }
  }

  void _onPinUpdated(Map<String, dynamic> msg) {
    pinned.clear();
    pinned.addAll(_stringList(msg['pinned']));
    _changed();
  }

  /// Copies reactions from a synced message onto the matching message.
  void _applyReactions(Object? raw) {
    if (raw is! Map) return;
    for (final entry in raw.entries) {
      final id = entry.key.toString();
      final reactions = entry.value;
      if (reactions is! List) continue;
      final index = messages.indexWhere((item) => item.id == id);
      if (index < 0) continue;
      final item = messages[index];
      item.reactions.clear();
      for (final r in reactions) {
        if (r is Map) {
          final glyph = r['glyph'];
          final sender = r['senderId']?.toString() ?? '';
          if (glyph is String && sender.isNotEmpty) {
            item.reactions.putIfAbsent(glyph, () => []).add(sender);
          }
        }
      }
    }
  }

  void _onMemberJoined(Map<String, dynamic> msg) {
    final raw = msg['member'];
    if (raw is! Map) return;
    final member = RoomMember.fromJson(raw.cast<String, dynamic>());
    members[member.clientId] = member;
    _changed();
    // The designated holder (the oldest member) shares the room keys with the newcomer.
    if (msg['keyHolderId'] == selfId && hasKey) {
      _wrapFor(member);
    }
  }

  void _onKicked(Map<String, dynamic> msg) {
    if (msg['clientId'] == selfId) {
      _kicked();
      return;
    }
    members.remove(msg['clientId']);
    _changed();
  }

  void _onMemberLeft(Map<String, dynamic> msg) {
    members.remove(msg['clientId']);
    if (keyState == KeyState.exchanging) {
      // The holder may have left before sending the key: ask again, or take over alone.
      retryKeyExchange();
    }
    _changed();
  }

  // ------------------------------------------------------------ key flow

  /// Adds a key if this device does not hold it yet. Saves the list.
  Future<bool> _addKey(SecretKey key) async {
    final b64 = base64Encode(await key.extractBytes());
    if (_keys.any((entry) => entry.b64 == b64)) return false;
    _keys.add(_KeyEntry(key, b64));
    try {
      await store.writeRoomKeys(roomId, _keys.map((entry) => entry.b64).toList());
    } catch (_) {
      // The key still works in memory for this session.
    }
    return true;
  }

  Future<void> _createKey() async {
    if (!hasKey) {
      await _addKey(await crypto.newRoomKey());
    }
    _keyTimeout?.cancel();
    keyState = KeyState.ready;
  }

  /// Waits for a wrapped key, with a timeout so the UI never spins forever.
  void _awaitKey() {
    keyState = KeyState.exchanging;
    _keyTimeout?.cancel();
    _keyTimeout = Timer(kKeyTimeout, () {
      if (keyState == KeyState.exchanging) {
        keyState = KeyState.failed;
        _changed();
      }
    });
  }

  /// Asks the other members to send the room key again (retry button).
  /// When this device is alone, it creates the key itself.
  void retryKeyExchange() {
    if (closed || !joined || hasKey) return;
    if (members.length <= 1) {
      _createKey().then((_) => _changed());
      return;
    }
    _awaitKey();
    ws.send({'type': 'key_request', 'roomId': roomId});
    _changed();
  }

  /// For messages that show "needs an older key": asks the other members to
  /// send every room key they hold. Returns false when nobody else is here.
  bool requestKeyAgain() {
    if (closed || !joined || members.length <= 1) return false;
    return ws.send({'type': 'key_request', 'roomId': roomId});
  }

  /// Another member asked for the keys: wrap each one for them if we hold any.
  void _onKeyRequest(Map<String, dynamic> msg) {
    final requester = msg['fromId'] as String?;
    if (requester == null || requester == selfId || !hasKey) return;
    final known = members[requester];
    final publicKey = known?.publicKey ?? msg['publicKey'] as String?;
    if (publicKey == null) return;
    _wrapFor(known ?? RoomMember(clientId: requester, name: '', publicKey: publicKey));
  }

  Future<void> _wrapFor(RoomMember member) async {
    final me = selfId;
    if (me == null) return;
    for (final entry in List<_KeyEntry>.of(_keys)) {
      try {
        final wrapped = await crypto.wrapRoomKey(
          roomKey: entry.key,
          roomId: roomId,
          fromId: me,
          toId: member.clientId,
          toPublicKey: member.publicKey,
        );
        ws.send({
          'type': 'wrapped_key',
          'roomId': roomId,
          'toId': member.clientId,
          'iv': wrapped.iv,
          'ciphertext': wrapped.ciphertext,
          'mac': wrapped.mac,
        });
      } catch (_) {
        _emit(RoomEvent(S.t('keyShareFailed')));
      }
    }
  }

  Future<void> _onWrappedKey(Map<String, dynamic> msg) async {
    final fromId = msg['fromId'] as String?;
    if (msg['toId'] != selfId || fromId == null) return;
    final sender = members[fromId];
    final me = selfId;
    if (sender == null || me == null) return;
    try {
      final key = await crypto.unwrapRoomKey(
        roomId: roomId,
        fromId: fromId,
        toId: me,
        fromPublicKey: sender.publicKey,
        iv: msg['iv'] as String,
        ciphertext: msg['ciphertext'] as String,
        mac: msg['mac'] as String,
      );
      // A key we already hold changes nothing.
      if (!await _addKey(key)) return;
      _keyTimeout?.cancel();
      keyState = KeyState.ready;
      // Messages that failed with the old keys get another try with the new one.
      for (final item in messages) {
        if (item.state == ItemState.failed) item.state = ItemState.pending;
      }
      await _decryptPending();
    } catch (_) {
      // Wrong or forged key: keep waiting, another member may send a valid one.
      _emit(RoomEvent(S.t('keyReceiveFailed')));
    }
    _changed();
  }

  // ------------------------------------------------------------ chat items

  List<ChatItem> _parseRecords(Object? raw) {
    if (raw is! List) return <ChatItem>[];
    final out = <ChatItem>[];
    for (final record in raw) {
      if (record is! Map) continue;
      try {
        final json = record.cast<String, dynamic>();
        final item = ChatItem.fromJson(json);
        if (json['deleted'] == true) {
          item.state = ItemState.deleted;
        } else if (json['fileStub'] == true) {
          item.state = ItemState.unavailable;
        }
        out.add(item);
      } catch (_) {
        // Malformed record: skip it.
      }
    }
    return out;
  }

  /// Marks messages as deleted here: their content is dropped from memory and
  /// a deletion stub replaces them on disk. Ids stay known, so a copy that
  /// arrives later (history from another member) is ignored.
  void _applyDeletedIds(Iterable<String> ids) {
    final stubs = <ChatItem>[];
    for (final id in ids) {
      _ids.add(id);
      final index = messages.indexWhere((m) => m.id == id);
      if (index < 0) continue;
      final item = messages[index];
      if (item.state == ItemState.deleted) continue;
      item
        ..state = ItemState.deleted
        ..file = null
        ..text = null
        ..caption = null
        ..replyTo = null;
      final transfer = item.transferId;
      if (transfer != null) {
        _incomingFiles.remove(transfer);
        store.deleteFileBlob(roomId, transfer).catchError((_) {});
      }
      stubs.add(item);
    }
    if (stubs.isNotEmpty) _save(stubs);
  }

  List<String> _stringList(Object? raw) {
    if (raw is! List) return <String>[];
    return raw.whereType<String>().toList();
  }

  /// Adds items this device has not seen yet, keeps the list in time order,
  /// saves the new ones when [persist] is set, and decrypts what it can.
  Future<void> _merge(Iterable<ChatItem> incoming, {required bool persist}) async {
    final fresh = <ChatItem>[];
    for (final item in incoming) {
      if (_ids.add(item.id)) {
        _stamp(item);
        fresh.add(item);
      }
    }
    if (fresh.isEmpty) return;
    messages.addAll(fresh);
    _sortMessages();
    // Decrypt first: whether an item is a file is only known after decryption.
    await _decryptPending();
    if (persist) await _save(fresh);
  }

  /// Fills [ChatItem.receivedAt] when the host did not stamp the message (an
  /// older host, or a message this device created before the echo arrived).
  void _stamp(ChatItem item) {
    if (item.receivedAt != null) return;
    final skew = ws.clockSkew.value;
    if (skew == 0 && clockSkew == 0) {
      // No skew learned yet: the sender time is the best we have.
      return;
    }
    item.receivedAt = ClockSync.referenceTime(
      timestamp: item.timestamp,
      skewMs: skew != 0 ? skew : clockSkew,
      receivedAt: null,
    );
  }

  /// Sorts by the reference (host) clock, so devices with different clocks still
  /// see one order. Ties keep arrival order; the id makes it deterministic.
  void _sortMessages() {
    messages.sort((a, b) {
      final byTime = ClockSync.compare(a: a.referenceTime, b: b.referenceTime);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
  }

  /// Recomputes [unread] from the messages newer than the last read position.
  void _recountUnread() {
    if (lastReadAt <= 0) {
      unread = 0;
      return;
    }
    var count = 0;
    for (final item in messages) {
      if (item.state == ItemState.deleted) continue;
      if (isMine(item)) continue;
      if (item.referenceTime > lastReadAt) count++;
    }
    unread = count;
  }

  /// True when this message was sent by this device.
  ///
  /// The device's permanent user code decides it, not the connection id: a
  /// restart gives this device a new connection id, so a message written before
  /// the restart would otherwise look like somebody else's. The connection id is
  /// only the fallback, for a message from a client that has no user code (a
  /// browser guest) or an older host.
  bool isMine(ChatItem item) => isMessageFromMe(
        senderCode: item.senderCode,
        myCode: ws.userCode,
        senderId: item.senderId,
        myId: selfId,
      );

  /// Marks every message up to [at] (reference clock) as read on this device.
  /// The position is saved, so the badge stays cleared after a restart.
  Future<void> markRead({int? at}) async {
    final target = at ?? _newestReferenceTime();
    if (target <= lastReadAt) {
      if (unread != 0) {
        unread = 0;
        _changed();
      }
      return;
    }
    lastReadAt = target;
    unread = 0;
    try {
      await store.writeLastRead(roomId, target);
    } catch (_) {
      // The badge is still cleared for this session.
    }
    onRead?.call(target);
    _receiptForNewest();
    _changed();
  }

  /// Reference time of the newest message here, or the current reference time
  /// when the room is empty.
  int _newestReferenceTime() {
    var newest = 0;
    for (final item in messages) {
      if (item.referenceTime > newest) newest = item.referenceTime;
    }
    return newest > 0 ? newest : ws.referenceNow();
  }

  Future<void> _save(Iterable<ChatItem> items) {
    final keepFiles = saveFilesLocally();
    final ready = <ChatItem>[];
    for (final item in items) {
      final undecided = item.state == ItemState.pending || item.state == ItemState.failed;
      if (!keepFiles && undecided) {
        // Not known yet whether this is a file, so it is not written. It is saved
        // as soon as it decrypts (see _decrypt).
        _deferredSave.add(item.id);
        continue;
      }
      ready.add(item);
    }
    final records = ready.map((item) => _recordFor(item, keepFiles)).toList();
    return store.appendRecords(roomId, records).catchError((_) {});
  }

  /// The saved form of one item. Deleted items and files that are not kept
  /// become stubs with no content.
  Map<String, dynamic> _recordFor(ChatItem item, bool keepFiles) {
    final stub = <String, dynamic>{
      'id': item.id,
      'senderId': item.senderId,
      if (item.senderCode != null) 'senderCode': item.senderCode,
      'senderName': item.senderName,
      if (item.avatarId != null) 'avatarId': item.avatarId,
      'colorIndex': item.colorIndex,
      'timestamp': item.timestamp,
      'iv': '',
      'ciphertext': '',
      'mac': '',
    };
    if (item.state == ItemState.deleted) return {...stub, 'deleted': true};
    // A file stub keeps its encrypted envelope: name, type, size and caption only,
    // never the file bytes. That keeps the caption across restarts.
    final isFile = item.file != null || item.transferId != null || item.fileName != null;
    if (item.state == ItemState.unavailable || (isFile && !keepFiles)) {
      return {
        ...stub,
        if (item.ciphertext.isNotEmpty) ...{
          'iv': item.iv,
          'ciphertext': item.ciphertext,
          'mac': item.mac,
        },
        'fileStub': true,
      };
    }
    return item.toJson();
  }

  void _onIncoming(Map<String, dynamic> msg) {
    final item = ChatItem.fromJson(msg);
    final transfer = item.transferId;
    if (transfer != null) messages.removeWhere((m) => m.id == 'xfer-$transfer');
    // Our own message comes back as an echo: mark it delivered and keep it locally.
    final index = messages.indexWhere((m) => m.id == item.id);
    if (index >= 0) {
      final mine = messages[index];
      // The echo carries the host clock: use it for ordering from now on.
      if (item.receivedAt != null) mine.receivedAt = item.receivedAt;
      if (mine.sendStatus != null) {
        mine.sendStatus = SendStatus.sent;
        _sendTimers.remove(item.id)?.cancel();
        _save([mine]);
        _changed();
      }
      _sortMessages();
      return;
    }
    _merge([item], persist: true).then((_) {
      _recountUnread();
      // Another device wrote this: the app may show a badge or a notification.
      if (!isMine(item)) onMessageFromOther?.call(item);
      _changed();
    });
  }

  Future<void> _decrypt(ChatItem item) async {
    // Without any key the item stays pending until one arrives.
    if (!hasKey) return;
    for (final entry in List<_KeyEntry>.of(_keys)) {
      try {
        final plain = await crypto.decryptMessage(
          roomKey: entry.key,
          roomId: roomId,
          senderId: item.senderId,
          timestamp: item.timestamp,
          iv: item.iv,
          ciphertext: item.ciphertext,
          mac: item.mac,
        );
        _applyPlain(item, plain);
        item.state = ItemState.ready;
        if (item.transferId != null) await _attachFile(item);
        if (_deferredSave.remove(item.id)) _save([item]);
        return;
      } catch (_) {
        // Not this key: try the next one.
      }
    }
    item.state = ItemState.failed;
  }

  /// Plaintext envelope: `{\"v\":1,\"text\":...,\"replyTo\":{...}}`. Older plain
  /// text (no envelope) is shown as it is.
  void _applyPlain(ChatItem item, String plain) {
    try {
      final obj = jsonDecode(plain);
      if (obj is Map && obj['v'] == 1) {
        final reply = obj['replyTo'];
        if (reply is Map) item.replyTo = ReplyRef.fromJson(reply.cast<String, dynamic>());
        item.caption = _captionOf(obj);
        if (obj['text'] is String) {
          item.text = obj['text'] as String;
          _collectMentions(item);
          return;
        }
        final file = obj['file'];
        if (file is Map && file['data'] is! String) {
          // Chunked file: name, type and size. The bytes come as chunks (see _attachFile).
          item.fileName = file['name']?.toString() ?? 'file';
          item.fileMime = file['mime']?.toString() ?? 'application/octet-stream';
          item.fileSize = (file['size'] as num?)?.toInt() ?? 0;
          return;
        }
        if (file is Map) {
          item.file = FileRef(
            name: file['name']?.toString() ?? 'file',
            mime: file['mime']?.toString() ?? 'application/octet-stream',
            size: (file['size'] as num?)?.toInt() ?? 0,
            bytes: base64Decode(file['data'] as String),
          );
          return;
        }
      }
    } catch (_) {
      // Not a valid envelope: fall through to legacy plain text.
    }
    item.text = plain;
    _collectMentions(item);
  }

  /// Names mentioned in the decrypted text (`@name`), matched against the
  /// members of this room. Shown highlighted by the bubbles.
  void _collectMentions(ChatItem item) {
    final text = item.text;
    if (text == null || !text.contains('@')) return;
    final names = <String>{
      for (final member in members.values)
        if (member.name.trim().isNotEmpty) member.name.trim(),
      if (name.trim().isNotEmpty) name.trim(),
    };
    item.mentions
      ..clear()
      ..addAll(mentionsIn(text, names));
  }

  /// True when [item] mentions this device's display name.
  bool mentionsMe(ChatItem item) {
    final myName = ws.name;
    if (myName == null || myName.isEmpty) return false;
    for (final mentioned in item.mentions) {
      if (mentioned.toLowerCase() == myName.toLowerCase()) return true;
    }
    return false;
  }

  Future<void> _decryptPending() async {
    for (final item in List<ChatItem>.of(messages)) {
      if (item.state == ItemState.pending) {
        await _decrypt(item);
      } else if (item.state == ItemState.unavailable && item.caption == null) {
        await _readStubCaption(item);
      }
    }
  }

  /// A file stub has no bytes, but its caption is still readable: decrypt only that.
  Future<void> _readStubCaption(ChatItem item) async {
    if (!hasKey || item.ciphertext.isEmpty) return;
    for (final entry in List<_KeyEntry>.of(_keys)) {
      try {
        final plain = await crypto.decryptMessage(
          roomKey: entry.key,
          roomId: roomId,
          senderId: item.senderId,
          timestamp: item.timestamp,
          iv: item.iv,
          ciphertext: item.ciphertext,
          mac: item.mac,
        );
        final obj = jsonDecode(plain);
        if (obj is Map) item.caption = _captionOf(obj);
        return;
      } catch (_) {
        // Not this key: try the next one.
      }
    }
  }

  /// The caption in a decrypted envelope, or null when there is none.
  static String? _captionOf(Map obj) => _cleanCaption(obj['caption'] is String ? obj['caption'] as String : null);

  /// Trims a caption and limits it to [kMaxCaptionChars] characters. Empty means none.
  static String? _cleanCaption(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    return String.fromCharCodes(trimmed.runes.take(kMaxCaptionChars));
  }

  /// Encrypts and sends [text], optionally as a reply. The item appears
  /// immediately as "sending" and becomes "sent" when the host echoes it back.
  Future<void> send(String text, {ReplyRef? replyTo}) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    await _sendEnvelope({'v': 1, 'text': trimmed}, replyTo: replyTo, text: trimmed);
  }

  /// Sends a file of at most [kMaxFileBytes] in encrypted chunks. Returns an error
  /// message, or null when the transfer has started (it continues in the background).
  Future<String?> sendFile(
    String name,
    Uint8List bytes,
    String mime, {
    ReplyRef? replyTo,
    String? caption,
  }) async {
    if (bytes.length > kMaxFileBytes) return S.t('fileTooLarge');
    if (bytes.isEmpty) return S.t('fileEmpty');
    // Files ride inside the encrypted envelope; a room without encryption has
    // no envelope, so it stays text-only.
    if (!encryptionEnabled) return S.t('roomEncryptionOnlyText');
    if (!canSend) return S.t('notConnected');
    final key = _primary;
    final me = selfId;
    if (key == null || me == null) return S.t('notConnected');

    final transferId = _randomHex(16);
    final id = _newId();
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final chunks = (bytes.length + kFileChunkSize - 1) ~/ kFileChunkSize;
    final text = _cleanCaption(caption);
    // The name, type and caption travel inside the encrypted envelope, like any message.
    final meta = await crypto.encryptMessage(
      roomKey: key,
      roomId: roomId,
      senderId: me,
      timestamp: timestamp,
      plaintext: jsonEncode({
        'v': 1,
        if (replyTo != null) 'replyTo': replyTo.toJson(),
        if (text != null) 'caption': text,
        'file': {'name': name, 'mime': mime, 'size': bytes.length},
      }),
    );

    final item = ChatItem(
      id: id,
      senderId: me,
      senderCode: ws.userCode,
      senderName: '',
      timestamp: timestamp,
      iv: meta.iv,
      ciphertext: meta.ciphertext,
      mac: meta.mac,
    )
      ..state = ItemState.ready
      ..replyTo = replyTo
      ..sendStatus = SendStatus.sending
      ..transferId = transferId
      ..fileName = name
      ..fileMime = mime
      ..fileSize = bytes.length
      ..caption = text
      ..transferProgress = 0
      ..file = FileRef(name: name, mime: mime, size: bytes.length, bytes: bytes);
    messages.add(item);
    _ids.add(id);
    final out = _Outgoing(transferId, chunks);
    _outgoing[transferId] = out;
    _changed();
    unawaited(_runSend(item, out, bytes, key, me, meta));
    return null;
  }

  /// Sends the chunks with at most [kFileWindow] unacknowledged, then the envelope.
  Future<void> _runSend(
    ChatItem item,
    _Outgoing out,
    Uint8List bytes,
    SecretKey key,
    String me,
    EncryptedBlob meta,
  ) async {
    final keyBytes = Uint8List.fromList(await key.extractBytes());
    final sealed = <Uint8List>[];
    try {
      final started = ws.send({
        'type': 'file_start',
        'roomId': roomId,
        'transferId': out.id,
        'size': bytes.length,
        'chunkSize': kFileChunkSize,
        'chunks': out.chunks,
      });
      if (!started) return _failSend(item, out);

      for (var i = 0; i < out.chunks; i++) {
        while (!out.cancelled && i - out.acked >= kFileWindow) {
          await out.wait(kFileAckTimeout);
        }
        if (out.cancelled) return;
        final start = i * kFileChunkSize;
        final end = min(start + kFileChunkSize, bytes.length);
        final part = await compute(
          sealChunkJob,
          ChunkSealJob(
            key: keyBytes,
            data: Uint8List.sublistView(bytes, start, end),
            aad: _chunkAad(roomId, me, out.id, i),
            nonce: _randomBytes(12),
          ),
        );
        if (out.cancelled) return;
        sealed.add(part);
        if (!ws.sendBytes(_frame(out.id, i, part))) return _failSend(item, out);
      }

      while (!out.cancelled && out.acked < out.chunks) {
        await out.wait(kFileAckTimeout);
      }
      if (out.cancelled) return;
      _outgoing.remove(out.id);
      final ended = ws.send({
        'type': 'file_end',
        'roomId': roomId,
        'transferId': out.id,
        'id': item.id,
        'timestamp': item.timestamp,
        'iv': meta.iv,
        'ciphertext': meta.ciphertext,
        'mac': meta.mac,
      });
      if (!ended) return _failSend(item, out);

      item.transferProgress = null;
      if (saveFilesLocally()) {
        store.writeFileBlob(roomId, out.id, _joinParts(sealed)).catchError((_) => _storeFailed());
      }
      // The host echoes the message back; until then it counts as sending.
      _sendTimers[item.id] = Timer(kSendTimeout, () {
        if (item.sendStatus == SendStatus.sending) {
          item.sendStatus = SendStatus.failed;
          _changed();
        }
      });
      _changed();
    } catch (_) {
      _failSend(item, out);
    }
  }

  void _failSend(ChatItem item, _Outgoing out) {
    if (!out.cancelled) {
      out.cancel();
      ws.send({'type': 'file_cancel', 'roomId': roomId, 'transferId': out.id});
    }
    _outgoing.remove(out.id);
    item.transferProgress = null;
    item.sendStatus = SendStatus.failed;
    _changed();
  }

  /// Stops a file this device is sending. Receivers drop the partial file.
  void cancelFile(ChatItem item) {
    final id = item.transferId;
    final out = id == null ? null : _outgoing[id];
    if (out == null) return;
    _failSend(item, out);
  }

  void _onFileAck(Map<String, dynamic> msg) {
    final id = msg['transferId'];
    final index = msg['index'];
    if (id is! String || index is! int) return;
    final out = _outgoing[id];
    if (out == null) return;
    out.onAck(index);
    final item = _itemForTransfer(id);
    if (item != null) item.transferProgress = out.acked / out.chunks;
    _changed();
  }

  /// A new chunked file is starting in this room: show a placeholder with progress.
  void _onFileStart(Map<String, dynamic> msg) {
    final id = msg['transferId'];
    final from = msg['fromId'];
    final size = msg['size'];
    final chunkSize = msg['chunkSize'];
    final chunks = msg['chunks'];
    if (id is! String || from is! String || size is! int || chunkSize is! int || chunks is! int) return;
    if (from == selfId) return;
    _incomingFiles[id] = _Incoming(size: size, chunkSize: chunkSize, chunks: chunks);
    messages.add(
      ChatItem(
        id: 'xfer-$id',
        senderId: from,
        senderName: members[from]?.name ?? '',
        timestamp: DateTime.now().millisecondsSinceEpoch,
        iv: '',
        ciphertext: '',
        mac: '',
      )
        ..state = ItemState.ready
        ..transferId = id
        ..fileSize = size
        ..transferProgress = 0,
    );
    _changed();
  }

  /// One sealed chunk from a sender. Chunks arrive in order; anything else is ignored.
  void _onFrame(Uint8List data) {
    if (data.length <= kFileFrameHeader || data[0] != kFileFrameTag) return;
    final id = _hex(data, 1, 17);
    final index = ByteData.sublistView(data, 17, 21).getUint32(0, Endian.big);
    final incoming = _incomingFiles[id];
    if (incoming == null || index != incoming.parts.length || index >= incoming.chunks) return;
    incoming.parts.add(Uint8List.fromList(data.sublist(kFileFrameHeader)));
    final item = _itemForTransfer(id);
    if (item != null) item.transferProgress = incoming.parts.length / incoming.chunks;
    _changed();
  }

  void _onFileCancel(Map<String, dynamic> msg) {
    final id = msg['transferId'];
    if (id is! String) return;
    _incomingFiles.remove(id);
    final out = _outgoing.remove(id);
    out?.cancel();
    messages.removeWhere((m) => m.id == 'xfer-$id');
    for (final m in messages) {
      if (m.transferId != id) continue;
      m.transferProgress = null;
      if (out != null) m.sendStatus = SendStatus.failed;
    }
    _emit(RoomEvent(S.t('fileCancelled')));
    _changed();
  }

  ChatItem? _itemForTransfer(String id) {
    for (final m in messages) {
      if (m.transferId == id) return m;
    }
    return null;
  }

  /// Decrypts a chunked file once its envelope is known. The bytes come from the
  /// chunks in memory, or from the saved blob. Never throws; the file stays
  /// unavailable when something is missing.
  Future<void> _attachFile(ChatItem item) async {
    final id = item.transferId;
    final size = item.fileSize;
    if (id == null || size <= 0) return;
    try {
      final incoming = _incomingFiles[id];
      final chunkSize = incoming?.chunkSize ?? kFileChunkSize;
      final chunks = (size + chunkSize - 1) ~/ chunkSize;
      var parts = incoming != null && incoming.parts.length == chunks ? incoming.parts : null;
      if (parts == null) {
        final blob = await store.readFileBlob(roomId, id);
        if (blob == null) return;
        parts = _splitBlob(blob, size, chunkSize);
        if (parts == null) return;
      }

      final keys = [for (final entry in _keys) Uint8List.fromList(await entry.key.extractBytes())];
      final out = BytesBuilder(copy: false);
      for (var i = 0; i < chunks; i++) {
        final plain = await _openChunk(keys, parts[i], _chunkAad(roomId, item.senderId, id, i));
        if (plain == null) return; // Keep the chunks: a later key may open them.
        out.add(plain);
      }
      final bytes = out.takeBytes();
      if (bytes.length != size) return;

      _incomingFiles.remove(id);
      item.file = FileRef(
        name: item.fileName ?? 'file',
        mime: item.fileMime ?? 'application/octet-stream',
        size: size,
        bytes: bytes,
      );
      item.transferProgress = null;
      if (incoming != null && saveFilesLocally()) {
        await store.writeFileBlob(roomId, id, _joinParts(parts)).catchError((_) => _storeFailed());
      }
      _changed();
    } catch (_) {
      // Leave the file unavailable on this device.
    }
  }

  Future<Uint8List?> _openChunk(List<Uint8List> keys, Uint8List sealed, Uint8List aad) async {
    for (final key in keys) {
      try {
        return await compute(openChunkJob, ChunkOpenJob(key: key, sealed: sealed, aad: aad));
      } catch (_) {
        // Not this key: try the next one.
      }
    }
    return null;
  }

  /// Cuts a saved blob back into sealed chunks. Null when the sizes do not match.
  List<Uint8List>? _splitBlob(Uint8List blob, int size, int chunkSize) {
    final parts = <Uint8List>[];
    var offset = 0;
    for (var start = 0; start < size; start += chunkSize) {
      final length = min(chunkSize, size - start) + kFileChunkOverhead;
      if (offset + length > blob.length) return null;
      parts.add(Uint8List.sublistView(blob, offset, offset + length));
      offset += length;
    }
    return offset == blob.length ? parts : null;
  }

  Uint8List _joinParts(List<Uint8List> parts) {
    final out = BytesBuilder(copy: false);
    for (final part in parts) {
      out.add(part);
    }
    return out.takeBytes();
  }

  /// Chunk additional data: binds each chunk to its room, sender, transfer and position.
  Uint8List _chunkAad(String roomId, String senderId, String transferId, int index) =>
      Uint8List.fromList(utf8.encode('chunk|$roomId|$senderId|$transferId|$index'));

  Uint8List _frame(String transferId, int index, Uint8List sealed) {
    final out = Uint8List(kFileFrameHeader + sealed.length);
    out[0] = kFileFrameTag;
    for (var i = 0; i < 16; i++) {
      out[1 + i] = int.parse(transferId.substring(i * 2, i * 2 + 2), radix: 16);
    }
    ByteData.sublistView(out).setUint32(17, index, Endian.big);
    out.setRange(kFileFrameHeader, out.length, sealed);
    return out;
  }

  String _hex(Uint8List data, int start, int end) {
    final buf = StringBuffer();
    for (var i = start; i < end; i++) {
      buf.write(data[i].toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  String _randomHex(int bytes) =>
      List.generate(bytes, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

  Uint8List _randomBytes(int length) =>
      Uint8List.fromList(List<int>.generate(length, (_) => _random.nextInt(256)));

  /// Reference time of this device, corrected to the host's clock.
  int get referenceNow => ws.referenceNow();

  Future<void> _sendEnvelope(
    Map<String, dynamic> body, {
    ReplyRef? replyTo,
    String? text,
    FileRef? file,
  }) async {
    final me = selfId;
    if (!canSend || me == null) return;
    if (!encryptionEnabled) {
      await _sendPlain(body, replyTo: replyTo, text: text, me: me);
      return;
    }
    final key = _primary;
    if (key == null) return;

    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final id = _newId();
    final envelope = jsonEncode({
      ...body,
      if (replyTo != null) 'replyTo': replyTo.toJson(),
    });
    final blob = await crypto.encryptMessage(
      roomKey: key,
      roomId: roomId,
      senderId: me,
      timestamp: timestamp,
      plaintext: envelope,
    );

    final item = ChatItem(
      id: id,
      senderId: me,
      senderCode: ws.userCode,
      senderName: '',
      timestamp: timestamp,
      iv: blob.iv,
      ciphertext: blob.ciphertext,
      mac: blob.mac,
      avatarId: avatarId,
      colorIndex: colorIndex,
    )
      ..state = ItemState.ready
      ..text = text
      ..file = file
      ..replyTo = replyTo
      ..sendStatus = SendStatus.sending;
    messages.add(item);
    _ids.add(id);

    final sent = ws.send({
      'type': 'message',
      'roomId': roomId,
      'id': id,
      'avatarId': avatarId,
      'colorIndex': colorIndex,
      'iv': blob.iv,
      'ciphertext': blob.ciphertext,
      'mac': blob.mac,
      'timestamp': timestamp,
    });
    _trackSent(item, sent);
  }

  /// Sends one message of a room whose end-to-end encryption is off: plain text,
  /// no envelope. Replies, forwards and files need the envelope, so they are
  /// not available there (the UI says so).
  Future<void> _sendPlain(
    Map<String, dynamic> body, {
    ReplyRef? replyTo,
    String? text,
    FileRef? file,
    required String me,
  }) async {
    final plain = text ?? (body['text'] is String ? body['text'] as String : '');
    if (plain.isEmpty || file != null) return;
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final id = _newId();
    final item = ChatItem(
      id: id,
      senderId: me,
      senderName: '',
      timestamp: timestamp,
      iv: '',
      ciphertext: '',
      mac: '',
      senderCode: ws.userCode,
      avatarId: avatarId,
      colorIndex: colorIndex,
      encrypted: false,
    )
      ..state = ItemState.ready
      ..text = plain
      ..sendStatus = SendStatus.sending;
    messages.add(item);
    _ids.add(id);
    final sent = ws.send({
      'type': 'message',
      'roomId': roomId,
      'id': id,
      'avatarId': avatarId,
      'colorIndex': colorIndex,
      'text': plain,
      'timestamp': timestamp,
    });
    _trackSent(item, sent);
  }

  /// Marks a fresh message as waiting for the host's echo, or queues it when the
  /// connection is gone.
  void _trackSent(ChatItem item, bool sent) {
    if (!sent) {
      // No host right now: the message waits here and leaves when it is back.
      _queue(item);
    } else {
      _sendTimers[item.id] = Timer(kSendTimeout, () {
        if (item.sendStatus == SendStatus.sending) {
          item.sendStatus = SendStatus.failed;
          _changed();
        }
      });
    }
    _changed();
  }

  // ------------------------------------------------------------ offline outbox

  /// Brings back what was written while the host was away, before this screen
  /// even shows the room. The text comes from the encrypted queue on disk.
  Future<void> _restoreOutbox() async {
    try {
      final pending = await outbox.load(roomId);
      if (pending.isEmpty || _disposed) return;
      for (final saved in pending) {
        if (_ids.contains(saved.id)) continue;
        final item = ChatItem(
          id: saved.id,
          senderId: selfId ?? '',
          senderName: '',
          timestamp: saved.timestamp,
          iv: '',
          ciphertext: '',
          mac: '',
          encrypted: encryptionEnabled,
        )
          ..state = ItemState.ready
          ..text = saved.text
          ..sendStatus = SendStatus.sending
          ..queued = true;
        _ids.add(item.id);
        messages.add(item);
        _outbox.add(item);
      }
      _sortMessages();
      _changed();
    } catch (_) {
      // A broken queue must not stop the room from opening.
    }
  }

  /// Writes the queue (text only) encrypted with the device key.
  void _persistOutbox() {
    final pending = [
      for (final item in _outbox)
        if (item.text != null) PendingMessage(id: item.id, timestamp: item.timestamp, text: item.text!),
    ];
    outbox.save(roomId, pending).catchError((_) {});
  }

  /// Messages waiting for the connection, oldest first. What waits on disk is
  /// the text, sealed with the device key (see OutboxStore); the envelope is
  /// built again when the host is back, because the sender id of a new session
  /// is part of the encryption binding.
  final List<ChatItem> _outbox = [];

  /// How many of this device's messages are waiting to be sent.
  int get queuedCount => _outbox.length;

  /// The queued messages, for the retry/delete list in the composer.
  List<ChatItem> get queued => List<ChatItem>.unmodifiable(_outbox);

  void _queue(ChatItem item) {
    item
      ..sendStatus = SendStatus.sending
      ..queued = true;
    _outbox.add(item);
    _persistOutbox();
    _changed();
  }

  /// Sends what waited for the host, oldest first. Called after a (re)join, and
  /// safe to call any time.
  ///
  /// Each message is sealed again with this session's id and the current room
  /// key: a session id is part of the AAD, so an envelope from the previous
  /// connection would no longer open.
  Future<void> flushOutbox() async {
    if (_outbox.isEmpty || !canSend) return;
    final me = selfId;
    if (me == null) return;
    final key = _primary;
    for (final item in List<ChatItem>.of(_outbox)) {
      // A plaintext room sends text; a room with a key seals it again.
      if (encryptionEnabled && key != null && item.text != null) {
        final blob = await crypto.encryptMessage(
          roomKey: key,
          roomId: roomId,
          senderId: me,
          timestamp: item.timestamp,
          plaintext: jsonEncode({'v': 1, 'text': item.text}),
        );
        item
          ..senderId = me
          ..iv = blob.iv
          ..ciphertext = blob.ciphertext
          ..mac = blob.mac;
      }
      final sent = ws.send({
        'type': 'message',
        'roomId': roomId,
        'id': item.id,
        'avatarId': item.avatarId,
        'colorIndex': item.colorIndex,
        if (item.encrypted && item.ciphertext.isNotEmpty) ...{
          'iv': item.iv,
          'ciphertext': item.ciphertext,
          'mac': item.mac,
        } else
          'text': item.text ?? '',
        'timestamp': item.timestamp,
      });
      if (!sent) {
        // Still offline: the rest keep waiting.
        _persistOutbox();
        return;
      }
      _outbox.remove(item);
      item.queued = false;
      _sendTimers[item.id] = Timer(kSendTimeout, () {
        if (item.sendStatus == SendStatus.sending) {
          item.sendStatus = SendStatus.failed;
          _changed();
        }
      });
    }
    _persistOutbox();
    _save(messages.where((m) => _ids.contains(m.id)).toList());
    _changed();
  }

  /// Tries the queue again now (the retry button of the queued list).
  void retryQueued() {
    unawaited(flushOutbox());
  }

  /// Throws one queued message away, here and in the saved queue.
  void deleteQueued(String id) {
    final index = _outbox.indexWhere((item) => item.id == id);
    if (index < 0) return;
    final item = _outbox.removeAt(index);
    item.queued = false;
    messages.remove(item);
    // The record stays on disk as a deletion stub, like any deleted message.
    store.appendRecords(roomId, [
      {'id': item.id, 'senderId': item.senderId, 'senderName': item.senderName,
        'timestamp': item.timestamp, 'deleted': true},
    ]).catchError((_) {});
    _persistOutbox();
    _changed();
  }

  // -------------------------------------------------------- new message types

  /// Re-encrypts an existing message with fresh text and an IV. Returns true
  /// when the edit was sent (the host replaces the stored envelope).
  Future<bool> editMessage(ChatItem item, String text) async {
    final me = selfId;
    if (!canSend || me == null) return false;
    if (!encryptionEnabled) {
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final sent = ws.send({
        'type': 'edit_message',
        'roomId': roomId,
        'messageId': item.id,
        'text': text,
        'timestamp': timestamp,
      });
      if (!sent) return false;
      item
        ..text = text
        ..timestamp = timestamp
        ..edited = true;
      _save([item]);
      _changed();
      return true;
    }
    final key = _primary;
    if (key == null) return false;
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final envelope = jsonEncode({'v': 1, 'text': text});
    final blob = await crypto.encryptMessage(
      roomKey: key,
      roomId: roomId,
      senderId: me,
      timestamp: timestamp,
      plaintext: envelope,
    );
    final sent = ws.send({
      'type': 'edit_message',
      'roomId': roomId,
      'messageId': item.id,
      'iv': blob.iv,
      'ciphertext': blob.ciphertext,
      'mac': blob.mac,
      'timestamp': timestamp,
    });
    if (!sent) return false;
    item
      ..iv = blob.iv
      ..ciphertext = blob.ciphertext
      ..mac = blob.mac
      ..timestamp = timestamp
      ..text = text
      ..edited = true;
    _save([item]);
    _changed();
    return true;
  }

  /// Toggles a reaction glyph on a message. The glyph travels openly; the
  /// message stays encrypted. Returns false when not sent.
  bool toggleReaction(ChatItem item, String glyph) {
    if (!canSend) return false;
    return ws.send({
      'type': 'reaction',
      'roomId': roomId,
      'messageId': item.id,
      'glyph': glyph,
    });
  }

  /// Reports that this device read [item]. The host relays this only to the
  /// sender, so it never reaches a third party.
  bool sendReadReceipt(ChatItem item) {
    final target = item.senderId;
    final me = selfId;
    if (target.isEmpty || (me != null && target == me)) return false;
    if (!members.containsKey(target)) return false;
    if (_lastReceiptId == item.id) return false;
    _lastReceiptId = item.id;
    return ws.send({
      'type': 'read_receipt',
      'roomId': roomId,
      'messageId': item.id,
      'targetClientId': target,
    });
  }

  /// The last message this device told someone it had read.
  String? _lastReceiptId;

  /// Sends a receipt for the newest message from someone else, so their ticks
  /// turn into "read". Only one receipt per message is sent.
  void _receiptForNewest() {
    for (final item in messages.reversed) {
      if (!isMine(item)) {
        if (item.state == ItemState.ready) sendReadReceipt(item);
        return;
      }
    }
  }

  /// Pins or unpins a message (only the sender or the room owner).
  bool setPin(ChatItem item, bool pin) {
    if (!canSend) return false;
    return ws.send({
      'type': 'pin',
      'roomId': roomId,
      'messageId': item.id,
      'action': pin ? 'pin' : 'unpin',
    });
  }

  /// Forwards an existing message into this room: a fresh id, the same
  /// encrypted envelope, and the forward flag on. Returns false when not sent.
  Future<bool> forwardMessage(ChatItem item) async {
    final key = _primary;
    final me = selfId;
    if (!canSend || key == null || me == null) return false;
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final id = _newId();
    final blob = await crypto.encryptMessage(
      roomKey: key,
      roomId: roomId,
      senderId: me,
      timestamp: timestamp,
      plaintext: jsonEncode({'v': 1, 'forwarded': true, 'text': item.text}),
    );
    final forwarded = ChatItem(
      id: id,
      senderId: me,
      senderCode: ws.userCode,
      senderName: '',
      timestamp: timestamp,
      iv: blob.iv,
      ciphertext: blob.ciphertext,
      mac: blob.mac,
      avatarId: avatarId,
      colorIndex: colorIndex,
      forwarded: true,
    )
      ..state = ItemState.ready
      ..text = item.text
      ..file = item.file
      ..replyTo = item.replyTo
      ..sendStatus = SendStatus.sending;
    final sent = ws.send({
      'type': 'forward',
      'roomId': roomId,
      'id': id,
      'avatarId': avatarId,
      'colorIndex': colorIndex,
      'iv': blob.iv,
      'ciphertext': blob.ciphertext,
      'mac': blob.mac,
      'timestamp': timestamp,
    });
    if (!sent) return false;
    messages.add(forwarded);
    _ids.add(id);
    _sendTimers[id] = Timer(kSendTimeout, () {
      if (forwarded.sendStatus == SendStatus.sending) {
        forwarded.sendStatus = SendStatus.failed;
        _changed();
      }
    });
    _changed();
    return true;
  }

  // ------------------------------------------------------------ history

  /// Asks one other member to send the room history. Returns false when this
  /// device cannot ask (not joined, or nobody else is in the room).
  bool requestHistory() {
    if (closed || !joined || members.length <= 1) return false;
    _historyRetries = 0;
    return _sendHistoryRequest();
  }

  bool _sendHistoryRequest() {
    _historyRequested = true;
    _incoming = null;
    _historyTimer?.cancel();
    _historyTimer = Timer(kHistoryTimeout, () {
      if (_historyRequested && _incoming == null) {
        _historyRequested = false;
        _emit(RoomEvent(S.t('historyNoResponse')));
      }
    });
    final sent = ws.send({'type': 'history_request', 'roomId': roomId});
    if (!sent) {
      _historyRequested = false;
      _historyTimer?.cancel();
    }
    return sent;
  }

  /// Another member asked for the history. The records are already encrypted
  /// with the room key, so they are sent as they are, in chunks. The host
  /// relays them only to the member named in toId.
  Future<void> _serveHistory(Map<String, dynamic> msg) async {
    final to = msg['fromId'] as String?;
    if (to == null || to == selfId || !joined || closed) return;
    List<Map<String, dynamic>> records = const [];
    try {
      // Deleted records are not shared. File stubs (no bytes here) are not shared.
      final stored = (await store.readRecords(roomId))
          .where((r) => r['deleted'] != true && r['fileStub'] != true)
          .toList();
      records = [];
      for (final record in stored) {
        final transfer = record['transferId'];
        if (transfer is! String) {
          records.add(record);
          continue;
        }
        // A file travels with its saved blob (sealed chunks) and its size.
        // A file without a blob here is not shared.
        final blob = await store.readFileBlob(roomId, transfer).catchError((_) => null);
        final index = messages.indexWhere((m) => m.transferId == transfer);
        final size = index < 0 ? 0 : messages[index].fileSize;
        if (blob == null || size <= 0) continue;
        records.add({...record, 'size': size, 'blob': base64Encode(blob)});
      }
    } catch (_) {
      return;
    }
    final batches = _batch(records);
    ws.send({'type': 'history_start', 'roomId': roomId, 'toId': to, 'chunks': batches.length});
    for (var i = 0; i < batches.length; i++) {
      ws.send({
        'type': 'history_chunk',
        'roomId': roomId,
        'toId': to,
        'seq': i,
        'records': batches[i],
      });
    }
    ws.send({'type': 'history_end', 'roomId': roomId, 'toId': to, 'chunks': batches.length});
  }

  /// Splits records into chunks of about [kHistoryChunkChars]. A single large
  /// file record may make a chunk larger on its own.
  List<List<Map<String, dynamic>>> _batch(List<Map<String, dynamic>> records) {
    final batches = <List<Map<String, dynamic>>>[];
    var current = <Map<String, dynamic>>[];
    var size = 0;
    for (final record in records) {
      final length = ((record['ciphertext'] as String?)?.length ?? 0) +
          ((record['blob'] as String?)?.length ?? 0);
      if (current.isNotEmpty && size + length > kHistoryChunkChars) {
        batches.add(current);
        current = <Map<String, dynamic>>[];
        size = 0;
      }
      current.add(record);
      size += length;
    }
    if (current.isNotEmpty) batches.add(current);
    return batches;
  }

  void _onHistoryUnavailable() {
    if (!_historyRequested) return;
    _historyRequested = false;
    _historyTimer?.cancel();
    _emit(RoomEvent(S.t('historyUnavailable')));
  }

  void _onHistoryStart(Map<String, dynamic> msg) {
    // Only history we asked for is accepted.
    if (!_historyRequested) return;
    _historyTimer?.cancel();
    final chunks = msg['chunks'];
    _incoming = _IncomingHistory(chunks is int ? chunks : 0);
  }

  Future<void> _onHistoryChunk(Map<String, dynamic> msg) async {
    final session = _incoming;
    if (session == null) return;
    final seq = msg['seq'];
    if (seq is int) session.seen.add(seq);
    final raw = msg['records'];
    if (raw is List) {
      for (final record in raw) {
        if (record is Map) await _acceptHistoryFile(record.cast<String, dynamic>());
      }
    }
    await _merge(_parseRecords(raw), persist: true);
    _changed();
  }

  /// A history record may carry its file's saved bytes (sealed chunks). They are
  /// kept the way a live transfer keeps them: written to the blob store when
  /// files are saved here, otherwise held in memory for this session. The record
  /// is then decrypted as usual (see _attachFile). Never throws.
  Future<void> _acceptHistoryFile(Map<String, dynamic> record) async {
    final transferId = record['transferId'];
    final size = record['size'];
    final blob = record['blob'];
    if (transferId is! String || size is! int || size <= 0 || blob is! String) return;
    // Already have this file's bytes: nothing to store.
    if (messages.any((m) => m.transferId == transferId && m.file != null)) return;
    try {
      final bytes = base64Decode(blob);
      final parts = _splitBlob(bytes, size, kFileChunkSize);
      if (parts == null) return;
      if (saveFilesLocally()) {
        await store.writeFileBlob(roomId, transferId, bytes).catchError((_) => _storeFailed());
      } else {
        final incoming = _Incoming(size: size, chunkSize: kFileChunkSize, chunks: parts.length);
        incoming.parts.addAll(parts);
        _incomingFiles[transferId] = incoming;
      }
    } catch (_) {
      // Bad or missing bytes: the file stays unavailable on this device.
    }
  }

  void _onHistoryEnd(Map<String, dynamic> msg) {
    final session = _incoming;
    if (session == null) return;
    _incoming = null;
    _historyRequested = false;
    if (session.seen.length >= session.expectedChunks) {
      _historyRetries = 0;
      _emit(RoomEvent(S.t('historySynced')));
      return;
    }
    // Some chunks did not arrive: ask once more. Saved records are not duplicated.
    if (_historyRetries < 1) {
      _historyRetries++;
      _sendHistoryRequest();
      return;
    }
    _emit(RoomEvent(S.t('historyIncomplete')));
  }

  /// Deletes this room's history from this device. Keys stay, so the room
  /// still opens later. Nothing is sent to the host or to other members.
  Future<void> clearLocalHistory() async {
    _ids.clear();
    messages.clear();
    _incoming = null;
    _historyRequested = false;
    _historyTimer?.cancel();
    _changed();
    try {
      await store.clearHistory(roomId);
    } catch (_) {
      // Nothing saved yet, or the file is busy: the memory copy is already cleared.
    }
  }

  /// Removes a message on this device only. Nothing is sent to the host.
  void deleteForMe(ChatItem item) {
    _applyDeletedIds([item.id]);
    _changed();
  }

  /// Removes a message for everyone. The sender can delete their own message;
  /// the owner (with the owner token) can delete anyone's. Returns false when
  /// not allowed or offline. The item disappears when the host echoes it back.
  bool deleteForEveryone(ChatItem item) {
    if (!joined || closed) return false;
    final mine = item.senderId == selfId;
    if (mine) {
      return ws.send({'type': 'delete_message', 'roomId': roomId, 'messageId': item.id});
    }
    final token = ws.ownerTokens[roomId];
    if (!canManage || token == null) return false;
    return ws.send({
      'type': 'delete_message',
      'roomId': roomId,
      'messageId': item.id,
      'ownerToken': token,
    });
  }

  // ------------------------------------------------------------ leaving

  /// Tells the host we are leaving and drops the keys from memory.
  /// Saved keys stay on this device.
  void leave() {
    if (joined && !closed) {
      ws.send({'type': 'leave_room', 'roomId': roomId});
    }
    closed = true;
    _keys.clear();
    // The password is not kept: coming back asks for it again.
    _password = null;
    // Queued messages already left do not need to wait on disk anymore.
    _persistOutbox();
  }

  /// Removes the room's keys and history from this device.
  /// Recreates this room on the host with the same id (its key is still saved
  /// on this device). This device becomes the owner.
  ///
  /// The host refuses a room it deleted (a tombstone): that is [RestoreResult.deleted],
  /// and the caller should remove the room from this device. If the room is already
  /// live on the host, this device simply joins it.
  Future<RestoreResult> restore(String name) async {
    if (closed) return RestoreResult.failed;
    final done = Completer<RestoreResult>();
    final sub = ws.messages.listen((msg) {
      if (done.isCompleted) return;
      if (msg['type'] == 'error') {
        final text = msg['message']?.toString();
        if (text == 'Room was deleted') {
          done.complete(RestoreResult.deleted);
        } else if (text == 'Room already exists') {
          done.complete(RestoreResult.joinExisting);
        } else {
          done.complete(RestoreResult.failed);
        }
      } else if (msg['type'] == 'room_created') {
        final room = msg['room'];
        if (room is Map && room['id'] == roomId) done.complete(RestoreResult.restored);
      }
    });
    ws.restoringRooms.add(roomId);
    try {
      if (!ws.send({'type': 'create_room', 'name': name, 'restoreRoomId': roomId})) return RestoreResult.failed;
      final result = await done.future.timeout(kJoinTimeout, onTimeout: () => RestoreResult.failed);
      if (result == RestoreResult.restored || result == RestoreResult.joinExisting) _sendJoin();
      return result;
    } finally {
      ws.restoringRooms.remove(roomId);
      await sub.cancel();
    }
  }

  /// Removes every local trace of this room: keys, saved messages, history and
  /// name. If joined, this device first leaves the room on the host.
  void deleteFromDevice() {
    if (joined) leave();
    closed = true;
    _forgetRoom();
    _keyTimeout?.cancel();
    _joinTimer?.cancel();
    _historyTimer?.cancel();
    _cancelSendTimers();
    members.clear();
    messages.clear();
    _ids.clear();
    _deferredSave.clear();
    _changed();
  }

  void _forgetRoom() {
    _keys.clear();
    store.deleteRoom(roomId).catchError((_) {});
    outbox.clear(roomId).catchError((_) {});
  }

  void _close() {
    closed = true;
    _forgetRoom();
    _keyTimeout?.cancel();
    _joinTimer?.cancel();
    _historyTimer?.cancel();
    _cancelSendTimers();
    members.clear();
    messages.clear();
    _ids.clear();
    _emit(RoomEvent(S.t('roomClosed'), roomClosed: true));
    _changed();
  }

  /// This device was removed from the room by its owner.
  void _kicked() {
    closed = true;
    _forgetRoom();
    _keyTimeout?.cancel();
    _joinTimer?.cancel();
    _historyTimer?.cancel();
    _cancelSendTimers();
    members.clear();
    messages.clear();
    _ids.clear();
    _emit(RoomEvent(S.t('youWereRemoved'), roomClosed: true));
    _changed();
  }

  // ------------------------------------------------------------ owner

  /// True when this device can manage the room: it is the owner connection
  /// and holds the owner token.
  bool get canManage => isOwner && joined && !closed && ws.ownerTokens.containsKey(roomId);

  /// Sends an owner-only command with the owner token. False when not allowed or offline.
  bool _ownerSend(Map<String, dynamic> payload) {
    final token = ws.ownerTokens[roomId];
    if (!canManage || token == null) return false;
    return ws.send({...payload, 'roomId': roomId, 'ownerToken': token});
  }

  bool renameRoom(String newName) => _ownerSend({'type': 'rename_room', 'newName': newName.trim()});

  /// Owner only: how deleted messages look for everyone in this room.
  bool setDeletedMessageMode(String mode) =>
      _ownerSend({'type': 'set_room_settings', 'deletedMessageMode': normalizeDeletedMode(mode)});

  /// Anything other than 'hide' is the default, 'placeholder'.
  static String normalizeDeletedMode(Object? value) => value == 'hide' ? 'hide' : 'placeholder';

  /// Owner only: sets the room logo. The host checks the owner token and the id.
  bool setRoomIcon(String icon) {
    if (!kRoomIconIds.contains(icon)) return false;
    return _ownerSend({'type': 'set_room_settings', 'roomIcon': icon});
  }

  /// Unknown or missing logo ids fall back to the default logo.
  static String normalizeRoomIcon(Object? value) =>
      value is String && kRoomIconIds.contains(value) ? value : kDefaultRoomIcon;

  bool kickMember(String clientId) => _ownerSend({'type': 'kick_member', 'targetClientId': clientId});

  /// Deletes the room for everyone. The room closes for this device too.
  bool deleteRoom() {
    final sent = _ownerSend({'type': 'delete_room'});
    if (sent) {
      // Nothing to tell the host on leave any more.
      closed = true;
      _forgetRoom();
      _changed();
    }
    return sent;
  }

  void _cancelSendTimers() {
    for (final timer in _sendTimers.values) {
      timer.cancel();
    }
    _sendTimers.clear();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _emit(RoomEvent event) {
    if (!_disposed && !_events.isClosed) _events.add(event);
  }

  /// A file's data could not be written to this device's storage. Tell the user:
  /// the file still works in this session, but will not be there after a restart.
  void _storeFailed() {
    _emit(RoomEvent(S.t('fileNotStored')));
  }

  String _newId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  @override
  void dispose() {
    _disposed = true;
    _typingTimer?.cancel();
    _keyTimeout?.cancel();
    _joinTimer?.cancel();
    _historyTimer?.cancel();
    _cancelSendTimers();
    _sub?.cancel();
    _keys.clear();
    _events.close();
    super.dispose();
  }
}
