// Local chat host written in Dart: the same WebSocket protocol as
// server/index.js (protocol version 4), so Android phones can host a room
// without Node.js. Pure Dart (dart:io only), so it can run in tests too.
//
// Rooms and messages live ONLY in memory. The only thing written to disk is
// the list of deleted-room tombstones (when a file path is given).
// The server never sees plaintext: it stores and relays encrypted envelopes.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'guest_page.dart';

const int kServerProtocolVersion = 4;

const int _maxMessagesPerRoom = 100;
const int _maxNameLength = 32;
const int _maxRoomNameLength = 50;
// A 10 MB file travels as chunks now, but a legacy message still fits here.
const int _maxCipherLength = 19000000;
const int _maxRoomCipherChars = 64000000;
const int _maxWsPayloadBytes = 32 * 1024 * 1024;
const int _maxHistoryChunkChars = _maxCipherLength + 1024 * 1024;
// A file record in history may carry its saved blob (base64 of sealed chunks).
const int _maxFileBlobChars = 19000000;
const int _maxWrappedKeyLength = 256;
// Room passwords (access control, independent of end-to-end encryption): only a
// salted PBKDF2 hash is kept, never the password. PBKDF2 is the secure KDF the
// pure-Dart host can run on every device (the Node host uses scrypt).
const int _minRoomPassword = 4;
const int _maxRoomPassword = 64;
const int _passwordSaltBytes = 16;
const int _passwordHashBytes = 32;
const int _passwordIterations = 120000;
// A message in a room without end-to-end encryption is plain text.
const int _maxPlaintextLength = 20000;

// Game lobbies: a room can host lobbies for games this build does not ship yet.
// The host keeps the seats and the rules in memory; no game logic lives here.
const int _minLobbyCapacity = 1;
const int _maxLobbyCapacity = 32;
const int _defaultLobbyMin = 2;
const int _defaultLobbyMax = 8;
const int _maxGameIdLength = 64;

/// Chess: the longest game the host keeps, the reasons it accepts and how much
/// slack a claimed flag gets (the same numbers as server/index.js).
const int _maxChessMoves = 600;
const int _chessGraceMs = 2500;
const Set<String> _chessReasons = {
  'checkmate',
  'stalemate',
  'fiftyMove',
  'threefold',
  'insufficientMaterial',
  'timeout',
  'resignation',
  'agreement',
  'abandoned',
};
const int _maxLobbiesPerRoom = 16;
const int _maxTombstones = 5000;
const int _maxFileBytes = 10 * 1024 * 1024;
const int _fileChunkMin = 256 * 1024;
const int _fileChunkMax = 512 * 1024;
const int _fileFrameTag = 0x46;
const int _fileFrameHeader = 1 + 16 + 4;
// How members see deleted messages; set per room by its owner (same as server/index.js).
const List<String> _deletedMessageModes = ['placeholder', 'hide'];
// Room logos the owner can pick from (same list as server/index.js).
const List<String> _roomIcons = [
  'chat', 'star', 'bolt', 'heart', 'leaf', 'moon', 'sun', 'rocket', 'shield', 'fire', 'music', 'book',
];
const int _fileChunkOverhead = 12 + 16;
const int _maxTransfersPerClient = 2;
const int _maxFileMetaChars = 4096;
const int _x25519Bytes = 32;
const int _aesIvBytes = 12;
const int _aesMacBytes = 16;

final RegExp _roomIdPattern =
    RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
final RegExp _fileIdPattern = RegExp(r'^[0-9a-f]{32}$');
// A device's permanent user code: "U-" plus 6 to 16 letters or digits.
final RegExp _userCodePattern = RegExp(r'^U-[A-Za-z0-9]{6,16}$');
// A bundled avatar id (av_01 .. av_50).
final RegExp _avatarIdPattern = RegExp(r'^av_(?:0[1-9]|[1-4][0-9]|50)$');
final RegExp _base64Re = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');

/// Identity colours. Same list as server/index.js; the server picks one at
/// join and keeps it stable for the device.
const List<int> _identityColors = [
  0xFF2AABEE, 0xFF229ED9, 0xFF0EA5E9, 0xFF3B82F6, 0xFF6366F1, 0xFF8B5CF6,
  0xFFA855F7, 0xFFD946EF, 0xFFEC4899, 0xFFF43F5E, 0xFFF59E0B, 0xFFF97316,
  0xFFEF4444, 0xFF10B981, 0xFF14B8A6, 0xFF06B6D4, 0xFF60A5FA, 0xFF34D399,
  0xFFA3E635, 0xFFFBBF24, 0xFFFB7185, 0xFFC084FC, 0xFF2DD4BF, 0xFF4ADE80,
  0xFFFACC15, 0xFFFB923C, 0xFFF87171, 0xFF38BDF8, 0xFF818CF8, 0xFFC084FC,
  0xFFF472B6, 0xFF34D399, 0xFF60D394, 0xFF7DD3FC, 0xFFA78BFA, 0xFFF0ABFC,
  0xFF22D3EE, 0xFF84CC16, 0xFFEAB308, 0xFFF97316, 0xFFFB2D6E, 0xFFC026D3,
  0xFF4F46E5, 0xFF0EA5E9, 0xFF10B981, 0xFFF59E0B, 0xFFEC4899, 0xFF8B5CF6,
  0xFF06B6D4, 0xFF16A34A, 0xFFDC2626, 0xFF9333EA, 0xFF0891B2, 0xFFCA8A04,
];
// The palette length can't be a const expression, so it is read at run time;
// it stays equal to IDENTITY_COLORS.length in server/index.js.
int get _identityColorCount => _identityColors.length;

/// True when [value] is base64 that decodes to exactly [bytes] bytes.
bool _isBase64OfLength(Object? value, int bytes) {
  if (value is! String || value.isEmpty || !_base64Re.hasMatch(value)) return false;
  try {
    return base64Decode(value).length == bytes;
  } catch (_) {
    return false;
  }
}

/// True when [value] is a non-empty base64 string no longer than [maxChars].
bool _isBase64Bounded(Object? value, int maxChars) {
  return value is String &&
      value.isNotEmpty &&
      value.length <= maxChars &&
      _base64Re.hasMatch(value);
}

/// An integer JSON number (JavaScript has one number type, so 1.0 counts).
int? _asInt(Object? value) {
  if (value is int) return value;
  if (value is double && value == value.truncateToDouble() && value.abs() <= 9007199254740991) {
    return value.toInt();
  }
  return null;
}

String _cleanName(Object? value, int maxLength) {
  if (value is! String) return '';
  final trimmed = value.trim();
  return trimmed.length > maxLength ? trimmed.substring(0, maxLength) : trimmed;
}

/// Stable identity colour index for a device. Derived from the permanent user
/// code when one exists (so it survives reconnects), otherwise from the
/// per-connection clientId (same rule as server/index.js).
int _pickColorIndex(String clientId, String? userCode) {
  final basis = userCode != null && _userCodePattern.hasMatch(userCode) ? userCode : clientId;
  var sum = 0;
  for (var i = 0; i < basis.length; i++) {
    sum = ((sum * 31 + basis.codeUnitAt(i)) & 0xFFFFFFFF);
  }
  return sum % _identityColorCount;
}

/// Normalises an avatar id; a malformed value becomes null (no avatar).
String? _normalizeAvatarId(Object? value) {
  return value is String && _avatarIdPattern.hasMatch(value) ? value : null;
}

class _Client {
  _Client(this.id, this.ws);

  final String id;
  final WebSocket ws;
  String? name;
  String? publicKey;
  String? roomId;
  String? userCode;
  String? avatarId;
  int colorIndex = 0;

  /// True for a browser connection (it sends an Origin header). Browser
  /// connections are guests: they may chat but not manage rooms.
  bool browser = false;
}

/// Management commands a browser guest may not send (same list as server/index.js).
const Set<String> _guestBlockedTypes = {
  // A guest may chat and send files, nothing else: no room of its own, no
  // management, no rules of a room.
  'create_room',
  'delete_room',
  'set_room_settings',
  'rename_room',
  'kick_member',
  'delete_message',
  'set_room_password',
  'clear_room_password',
  // Guests are chat and files only: no games, not even as a watcher.
  'chess_move',
  'chess_command',
  'game_lobby_create',
  'game_lobby_join',
  'game_lobby_queue',
  'game_lobby_leave',
  'game_lobby_start',
  'game_lobby_delete',
  'game_lobby_watch',
};

/// Headers for the guest page (same as server/index.js).
const Map<String, String> _guestPageHeaders = {
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
  'Content-Security-Policy':
      "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self' ws: wss:; img-src 'self'; base-uri 'none'; form-action 'none'",
};

/// Shown instead of the guest page when the built page is empty or missing
/// (the same fallback as server/index.js).
const String kGuestPageMissingHtml = '''
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>L Chat — guest page unavailable</title>
<style>
  body { font-family: system-ui, sans-serif; margin: 0; padding: 32px; background: #eef1fe; color: #101828; }
  main { max-width: 520px; margin: 0 auto; background: #fff; border-radius: 14px; padding: 20px 22px; }
  code { background: #f1f5f9; border-radius: 6px; padding: 2px 6px; }
  p { line-height: 1.7; }
</style></head>
<body><main>
  <h1>Guest page is not built</h1>
  <p>The chat server is running, but the browser guest page is missing from this build.</p>
  <p>Build it with <code>node scripts/build-guest-page.js</code>.</p>
  <p>The app itself connects over WebSocket and is not affected.</p>
</main></body></html>''';

class _Member {
  _Member(this.clientId, this.name, this.publicKey,
      {this.userCode, this.avatarId, this.colorIndex = 0, this.guest = false});

  final String clientId;
  final String name;
  final String publicKey;
  final String? userCode;
  final String? avatarId;
  final int colorIndex;
  /// A browser connection: chat and files only, badged as a guest.
  final bool guest;
}

class _Transfer {
  _Transfer(this.senderId, this.chunkSize, this.chunks);

  final String senderId;
  final int chunkSize;
  final int chunks;
  int next = 0;
}

/// One game lobby: who plays, who waits in the queue and who watches.
class _Lobby {
  _Lobby({
    required this.lobbyId,
    required this.roomId,
    required this.gameId,
    required this.adminId,
    required this.minPlayers,
    required this.maxPlayers,
    required this.createdAt,
  });

  final String lobbyId;
  final String roomId;
  final String gameId;
  String adminId;
  final int minPlayers;
  final int maxPlayers;
  final int createdAt;
  String status = 'waiting';
  final List<String> players = [];
  final List<String> queue = [];
  final List<String> spectators = [];

  /// Settings the table was created with (a chess time control).
  Map<String, dynamic> options = {};

  /// The game played at this table, once it starts (chess only for now).
  _ChessGame? chess;
}

/// One chess game, as the host keeps it: the move list, whose turn it is, both
/// clocks and the result. The board rules live in the app; the host referees
/// turn order, clocks, seats and endings.
class _ChessGame {
  _ChessGame({
    required this.whiteId,
    required this.blackId,
    required this.initialMs,
    required this.incrementMs,
  })  : clockWhite = initialMs,
        clockBlack = initialMs,
        moveAt = DateTime.now().millisecondsSinceEpoch,
        startedAt = DateTime.now().millisecondsSinceEpoch;

  static const String startFen = 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1';

  String? whiteId;
  String? blackId;
  String fen = startFen;
  final List<Map<String, dynamic>> moves = [];
  String turn = 'w';
  int clockWhite;
  int clockBlack;
  final int incrementMs;
  int moveAt;
  final int startedAt;
  Map<String, dynamic>? result;
  String? drawOfferBy;
  String? rematchOfferBy;
  final Set<String> rematchAsked = {};

  bool get hasClock => clockWhite > 0 || clockBlack > 0;

  int remaining(String color) {
    final base = color == 'w' ? clockWhite : clockBlack;
    final elapsed = turn == color ? DateTime.now().millisecondsSinceEpoch - moveAt : 0;
    return base - (elapsed < 0 ? 0 : elapsed);
  }
}

class _Room {
  _Room({
    required this.id,
    required this.name,
    required this.ownerToken,
    required this.ownerId,
  });

  final String id;
  String name;
  final String ownerToken;
  String ownerId;
  final Map<String, _Member> members = {};
  List<Map<String, dynamic>> messages = [];
  final Set<String> deletedMessageIds = {};
  final Map<String, _Transfer> transfers = {};
  String deletedMessageMode = 'placeholder';
  String roomIcon = 'chat';
  /// End-to-end encryption for this room (on unless the owner turned it off).
  bool encryptionEnabled = true;
  /// Salted password hash; both null when the room has no password.
  List<int>? passwordSalt;
  List<int>? passwordHash;
  final List<String> pinned = [];
  final Map<String, List<Map<String, dynamic>>> reactions = {};
}

/// The chat host. Create it, then call [start]; call [stop] to close everything.
class ChatServer {
  ChatServer({
    this.port = 8080,
    this.host = '0.0.0.0',
    this.roomCipherBudget = _maxRoomCipherChars,
    this.tombstoneFile,
  });

  final int port;
  final String host;
  final int roomCipherBudget;

  /// Where deleted-room tombstones are saved. Null keeps them in memory only.
  final String? tombstoneFile;

  HttpServer? _http;
  final Map<String, _Client> _clients = {};
  final Map<String, _Room> _rooms = {};
  /// lobbyId -> lobby (in memory only, like the rooms).
  final Map<String, _Lobby> _lobbies = {};
  final Set<String> _deletedRoomIds = {};
  final Random _rng = Random.secure();

  /// The port actually listening (useful when [port] is 0 in tests).
  int get boundPort => _http?.port ?? port;

  bool get isRunning => _http != null;

  Future<void> start() async {
    if (_http != null) return;
    _deletedRoomIds.addAll(_loadTombstones());
    final http = await HttpServer.bind(host, port);
    _http = http;
    http.listen(_onRequest, onError: (_) {});
  }

  Future<void> stop() async {
    final http = _http;
    _http = null;
    for (final client in _clients.values.toList()) {
      try {
        await client.ws.close();
      } catch (_) {
        // Already closed.
      }
    }
    _clients.clear();
    _rooms.clear();
    await http?.close(force: true);
  }

  // ------------------------------------------------------------ connections

  void _onRequest(HttpRequest request) {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      _servePage(request);
      return;
    }
    // A browser always sends Origin on a WebSocket connection; the app does not.
    final browser = request.headers.value('origin') != null;
    WebSocketTransformer.upgrade(request).then((ws) => _onConnection(ws, browser: browser), onError: (_) {});
  }

  /// Plain GET: the guest web page on `/` (or `/guest`). Everything else is 404.
  ///
  /// A missing guest page answers 503 with a short page that explains how to
  /// build it: the WebSocket protocol never depends on the page, and serving it
  /// must never take the server down (same rule as server/index.js).
  void _servePage(HttpRequest request) {
    final response = request.response;
    try {
      if (request.method == 'GET' && (request.uri.path == '/' || request.uri.path == '/guest')) {
        response.headers.contentType = ContentType('text', 'html', charset: 'utf-8');
        _guestPageHeaders.forEach(response.headers.set);
        if (kGuestPageHtml.isEmpty) {
          response.statusCode = HttpStatus.serviceUnavailable;
          response.write(kGuestPageMissingHtml);
        } else {
          response.statusCode = HttpStatus.ok;
          response.write(kGuestPageHtml);
        }
      } else {
        response.statusCode = HttpStatus.notFound;
        response.write('Not found');
      }
    } catch (_) {
      // A broken page response must not reach the chat protocol.
      try {
        response.statusCode = HttpStatus.internalServerError;
        response.write('Error');
      } catch (_) {
        // The response is already gone.
      }
    }
    response.close().catchError((_) {});
  }

  void _onConnection(WebSocket ws, {bool browser = false}) {
    final client = _Client(_uuid(), ws)..browser = browser;
    _clients[client.id] = client;
    ws.listen(
      (data) => _onData(client, data),
      onDone: () => _onClose(client.id),
      onError: (_) => _onClose(client.id),
      cancelOnError: true,
    );
  }

  void _onClose(String clientId) {
    _leaveCurrentRoom(clientId);
    _clients.remove(clientId);
  }

  void _onData(_Client client, Object? data) {
    if (data is List<int>) {
      _handleFileChunk(client, data is Uint8List ? data : Uint8List.fromList(data));
      return;
    }
    if (data is! String) return;
    if (data.length > _maxWsPayloadBytes) return _sendError(client, 'Message too large');
    final Object? parsed;
    try {
      parsed = jsonDecode(data);
    } catch (_) {
      return _sendError(client, 'Invalid message');
    }
    if (parsed is! Map<String, dynamic>) return _sendError(client, 'Invalid message');
    // The dispatch is async (password hashing); a failure must not take the
    // host down with it.
    unawaited(_dispatch(client, parsed).catchError((Object error) {
      _sendError(client, 'Invalid message');
    }));
  }

  void _send(_Client client, Map<String, dynamic> payload) {
    try {
      if (client.ws.readyState == WebSocket.open) client.ws.add(jsonEncode(payload));
    } catch (_) {
      // The socket closed while sending. Cleanup happens in onDone.
    }
  }

  void _sendError(_Client client, String message, {String? code}) {
    _send(client, {'type': 'error', 'message': message, if (code != null) 'code': code});
  }

  void _broadcastAll(Map<String, dynamic> payload) {
    for (final client in _clients.values.toList()) {
      _send(client, payload);
    }
  }

  void _broadcastToRoom(_Room room, Map<String, dynamic> payload, {String? exceptClientId}) {
    for (final clientId in room.members.keys.toList()) {
      if (clientId == exceptClientId) continue;
      final client = _clients[clientId];
      if (client != null) _send(client, payload);
    }
  }

  // ------------------------------------------------------------ dispatch

  Future<void> _dispatch(_Client client, Map<String, dynamic> data) async {
    final type = data['type'];
    final clientId = client.id;

    // Only "join" is allowed before the client has a name and public key.
    if (type == 'join') {
      final name = _cleanName(data['name'], _maxNameLength);
      if (name.isEmpty) return _sendError(client, 'Name is required');
      if (!_isBase64OfLength(data['publicKey'], _x25519Bytes)) {
        return _sendError(client, 'Invalid public key');
      }
      client.name = name;
      client.publicKey = data['publicKey'] as String;
      // Optional and kept only when well-formed; older apps send no code.
      final code = data['userCode'];
      client.userCode = code is String && _userCodePattern.hasMatch(code) ? code : null;
      client.avatarId = _normalizeAvatarId(data['avatarId']);
      // Recompute the identity colour once the stable user code is known.
      client.colorIndex = _pickColorIndex(clientId, client.userCode);
      return _send(client, {
        'type': 'welcome',
        'clientId': clientId,
        'protocol': kServerProtocolVersion,
        'deletedRoomIds': _deletedRoomIds.toList(),
        'serverTime': DateTime.now().millisecondsSinceEpoch,
        'colorIndex': client.colorIndex,
      });
    }

    if (client.name == null) return _sendError(client, 'Join first');
    if (client.browser && _guestBlockedTypes.contains(type)) {
      return _sendError(client, 'Guests cannot manage rooms');
    }

    switch (type) {
      case 'list_rooms':
        return _send(client, {
          'type': 'rooms',
          'rooms': _rooms.values.map(_roomSummary).toList(),
          'deletedRoomIds': _deletedRoomIds.toList(),
        });

      case 'create_room':
        return await _createRoom(client, data);

      case 'join_room':
        return await _joinRoom(client, data);

      case 'delete_room': {
        // Owner only. Removes the room, its messages and its members.
        final room = _rooms[data['roomId']];
        if (room == null) return _sendError(client, 'Room not found');
        if (!_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the room owner can do this');
        }
        for (final memberId in room.members.keys) {
          final member = _clients[memberId];
          if (member != null) member.roomId = null;
        }
        // A deleted room takes its lobbies with it.
        _lobbies.removeWhere((_, lobby) => lobby.roomId == room.id);
        room.members.clear();
        room.messages = [];
        _rooms.remove(room.id);
        _rememberDeletedRoom(room.id);
        return _broadcastAll({'type': 'room_deleted', 'roomId': room.id});
      }

      case 'set_room_settings': {
        // Owner only. Changes the room's logo and/or how deleted messages show.
        // Applies to every member, and is announced to them with both values.
        final room = _rooms[data['roomId']];
        if (room == null) return _sendError(client, 'Room not found');
        if (!_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the room owner can do this');
        }
        final hasMode = data.containsKey('deletedMessageMode');
        final hasIcon = data.containsKey('roomIcon');
        final hasEncryption = data.containsKey('encryptionEnabled');
        if (!hasMode && !hasIcon && !hasEncryption) {
          return _sendError(client, 'Nothing to change');
        }
        final encryption = data['encryptionEnabled'];
        if (hasEncryption && encryption is! bool) {
          return _sendError(client, 'Invalid encryption setting');
        }
        final mode = data['deletedMessageMode'];
        if (hasMode && (mode is! String || !_deletedMessageModes.contains(mode))) {
          return _sendError(client, 'Invalid deleted message mode');
        }
        final icon = data['roomIcon'];
        if (hasIcon && (icon is! String || !_roomIcons.contains(icon))) {
          return _sendError(client, 'Invalid room icon');
        }
        if (mode is String) room.deletedMessageMode = mode;
        if (icon is String) room.roomIcon = icon;
        if (encryption is bool) {
          // Stored messages keep their own shape; the flag decides how new ones
          // travel, and turning it back on does not re-encrypt history.
          room.encryptionEnabled = encryption;
        }
        return _broadcastToRoom(room, {
          'type': 'room_settings_updated',
          'roomId': room.id,
          'deletedMessageMode': room.deletedMessageMode,
          'roomIcon': room.roomIcon,
          'encryptionEnabled': room.encryptionEnabled,
        });
      }

      case 'set_room_password': {
        // Owner only. Members already inside stay; only the next join needs the
        // new password.
        final room = _rooms[data['roomId']];
        if (room == null) return _sendError(client, 'Room not found');
        if (!_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the room owner can do this');
        }
        final password = data['password'];
        if (password is! String || password.length < _minRoomPassword) {
          return _sendError(client, 'The password is too short', code: 'PASSWORD_TOO_SHORT');
        }
        if (password.length > _maxRoomPassword) {
          return _sendError(client, 'The password is too long', code: 'PASSWORD_TOO_LONG');
        }
        await _setRoomPassword(room, password);
        return _broadcastToRoom(room, {
          'type': 'room_password_changed',
          'roomId': room.id,
          'hasPassword': true,
        });
      }

      case 'clear_room_password': {
        // Owner only. The room becomes open to join again.
        final room = _rooms[data['roomId']];
        if (room == null) return _sendError(client, 'Room not found');
        if (!_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the room owner can do this');
        }
        room.passwordHash = null;
        room.passwordSalt = null;
        return _broadcastToRoom(room, {
          'type': 'room_password_changed',
          'roomId': room.id,
          'hasPassword': false,
        });
      }

      case 'rename_room': {
        final room = _rooms[data['roomId']];
        if (room == null) return _sendError(client, 'Room not found');
        if (!_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the room owner can do this');
        }
        final name = _cleanName(data['newName'], _maxRoomNameLength);
        if (name.isEmpty) return _sendError(client, 'Room name is required');
        room.name = name;
        return _broadcastAll({'type': 'room_renamed', 'roomId': room.id, 'name': name});
      }

      case 'kick_member': {
        final room = _rooms[data['roomId']];
        if (room == null) return _sendError(client, 'Room not found');
        if (!_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the room owner can do this');
        }
        final targetId = data['targetClientId'];
        if (targetId is! String || !room.members.containsKey(targetId)) {
          return _sendError(client, 'Target is not a member of this room');
        }
        if (targetId == room.ownerId) return _sendError(client, 'The owner cannot be removed');
        // Send before removing so the target gets the notice too.
        _broadcastToRoom(room, {'type': 'member_kicked', 'roomId': room.id, 'clientId': targetId});
        room.members.remove(targetId);
        final target = _clients[targetId];
        if (target != null) target.roomId = null;
        return;
      }

      case 'leave_room':
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        return _leaveCurrentRoom(clientId);

      // ------------------------------------------------------- game lobbies
      // A lobby groups members of one room for a game this build does not ship
      // yet: the host only keeps the seats and the rules.

      case 'game_lobby_list': {
        final room = _rooms[client.roomId];
        if (room == null) return _sendError(client, 'You are not in a room');
        return _send(client, {
          'type': 'game_lobbies',
          'roomId': room.id,
          'lobbies': _lobbyList(room),
        });
      }

      case 'game_lobby_create': {
        final room = _rooms[client.roomId];
        if (room == null) return _sendError(client, 'You are not in a room');
        final gameId = data['gameId'];
        if (gameId is! String || gameId.isEmpty || gameId.length > _maxGameIdLength) {
          return _sendError(client, 'Invalid game id');
        }
        if (_lobbyList(room).length >= _maxLobbiesPerRoom) {
          return _sendError(client, 'Too many lobbies in this room');
        }
        final minPlayers = data.containsKey('minPlayers') ? _asInt(data['minPlayers']) : _defaultLobbyMin;
        final maxPlayers = data.containsKey('maxPlayers') ? _asInt(data['maxPlayers']) : _defaultLobbyMax;
        if (minPlayers == null || maxPlayers == null ||
            minPlayers < _minLobbyCapacity || maxPlayers > _maxLobbyCapacity ||
            minPlayers > maxPlayers) {
          return _sendError(client, 'Invalid lobby capacity');
        }
        final lobby = _Lobby(
          lobbyId: _uuid(),
          roomId: room.id,
          gameId: gameId,
          adminId: client.id,
          minPlayers: minPlayers,
          maxPlayers: maxPlayers,
          createdAt: DateTime.now().millisecondsSinceEpoch,
        )..options = _normalizeLobbyOptions(data['options']);
        lobby.players.add(client.id);
        _refreshLobbyStatus(lobby);
        _lobbies[lobby.lobbyId] = lobby;
        // The creator gets the lobby id back; the room hears about it.
        _send(client, {'type': 'game_lobby_created', 'lobby': _lobbyView(lobby)});
        _broadcastLobby(lobby);
        _broadcastLobbies(room);
        return;
      }

      case 'game_lobby_join': {
        final lobby = _lobbyForClient(client, data['lobbyId']);
        if (lobby == null) return;
        if (_lobbySeat(lobby, client.id) != null) {
          return _send(client, {'type': 'game_lobby_state', 'lobby': _lobbyView(lobby)});
        }
        // A game in progress can only be watched.
        final wantsSpectator = data['spectator'] == true ||
            lobby.status == 'playing' || lobby.status == 'finished';
        if (wantsSpectator) {
          lobby.spectators.add(client.id);
        } else if (lobby.players.length < lobby.maxPlayers) {
          lobby.players.add(client.id);
          _refreshLobbyStatus(lobby);
        } else {
          // Full: the newcomer waits in the queue for a free seat.
          lobby.queue.add(client.id);
          _refreshLobbyStatus(lobby);
        }
        _broadcastLobby(lobby);
        final lobbyRoom = _rooms[lobby.roomId];
        if (lobbyRoom != null) _broadcastLobbies(lobbyRoom);
        return;
      }

      case 'game_lobby_queue': {
        final lobby = _lobbyForClient(client, data['lobbyId']);
        if (lobby == null) return;
        if (lobby.status == 'playing' || lobby.status == 'finished') {
          return _sendError(client, 'The game already started');
        }
        if (_lobbySeat(lobby, client.id) != null) {
          return _sendError(client, 'You are already in this lobby');
        }
        if (lobby.players.length < lobby.maxPlayers) {
          lobby.players.add(client.id);
        } else {
          lobby.queue.add(client.id);
        }
        _refreshLobbyStatus(lobby);
        _broadcastLobby(lobby);
        final lobbyRoom = _rooms[lobby.roomId];
        if (lobbyRoom != null) _broadcastLobbies(lobbyRoom);
        return;
      }

      case 'game_lobby_leave': {
        final lobby = _lobbyForClient(client, data['lobbyId']);
        if (lobby == null) return;
        if (_lobbySeat(lobby, client.id) == null) {
          return _sendError(client, 'You are not in this lobby');
        }
        lobby.players.remove(client.id);
        lobby.queue.remove(client.id);
        lobby.spectators.remove(client.id);
        if (lobby.players.isEmpty && lobby.queue.isEmpty) {
          // Nobody left to play: the lobby closes instead of lingering.
          return _closeLobby(lobby, 'empty');
        }
        _fillLobbySeats(lobby);
        _broadcastLobby(lobby);
        final lobbyRoom = _rooms[lobby.roomId];
        if (lobbyRoom != null) _broadcastLobbies(lobbyRoom);
        return;
      }

      case 'game_lobby_start': {
        final lobby = _lobbyForClient(client, data['lobbyId']);
        if (lobby == null) return;
        if (!_requireLobbyAdmin(client, lobby)) return;
        // A finished chess table starts the next game with the colours swapped.
        final rematch = lobby.gameId == 'chess' && lobby.status == 'finished';
        if (!rematch && (lobby.status == 'playing' || lobby.status == 'finished')) {
          return _sendError(client, 'The game already started');
        }
        if (lobby.players.length < lobby.minPlayers) {
          return _sendError(client, 'Not enough players');
        }
        lobby.status = 'playing';
        // Everyone still waiting for a seat watches from now on.
        lobby.spectators.addAll(lobby.queue);
        lobby.queue.clear();
        if (lobby.gameId == 'chess') {
          _startChess(lobby, swapColours: rematch);
          _broadcastChess(lobby);
        }
        _broadcastLobby(lobby);
        final lobbyRoom = _rooms[lobby.roomId];
        if (lobbyRoom != null) _broadcastLobbies(lobbyRoom);
        return;
      }

      // ------------------------------------------------------------- chess

      case 'chess_move': {
        final lobby = _chessLobbyFor(client, data['lobbyId']);
        if (lobby == null) return;
        final chess = lobby.chess!;
        if (chess.result != null) return _sendError(client, 'The game is over');
        if (lobby.status != 'playing') return _sendError(client, 'The game has not started');
        final colour = _chessColour(lobby, client.id);
        if (colour == null) return _sendError(client, 'Only the players can move');
        if (chess.turn != colour) return _sendError(client, 'It is not your turn');
        final from = _asInt(data['from']);
        final to = _asInt(data['to']);
        if (from == null || to == null || from < 0 || from > 63 || to < 0 || to > 63 || from == to) {
          return _sendError(client, 'Invalid move');
        }
        final rawPromo = data['promo'];
        final promo = rawPromo is String ? rawPromo.toLowerCase() : null;
        if (promo != null && !const ['q', 'r', 'b', 'n'].contains(promo)) {
          return _sendError(client, 'Invalid promotion');
        }
        if (chess.moves.length >= _maxChessMoves) {
          return _finishChess(lobby, {
            'winner': null,
            'reason': 'fiftyMove',
            'by': client.id,
          });
        }
        if (chess.hasClock) {
          final left = chess.remaining(colour);
          if (left <= 0) {
            return _finishChess(lobby, {
              'winner': colour == 'w' ? 'b' : 'w',
              'reason': 'timeout',
              'by': client.id,
            });
          }
          final next = left + chess.incrementMs;
          if (colour == 'w') {
            chess.clockWhite = next;
          } else {
            chess.clockBlack = next;
          }
        }
        final move = <String, dynamic>{'from': from, 'to': to};
        if (promo != null) move['promo'] = promo;
        final san = data['san'];
        if (san is String && san.length <= 12) move['san'] = san;
        chess.moves.add(move);
        final fen = data['fen'];
        if (fen is String && fen.length <= 120) chess.fen = fen;
        chess.turn = colour == 'w' ? 'b' : 'w';
        chess.moveAt = DateTime.now().millisecondsSinceEpoch;
        chess.drawOfferBy = null;
        final claimed = data['result'];
        if (claimed is Map) {
          final reason = claimed['reason'];
          if (reason is String && _chessReasons.contains(reason)) {
            return _finishChess(lobby, {
              'winner': reason == 'checkmate' ? colour : null,
              'reason': reason,
              'by': client.id,
            });
          }
        }
        _broadcastChess(lobby);
        return;
      }

      case 'chess_command': {
        final lobby = _chessLobbyFor(client, data['lobbyId']);
        if (lobby == null) return;
        final chess = lobby.chess!;
        final colour = _chessColour(lobby, client.id);
        if (colour == null && lobby.adminId != client.id) {
          return _sendError(client, 'Only the players can do this');
        }
        final action = data['action'];
        switch (action) {
          case 'resign':
            if (colour == null || chess.result != null) return;
            return _finishChess(lobby, {
              'winner': colour == 'w' ? 'b' : 'w',
              'reason': 'resignation',
              'by': client.id,
            });
          case 'draw_offer':
            if (colour == null || chess.result != null) return;
            chess.drawOfferBy = client.id;
            _broadcastChess(lobby);
            return;
          case 'draw_accept':
            if (colour == null || chess.result != null) return;
            final offerBy = chess.drawOfferBy;
            if (offerBy == null || offerBy == client.id) {
              return _sendError(client, 'No draw was offered');
            }
            return _finishChess(lobby, {
              'winner': null,
              'reason': 'agreement',
              'by': client.id,
            });
          case 'draw_decline':
            if (colour == null || chess.result != null) return;
            chess.drawOfferBy = null;
            _broadcastChess(lobby);
            return;
          case 'finish':
            if (colour == null || chess.result != null) return;
            final reason = data['reason'];
            if (reason is! String || !_chessReasons.contains(reason)) {
              return _sendError(client, 'Unknown reason');
            }
            var winner = data['winner'] == 'w' ? 'w' : (data['winner'] == 'b' ? 'b' : null);
            if (reason == 'checkmate' && winner == null) winner = colour;
            if (reason == 'timeout' && winner != null) {
              final loser = winner == 'w' ? 'b' : 'w';
              if (chess.remaining(loser) > _chessGraceMs) {
                return _sendError(client, 'That clock has time left');
              }
            } else if (const ['checkmate', 'stalemate', 'fiftyMove', 'threefold',
                'insufficientMaterial'].contains(reason)) {
              if (colour == chess.turn) return _sendError(client, 'Not the side that moved');
              if (reason == 'checkmate' && winner != colour) {
                return _sendError(client, 'A win is the mover\'s');
              }
            }
            return _finishChess(lobby, {
              'winner': winner,
              'reason': reason,
              'by': client.id,
            });
          case 'rematch':
            if (colour == null) return;
            chess.rematchOfferBy = client.id;
            chess.rematchAsked.add(client.id);
            final white = chess.whiteId;
            final black = chess.blackId;
            if (white != null && black != null &&
                chess.rematchAsked.contains(white) &&
                chess.rematchAsked.contains(black)) {
              lobby.status = 'playing';
              _startChess(lobby, swapColours: true);
              _broadcastChess(lobby);
              _broadcastLobby(lobby);
              final room = _rooms[lobby.roomId];
              if (room != null) _broadcastLobbies(room);
              return;
            }
            _broadcastChess(lobby);
            return;
          case 'abort':
            if (chess.result != null) return;
            return _finishChess(lobby, {
              'winner': colour == null ? null : (colour == 'w' ? 'b' : 'w'),
              'reason': 'abandoned',
              'by': client.id,
            });
          case 'sync':
            return _send(client, {
              'type': 'chess_state',
              'roomId': lobby.roomId,
              'lobbyId': lobby.lobbyId,
              'chess': _chessView(lobby),
            });
          default:
            return _sendError(client, 'Unknown chess action');
        }
      }

      case 'game_lobby_watch': {
        final lobby = _lobbyForClient(client, data['lobbyId']);
        if (lobby == null) return;
        if (_lobbySeat(lobby, client.id) != null) {
          return _send(client, {'type': 'game_lobby_state', 'lobby': _lobbyView(lobby)});
        }
        lobby.spectators.add(client.id);
        _broadcastLobby(lobby);
        final room = _rooms[lobby.roomId];
        if (room != null) _broadcastLobbies(room);
        if (lobby.chess != null) {
          return _send(client, {
            'type': 'chess_state',
            'roomId': lobby.roomId,
            'lobbyId': lobby.lobbyId,
            'chess': _chessView(lobby),
          });
        }
        return;
      }

      case 'game_lobby_delete': {
        final lobby = _lobbyForClient(client, data['lobbyId']);
        if (lobby == null) return;
        if (!_requireLobbyAdmin(client, lobby)) return;
        return _closeLobby(lobby, 'deleted');
      }

      case 'game_lobby_state': {
        final lobby = _lobbyForClient(client, data['lobbyId']);
        if (lobby == null) return;
        return _send(client, {'type': 'game_lobby_state', 'lobby': _lobbyView(lobby)});
      }

      case 'message':
        return _message(client, data);

      case 'delete_message':
        return _deleteMessage(client, data);

      case 'file_start':
        return _fileStart(client, data);

      case 'file_cancel': {
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        final room = _rooms[client.roomId];
        final transfer = room?.transfers[data['transferId']];
        if (room == null || transfer == null || transfer.senderId != clientId) {
          return _sendError(client, 'Unknown file transfer');
        }
        return _dropTransfer(room, data['transferId'] as String, 'cancelled');
      }

      case 'file_end':
        return _fileEnd(client, data);

      case 'wrapped_key':
        return _wrappedKey(client, data);

      case 'key_request': {
        // The server only relays the request; it never sees key material.
        final room = _rooms[client.roomId];
        if (room == null || client.roomId != data['roomId']) {
          return _sendError(client, 'You are not in this room');
        }
        final member = room.members[clientId]!;
        return _broadcastToRoom(
          room,
          {'type': 'key_request', 'roomId': room.id, 'fromId': clientId, 'publicKey': member.publicKey},
          exceptClientId: clientId,
        );
      }

      case 'history_request': {
        final room = _rooms[client.roomId];
        if (room == null || client.roomId != data['roomId']) {
          return _sendError(client, 'You are not in this room');
        }
        final member = room.members[clientId]!;
        final responder = _pickHistoryResponder(room, clientId);
        if (responder == null) {
          return _send(client, {'type': 'history_unavailable', 'roomId': room.id});
        }
        final target = _clients[responder];
        if (target == null) return;
        return _send(target, {
          'type': 'history_request',
          'roomId': room.id,
          'fromId': clientId,
          'publicKey': member.publicKey,
        });
      }

      case 'history_start':
      case 'history_chunk':
      case 'history_end':
        return _relayHistory(client, data, type as String);

      case 'edit_message': {
        // Only the sender (or the owner) may edit. The client re-encrypts the
        // text with a fresh IV; the server replaces the stored envelope.
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        final room = _rooms[data['roomId']];
        final messageId = data['messageId'];
        if (room == null || messageId is! String) return _sendError(client, 'Invalid message');
        final index = room.messages.indexWhere((m) => m['id'] == messageId);
        if (index < 0) return _sendError(client, 'Message not found');
        if (room.messages[index]['senderId'] != client.id && !_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the sender or the room owner can edit this message');
        }
        final timestamp = _asInt(data['timestamp']);
        if (timestamp == null || timestamp <= 0) return _sendError(client, 'Invalid timestamp');
        final edited = Map<String, dynamic>.from(room.messages[index]);
        // Same rule as a new message: the room's own shape decides.
        if (!room.encryptionEnabled) {
          final text = data['text'];
          if (text is! String || text.isEmpty || text.length > _maxPlaintextLength) {
            return _sendError(client, 'Invalid message text');
          }
          edited
            ..remove('iv')
            ..remove('ciphertext')
            ..remove('mac')
            ..['text'] = text
            ..['encrypted'] = false;
        } else {
          if (!_isBase64OfLength(data['iv'], _aesIvBytes) ||
              !_isBase64OfLength(data['mac'], _aesMacBytes) ||
              !_isBase64Bounded(data['ciphertext'], _maxCipherLength)) {
            return _sendError(client, 'Invalid encrypted message');
          }
          edited
            ..remove('text')
            ..['iv'] = data['iv']
            ..['ciphertext'] = data['ciphertext']
            ..['mac'] = data['mac']
            ..['encrypted'] = true;
        }
        edited['timestamp'] = timestamp;
        room.messages[index] = edited;
        return _broadcastToRoom(room, {
          'type': 'message_edited', 'roomId': room.id, 'messageId': messageId, 'message': edited,
        });
      }

      case 'reaction': {
        // A quick reaction. The glyph travels openly; the message stays encrypted.
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        final room = _rooms[data['roomId']];
        final messageId = data['messageId'];
        if (room == null || messageId is! String) return _sendError(client, 'Invalid message');
        final glyph = data['glyph'];
        if (glyph is! String || glyph.length > 16) return _sendError(client, 'Invalid reaction');
        if (room.messages.indexWhere((m) => m['id'] == messageId) < 0) {
          return _sendError(client, 'Message not found');
        }
        final react = <String, dynamic>{
          'roomId': room.id, 'messageId': messageId,
          'senderId': client.id, 'senderName': client.name,
          'avatarId': client.avatarId, 'colorIndex': client.colorIndex,
          'glyph': glyph, 'timestamp': DateTime.now().millisecondsSinceEpoch,
        };
        final list = room.reactions[messageId] ?? <Map<String, dynamic>>[];
        final existing = list.indexWhere((r) => r['senderId'] == client.id);
        if (existing >= 0) {
          if (list[existing]['glyph'] == glyph) {
            list.removeAt(existing);
          } else {
            list[existing] = react;
          }
        } else {
          list.add(react);
        }
        if (list.isEmpty) {
          room.reactions.remove(messageId);
        } else {
          room.reactions[messageId] = list;
        }
        return _broadcastToRoom(room, {
          'type': 'reaction', 'roomId': room.id, 'messageId': messageId, 'reactions': list,
        });
      }

      case 'typing': {
        // "Is typing" is relayed to the rest of the room and never stored.
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        final room = _rooms[client.roomId];
        if (room == null) return _sendError(client, 'Room not found');
        _broadcastToRoom(
          room,
          {'type': 'typing', 'roomId': room.id, 'byId': client.id, 'name': client.name},
          exceptClientId: client.id,
        );
        return;
      }

      case 'read_receipt': {
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        final room = _rooms[data['roomId']];
        final messageId = data['messageId'];
        if (room == null || messageId is! String) return _sendError(client, 'Invalid message');
        final targetId = data['targetClientId'];
        if (targetId is! String || !room.members.containsKey(targetId)) {
          return _sendError(client, 'Target is not a member of this room');
        }
        final target = _clients[targetId];
        if (target != null) {
          _send(target, {
            'type': 'read_receipt', 'roomId': room.id, 'messageId': messageId, 'byId': client.id,
          });
        }
        return;
      }

      case 'pin': {
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        final room = _rooms[data['roomId']];
        final messageId = data['messageId'];
        if (room == null || messageId is! String) return _sendError(client, 'Invalid message');
        Map<String, dynamic>? target;
        for (final m in room.messages) {
          if (m['id'] == messageId) {
            target = m;
            break;
          }
        }
        if (target == null) return _sendError(client, 'Message not found');
        if (target['senderId'] != client.id && !_isOwnerToken(room, data['ownerToken'])) {
          return _sendError(client, 'Only the sender or the room owner can pin this message');
        }
        if (data['action'] == 'unpin') {
          room.pinned.remove(messageId);
        } else if (!room.pinned.contains(messageId) && room.pinned.length < 10) {
          room.pinned.add(messageId);
        } else if (room.pinned.length >= 10) {
          return _sendError(client, 'Too many pinned messages');
        }
        return _broadcastToRoom(room, {
          'type': 'pin_updated', 'roomId': room.id, 'pinned': room.pinned.toList(),
        });
      }

      case 'forward': {
        if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
        final room = _rooms[data['roomId']];
        if (room == null) return _sendError(client, 'Room not found');
        final id = data['id'];
        if (id is! String || id.isEmpty || id.length > 64) return _sendError(client, 'Invalid message id');
        final timestamp = _asInt(data['timestamp']);
        if (timestamp == null || timestamp <= 0) return _sendError(client, 'Invalid timestamp');
        if (!_isBase64OfLength(data['iv'], _aesIvBytes) ||
            !_isBase64OfLength(data['mac'], _aesMacBytes) ||
            !_isBase64Bounded(data['ciphertext'], _maxCipherLength)) {
          return _sendError(client, 'Invalid encrypted message');
        }
        final message = <String, dynamic>{
          'id': id,
          'roomId': room.id,
          'senderId': client.id,
          'senderName': client.name,
          'senderCode': client.userCode,
          'avatarId': client.avatarId,
          'colorIndex': client.colorIndex,
          // Badges travel with the message so old history keeps them.
          'senderGuest': client.browser,
          'senderOwner': room.ownerId == client.id,
          'timestamp': timestamp,
          'receivedAt': DateTime.now().millisecondsSinceEpoch,
          'iv': data['iv'],
          'ciphertext': data['ciphertext'],
          'mac': data['mac'],
          'transferId': data['transferId'],
          'forwarded': true,
        };
        _storeMessage(room, message);
        return _broadcastToRoom(room, {'type': 'message', ...message});
      }

      default:
        return _sendError(client, 'Unknown message type');
    }
  }

  Future<void> _createRoom(_Client client, Map<String, dynamic> data) async {
    final name = _cleanName(data['name'], _maxRoomNameLength);
    if (name.isEmpty) return _sendError(client, 'Room name is required');
    // Restoring a room this device still has locally: same id, new owner.
    // Refused when the room is live or was deleted by its owner.
    var roomId = _uuid();
    if (data.containsKey('restoreRoomId')) {
      final restore = data['restoreRoomId'];
      if (restore is! String || !_roomIdPattern.hasMatch(restore)) {
        return _sendError(client, 'Invalid room id');
      }
      if (_rooms.containsKey(restore)) return _sendError(client, 'Room already exists');
      if (_deletedRoomIds.contains(restore)) return _sendError(client, 'Room was deleted');
      roomId = restore;
    }
    // Optional password: an access check only, independent of encryption.
    final rawPassword = data['password'];
    if (rawPassword != null && rawPassword is! String) {
      return _sendError(client, 'Invalid password');
    }
    final password = rawPassword is String && rawPassword.isNotEmpty ? rawPassword : null;
    if (password != null && password.length < _minRoomPassword) {
      return _sendError(client, 'The password is too short', code: 'PASSWORD_TOO_SHORT');
    }
    if (password != null && password.length > _maxRoomPassword) {
      return _sendError(client, 'The password is too long', code: 'PASSWORD_TOO_LONG');
    }
    // End-to-end encryption is on by default; turning it off means this host can
    // read the messages, which the clients say out loud.
    final encryption = data['encryptionEnabled'];
    if (encryption != null && encryption is! bool) {
      return _sendError(client, 'Invalid encryption setting');
    }
    // Joining the new room leaves any previous one.
    _leaveCurrentRoom(client.id);
    final room = _Room(
      id: roomId,
      name: name,
      ownerToken: _randomToken(24),
      ownerId: client.id,
    )..encryptionEnabled = encryption is bool ? encryption : true;
    if (password != null) {
      await _setRoomPassword(room, password);
    }
    _rooms[room.id] = room;
    room.members[client.id] = _Member(
      client.id, client.name!, client.publicKey!,
      userCode: client.userCode, avatarId: client.avatarId, colorIndex: client.colorIndex,
      guest: client.browser,
    );
    client.roomId = room.id;
    _send(client, {
      'type': 'room_created',
      'room': _roomSummary(room),
      // Only the creator ever receives the owner token.
      'ownerToken': room.ownerToken,
    });
  }

  Future<void> _joinRoom(_Client client, Map<String, dynamic> data) async {
    final room = _rooms[data['roomId']];
    if (room == null) return _sendError(client, 'Room not found');
    if (!_isBase64OfLength(data['publicKey'], _x25519Bytes)) {
      return _sendError(client, 'Invalid public key');
    }
    // A password-protected room answers nothing (no members, no history, no key
    // exchange) until the password is right. Members already inside keep their
    // access, so changing the password never kicks them out.
    if (room.passwordHash != null && client.roomId != room.id) {
      final given = data['password'];
      if (given is! String || given.isEmpty) {
        return _sendError(client, 'This room needs a password', code: 'ROOM_PASSWORD_REQUIRED');
      }
      if (!await _passwordMatches(room, given)) {
        return _sendError(client, 'Wrong room password', code: 'ROOM_PASSWORD_INVALID');
      }
    }
    // Presenting the owner token (e.g. after a reconnect) restores ownership.
    _claimOwnership(room, client.id, data['ownerToken']);
    final isOwner = room.ownerId == client.id;

    // Already a member: answer with the current state, nothing re-broadcast.
    if (client.roomId == room.id) {
      final member = room.members[client.id];
      if (member != null) {
        room.members[client.id] = _Member(member.clientId, member.name, data['publicKey'] as String,
          userCode: client.userCode, avatarId: client.avatarId, colorIndex: client.colorIndex,
          guest: client.browser);
      }
      final holder = room.ownerId == client.id && room.members.length == 1
          ? null
          : _keyHolderFor(room, client.id);
      return _send(client, _roomJoinedPayload(room, holder, isOwner));
    }
    // Joining a room leaves the previous one.
    _leaveCurrentRoom(client.id);

    final keyHolderId = _keyHolderFor(room, client.id);
    final member = _Member(client.id, client.name!, data['publicKey'] as String,
      userCode: client.userCode, avatarId: client.avatarId, colorIndex: client.colorIndex,
      // A browser connection is a guest: the clients show a badge for it.
      guest: client.browser);
    room.members[client.id] = member;
    client.roomId = room.id;

    _send(client, _roomJoinedPayload(room, keyHolderId, isOwner));
    _broadcastToRoom(
      room,
      {
        'type': 'member_joined',
        'roomId': room.id,
        'member': _memberPublicView(room, member),
        'keyHolderId': keyHolderId,
      },
      exceptClientId: client.id,
    );
  }

  void _message(_Client client, Map<String, dynamic> data) {
    if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
    final id = data['id'];
    if (id is! String || id.isEmpty || id.length > 64) return _sendError(client, 'Invalid message id');
    final timestamp = _asInt(data['timestamp']);
    if (timestamp == null || timestamp <= 0) return _sendError(client, 'Invalid timestamp');
    final room = _rooms[client.roomId];
    if (room == null) return _sendError(client, 'Room not found');

    // The room decides: encrypted rooms take only envelopes, rooms with
    // end-to-end encryption turned off take plain text.
    final plain = data.containsKey('text');
    if (!room.encryptionEnabled) {
      if (!plain) return _sendError(client, 'This room is not encrypted: send text');
      final text = data['text'];
      if (text is! String || text.isEmpty || text.length > _maxPlaintextLength) {
        return _sendError(client, 'Invalid message text');
      }
    } else {
      if (plain) return _sendError(client, 'Plaintext messages are not accepted');
      if (!_isBase64OfLength(data['iv'], _aesIvBytes) ||
          !_isBase64OfLength(data['mac'], _aesMacBytes) ||
          !_isBase64Bounded(data['ciphertext'], _maxCipherLength)) {
        return _sendError(client, 'Invalid encrypted message');
      }
    }

    final message = <String, dynamic>{
      'id': id,
      'roomId': room.id,
      'senderId': client.id,
      'senderName': client.name,
      'senderCode': client.userCode,
      'avatarId': client.avatarId,
      'colorIndex': client.colorIndex,
      'timestamp': timestamp,
      // receivedAt is the server clock: clients order and display by it, so
      // devices with different clocks still see one order.
      'receivedAt': DateTime.now().millisecondsSinceEpoch,
      // One shape per message: either an envelope or plain text.
      if (plain) ...{
        'text': data['text'],
        'encrypted': false,
      } else ...{
        'iv': data['iv'],
        'ciphertext': data['ciphertext'],
        'mac': data['mac'],
        'encrypted': true,
      },
    };
    _storeMessage(room, message);
    _broadcastToRoom(room, {'type': 'message', ...message});
  }

  /// Keeps the room's history within its count and memory budget: the oldest go first.
  void _storeMessage(_Room room, Map<String, dynamic> message) {
    room.messages.add(message);
    if (room.messages.length > _maxMessagesPerRoom) {
      room.messages.removeRange(0, room.messages.length - _maxMessagesPerRoom);
    }
    var total = room.messages.fold<int>(0, (n, m) => n + _messageSize(m));
    while (room.messages.length > 1 && total > roomCipherBudget) {
      total -= _messageSize(room.messages.removeAt(0));
    }
  }

  void _deleteMessage(_Client client, Map<String, dynamic> data) {
    if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
    final room = _rooms[data['roomId']];
    final messageId = data['messageId'];
    if (room == null || messageId is! String) return _sendError(client, 'Invalid message');
    final index = room.messages.indexWhere((m) => m['id'] == messageId);
    if (index < 0) return _sendError(client, 'Message not found');
    final isSender = room.messages[index]['senderId'] == client.id;
    if (!isSender && !_isOwnerToken(room, data['ownerToken'])) {
      return _sendError(client, 'Only the sender or the room owner can delete this message');
    }
    room.messages.removeAt(index);
    _addCapped(room.deletedMessageIds, messageId);
    _broadcastToRoom(room, {'type': 'message_deleted', 'roomId': room.id, 'messageId': messageId});
  }

  void _fileStart(_Client client, Map<String, dynamic> data) {
    if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
    final room = _rooms[client.roomId];
    if (room == null) return _sendError(client, 'Room not found');
    final transferId = data['transferId'];
    if (transferId is! String || !_fileIdPattern.hasMatch(transferId)) {
      return _sendError(client, 'Invalid transfer id');
    }
    final size = _asInt(data['size']);
    if (size == null || size <= 0 || size > _maxFileBytes) {
      return _sendError(client, 'File is empty or larger than 10 MB');
    }
    final chunkSize = _asInt(data['chunkSize']);
    if (chunkSize == null || chunkSize < _fileChunkMin || chunkSize > _fileChunkMax) {
      return _sendError(client, 'Invalid chunk size');
    }
    final chunks = (size + chunkSize - 1) ~/ chunkSize;
    if (_asInt(data['chunks']) != chunks) return _sendError(client, 'Invalid chunk count');
    if (room.transfers.containsKey(transferId)) return _sendError(client, 'Transfer already exists');
    var active = 0;
    for (final t in room.transfers.values) {
      if (t.senderId == client.id) active += 1;
    }
    if (active >= _maxTransfersPerClient) {
      return _sendError(client, 'Too many file transfers at once');
    }
    room.transfers[transferId] = _Transfer(client.id, chunkSize, chunks);
    _broadcastToRoom(
      room,
      {
        'type': 'file_start',
        'roomId': room.id,
        'transferId': transferId,
        'fromId': client.id,
        'size': size,
        'chunkSize': chunkSize,
        'chunks': chunks,
      },
      exceptClientId: client.id,
    );
  }

  void _fileEnd(_Client client, Map<String, dynamic> data) {
    // The chunks are all relayed. This envelope carries the encrypted file name
    // and type, and is stored like any other message.
    if (client.roomId != data['roomId']) return _sendError(client, 'You are not in this room');
    final room = _rooms[client.roomId];
    if (room == null) return _sendError(client, 'Room not found');
    final transferId = data['transferId'];
    final transfer = transferId is String ? room.transfers[transferId] : null;
    if (transfer == null || transfer.senderId != client.id) {
      return _sendError(client, 'Unknown file transfer');
    }
    if (transfer.next != transfer.chunks) return _sendError(client, 'File is incomplete');
    final id = data['id'];
    if (id is! String || id.isEmpty || id.length > 64) return _sendError(client, 'Invalid message id');
    final timestamp = _asInt(data['timestamp']);
    if (timestamp == null || timestamp <= 0) return _sendError(client, 'Invalid timestamp');
    if (!_isBase64OfLength(data['iv'], _aesIvBytes) ||
        !_isBase64OfLength(data['mac'], _aesMacBytes) ||
        !_isBase64Bounded(data['ciphertext'], _maxFileMetaChars)) {
      return _sendError(client, 'Invalid encrypted message');
    }
    room.transfers.remove(transferId);
    final message = <String, dynamic>{
      'id': id,
      'roomId': room.id,
      'senderId': client.id,
      'senderName': client.name,
      'senderCode': client.userCode,
      'avatarId': client.avatarId,
      'colorIndex': client.colorIndex,
      'timestamp': timestamp,
      'iv': data['iv'],
      'ciphertext': data['ciphertext'],
      'mac': data['mac'],
      'transferId': transferId,
    };
    _storeMessage(room, message);
    _broadcastToRoom(room, {'type': 'message', ...message});
  }

  /// One binary chunk frame from the sender: check it, relay it, acknowledge it.
  void _handleFileChunk(_Client client, Uint8List buf) {
    final room = client.roomId == null ? null : _rooms[client.roomId];
    if (room == null) return _sendError(client, 'You are not in this room');
    if (buf.length <= _fileFrameHeader || buf[0] != _fileFrameTag) {
      return _sendError(client, 'Invalid file chunk');
    }
    final transferId = _hex(buf, 1, 17);
    final index = ByteData.sublistView(buf, 17, 21).getUint32(0, Endian.big);
    final transfer = room.transfers[transferId];
    if (transfer == null || transfer.senderId != client.id) {
      return _sendError(client, 'Unknown file transfer');
    }
    if (index != transfer.next || index >= transfer.chunks) {
      return _sendError(client, 'Chunk out of order');
    }
    if (buf.length - _fileFrameHeader > transfer.chunkSize + _fileChunkOverhead) {
      return _sendError(client, 'Chunk too large');
    }
    transfer.next += 1;
    // Relay the same bytes to every other member.
    for (final memberId in room.members.keys.toList()) {
      if (memberId == client.id) continue;
      final member = _clients[memberId];
      if (member == null || member.ws.readyState != WebSocket.open) continue;
      try {
        member.ws.add(buf);
      } catch (_) {
        // That member is closing; its cleanup runs on its own.
      }
    }
    _send(client, {'type': 'file_ack', 'transferId': transferId, 'index': index});
  }

  void _dropTransfer(_Room room, String transferId, String reason, {String? exceptClientId}) {
    if (room.transfers.remove(transferId) == null) return;
    _broadcastToRoom(
      room,
      {'type': 'file_cancel', 'roomId': room.id, 'transferId': transferId, 'reason': reason},
      exceptClientId: exceptClientId,
    );
  }

  void _wrappedKey(_Client client, Map<String, dynamic> data) {
    // A room key wrapped for one member. Routed only to that member.
    final room = _rooms[client.roomId];
    if (room == null || client.roomId != data['roomId']) {
      return _sendError(client, 'You are not in this room');
    }
    final toId = data['toId'];
    if (toId is! String || !room.members.containsKey(toId) || toId == client.id) {
      return _sendError(client, 'Target is not a member of this room');
    }
    if (!_isBase64OfLength(data['iv'], _aesIvBytes) ||
        !_isBase64OfLength(data['mac'], _aesMacBytes) ||
        !_isBase64Bounded(data['ciphertext'], _maxWrappedKeyLength)) {
      return _sendError(client, 'Invalid wrapped key');
    }
    final target = _clients[toId];
    if (target == null) return _sendError(client, 'Target is not connected');
    _send(target, {
      'type': 'wrapped_key',
      'roomId': room.id,
      'fromId': client.id,
      'toId': toId,
      'iv': data['iv'],
      'ciphertext': data['ciphertext'],
      'mac': data['mac'],
    });
  }

  void _relayHistory(_Client client, Map<String, dynamic> data, String type) {
    // Encrypted history frames go from the responder to the new member only.
    // The server checks the route and size but never decrypts anything.
    final room = _rooms[client.roomId];
    if (room == null || client.roomId != data['roomId']) {
      return _sendError(client, 'You are not in this room');
    }
    final toId = data['toId'];
    final target = toId is String ? _clients[toId] : null;
    if (target == null || !room.members.containsKey(toId)) {
      return _sendError(client, 'History target is not in this room');
    }
    final payload = Map<String, dynamic>.from(data)
      ..['fromId'] = client.id
      ..remove('toId');
    if (type == 'history_chunk') {
      // A chunk carries saved records. Each is checked, but its content stays encrypted.
      final records = data['records'];
      if (records is! List) return _sendError(client, 'History chunk is malformed');
      var total = 0;
      for (final record in records) {
        if (record is! Map || record['ciphertext'] is! String) {
          return _sendError(client, 'History chunk is malformed');
        }
        final ciphertext = record['ciphertext'] as String;
        if (ciphertext.length > _maxCipherLength) return _sendError(client, 'History record too large');
        total += ciphertext.length;
        // A file record may carry its saved blob (base64 of sealed chunks).
        if (record.containsKey('blob')) {
          final blob = record['blob'];
          if (blob is! String) return _sendError(client, 'History chunk is malformed');
          if (blob.length > _maxFileBlobChars) return _sendError(client, 'History file too large');
          total += blob.length;
        }
      }
      if (total > _maxHistoryChunkChars) return _sendError(client, 'History chunk too large');
      // Records deleted for everyone are never passed on.
      payload['records'] = records
          .where((r) => !room.deletedMessageIds.contains((r as Map)['id']))
          .toList();
    }
    _send(target, payload);
  }

  // -------------------------------------------------------- game lobbies

  /// The public shape of a lobby: ids and names only.
  /// A fresh game: colours, clocks and the side to move.
  void _startChess(_Lobby lobby, {bool swapColours = false}) {
    final control = lobby.options['timeControl'];
    final initialMs = control is Map ? (_asInt(control['initialMs']) ?? 0) : 0;
    final incrementMs = control is Map ? (_asInt(control['incrementMs']) ?? 0) : 0;
    final seats = lobby.players.take(lobby.maxPlayers).toList();
    lobby.chess = _ChessGame(
      whiteId: swapColours ? (seats.length > 1 ? seats[1] : null) : (seats.isEmpty ? null : seats[0]),
      blackId: swapColours ? (seats.isEmpty ? null : seats[0]) : (seats.length > 1 ? seats[1] : null),
      initialMs: initialMs,
      incrementMs: incrementMs,
    );
  }

  Map<String, dynamic> _lobbyView(_Lobby lobby) {
    List<Map<String, dynamic>> seats(List<String> ids) => [
          for (final id in ids) {'clientId': id, 'name': _clients[id]?.name},
        ];
    return {
      'lobbyId': lobby.lobbyId,
      'roomId': lobby.roomId,
      'gameId': lobby.gameId,
      'adminId': lobby.adminId,
      'minPlayers': lobby.minPlayers,
      'maxPlayers': lobby.maxPlayers,
      'status': lobby.status,
      'players': seats(lobby.players),
      'queue': seats(lobby.queue),
      'spectators': seats(lobby.spectators),
      'options': lobby.options,
      'createdAt': lobby.createdAt,
      if (lobby.chess != null) 'chess': _chessView(lobby),
    };
  }

  Map<String, dynamic> _chessView(_Lobby lobby) {
    final chess = lobby.chess!;
    return {
      'lobbyId': lobby.lobbyId,
      'fen': chess.fen,
      'moves': chess.moves,
      'whiteId': chess.whiteId,
      'blackId': chess.blackId,
      'turn': chess.turn,
      'clock': {
        'w': chess.clockWhite,
        'b': chess.clockBlack,
        'inc': chess.incrementMs,
      },
      'moveAt': chess.moveAt,
      'startedAt': chess.startedAt,
      'result': chess.result,
      'drawOfferBy': chess.drawOfferBy,
      'rematchOfferBy': chess.rematchOfferBy,
    };
  }

  /// The side a member plays at this table, or null for a watcher.
  String? _chessColour(_Lobby lobby, String clientId) {
    final chess = lobby.chess;
    if (chess != null) {
      if (chess.whiteId == clientId) return 'w';
      if (chess.blackId == clientId) return 'b';
    }
    final index = lobby.players.indexOf(clientId);
    if (index == 0) return 'w';
    if (index == 1) return 'b';
    return null;
  }

  void _broadcastChess(_Lobby lobby) {
    final room = _rooms[lobby.roomId];
    if (room == null || lobby.chess == null) return;
    _broadcastToRoom(room, {
      'type': 'chess_state',
      'roomId': room.id,
      'lobbyId': lobby.lobbyId,
      'chess': _chessView(lobby),
    });
  }

  void _finishChess(_Lobby lobby, Map<String, dynamic> result) {
    final chess = lobby.chess;
    if (chess == null || chess.result != null) return;
    chess.result = result;
    chess.drawOfferBy = null;
    chess.rematchOfferBy = null;
    lobby.status = 'finished';
    _broadcastChess(lobby);
    _broadcastLobby(lobby);
    final room = _rooms[lobby.roomId];
    if (room != null) _broadcastLobbies(room);
  }

  /// The table of the caller's room, or an error.
  _Lobby? _chessLobbyFor(_Client client, Object? lobbyId) {
    final lobby = _lobbyForClient(client, lobbyId);
    if (lobby == null) return null;
    if (lobby.chess == null) {
      _sendError(client, 'This table is not playing anything');
      return null;
    }
    return lobby;
  }

  /// Only the keys the games use, with sane numbers.
  Map<String, dynamic> _normalizeLobbyOptions(Object? raw) {
    if (raw is! Map) return {};
    final out = <String, dynamic>{};
    final control = raw['timeControl'];
    if (control is Map) {
      final initial = _asInt(control['initialMs']) ?? 0;
      final increment = _asInt(control['incrementMs']) ?? 0;
      out['timeControl'] = {
        'initialMs': initial.clamp(0, 4 * 60 * 60 * 1000),
        'incrementMs': increment.clamp(0, 120 * 1000),
      };
    }
    return out;
  }

  /// Every lobby of one room, oldest first.
  List<Map<String, dynamic>> _lobbyList(_Room room) {
    final list = _lobbies.values
        .where((l) => l.roomId == room.id && l.status != 'cancelled')
        .toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return list.map(_lobbyView).toList();
  }

  void _broadcastLobbies(_Room room) {
    _broadcastToRoom(room, {
      'type': 'game_lobbies',
      'roomId': room.id,
      'lobbies': _lobbyList(room),
    });
  }

  void _broadcastLobby(_Lobby lobby) {
    final room = _rooms[lobby.roomId];
    if (room == null) return;
    _broadcastToRoom(room, {'type': 'game_lobby_state', 'lobby': _lobbyView(lobby)});
  }

  /// Where a client sits in a lobby, or null.
  String? _lobbySeat(_Lobby lobby, String clientId) {
    if (lobby.players.contains(clientId)) return 'player';
    if (lobby.queue.contains(clientId)) return 'queue';
    if (lobby.spectators.contains(clientId)) return 'spectator';
    return null;
  }

  /// waiting / full follow the seat count; playing and finished stay put.
  void _refreshLobbyStatus(_Lobby lobby) {
    if (lobby.status == 'playing' || lobby.status == 'finished') return;
    lobby.status = lobby.players.length >= lobby.maxPlayers ? 'full' : 'waiting';
  }

  /// Drops clients who are gone, then fills free seats from the queue.
  void _fillLobbySeats(_Lobby lobby) {
    bool here(String id) {
      final client = _clients[id];
      return client != null && client.roomId == lobby.roomId;
    }

    lobby.players.removeWhere((id) => !here(id));
    lobby.queue.removeWhere((id) => !here(id));
    lobby.spectators.removeWhere((id) => !here(id));
    while (lobby.players.length < lobby.maxPlayers && lobby.queue.isNotEmpty) {
      lobby.players.add(lobby.queue.removeAt(0));
    }
    if (!lobby.players.contains(lobby.adminId)) {
      // The admin seat passes on, never stays empty while somebody is here.
      final next = lobby.players.isNotEmpty
          ? lobby.players.first
          : (lobby.queue.isNotEmpty ? lobby.queue.first : (lobby.spectators.isNotEmpty ? lobby.spectators.first : null));
      if (next != null) lobby.adminId = next;
    }
    _refreshLobbyStatus(lobby);
  }

  /// Removes a lobby for good and tells the room.
  void _closeLobby(_Lobby lobby, String reason) {
    lobby.status = 'cancelled';
    _lobbies.remove(lobby.lobbyId);
    final room = _rooms[lobby.roomId];
    if (room == null) return;
    _broadcastToRoom(room, {
      'type': 'game_lobby_closed',
      'roomId': room.id,
      'lobbyId': lobby.lobbyId,
      'reason': reason,
    });
    _broadcastLobbies(room);
  }

  /// Takes a client out of every lobby of a room (leaving or disconnecting).
  void _dropClientFromLobbies(String clientId, String roomId) {
    for (final lobby in _lobbies.values.toList()) {
      if (lobby.roomId != roomId) continue;
      if (_lobbySeat(lobby, clientId) == null) continue;
      // A live chess game ends when one of its players walks out.
      if (lobby.chess != null && lobby.chess!.result == null && lobby.players.contains(clientId)) {
        _finishChess(lobby, {
          'winner': _chessColour(lobby, clientId) == 'w' ? 'b' : 'w',
          'reason': 'abandoned',
          'by': clientId,
        });
      }
      lobby.players.remove(clientId);
      lobby.queue.remove(clientId);
      lobby.spectators.remove(clientId);
      if (lobby.players.isEmpty && lobby.queue.isEmpty) {
        _closeLobby(lobby, 'empty');
        continue;
      }
      _fillLobbySeats(lobby);
      _broadcastLobby(lobby);
    }
    final room = _rooms[roomId];
    if (room != null) _broadcastLobbies(room);
  }

  /// The lobby in the caller's room, or null (an error has been sent).
  _Lobby? _lobbyForClient(_Client client, Object? lobbyId) {
    if (lobbyId is! String || lobbyId.isEmpty) {
      _sendError(client, 'Invalid lobby id');
      return null;
    }
    final lobby = _lobbies[lobbyId];
    if (lobby == null || lobby.roomId != client.roomId) {
      _sendError(client, 'Lobby not found');
      return null;
    }
    return lobby;
  }

  /// Admin-only lobby actions: the admin must be a player, not a watcher.
  bool _requireLobbyAdmin(_Client client, _Lobby lobby) {
    if (lobby.adminId != client.id) {
      _sendError(client, 'Only the lobby admin can do this');
      return false;
    }
    if (!lobby.players.contains(client.id)) {
      _sendError(client, 'Only a player can do this');
      return false;
    }
    return true;
  }

  void _leaveCurrentRoom(String clientId) {
    final client = _clients[clientId];
    if (client == null || client.roomId == null) return;
    final room = _rooms[client.roomId];
    client.roomId = null;
    if (room == null) return;

    // A sender who leaves takes their unfinished transfers with them.
    for (final entry in room.transfers.entries.toList()) {
      if (entry.value.senderId == clientId) {
        _dropTransfer(room, entry.key, 'sender left', exceptClientId: clientId);
      }
    }
    // Leaving a room also leaves its lobbies.
    _dropClientFromLobbies(clientId, room.id);
    room.members.remove(clientId);
    if (room.members.isNotEmpty) {
      _broadcastToRoom(room, {'type': 'member_left', 'roomId': room.id, 'clientId': clientId});
    }
  }

  // ------------------------------------------------------------ helpers

  Map<String, dynamic> _roomSummary(_Room room) {
    final last = room.messages.isEmpty ? null : room.messages.last;
    final lastActivity = last == null
        ? 0
        : (_asInt(last['receivedAt']) ?? _asInt(last['timestamp']) ?? 0);
    return {
      'id': room.id,
      'name': room.name,
      'memberCount': room.members.length,
      'ownerId': room.ownerId,
      'deletedMessageMode': room.deletedMessageMode,
      'roomIcon': room.roomIcon,
      // Server clock of the newest message (0 when empty): clients compare it
      // with the last message they read to show an unread badge.
      'lastActivity': lastActivity,
      'messageCount': room.messages.length,
      // Access control only: the hash and salt never leave the host.
      'hasPassword': room.passwordHash != null,
      // End-to-end encryption on/off for this room.
      'encryptionEnabled': room.encryptionEnabled,
    };
  }

  Map<String, dynamic> _memberPublicView(_Room room, _Member member) => {
        'clientId': member.clientId,
        'name': member.name,
        'publicKey': member.publicKey,
        'isOwner': room.ownerId == member.clientId,
        'userCode': member.userCode,
        'avatarId': member.avatarId,
        'colorIndex': member.colorIndex,
        // Two different badges: a guest and the room owner.
        'isGuest': member.guest,
      };

  Map<String, dynamic> _roomJoinedPayload(_Room room, String? keyHolderId, bool isOwner) => {
        'type': 'room_joined',
        'roomId': room.id,
        'name': room.name,
        // Null when the joiner is alone and must create the room key itself.
        'keyHolderId': keyHolderId,
        'isOwner': isOwner,
        'members': room.members.values.map((m) => _memberPublicView(room, m)).toList(),
        'history': room.messages,
        'deletedMessageIds': room.deletedMessageIds.toList(),
        'deletedMessageMode': room.deletedMessageMode,
        'roomIcon': room.roomIcon,
        'hasPassword': room.passwordHash != null,
        'encryptionEnabled': room.encryptionEnabled,
        'pinned': room.pinned.toList(),
        'reactions': Map<String, List<Map<String, dynamic>>>.from(room.reactions),
      };

  /// The online member who answers a history request: the owner when online,
  /// otherwise the oldest online member. Never the requester.
  String? _pickHistoryResponder(_Room room, String requesterId) {
    bool online(String id) => id != requesterId && room.members.containsKey(id) && _clients.containsKey(id);
    if (online(room.ownerId)) return room.ownerId;
    for (final id in room.members.keys) {
      if (online(id)) return id;
    }
    return null;
  }

  String? _keyHolderFor(_Room room, String exceptClientId) {
    for (final id in room.members.keys) {
      if (id != exceptClientId) return id;
    }
    return null;
  }

  /// True when [token] is the secret owner token of [room] (constant-time compare).
  bool _isOwnerToken(_Room room, Object? token) {
    if (token is! String || token.isEmpty || token.length > 128) return false;
    final given = utf8.encode(token);
    final expected = utf8.encode(room.ownerToken);
    if (given.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < given.length; i++) {
      diff |= given[i] ^ expected[i];
    }
    return diff == 0;
  }

  void _claimOwnership(_Room room, String clientId, Object? token) {
    if (_isOwnerToken(room, token)) room.ownerId = clientId;
  }

  void _rememberDeletedRoom(String id) {
    _addCapped(_deletedRoomIds, id);
    _saveTombstones();
  }

  /// Adds to a set and keeps only the newest [_maxTombstones] entries.
  void _addCapped(Set<String> set, String id) {
    set.add(id);
    while (set.length > _maxTombstones) {
      set.remove(set.first);
    }
  }

  List<String> _loadTombstones() {
    final file = tombstoneFile;
    if (file == null) return const [];
    try {
      final list = jsonDecode(File(file).readAsStringSync());
      if (list is! List) return const [];
      return list.whereType<String>().where(_roomIdPattern.hasMatch).toList();
    } catch (_) {
      // A missing or damaged file means no tombstones.
      return const [];
    }
  }

  /// Writes tombstones atomically (temp file, then rename).
  void _saveTombstones() {
    final file = tombstoneFile;
    if (file == null) return;
    try {
      final target = File(file);
      target.parent.createSync(recursive: true);
      final tmp = File('$file.tmp');
      tmp.writeAsStringSync(jsonEncode(_deletedRoomIds.toList()), flush: true);
      tmp.renameSync(target.path);
    } catch (_) {
      // Keep serving: the deletion still holds until restart.
    }
  }

  String _hex(Uint8List data, int start, int end) {
    final buf = StringBuffer();
    for (var i = start; i < end; i++) {
      buf.write(data[i].toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  String _uuid() {
    final b = List<int>.generate(16, (_) => _rng.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = _hex(Uint8List.fromList(b), 0, 16);
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20, 32)}';
  }

  /// Bytes-ish size of one stored message, for the per-room memory budget.
  static int _messageSize(Map<String, dynamic> message) {
    final cipher = message['ciphertext'];
    if (cipher is String) return cipher.length;
    final text = message['text'];
    if (text is String) return text.length;
    return 0;
  }

  /// Stores a salted PBKDF2 hash of [password]; the password itself is dropped.
  Future<void> _setRoomPassword(_Room room, String password) async {
    final random = Random.secure();
    final salt = List<int>.generate(_passwordSaltBytes, (_) => random.nextInt(256));
    room.passwordSalt = salt;
    room.passwordHash = await _derivePassword(password, salt);
  }

  /// True when [password] matches the room's stored hash (constant time).
  Future<bool> _passwordMatches(_Room room, String password) async {
    final salt = room.passwordSalt;
    final expected = room.passwordHash;
    if (salt == null || expected == null) return true;
    final given = await _derivePassword(password, salt);
    if (given.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < given.length; i++) {
      diff |= given[i] ^ expected[i];
    }
    return diff == 0;
  }

  static Future<List<int>> _derivePassword(String password, List<int> salt) async {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: _passwordIterations,
      bits: _passwordHashBytes * 8,
    );
    final key = await pbkdf2.deriveKey(
      secretKey: SecretKey(utf8.encode(password)),
      nonce: salt,
    );
    return key.extractBytes();
  }

  String _randomToken(int bytes) {
    final b = List<int>.generate(bytes, (_) => _rng.nextInt(256));
    return base64Url.encode(b).replaceAll('=', '');
  }
}
