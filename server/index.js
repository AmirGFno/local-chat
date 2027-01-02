// Local chat host: a lightweight WebSocket server that keeps rooms and
// messages ONLY in memory. Nothing is written to disk.
//
// End-to-end encryption: the server never sees plaintext. Clients exchange
// public keys through this server, wrap room keys for each other (`toId`
// routing) and send encrypted message envelopes. The server only stores and
// relays those envelopes. It never logs message or key material.

const fs = require('fs');
const path = require('path');
const { randomUUID, randomBytes, timingSafeEqual, scryptSync } = require('crypto');
const http = require('http');
const { WebSocketServer } = require('ws');

const PROTOCOL_VERSION = 4;
// How members see deleted messages. Set per room by its owner, for everyone in it.
// 'placeholder': a "message deleted" line stays; 'hide': the message is not shown.
const DELETED_MESSAGE_MODES = ['placeholder', 'hide'];
const DEFAULT_DELETED_MESSAGE_MODE = 'placeholder';
// Room logos the owner can pick from. The app draws the matching icon.
const ROOM_ICONS = ['chat', 'star', 'bolt', 'heart', 'leaf', 'moon', 'sun', 'rocket', 'shield', 'fire', 'music', 'book'];
const DEFAULT_ROOM_ICON = 'chat';
const MAX_MESSAGES_PER_ROOM = 100;
const MAX_NAME_LENGTH = 32;
const MAX_ROOM_NAME_LENGTH = 50;
// Room passwords (access control, independent of end-to-end encryption).
// Never stored or logged in plain: only a salted scrypt hash is kept.
const MIN_ROOM_PASSWORD = 4;
const MAX_ROOM_PASSWORD = 64;
const PASSWORD_SALT_BYTES = 16;
const PASSWORD_HASH_BYTES = 64;
// A message in a room without end-to-end encryption is plain text.
const MAX_PLAINTEXT_LENGTH = 20000;

// Game lobbies: rooms can host lobbies for games that are not part of this
// build yet. The host keeps them in memory and enforces the rules; no game
// logic lives here.
const MIN_LOBBY_CAPACITY = 1;
const MAX_LOBBY_CAPACITY = 32;
const DEFAULT_LOBBY_MIN = 2;
const DEFAULT_LOBBY_MAX = 8;
const MAX_GAME_ID_LENGTH = 64;
const MAX_LOBBIES_PER_ROOM = 16;
const LOBBY_STATUSES = new Set(['waiting', 'full', 'playing', 'finished', 'cancelled']);

/// Bytes-ish size of one stored message, for the per-room memory budget.
function messageSize(message) {
  if (message.ciphertext) return message.ciphertext.length;
  if (message.text) return message.text.length;
  return 0;
}
// A file up to 10 MB is sent inside one encrypted envelope:
// 10 MB -> base64 (x4/3) -> JSON envelope -> base64 again (x4/3) is about 18.7M chars.
const MAX_CIPHERTEXT_LENGTH = 19000000; // base64 characters
// Memory cap per room: the newest messages are kept up to this many ciphertext
// characters. A few 10 MB files fill it, and the oldest go first.
const MAX_ROOM_CIPHERTEXT_CHARS = 64000000;
const MAX_WS_PAYLOAD_BYTES = 32 * 1024 * 1024;
// A history chunk is a batch of saved records. The client keeps batches small,
// except that one large file record may fill a chunk on its own.
const ROOM_ID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
// A device's permanent user code: "U-" plus 6 to 16 letters or digits.
const USER_CODE_PATTERN = /^U-[A-Za-z0-9]{6,16}$/;
const MAX_HISTORY_CHUNK_CHARS = MAX_CIPHERTEXT_LENGTH + 1024 * 1024;
// A file record in history may carry its saved blob (base64 of sealed chunks).
const MAX_FILE_BLOB_CHARS = 19000000;
const MAX_WRAPPED_KEY_LENGTH = 256; // base64 characters

// Chunked file transfer. A file is cut into chunks, each encrypted separately
// by the sender. The server relays chunk frames as-is and never stores them.
const MAX_FILE_BYTES = 10 * 1024 * 1024;
const FILE_CHUNK_MIN = 256 * 1024;
const FILE_CHUNK_MAX = 512 * 1024;
const FILE_WINDOW = 8; // chunks the sender may have unacknowledged (enforced by the client)
const FILE_FRAME_TAG = 0x46; // 'F'
const FILE_FRAME_HEADER = 1 + 16 + 4; // tag, transfer id bytes, chunk index (uint32 BE)
const FILE_CHUNK_OVERHEAD = 12 + 16; // nonce and tag around each encrypted chunk
const FILE_BUFFER_LIMIT = 16 * 1024 * 1024; // a receiver further behind than this is dropped
const MAX_TRANSFERS_PER_CLIENT = 2;
const MAX_FILE_META_CHARS = 4096; // encrypted name and type of a file
const FILE_ID_PATTERN = /^[0-9a-f]{32}$/;
const X25519_KEY_BYTES = 32;
const AES_GCM_IV_BYTES = 12;
const AES_GCM_MAC_BYTES = 16;

// Identity colors. The server picks one at join and keeps it stable for the
// device, so every message, member card and bubble shows the same colour.
// The app derives a light and a dark variant from the index.
const IDENTITY_COLORS = [
  '#2AABEE', '#229ED9', '#0EA5E9', '#3B82F6', '#6366F1', '#8B5CF6',
  '#A855F7', '#D946EF', '#EC4899', '#F43F5E', '#F59E0B', '#F97316',
  '#EF4444', '#10B981', '#14B8A6', '#06B6D4', '#60A5FA', '#34D399',
  '#A3E635', '#FBBF24', '#FB7185', '#C084FC', '#2DD4BF', '#4ADE80',
  '#FACC15', '#FB923C', '#F87171', '#38BDF8', '#818CF8', '#C084FC',
  '#F472B6', '#34D399', '#60D394', '#7DD3FC', '#A78BFA', '#F0ABFC',
  '#22D3EE', '#84CC16', '#EAB308', '#F97316', '#FB2D6E', '#C026D3',
  '#4F46E5', '#0EA5E9', '#10B981', '#F59E0B', '#EC4899', '#8B5CF6',
  '#06B6D4', '#16A34A', '#DC2626', '#9333EA', '#0891B2', '#CA8A04',
];
const IDENTITY_COLOR_COUNT = IDENTITY_COLORS.length;
const AVATAR_ID_PATTERN = /^av_(?:0[1-9]|[1-4][0-9]|50)$/;

const BASE64_RE = /^[A-Za-z0-9+/]+={0,2}$/;

/** True when `value` is a base64 string that decodes to exactly `bytes` bytes. */
function isBase64OfLength(value, bytes) {
  if (typeof value !== 'string' || value.length === 0 || !BASE64_RE.test(value)) return false;
  return Buffer.from(value, 'base64').length === bytes;
}

/** True when `value` is a base64 string no longer than `maxChars`. */
function isBase64Bounded(value, maxChars) {
  return typeof value === 'string' && value.length > 0 && value.length <= maxChars && BASE64_RE.test(value);
}

/**
 * Creates (but does not start listening on) a chat server.
 * @param {{port?: number, host?: string}} options
 * @returns {WebSocketServer}
 */
/** Reads saved room tombstones. A missing or damaged file means none. */
function loadTombstones(file) {
  if (!file) return [];
  try {
    const list = JSON.parse(fs.readFileSync(file, 'utf8'));
    return Array.isArray(list)
      ? list.filter((id) => typeof id === 'string' && ROOM_ID_PATTERN.test(id))
      : [];
  } catch {
    return [];
  }
}

/** Writes tombstones atomically (temp file, then rename) so a crash never leaves half a file. */
function saveTombstones(file, ids) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify([...ids]));
  fs.renameSync(tmp, file);
}

// Management commands a browser guest may not send (see the guest page).
const GUEST_BLOCKED_TYPES = new Set([
  // A guest may chat and send files, nothing else: no room of its own, no
  // management, no rules of a room.
  'create_room', 'delete_room', 'set_room_settings', 'rename_room', 'kick_member',
  'delete_message', 'set_room_password', 'clear_room_password',
  // Guests are chat and files only: no games, not even as a watcher.
  'chess_move', 'chess_command', 'game_lobby_create', 'game_lobby_join',
  'game_lobby_queue', 'game_lobby_leave', 'game_lobby_start', 'game_lobby_delete',
  'game_lobby_watch',
]);

// The guest page is built from server/web by scripts/build-guest-page.js.
// A missing build must never stop the server: the WebSocket protocol (the app
// and every other client) works without it, and only the browser page is
// unavailable, answered with a 503 page that says how to build it.
// The bundled avatars (web/avatars/av_XX.png) served to the guest page.
const AVATAR_FILE = /^av_(0[1-9]|[1-4][0-9]|50)\.png$/;
function loadAvatar(name) {
  if (!AVATAR_FILE.test(name)) return null;
  try {
    return fs.readFileSync(path.join(__dirname, 'web', 'avatars', name));
  } catch (err) {
    // No avatars in this copy: the page falls back to names only.
    return null;
  }
}

function loadGuestPage() {
  try {
    return fs.readFileSync(path.join(__dirname, 'web', 'guest.html'), 'utf8');
  } catch (err) {
    console.warn(
      `Guest page not found (${err.code || err.message}): run "node scripts/build-guest-page.js". ` +
        'The chat protocol keeps working; only the browser page is unavailable.',
    );
    return null;
  }
}

// Shown instead of the guest page when web/guest.html is missing.
const GUEST_PAGE_MISSING_HTML = `<!doctype html>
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
  <p>The chat server is running, but the browser guest page (<code>web/guest.html</code>)
  is missing from this copy of the server.</p>
  <p>Build it next to <code>index.js</code>:</p>
  <p><code>node scripts/build-guest-page.js</code></p>
  <p>The app itself connects over WebSocket and is not affected.</p>
</main></body></html>`;

const GUEST_PAGE_HEADERS = {
  'Content-Type': 'text/html; charset=utf-8',
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
  'Content-Security-Policy':
    "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self' ws: wss:; img-src 'self'; base-uri 'none'; form-action 'none'",
};

function createChatServer({
  port = 8080,
  host = '0.0.0.0',
  roomCipherBudget = MAX_ROOM_CIPHERTEXT_CHARS,
  tombstoneFile = null,
  // The built guest page. Undefined reads web/guest.html (missing is fine);
  // null means "no page" (the tests use it to check the 503 answer).
  guestPageHtml,
} = {}) {
  const guestPage = guestPageHtml === undefined ? loadGuestPage() : guestPageHtml;
  // clientId -> { ws, name, publicKey, roomId }
  const clients = new Map();
  // roomId -> { id, name, createdAt, ownerToken, ownerId, members: Map<clientId, {clientId,name,publicKey}>, messages: [] }
  // ownerId is the owner's clientId: the creator at first, then whichever
  // connection last presented the owner token. It is kept when the owner leaves.
  // ownerToken is a secret given only to the creator. It proves ownership,
  // so a public key alone can never manage a room. Rooms live until the
  // owner deletes them or the server restarts; an empty room is kept.
  const rooms = new Map();
  /** lobbyId -> lobby. A lobby belongs to one room and lives only in memory. */
  const lobbies = new Map();
  // Ids of rooms deleted by their owner. Sent to every client on connect and on
  // list_rooms, so members who were offline learn about the deletion. RAM only.
  const deletedRoomIds = new Set(loadTombstones(tombstoneFile));
  const MAX_TOMBSTONES = 5000;
  function rememberDeletedRoom(id) {
    addTombstone(deletedRoomIds, id);
    if (tombstoneFile) {
      try {
        saveTombstones(tombstoneFile, deletedRoomIds);
      } catch (err) {
        // Keep serving: the deletion still holds for this run, it just will not survive a restart.
        console.error('Could not save deleted-room list:', err.message);
      }
    }
  }

  // One HTTP port: plain GET serves the guest web page, and WebSocket upgrades
  // go to the WebSocket server. The two never clash.
  const httpServer = http.createServer(onHttpRequest);
  const wss = new WebSocketServer({ server: httpServer, maxPayload: MAX_WS_PAYLOAD_BYTES });
  httpServer.on('error', (err) => wss.emit('error', err));
  httpServer.listen(port, host);
  // Closing the chat server also closes the HTTP port (the tests and the app rely on it).
  const closeWss = wss.close.bind(wss);
  wss.close = (cb) => {
    closeWss();
    httpServer.close(cb);
  };

  function onHttpRequest(req, res) {
    const route = (req.url || '/').split('?')[0];
    if (req.method === 'GET' && route.startsWith('/avatars/')) {
      const png = loadAvatar(route.slice('/avatars/'.length));
      if (png == null) {
        res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
        return res.end('Not found');
      }
      res.writeHead(200, {
        'Content-Type': 'image/png',
        // Avatars never change for an id, so they can be cached hard.
        'Cache-Control': 'public, max-age=86400',
        'X-Content-Type-Options': 'nosniff',
      });
      return res.end(png);
    }
    if (req.method === 'GET' && (route === '/' || route === '/guest')) {
      if (guestPage == null) {
        // The server itself is healthy: only the browser page is missing.
        res.writeHead(503, GUEST_PAGE_HEADERS);
        return res.end(GUEST_PAGE_MISSING_HTML);
      }
      res.writeHead(200, GUEST_PAGE_HEADERS);
      return res.end(guestPage);
    }
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Not found');
  }

  function send(ws, payload) {
    if (ws.readyState === ws.OPEN) {
      ws.send(JSON.stringify(payload));
    }
  }

  function sendError(ws, message, code) {
    send(ws, { type: 'error', message, ...(code ? { code } : {}) });
  }

  function broadcastAll(payload) {
    for (const client of clients.values()) {
      send(client.ws, payload);
    }
  }

  /// The online member who answers a history request: the owner when online,
  /// otherwise the oldest online member (Map keeps join order). Never the requester.
  function pickHistoryResponder(room, requesterId) {
    const online = (id) => id !== requesterId && room.members.has(id) && clients.has(id);
    if (online(room.ownerId)) return room.ownerId;
    for (const id of room.members.keys()) {
      if (online(id)) return id;
    }
    return null;
  }

  function transfersOf(room) {
    if (!room.transfers) room.transfers = new Map();
    return room.transfers;
  }

  /** Ends a file transfer for everyone in the room. */
  function dropTransfer(room, transferId, reason, exceptClientId = null) {
    if (!transfersOf(room).delete(transferId)) return;
    broadcastToRoom(room, { type: 'file_cancel', roomId: room.id, transferId, reason }, exceptClientId);
  }

  /** One binary chunk frame from the sender: check it, relay it, acknowledge it. */
  function handleFileChunk(ws, clientId, buf) {
    const client = clients.get(clientId);
    if (!client || !client.roomId) return sendError(ws, 'You are not in this room');
    if (buf.length <= FILE_FRAME_HEADER || buf[0] !== FILE_FRAME_TAG) {
      return sendError(ws, 'Invalid file chunk');
    }
    const transferId = buf.subarray(1, 17).toString('hex');
    const index = buf.readUInt32BE(17);
    const room = rooms.get(client.roomId);
    const transfer = room && transfersOf(room).get(transferId);
    if (!transfer || transfer.senderId !== clientId) return sendError(ws, 'Unknown file transfer');
    if (index !== transfer.next || index >= transfer.chunks) return sendError(ws, 'Chunk out of order');
    if (buf.length - FILE_FRAME_HEADER > transfer.chunkSize + FILE_CHUNK_OVERHEAD) {
      return sendError(ws, 'Chunk too large');
    }
    transfer.next += 1;

    // Relay the same bytes to every other member. A receiver that cannot keep up ends the transfer.
    for (const id of room.members.keys()) {
      if (id === clientId) continue;
      const member = clients.get(id);
      if (!member || member.ws.readyState !== member.ws.OPEN) continue;
      if (member.ws.bufferedAmount > FILE_BUFFER_LIMIT) {
        dropTransfer(room, transferId, 'receiver too slow');
        return sendError(ws, 'A member cannot keep up with the file; the transfer was cancelled');
      }
      member.ws.send(buf, { binary: true });
    }
    send(ws, { type: 'file_ack', transferId, index });
  }

  function broadcastToRoom(room, payload, exceptClientId = null) {
    for (const clientId of room.members.keys()) {
      if (clientId === exceptClientId) continue;
      const client = clients.get(clientId);
      if (client) send(client.ws, payload);
    }
  }

  function cleanName(value, maxLength) {
    if (typeof value !== 'string') return '';
    return value.trim().slice(0, maxLength);
  }

function addTombstone(set, id) {
  set.add(id);
  // Keep the newest tombstones; Sets iterate in insertion order.
  while (set.size > MAX_TOMBSTONES) set.delete(set.values().next().value);
}

/** Stable identity colour index for a device. Derived from the permanent user
 * code when one exists (so it survives reconnects), otherwise from the
 * per-connection clientId. */
function pickColorIndex(clientId, userCode) {
  const basis = userCode && USER_CODE_PATTERN.test(userCode) ? userCode : clientId;
  let sum = 0;
  for (let i = 0; i < basis.length; i++) sum = (sum * 31 + basis.charCodeAt(i)) >>> 0;
  return sum % IDENTITY_COLOR_COUNT;
}

/** Normalises an avatar id; any malformed value becomes null (no avatar). */
function normalizeAvatarId(value) {
  return typeof value === 'string' && AVATAR_ID_PATTERN.test(value) ? value : null;
}

  function roomSummary(room) {
    const last = room.messages.length > 0 ? room.messages[room.messages.length - 1] : null;
    return {
      id: room.id,
      name: room.name,
      memberCount: room.members.size,
      ownerId: room.ownerId,
      deletedMessageMode: room.deletedMessageMode,
      roomIcon: room.roomIcon,
      // Server clock of the newest message (0 when the room is empty). Clients
      // compare it with the last message they read to show an unread badge,
      // without having to open (and decrypt) the room.
      lastActivity: last ? (last.receivedAt ?? last.timestamp ?? 0) : 0,
      messageCount: room.messages.length,
      // Access control only: the hash and salt never leave the host.
      hasPassword: Boolean(room.passwordHash),
      // End-to-end encryption on/off for this room (on unless the owner turned
      // it off; rooms created before the flag existed are encrypted).
      encryptionEnabled: room.encryptionEnabled !== false,
    };
  }

  function memberPublicView(room, member) {
    return {
      clientId: member.clientId,
      name: member.name,
      publicKey: member.publicKey,
      isOwner: room.ownerId === member.clientId,
      userCode: member.userCode ?? null,
      avatarId: member.avatarId ?? null,
      colorIndex: member.colorIndex ?? pickColorIndex(member.clientId),
      // Two different badges: a guest (browser, chat and files only) and the
      // room owner (the one who manages the room).
      isGuest: member.guest === true,
    };
  }

  /** Salted scrypt hash of a room password; the plain password is not kept. */
  function hashRoomPassword(password) {
    const salt = randomBytes(PASSWORD_SALT_BYTES);
    const hash = scryptSync(password, salt, PASSWORD_HASH_BYTES);
    return { salt, hash };
  }

  /** True when `password` matches the room's stored hash. Constant time. */
  function roomPasswordMatches(room, password) {
    if (!room.passwordHash || !room.passwordSalt) return true;
    if (typeof password !== 'string') return false;
    const given = scryptSync(password, room.passwordSalt, PASSWORD_HASH_BYTES);
    return given.length === room.passwordHash.length && timingSafeEqual(given, room.passwordHash);
  }

  /** True when `token` is the secret owner token of `room`. */
  function isOwnerToken(room, token) {
    if (typeof token !== 'string' || token.length === 0 || token.length > 128) return false;
    const given = Buffer.from(token);
    const expected = Buffer.from(room.ownerToken);
    return given.length === expected.length && timingSafeEqual(given, expected);
  }

  /** Marks clientId as the connected owner when it presents the owner token. */
  function claimOwnership(room, clientId, token) {
    if (!isOwnerToken(room, token)) return false;
    room.ownerId = clientId;
    return true;
  }

  /**
   * Removes a client from its current room. Remaining members get
   * member_left. The room itself is kept, even when it becomes empty.
   */
  // ------------------------------------------------------------- game lobbies

  /** The public shape of a lobby: ids and names, nothing secret. */
  function lobbyView(lobby) {
    const nameOf = (clientId) => clients.get(clientId)?.name ?? null;
    return {
      lobbyId: lobby.lobbyId,
      roomId: lobby.roomId,
      gameId: lobby.gameId,
      adminId: lobby.adminId,
      minPlayers: lobby.minPlayers,
      maxPlayers: lobby.maxPlayers,
      status: lobby.status,
      players: lobby.players.map((id) => ({ clientId: id, name: nameOf(id) })),
      queue: lobby.queue.map((id) => ({ clientId: id, name: nameOf(id) })),
      spectators: lobby.spectators.map((id) => ({ clientId: id, name: nameOf(id) })),
      options: lobby.options ?? {},
      createdAt: lobby.createdAt,
      ...(lobby.chess ? { chess: chessView(lobby.chess, lobby.lobbyId) } : {}),
    };
  }

  // ------------------------------------------------------------------ chess
  // The host keeps one game per table: whose turn it is, the moves, both
  // clocks and the result. The board rules live in the app (both players run
  // the same engine); the host is the referee for turn order, clocks, seats and
  // endings, which is what keeps two devices in step.

  const CHESS_REASONS = new Set([
    'checkmate', 'stalemate', 'fiftyMove', 'threefold', 'insufficientMaterial',
    'timeout', 'resignation', 'agreement', 'abandoned',
  ]);
  const MAX_CHESS_MOVES = 600;
  const CHESS_GRACE_MS = 2500;

  /** A fresh game for a table: colours, clocks and the side to move. */
  function newChessGame(lobby, { swapColours = false } = {}) {
    const seats = lobby.players.slice(0, lobby.maxPlayers);
    const options = lobby.options ?? {};
    const control = options.timeControl ?? {};
    const initialMs = Number.isInteger(control.initialMs) ? control.initialMs : 0;
    const incrementMs = Number.isInteger(control.incrementMs) ? control.incrementMs : 0;
    const whiteId = swapColours ? seats[1] : seats[0];
    const blackId = swapColours ? seats[0] : seats[1];
    return {
      fen: 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1',
      moves: [],
      whiteId: whiteId ?? null,
      blackId: blackId ?? null,
      turn: 'w',
      clock: { w: initialMs, b: initialMs, inc: incrementMs },
      moveAt: Date.now(),
      startedAt: Date.now(),
      result: null,
      drawOfferBy: null,
      rematchOfferBy: null,
    };
  }

  function chessView(chess, lobbyId) {
    return {
      lobbyId,
      fen: chess.fen,
      moves: chess.moves,
      whiteId: chess.whiteId,
      blackId: chess.blackId,
      turn: chess.turn,
      clock: chess.clock,
      moveAt: chess.moveAt,
      startedAt: chess.startedAt,
      result: chess.result,
      drawOfferBy: chess.drawOfferBy,
      rematchOfferBy: chess.rematchOfferBy,
    };
  }

  function broadcastChess(lobby) {
    if (!lobby.chess) return;
    const room = rooms.get(lobby.roomId);
    if (!room) return;
    broadcastToRoom(room, {
      type: 'chess_state',
      roomId: room.id,
      lobbyId: lobby.lobbyId,
      chess: chessView(lobby.chess, lobby.lobbyId),
    });
  }

  function colorOfSeat(lobby, clientId) {
    if (lobby.chess) {
      if (lobby.chess.whiteId === clientId) return 'w';
      if (lobby.chess.blackId === clientId) return 'b';
    }
    const index = lobby.players.indexOf(clientId);
    if (index === 0) return 'w';
    if (index === 1) return 'b';
    return null;
  }

  function chessRemaining(chess, color) {
    const base = color === 'w' ? chess.clock.w : chess.clock.b;
    const elapsed = chess.turn === color ? Math.max(0, Date.now() - chess.moveAt) : 0;
    return base - elapsed;
  }

  /** Ends the game for everyone watching the table. */
  function finishChess(lobby, result) {
    if (!lobby.chess || lobby.chess.result) return;
    lobby.chess.result = result;
    lobby.chess.drawOfferBy = null;
    lobby.chess.rematchOfferBy = null;
    lobby.status = 'finished';
    broadcastChess(lobby);
    broadcastLobby(lobby);
    broadcastLobbies(rooms.get(lobby.roomId));
  }

  /** The table of the caller's room, or an error string. */
  function chessLobbyFor(ws, client, lobbyId) {
    const lobby = lobbyForClient(ws, client, lobbyId);
    if (!lobby) return null;
    if (!lobby.chess) {
      sendError(ws, 'This table is not playing anything');
      return null;
    }
    return lobby;
  }

  /** Every lobby of one room, oldest first. */
  function lobbyList(room) {
    return [...lobbies.values()]
      .filter((lobby) => lobby.roomId === room.id && lobby.status !== 'cancelled')
      .sort((a, b) => a.createdAt - b.createdAt)
      .map(lobbyView);
  }

  function broadcastLobbies(room) {
    broadcastToRoom(room, { type: 'game_lobbies', roomId: room.id, lobbies: lobbyList(room) });
  }

  function broadcastLobby(lobby) {
    const room = rooms.get(lobby.roomId);
    if (!room) return;
    broadcastToRoom(room, { type: 'game_lobby_state', lobby: lobbyView(lobby) });
  }

  /** Where a client sits in a lobby, or null. */
  function lobbySeat(lobby, clientId) {
    if (lobby.players.includes(clientId)) return 'player';
    if (lobby.queue.includes(clientId)) return 'queue';
    if (lobby.spectators.includes(clientId)) return 'spectator';
    return null;
  }

  /** waiting / full follow the player count; playing and finished stay put. */
  function refreshLobbyStatus(lobby) {
    if (lobby.status === 'playing' || lobby.status === 'finished' || lobby.status === 'cancelled') return;
    lobby.status = lobby.players.length >= lobby.maxPlayers ? 'full' : 'waiting';
  }

  /**
   * Fills free player seats from the queue, in order, and drops a player who is
   * gone. Status follows the seat count afterwards.
   */
  function fillLobbySeats(lobby) {
    lobby.players = lobby.players.filter((id) => {
      const client = clients.get(id);
      return client && client.roomId === lobby.roomId;
    });
    lobby.queue = lobby.queue.filter((id) => {
      const client = clients.get(id);
      return client && client.roomId === lobby.roomId;
    });
    lobby.spectators = lobby.spectators.filter((id) => {
      const client = clients.get(id);
      return client && client.roomId === lobby.roomId;
    });
    while (lobby.players.length < lobby.maxPlayers && lobby.queue.length > 0) {
      lobby.players.push(lobby.queue.shift());
    }
    if (!lobby.players.includes(lobby.adminId)) {
      // The admin seat is passed on, never left empty while somebody is here.
      const next = lobby.players[0] ?? lobby.queue[0] ?? lobby.spectators[0] ?? null;
      if (next) lobby.adminId = next;
    }
    refreshLobbyStatus(lobby);
  }

  /** Removes a lobby for good and tells the room. */
  function closeLobby(lobby, reason) {
    lobby.status = 'cancelled';
    lobbies.delete(lobby.lobbyId);
    const room = rooms.get(lobby.roomId);
    if (room) {
      broadcastToRoom(room, {
        type: 'game_lobby_closed',
        roomId: room.id,
        lobbyId: lobby.lobbyId,
        reason,
      });
      broadcastLobbies(room);
    }
  }

  /** Takes a client out of every lobby of a room (leaving or disconnecting). */
  function dropClientFromLobbies(clientId, roomId) {
    for (const lobby of [...lobbies.values()]) {
      if (lobby.roomId !== roomId) continue;
      const seat = lobbySeat(lobby, clientId);
      if (!seat) continue;
      // A live chess game ends when one of its players walks out.
      if (lobby.chess && !lobby.chess.result && lobby.players.includes(clientId)) {
        finishChess(lobby, {
          winner: colorOfSeat(lobby, clientId) === 'w' ? 'b' : 'w',
          reason: 'abandoned',
          by: clientId,
        });
      }
      lobby.players = lobby.players.filter((id) => id !== clientId);
      lobby.queue = lobby.queue.filter((id) => id !== clientId);
      lobby.spectators = lobby.spectators.filter((id) => id !== clientId);
      if (lobby.players.length === 0 && lobby.queue.length === 0) {
        closeLobby(lobby, 'empty');
        continue;
      }
      fillLobbySeats(lobby);
      broadcastLobby(lobby);
    }
    const room = rooms.get(roomId);
    if (room) broadcastLobbies(room);
  }

  /** Game options travel to every client, so only known keys with sane values
   *  are kept. */
  function normalizeLobbyOptions(raw) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {};
    const out = {};
    const control = raw.timeControl;
    if (control && typeof control === 'object') {
      const initialMs = Number.isFinite(control.initialMs) ? Math.round(control.initialMs) : 0;
      const incrementMs = Number.isFinite(control.incrementMs) ? Math.round(control.incrementMs) : 0;
      out.timeControl = {
        initialMs: Math.min(Math.max(initialMs, 0), 4 * 60 * 60 * 1000),
        incrementMs: Math.min(Math.max(incrementMs, 0), 120 * 1000),
      };
    }
    return out;
  }

  /** The lobby of the caller's room, or an error string. */
  function lobbyForClient(ws, client, lobbyId) {
    if (typeof lobbyId !== 'string' || lobbyId.length === 0) {
      sendError(ws, 'Invalid lobby id');
      return null;
    }
    const lobby = lobbies.get(lobbyId);
    if (!lobby || lobby.roomId !== client.roomId) {
      sendError(ws, 'Lobby not found');
      return null;
    }
    return lobby;
  }

  /** Admin-only lobby actions: the admin must be a player, not a watcher. */
  function requireLobbyAdmin(ws, lobby, clientId) {
    if (lobby.adminId !== clientId) {
      sendError(ws, 'Only the lobby admin can do this');
      return false;
    }
    if (!lobby.players.includes(clientId)) {
      sendError(ws, 'Only a player can do this');
      return false;
    }
    return true;
  }

  function leaveCurrentRoom(clientId) {
    const client = clients.get(clientId);
    if (!client || !client.roomId) return;

    const room = rooms.get(client.roomId);
    client.roomId = null;
    if (!room) return;

    // A sender who leaves takes their unfinished transfers with them.
    if (room.transfers) {
      for (const [id, transfer] of [...room.transfers]) {
        if (transfer.senderId === clientId) dropTransfer(room, id, 'sender left', clientId);
      }
    }
    // Leaving a room also leaves its lobbies.
    dropClientFromLobbies(clientId, room.id);
    room.members.delete(clientId);
    if (room.members.size > 0) {
      broadcastToRoom(room, { type: 'member_left', roomId: room.id, clientId });
    }
  }

  /** The longest-standing remaining member: the one holding the room key. */
  function keyHolderFor(room, exceptClientId) {
    for (const clientId of room.members.keys()) {
      if (clientId !== exceptClientId) return clientId;
    }
    return null;
  }

  /** Parses and validates one incoming message, returning a plain object or null. */
  function parse(raw) {
    let data;
    try {
      data = JSON.parse(raw.toString());
    } catch {
      return null;
    }
    return data && typeof data === 'object' && !Array.isArray(data) ? data : null;
  }

  wss.on('connection', (ws, req) => {
    // Send small frames right away instead of waiting to batch them (Nagle).
    req.socket.setNoDelay(true);
    const clientId = randomUUID();
    // A browser always sends Origin on a WebSocket connection; the app does not.
    // Browser connections are guests: they may chat but not manage rooms.
    const browser = req.headers.origin !== undefined;
    const colorIndex = pickColorIndex(clientId);
    clients.set(clientId, { ws, name: null, publicKey: null, roomId: null, userCode: null, avatarId: null, colorIndex, browser });

    ws.on('message', (raw, isBinary) => {
      if (isBinary) return handleFileChunk(ws, clientId, Buffer.from(raw));
      const data = parse(raw);
      if (!data) return sendError(ws, 'Invalid message');

      const client = clients.get(clientId);

      // Only "join" is allowed before the client has a name and public key.
      if (data.type === 'join') {
        const name = cleanName(data.name, MAX_NAME_LENGTH);
        if (!name) return sendError(ws, 'Name is required');
        if (!isBase64OfLength(data.publicKey, X25519_KEY_BYTES)) {
          return sendError(ws, 'Invalid public key');
        }
        client.name = name;
        client.publicKey = data.publicKey;
        // Optional and kept only when well-formed; older apps send no code.
        client.userCode = typeof data.userCode === 'string' && USER_CODE_PATTERN.test(data.userCode)
          ? data.userCode
          : null;
        client.avatarId = normalizeAvatarId(data.avatarId);
        // Recompute the identity colour once the stable user code is known, so
        // it survives reconnects (same user code -> same colour).
        client.colorIndex = pickColorIndex(clientId, client.userCode);
        // protocol lets the app detect an old server still running on the port.
        // serverTime lets clients correct clock skew; colorIndex is this
        // device's stable identity colour.
        return send(ws, {
          type: 'welcome',
          clientId,
          protocol: PROTOCOL_VERSION,
          deletedRoomIds: [...deletedRoomIds],
          serverTime: Date.now(),
          colorIndex: client.colorIndex,
        });
      }

      if (!client.name) {
        return sendError(ws, 'Join first');
      }
      if (client.browser && GUEST_BLOCKED_TYPES.has(data.type)) {
        return sendError(ws, 'Guests cannot manage rooms');
      }

      switch (data.type) {
        case 'list_rooms': {
          const list = [...rooms.values()].map(roomSummary);
          return send(ws, { type: 'rooms', rooms: list, deletedRoomIds: [...deletedRoomIds] });
        }

        case 'create_room': {
          const name = cleanName(data.name, MAX_ROOM_NAME_LENGTH);
          if (!name) return sendError(ws, 'Room name is required');
          // Restoring a room this device still has locally: same id, new owner.
          // Refused when the room is live or was deleted by its owner.
          let roomId = randomUUID();
          const restoring = data.restoreRoomId !== undefined;
          if (restoring) {
            if (typeof data.restoreRoomId !== 'string' || !ROOM_ID_PATTERN.test(data.restoreRoomId)) {
              return sendError(ws, 'Invalid room id');
            }
            if (rooms.has(data.restoreRoomId)) return sendError(ws, 'Room already exists');
            if (deletedRoomIds.has(data.restoreRoomId)) return sendError(ws, 'Room was deleted');
            roomId = data.restoreRoomId;
          }
          // Optional password: an access check only, independent of encryption.
          const wantsPassword = typeof data.password === 'string' && data.password.length > 0;
          if (wantsPassword && data.password.length < MIN_ROOM_PASSWORD) {
            return sendError(ws, 'The password is too short', 'PASSWORD_TOO_SHORT');
          }
          if (wantsPassword && data.password.length > MAX_ROOM_PASSWORD) {
            return sendError(ws, 'The password is too long', 'PASSWORD_TOO_LONG');
          }
          // End-to-end encryption is on by default. Turning it off means the
          // host can read the messages, which the clients say out loud.
          if (data.encryptionEnabled !== undefined && typeof data.encryptionEnabled !== 'boolean') {
            return sendError(ws, 'Invalid encryption setting');
          }
          // Joining the new room leaves any previous one.
          leaveCurrentRoom(clientId);
          const room = {
            id: roomId,
            name,
            createdAt: Date.now(),
            ownerToken: randomBytes(24).toString('base64url'),
            ownerId: clientId,
            deletedMessageMode: DEFAULT_DELETED_MESSAGE_MODE,
            roomIcon: DEFAULT_ROOM_ICON,
            encryptionEnabled: data.encryptionEnabled !== false,
            members: new Map(),
            messages: [],
            deletedMessageIds: new Set(),
          };
          if (wantsPassword) {
            const { salt, hash } = hashRoomPassword(data.password);
            room.passwordSalt = salt;
            room.passwordHash = hash;
          }
          rooms.set(room.id, room);
          room.members.set(clientId, {
            clientId,
            name: client.name,
            publicKey: client.publicKey,
            userCode: client.userCode,
            avatarId: client.avatarId,
            colorIndex: client.colorIndex,
            guest: client.browser === true,
          });
          client.roomId = room.id;
          return send(ws, {
            type: 'room_created',
            room: roomSummary(room),
            // Only the creator ever receives the owner token.
            ownerToken: room.ownerToken,
          });
        }

        case 'join_room': {
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');

          if (!isBase64OfLength(data.publicKey, X25519_KEY_BYTES)) {
            return sendError(ws, 'Invalid public key');
          }

          // A password-protected room answers nothing (no members, no history,
          // no key exchange) until the password is right. Members already in
          // the room keep their access, so a password change never kicks them.
          if (room.passwordHash && client.roomId !== room.id) {
            if (typeof data.password !== 'string' || data.password.length === 0) {
              return sendError(ws, 'This room needs a password', 'ROOM_PASSWORD_REQUIRED');
            }
            if (!roomPasswordMatches(room, data.password)) {
              return sendError(ws, 'Wrong room password', 'ROOM_PASSWORD_INVALID');
            }
          }

          // Presenting the owner token (e.g. after a reconnect) restores ownership.
          claimOwnership(room, clientId, data.ownerToken);
          const isOwner = room.ownerId === clientId;

          // Already a member (e.g. the creator, added by create_room): answer
          // with the current state instead of an error. Nothing is re-broadcast.
          if (client.roomId === room.id) {
            const member = room.members.get(clientId);
            if (member) member.publicKey = data.publicKey;
            // The creator makes the key when nobody else holds it yet.
            const holder = room.ownerId === clientId && room.members.size === 1
              ? null
              : keyHolderFor(room, clientId);
            return send(ws, roomJoinedPayload(room, holder, isOwner));
          }
          // Joining a room leaves the previous one.
          leaveCurrentRoom(clientId);

          const keyHolderId = keyHolderFor(room, clientId);
          const member = {
            clientId, name: client.name, publicKey: data.publicKey,
            userCode: client.userCode, avatarId: client.avatarId,
            colorIndex: client.colorIndex,
            // A browser connection is a guest: the clients show a badge for it.
            guest: client.browser === true,
          };
          room.members.set(clientId, member);
          client.roomId = room.id;

          send(ws, roomJoinedPayload(room, keyHolderId, isOwner));
          broadcastToRoom(
            room,
            { type: 'member_joined', roomId: room.id, member: memberPublicView(room, member), keyHolderId },
            clientId,
          );
          return;
        }

        case 'delete_room': {
          // Owner only. Removes the room, its messages and its members.
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (!isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the room owner can do this');
          }
          for (const memberId of room.members.keys()) {
            const member = clients.get(memberId);
            if (member) member.roomId = null;
          }
          // A deleted room takes its lobbies with it.
          for (const lobby of [...lobbies.values()]) {
            if (lobby.roomId === room.id) lobbies.delete(lobby.lobbyId);
          }
          room.members.clear();
          room.messages = [];
          rooms.delete(room.id);
          rememberDeletedRoom(room.id);
          return broadcastAll({ type: 'room_deleted', roomId: room.id });
        }

        case 'set_room_settings': {
          // Owner only. Changes the room's logo and/or how deleted messages show.
          // Applies to every member, and is announced to them with both values.
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (!isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the room owner can do this');
          }
          const hasMode = data.deletedMessageMode !== undefined;
          const hasIcon = data.roomIcon !== undefined;
          const hasEncryption = data.encryptionEnabled !== undefined;
          if (!hasMode && !hasIcon && !hasEncryption) return sendError(ws, 'Nothing to change');
          if (hasEncryption && typeof data.encryptionEnabled !== 'boolean') {
            return sendError(ws, 'Invalid encryption setting');
          }
          if (hasMode && !DELETED_MESSAGE_MODES.includes(data.deletedMessageMode)) {
            return sendError(ws, 'Invalid deleted message mode');
          }
          if (hasIcon && !ROOM_ICONS.includes(data.roomIcon)) {
            return sendError(ws, 'Invalid room icon');
          }
          if (hasMode) room.deletedMessageMode = data.deletedMessageMode;
          if (hasIcon) room.roomIcon = data.roomIcon;
          if (hasEncryption) {
            // Messages already stored keep their own shape; the flag decides how
            // new ones travel. Turning it back on does not re-encrypt history.
            room.encryptionEnabled = data.encryptionEnabled;
          }
          return broadcastToRoom(room, {
            type: 'room_settings_updated',
            roomId: room.id,
            deletedMessageMode: room.deletedMessageMode,
            roomIcon: room.roomIcon,
            encryptionEnabled: room.encryptionEnabled !== false,
          });
        }

        case 'set_room_password': {
          // Owner only. Members already in the room stay in; only the next join
          // needs the new password.
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (!isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the room owner can do this');
          }
          const password = data.password;
          if (typeof password !== 'string' || password.length < MIN_ROOM_PASSWORD) {
            return sendError(ws, 'The password is too short', 'PASSWORD_TOO_SHORT');
          }
          if (password.length > MAX_ROOM_PASSWORD) {
            return sendError(ws, 'The password is too long', 'PASSWORD_TOO_LONG');
          }
          const { salt, hash } = hashRoomPassword(password);
          room.passwordSalt = salt;
          room.passwordHash = hash;
          return broadcastToRoom(room, {
            type: 'room_password_changed',
            roomId: room.id,
            hasPassword: true,
          });
        }

        case 'clear_room_password': {
          // Owner only. The room becomes open to join again.
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (!isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the room owner can do this');
          }
          room.passwordHash = undefined;
          room.passwordSalt = undefined;
          return broadcastToRoom(room, {
            type: 'room_password_changed',
            roomId: room.id,
            hasPassword: false,
          });
        }

        case 'rename_room': {
          // Owner only. Everyone sees the new name in the room list.
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (!isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the room owner can do this');
          }
          const name = cleanName(data.newName, MAX_ROOM_NAME_LENGTH);
          if (!name) return sendError(ws, 'Room name is required');
          room.name = name;
          return broadcastAll({ type: 'room_renamed', roomId: room.id, name });
        }

        case 'kick_member': {
          // Owner only. The target is removed and told so; others see member_kicked.
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (!isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the room owner can do this');
          }
          const targetId = data.targetClientId;
          if (typeof targetId !== 'string' || !room.members.has(targetId)) {
            return sendError(ws, 'Target is not a member of this room');
          }
          if (targetId === room.ownerId) {
            return sendError(ws, 'The owner cannot be removed');
          }
          // Send before removing so the target gets the notice too.
          broadcastToRoom(room, { type: 'member_kicked', roomId: room.id, clientId: targetId });
          room.members.delete(targetId);
          const target = clients.get(targetId);
          if (target) target.roomId = null;
          return;
        }

        case 'leave_room': {
          if (client.roomId !== data.roomId) {
            return sendError(ws, 'You are not in this room');
          }
          leaveCurrentRoom(clientId);
          return;
        }

        // ------------------------------------------------------- game lobbies
        // A lobby groups members of one room for a game that is not part of
        // this build yet: the host only keeps the seats and the rules.

        case 'game_lobby_list': {
          const room = rooms.get(client.roomId);
          if (!room) return sendError(ws, 'You are not in a room');
          return send(ws, { type: 'game_lobbies', roomId: room.id, lobbies: lobbyList(room) });
        }

        case 'game_lobby_create': {
          const room = rooms.get(client.roomId);
          if (!room) return sendError(ws, 'You are not in a room');
          const gameId = data.gameId;
          if (typeof gameId !== 'string' || gameId.length === 0 || gameId.length > MAX_GAME_ID_LENGTH) {
            return sendError(ws, 'Invalid game id');
          }
          if (lobbyList(room).length >= MAX_LOBBIES_PER_ROOM) {
            return sendError(ws, 'Too many lobbies in this room');
          }
          const minPlayers = data.minPlayers === undefined ? DEFAULT_LOBBY_MIN : data.minPlayers;
          const maxPlayers = data.maxPlayers === undefined ? DEFAULT_LOBBY_MAX : data.maxPlayers;
          if (!Number.isInteger(minPlayers) || !Number.isInteger(maxPlayers)
            || minPlayers < MIN_LOBBY_CAPACITY || maxPlayers > MAX_LOBBY_CAPACITY
            || minPlayers > maxPlayers) {
            return sendError(ws, 'Invalid lobby capacity');
          }
          const now = Date.now();
          const lobby = {
            lobbyId: randomUUID(),
            roomId: room.id,
            gameId,
            adminId: clientId,
            minPlayers,
            maxPlayers,
            status: 'waiting',
            players: [clientId],
            queue: [],
            spectators: [],
            options: normalizeLobbyOptions(data.options),
            createdAt: now,
          };
          refreshLobbyStatus(lobby);
          lobbies.set(lobby.lobbyId, lobby);
          // The creator gets the lobby id back; the room hears about it.
          send(ws, { type: 'game_lobby_created', lobby: lobbyView(lobby) });
          broadcastLobby(lobby);
          return broadcastLobbies(room);
        }

        case 'game_lobby_join': {
          const lobby = lobbyForClient(ws, client, data.lobbyId);
          if (!lobby) return;
          const seat = lobbySeat(lobby, clientId);
          if (seat) return send(ws, { type: 'game_lobby_state', lobby: lobbyView(lobby) });
          // A game in progress can only be watched.
          const wantsSpectator = data.spectator === true
            || lobby.status === 'playing'
            || lobby.status === 'finished';
          if (wantsSpectator) {
            lobby.spectators.push(clientId);
          } else if (lobby.players.length < lobby.maxPlayers) {
            lobby.players.push(clientId);
            refreshLobbyStatus(lobby);
          } else {
            // Full: the newcomer waits in the queue for a free seat.
            lobby.queue.push(clientId);
            refreshLobbyStatus(lobby);
          }
          broadcastLobby(lobby);
          return broadcastLobbies(rooms.get(lobby.roomId));
        }

        case 'game_lobby_queue': {
          const lobby = lobbyForClient(ws, client, data.lobbyId);
          if (!lobby) return;
          if (lobby.status === 'playing' || lobby.status === 'finished') {
            return sendError(ws, 'The game already started');
          }
          if (lobbySeat(lobby, clientId)) {
            return sendError(ws, 'You are already in this lobby');
          }
          if (lobby.players.length < lobby.maxPlayers) {
            lobby.players.push(clientId);
          } else {
            lobby.queue.push(clientId);
          }
          refreshLobbyStatus(lobby);
          broadcastLobby(lobby);
          return broadcastLobbies(rooms.get(lobby.roomId));
        }

        case 'game_lobby_leave': {
          const lobby = lobbyForClient(ws, client, data.lobbyId);
          if (!lobby) return;
          const seat = lobbySeat(lobby, clientId);
          if (!seat) return sendError(ws, 'You are not in this lobby');
          lobby.players = lobby.players.filter((id) => id !== clientId);
          lobby.queue = lobby.queue.filter((id) => id !== clientId);
          lobby.spectators = lobby.spectators.filter((id) => id !== clientId);
          if (lobby.players.length === 0 && lobby.queue.length === 0) {
            // Nobody left to play: the lobby closes instead of lingering.
            return closeLobby(lobby, 'empty');
          }
          fillLobbySeats(lobby);
          broadcastLobby(lobby);
          return broadcastLobbies(rooms.get(lobby.roomId));
        }

        case 'game_lobby_start': {
          const lobby = lobbyForClient(ws, client, data.lobbyId);
          if (!lobby) return;
          if (!requireLobbyAdmin(ws, lobby, clientId)) return;
          // A finished chess table starts the next game with the colours
          // swapped, so the same two people can play again.
          const rematch = lobby.gameId === 'chess' && lobby.status === 'finished';
          if (!rematch && (lobby.status === 'playing' || lobby.status === 'finished')) {
            return sendError(ws, 'The game already started');
          }
          if (lobby.players.length < lobby.minPlayers) {
            return sendError(ws, 'Not enough players');
          }
          lobby.status = 'playing';
          // Everyone still waiting for a seat watches from now on.
          lobby.spectators.push(...lobby.queue);
          lobby.queue = [];
          if (lobby.gameId === 'chess') {
            lobby.chess = newChessGame(lobby, { swapColours: rematch });
            broadcastChess(lobby);
          }
          broadcastLobby(lobby);
          return broadcastLobbies(rooms.get(lobby.roomId));
        }

        // ------------------------------------------------------- chess
        // The host relays and referees one game per table. Moves are checked
        // against the seat and the turn, the clocks are the host's, and the
        // result is set once.

        case 'chess_move': {
          const lobby = chessLobbyFor(ws, client, data.lobbyId);
          if (!lobby) return;
          const chess = lobby.chess;
          if (chess.result) return sendError(ws, 'The game is over');
          if (lobby.status !== 'playing') return sendError(ws, 'The game has not started');
          const color = colorOfSeat(lobby, clientId);
          if (!color) return sendError(ws, 'Only the players can move');
          if (chess.turn !== color) return sendError(ws, 'It is not your turn');
          const from = data.from;
          const to = data.to;
          if (!Number.isInteger(from) || !Number.isInteger(to)
            || from < 0 || from > 63 || to < 0 || to > 63 || from === to) {
            return sendError(ws, 'Invalid move');
          }
          const promo = typeof data.promo === 'string' ? data.promo.toLowerCase() : undefined;
          if (promo !== undefined && !['q', 'r', 'b', 'n'].includes(promo)) {
            return sendError(ws, 'Invalid promotion');
          }
          if (chess.moves.length >= MAX_CHESS_MOVES) {
            return finishChess(lobby, { winner: null, reason: 'fiftyMove', by: clientId });
          }
          // Clock: the mover spends the time since their turn began and gets
          // the increment. A flag that already fell ends the game instead.
          if (chess.clock.w > 0 || chess.clock.b > 0) {
            const left = chessRemaining(chess, color);
            if (left <= 0) {
              return finishChess(lobby, {
                winner: color === 'w' ? 'b' : 'w',
                reason: 'timeout',
                by: clientId,
              });
            }
            const next = left + chess.clock.inc;
            if (color === 'w') chess.clock.w = next; else chess.clock.b = next;
          }
          const move = { from, to };
          if (promo) move.promo = promo;
          if (typeof data.san === 'string' && data.san.length <= 12) move.san = data.san;
          chess.moves.push(move);
          if (typeof data.fen === 'string' && data.fen.length <= 120) chess.fen = data.fen;
          chess.turn = color === 'w' ? 'b' : 'w';
          chess.moveAt = Date.now();
          chess.drawOfferBy = null;
          if (data.result && typeof data.result === 'object') {
            const reason = typeof data.result.reason === 'string' ? data.result.reason : '';
            if (CHESS_REASONS.has(reason)) {
              const winner = reason === 'checkmate'
                ? color
                : null;
              finishChess(lobby, { winner, reason, by: clientId });
              return;
            }
          }
          broadcastChess(lobby);
          return;
        }

        case 'chess_command': {
          const lobby = chessLobbyFor(ws, client, data.lobbyId);
          if (!lobby) return;
          const chess = lobby.chess;
          const color = colorOfSeat(lobby, clientId);
          const spectator = !color;
          if (spectator && lobby.adminId !== clientId) {
            return sendError(ws, 'Only the players can do this');
          }
          switch (data.action) {
            case 'resign': {
              if (!color || chess.result) return;
              return finishChess(lobby, {
                winner: color === 'w' ? 'b' : 'w',
                reason: 'resignation',
                by: clientId,
              });
            }
            case 'draw_offer': {
              if (!color || chess.result) return;
              chess.drawOfferBy = clientId;
              return broadcastChess(lobby);
            }
            case 'draw_accept': {
              if (!color || chess.result) return;
              // The other player has to have offered it.
              const offerBy = chess.drawOfferBy;
              if (!offerBy || offerBy === clientId) return sendError(ws, 'No draw was offered');
              return finishChess(lobby, { winner: null, reason: 'agreement', by: clientId });
            }
            case 'draw_decline': {
              if (!color || chess.result) return;
              chess.drawOfferBy = null;
              return broadcastChess(lobby);
            }
            case 'finish': {
              if (!color || chess.result) return;
              const reason = typeof data.reason === 'string' ? data.reason : '';
              if (!CHESS_REASONS.has(reason)) return sendError(ws, 'Unknown reason');
              let winner = data.winner === 'w' ? 'w' : (data.winner === 'b' ? 'b' : null);
              if (reason === 'timeout') {
                // A flag only counts against the side whose clock really ran
                // out (with a small grace for the network).
                if (winner !== null) {
                  const loser = winner === 'w' ? 'b' : 'w';
                  if (chessRemaining(chess, loser) > CHESS_GRACE_MS) {
                    return sendError(ws, 'That clock has time left');
                  }
                }
              } else if (reason === 'checkmate' || reason === 'stalemate'
                || reason === 'fiftyMove' || reason === 'threefold'
                || reason === 'insufficientMaterial') {
                // A board verdict comes from the player who just moved.
                if (color === chess.turn) return sendError(ws, 'Not the side that moved');
              }
              return finishChess(lobby, { winner, reason, by: clientId });
            }
            case 'rematch': {
              if (!color) return;
              chess.rematchOfferBy = clientId;
              const otherSeat = color === 'w' ? chess.blackId : chess.whiteId;
              const other = rooms.get(lobby.roomId)?.members.has(otherSeat);
              if (!other) return sendError(ws, 'The other player is not here');
              // Both players wanting it starts the next game at once.
              const asked = chess._rematchAsked instanceof Set ? chess._rematchAsked : new Set();
              asked.add(clientId);
              chess._rematchAsked = asked;
              if (asked.has(chess.whiteId) && asked.has(chess.blackId)) {
                lobby.status = 'playing';
                lobby.chess = newChessGame(lobby, { swapColours: true });
                broadcastChess(lobby);
                broadcastLobby(lobby);
                return broadcastLobbies(rooms.get(lobby.roomId));
              }
              return broadcastChess(lobby);
            }
            case 'abort': {
              if (chess.result) return;
              return finishChess(lobby, {
                winner: color ? (color === 'w' ? 'b' : 'w') : null,
                reason: 'abandoned',
                by: clientId,
              });
            }
            case 'sync': {
              return send(ws, {
                type: 'chess_state',
                roomId: lobby.roomId,
                lobbyId: lobby.lobbyId,
                chess: chessView(chess, lobby.lobbyId),
              });
            }
            default:
              return sendError(ws, 'Unknown chess action');
          }
        }

        case 'game_lobby_watch': {
          const lobby = lobbyForClient(ws, client, data.lobbyId);
          if (!lobby) return;
          if (lobbySeat(lobby, clientId)) {
            return send(ws, { type: 'game_lobby_state', lobby: lobbyView(lobby) });
          }
          lobby.spectators.push(clientId);
          broadcastLobby(lobby);
          broadcastLobbies(rooms.get(lobby.roomId));
          if (lobby.chess) {
            return send(ws, {
              type: 'chess_state',
              roomId: lobby.roomId,
              lobbyId: lobby.lobbyId,
              chess: chessView(lobby.chess, lobby.lobbyId),
            });
          }
          return;
        }

        case 'game_lobby_delete': {
          const lobby = lobbyForClient(ws, client, data.lobbyId);
          if (!lobby) return;
          if (!requireLobbyAdmin(ws, lobby, clientId)) return;
          return closeLobby(lobby, 'deleted');
        }

        case 'game_lobby_state': {
          const lobby = lobbyForClient(ws, client, data.lobbyId);
          if (!lobby) return;
          return send(ws, { type: 'game_lobby_state', lobby: lobbyView(lobby) });
        }

        case 'message': {
          if (client.roomId !== data.roomId) {
            return sendError(ws, 'You are not in this room');
          }
          if (typeof data.id !== 'string' || data.id.length === 0 || data.id.length > 64) {
            return sendError(ws, 'Invalid message id');
          }
          if (!Number.isSafeInteger(data.timestamp) || data.timestamp <= 0) {
            return sendError(ws, 'Invalid timestamp');
          }
          const room = rooms.get(client.roomId);
          if (!room) return sendError(ws, 'Room not found');

          // The room decides: encrypted rooms take only envelopes, rooms with
          // end-to-end encryption turned off take plain text.
          const plain = Object.prototype.hasOwnProperty.call(data, 'text');
          if (room.encryptionEnabled === false) {
            if (!plain) return sendError(ws, 'This room is not encrypted: send text');
            if (typeof data.text !== 'string' || data.text.length === 0
              || data.text.length > MAX_PLAINTEXT_LENGTH) {
              return sendError(ws, 'Invalid message text');
            }
          } else {
            if (plain) return sendError(ws, 'Plaintext messages are not accepted');
            if (!isBase64OfLength(data.iv, AES_GCM_IV_BYTES)
              || !isBase64OfLength(data.mac, AES_GCM_MAC_BYTES)
              || !isBase64Bounded(data.ciphertext, MAX_CIPHERTEXT_LENGTH)) {
              return sendError(ws, 'Invalid encrypted message');
            }
          }

          const message = {
            id: data.id,
            roomId: room.id,
            senderId: clientId,
            senderName: client.name,
            senderCode: client.userCode,
            avatarId: client.avatarId ?? null,
            colorIndex: client.colorIndex,
            // Badges travel with the message so old history keeps them.
            senderGuest: client.browser === true,
            senderOwner: room.ownerId === clientId,
            timestamp: data.timestamp,
            // receivedAt is the server clock: clients order and display by it,
            // so devices with different clocks still see one order.
            receivedAt: Date.now(),
            // One shape per message: either an envelope or plain text.
            ...(plain
              ? { text: data.text, encrypted: false }
              : { iv: data.iv, ciphertext: data.ciphertext, mac: data.mac, encrypted: true }),
          };
          room.messages.push(message);
          if (room.messages.length > MAX_MESSAGES_PER_ROOM) {
            room.messages.splice(0, room.messages.length - MAX_MESSAGES_PER_ROOM);
          }
          // Keep the room under its memory budget: drop the oldest first, never the new one.
          let total = room.messages.reduce((n, m) => n + messageSize(m), 0);
          while (room.messages.length > 1 && total > roomCipherBudget) {
            total -= messageSize(room.messages.shift());
          }
          return broadcastToRoom(room, { type: 'message', ...message });
        }

        case 'file_start': {
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(client.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (typeof data.transferId !== 'string' || !FILE_ID_PATTERN.test(data.transferId)) {
            return sendError(ws, 'Invalid transfer id');
          }
          if (!Number.isSafeInteger(data.size) || data.size <= 0 || data.size > MAX_FILE_BYTES) {
            return sendError(ws, 'File is empty or larger than 10 MB');
          }
          if (!Number.isSafeInteger(data.chunkSize)
            || data.chunkSize < FILE_CHUNK_MIN || data.chunkSize > FILE_CHUNK_MAX) {
            return sendError(ws, 'Invalid chunk size');
          }
          const chunks = Math.ceil(data.size / data.chunkSize);
          if (data.chunks !== chunks) return sendError(ws, 'Invalid chunk count');
          const transfers = transfersOf(room);
          if (transfers.has(data.transferId)) return sendError(ws, 'Transfer already exists');
          let active = 0;
          for (const t of transfers.values()) if (t.senderId === clientId) active += 1;
          if (active >= MAX_TRANSFERS_PER_CLIENT) return sendError(ws, 'Too many file transfers at once');
          transfers.set(data.transferId, { senderId: clientId, chunkSize: data.chunkSize, chunks, next: 0 });
          return broadcastToRoom(room, {
            type: 'file_start',
            roomId: room.id,
            transferId: data.transferId,
            fromId: clientId,
            size: data.size,
            chunkSize: data.chunkSize,
            chunks,
          }, clientId);
        }

        case 'file_cancel': {
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(client.roomId);
          const transfer = room && transfersOf(room).get(data.transferId);
          if (!transfer || transfer.senderId !== clientId) return sendError(ws, 'Unknown file transfer');
          return dropTransfer(room, data.transferId, 'cancelled');
        }

        case 'file_end': {
          // The file's chunks are all relayed. This message carries the encrypted
          // file name and type, and is stored like any other message.
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(client.roomId);
          if (!room) return sendError(ws, 'Room not found');
          const transfers = transfersOf(room);
          const transfer = transfers.get(data.transferId);
          if (!transfer || transfer.senderId !== clientId) return sendError(ws, 'Unknown file transfer');
          if (transfer.next !== transfer.chunks) return sendError(ws, 'File is incomplete');
          if (typeof data.id !== 'string' || data.id.length === 0 || data.id.length > 64) {
            return sendError(ws, 'Invalid message id');
          }
          if (!Number.isSafeInteger(data.timestamp) || data.timestamp <= 0) {
            return sendError(ws, 'Invalid timestamp');
          }
          if (!isBase64OfLength(data.iv, AES_GCM_IV_BYTES)
            || !isBase64OfLength(data.mac, AES_GCM_MAC_BYTES)
            || !isBase64Bounded(data.ciphertext, MAX_FILE_META_CHARS)) {
            return sendError(ws, 'Invalid encrypted message');
          }
          transfers.delete(data.transferId);
          const message = {
            id: data.id,
            roomId: room.id,
            senderId: clientId,
            senderName: client.name,
            senderCode: client.userCode,
            avatarId: client.avatarId ?? null,
            colorIndex: client.colorIndex,
            timestamp: data.timestamp,
            iv: data.iv,
            ciphertext: data.ciphertext,
            mac: data.mac,
            transferId: data.transferId,
          };
          room.messages.push(message);
          if (room.messages.length > MAX_MESSAGES_PER_ROOM) {
            room.messages.splice(0, room.messages.length - MAX_MESSAGES_PER_ROOM);
          }
          let total = room.messages.reduce((n, m) => n + messageSize(m), 0);
          while (room.messages.length > 1 && total > roomCipherBudget) {
            total -= messageSize(room.messages.shift());
          }
          return broadcastToRoom(room, { type: 'message', ...message });
        }

        case 'delete_message': {
          // The sender may delete their own message. The owner (with the owner
          // token) may delete anyone's. Removed from the host's history and
          // remembered as a tombstone, so members who join later do not get it.
          if (client.roomId !== data.roomId) {
            return sendError(ws, 'You are not in this room');
          }
          const room = rooms.get(data.roomId);
          if (!room || typeof data.messageId !== 'string') {
            return sendError(ws, 'Invalid message');
          }
          const index = room.messages.findIndex((m) => m.id === data.messageId);
          if (index < 0) return sendError(ws, 'Message not found');
          const isSender = room.messages[index].senderId === clientId;
          if (!isSender && !isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the sender or the room owner can delete this message');
          }
          room.messages.splice(index, 1);
          addTombstone(room.deletedMessageIds, data.messageId);
          return broadcastToRoom(room, { type: 'message_deleted', roomId: room.id, messageId: data.messageId });
        }

        case 'wrapped_key': {
          // A room key wrapped for one member. Route it only to that member.
          const room = rooms.get(client.roomId);
          if (!room || client.roomId !== data.roomId) {
            return sendError(ws, 'You are not in this room');
          }
          if (typeof data.toId !== 'string' || !room.members.has(data.toId) || data.toId === clientId) {
            return sendError(ws, 'Target is not a member of this room');
          }
          if (!isBase64OfLength(data.iv, AES_GCM_IV_BYTES)
            || !isBase64OfLength(data.mac, AES_GCM_MAC_BYTES)
            || !isBase64Bounded(data.ciphertext, MAX_WRAPPED_KEY_LENGTH)) {
            return sendError(ws, 'Invalid wrapped key');
          }
          const target = clients.get(data.toId);
          if (!target) return sendError(ws, 'Target is not connected');
          return send(target.ws, {
            type: 'wrapped_key',
            roomId: room.id,
            fromId: clientId,
            toId: data.toId,
            iv: data.iv,
            ciphertext: data.ciphertext,
            mac: data.mac,
          });
        }

        case 'key_request': {
          // Asks the other members of the room to wrap the room key for us.
          // The server only relays the request; it never sees key material.
          const room = rooms.get(client.roomId);
          if (!room || client.roomId !== data.roomId) {
            return sendError(ws, 'You are not in this room');
          }
          const member = room.members.get(clientId);
          return broadcastToRoom(room, {
            type: 'key_request',
            roomId: room.id,
            fromId: clientId,
            publicKey: member.publicKey,
          }, clientId);
        }

        case 'history_request': {
          // A new member asks for the room's history. The server picks one online
          // member to answer: the owner if present, otherwise the oldest online member.
          // Only that member sends the encrypted history back (see history_* below).
          const room = rooms.get(client.roomId);
          if (!room || client.roomId !== data.roomId) {
            return sendError(ws, 'You are not in this room');
          }
          const member = room.members.get(clientId);
          const responder = pickHistoryResponder(room, clientId);
          if (!responder) {
            return send(ws, { type: 'history_unavailable', roomId: room.id });
          }
          return send(clients.get(responder).ws, {
            type: 'history_request',
            roomId: room.id,
            fromId: clientId,
            publicKey: member.publicKey,
          });
        }

        case 'history_start':
        case 'history_chunk':
        case 'history_end': {
          // Encrypted history frames go from the responder to the new member only.
          // The server checks the route and size but never decrypts anything.
          const room = rooms.get(client.roomId);
          if (!room || client.roomId !== data.roomId) {
            return sendError(ws, 'You are not in this room');
          }
          const target = typeof data.toId === 'string' ? clients.get(data.toId) : null;
          if (!target || !room.members.has(data.toId)) {
            return sendError(ws, 'History target is not in this room');
          }
          if (data.type === 'history_chunk') {
            // A chunk carries saved records: { id, senderId, ..., ciphertext, iv, mac }.
            // Each record is checked here, but the content stays encrypted.
            if (!Array.isArray(data.records)) {
              return sendError(ws, 'History chunk is malformed');
            }
            let total = 0;
            for (const record of data.records) {
              if (!record || typeof record.ciphertext !== 'string') {
                return sendError(ws, 'History chunk is malformed');
              }
              if (record.ciphertext.length > MAX_CIPHERTEXT_LENGTH) {
                return sendError(ws, 'History record too large');
              }
              total += record.ciphertext.length;
              if (record.blob !== undefined) {
                if (typeof record.blob !== 'string') return sendError(ws, 'History chunk is malformed');
                if (record.blob.length > MAX_FILE_BLOB_CHARS) return sendError(ws, 'History file too large');
                total += record.blob.length;
              }
            }
            if (total > MAX_HISTORY_CHUNK_CHARS) {
              return sendError(ws, 'History chunk too large');
            }
          }
          const room2 = rooms.get(data.roomId);
          const payload = { ...data, fromId: clientId, toId: undefined };
          if (data.type === 'history_chunk' && room2) {
            // Records deleted for everyone are never passed on.
            payload.records = data.records.filter((r) => !room2.deletedMessageIds.has(r.id));
          }
          return send(target.ws, payload);
        }

        case 'edit_message': {
          // Only the sender (or the owner) may edit. The client re-encrypts the
          // text with a fresh IV; the server replaces the stored envelope and
          // relays it. The server never sees plaintext.
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(data.roomId);
          if (!room || typeof data.messageId !== 'string') return sendError(ws, 'Invalid message');
          const index = room.messages.findIndex((m) => m.id === data.messageId);
          if (index < 0) return sendError(ws, 'Message not found');
          if (room.messages[index].senderId !== clientId && !isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the sender or the room owner can edit this message');
          }
          if (!Number.isSafeInteger(data.timestamp) || data.timestamp <= 0) {
            return sendError(ws, 'Invalid timestamp');
          }
          // Same rule as a new message: the room's own shape decides.
          let edited;
          if (room.encryptionEnabled === false) {
            if (typeof data.text !== 'string' || data.text.length === 0
              || data.text.length > MAX_PLAINTEXT_LENGTH) {
              return sendError(ws, 'Invalid message text');
            }
            edited = { ...room.messages[index], iv: undefined, ciphertext: undefined, mac: undefined,
              text: data.text, encrypted: false, timestamp: data.timestamp };
          } else {
            if (!isBase64OfLength(data.iv, AES_GCM_IV_BYTES)
              || !isBase64OfLength(data.mac, AES_GCM_MAC_BYTES)
              || !isBase64Bounded(data.ciphertext, MAX_CIPHERTEXT_LENGTH)) {
              return sendError(ws, 'Invalid encrypted message');
            }
            edited = { ...room.messages[index], iv: data.iv, ciphertext: data.ciphertext, mac: data.mac,
              text: undefined, encrypted: true, timestamp: data.timestamp };
          }
          room.messages[index] = edited;
          return broadcastToRoom(room, { type: 'message_edited', roomId: room.id, messageId: data.messageId, message: edited });
        }

        case 'reaction': {
          // A quick reaction. The reaction glyph travels openly (it carries no
          // message text); the target message stays encrypted.
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(data.roomId);
          if (!room || typeof data.messageId !== 'string') return sendError(ws, 'Invalid message');
          if (typeof data.glyph !== 'string' || data.glyph.length > 16) return sendError(ws, 'Invalid reaction');
          if (room.messages.findIndex((m) => m.id === data.messageId) < 0) {
            return sendError(ws, 'Message not found');
          }
          const react = {
            roomId: room.id, messageId: data.messageId,
            senderId: clientId, senderName: client.name,
            avatarId: client.avatarId ?? null, colorIndex: client.colorIndex,
            glyph: data.glyph, timestamp: Date.now(),
          };
          if (!room.reactions) room.reactions = new Map();
          const list = room.reactions.get(data.messageId) ?? [];
          const existing = list.findIndex((r) => r.senderId === clientId);
          if (existing >= 0) {
            if (list[existing].glyph === data.glyph) {
              list.splice(existing, 1);
            } else {
              list[existing] = react;
            }
          } else {
            list.push(react);
          }
          if (list.length === 0) room.reactions.delete(data.messageId);
          else room.reactions.set(data.messageId, list);
          return broadcastToRoom(room, { type: 'reaction', roomId: room.id, messageId: data.messageId, reactions: list });
        }

        case 'typing': {
          // "Is typing" is relayed to the rest of the room and never stored:
          // nothing to keep, nothing to leak after it stops.
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(client.roomId);
          if (!room) return sendError(ws, 'Room not found');
          for (const id of room.members.keys()) {
            if (id === clientId) continue;
            const member = clients.get(id);
            if (member) send(member.ws, { type: 'typing', roomId: room.id, byId: clientId, name: client.name });
          }
          return;
        }

        case 'read_receipt': {
          // A member marks a message (and everything before it) as read. The
          // server relays the latest read id to the sender; nothing is stored.
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(data.roomId);
          if (!room || typeof data.messageId !== 'string') return sendError(ws, 'Invalid message');
          const targetId = data.targetClientId;
          if (typeof targetId !== 'string' || !room.members.has(targetId)) {
            return sendError(ws, 'Target is not a member of this room');
          }
          return send(clients.get(targetId).ws, {
            type: 'read_receipt', roomId: room.id, messageId: data.messageId, byId: clientId,
          });
        }

        case 'pin': {
          // The sender of a message, or the room owner, can pin it. Pins are
          // kept per room and announced to everyone.
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(data.roomId);
          if (!room || typeof data.messageId !== 'string') return sendError(ws, 'Invalid message');
          const target = room.messages.find((m) => m.id === data.messageId);
          if (!target) return sendError(ws, 'Message not found');
          if (target.senderId !== clientId && !isOwnerToken(room, data.ownerToken)) {
            return sendError(ws, 'Only the sender or the room owner can pin this message');
          }
          if (!room.pinned) room.pinned = [];
          const pins = room.pinned;
          if (data.action === 'unpin') {
            const i = pins.indexOf(data.messageId);
            if (i >= 0) pins.splice(i, 1);
          } else if (!pins.includes(data.messageId) && pins.length < 10) {
            pins.push(data.messageId);
          } else if (pins.length >= 10) {
            return sendError(ws, 'Too many pinned messages');
          }
          return broadcastToRoom(room, { type: 'pin_updated', roomId: room.id, pinned: [...pins] });
        }

        case 'forward': {
          // Forward a text, file or image message. The client re-wraps the
          // original encrypted envelope for the target room and marks it as a
          // forward. The server relays it like a normal message.
          if (client.roomId !== data.roomId) return sendError(ws, 'You are not in this room');
          const room = rooms.get(data.roomId);
          if (!room) return sendError(ws, 'Room not found');
          if (typeof data.id !== 'string' || data.id.length === 0 || data.id.length > 64) {
            return sendError(ws, 'Invalid message id');
          }
          if (!Number.isSafeInteger(data.timestamp) || data.timestamp <= 0) {
            return sendError(ws, 'Invalid timestamp');
          }
          if (!isBase64OfLength(data.iv, AES_GCM_IV_BYTES)
            || !isBase64OfLength(data.mac, AES_GCM_MAC_BYTES)
            || !isBase64Bounded(data.ciphertext, MAX_CIPHERTEXT_LENGTH)) {
            return sendError(ws, 'Invalid encrypted message');
          }
          const message = {
            id: data.id,
            roomId: room.id,
            senderId: clientId,
            senderName: client.name,
            senderCode: client.userCode,
            avatarId: client.avatarId ?? null,
            colorIndex: client.colorIndex,
            timestamp: data.timestamp,
            receivedAt: Date.now(),
            iv: data.iv,
            ciphertext: data.ciphertext,
            mac: data.mac,
            transferId: data.transferId,
            forwarded: true,
          };
          room.messages.push(message);
          if (room.messages.length > MAX_MESSAGES_PER_ROOM) {
            room.messages.splice(0, room.messages.length - MAX_MESSAGES_PER_ROOM);
          }
          let total = room.messages.reduce((n, m) => n + messageSize(m), 0);
          while (room.messages.length > 1 && total > roomCipherBudget) {
            total -= messageSize(room.messages.shift());
          }
          return broadcastToRoom(room, { type: 'message', ...message });
        }

        default:
          return sendError(ws, 'Unknown message type');
      }
    });

    ws.on('close', () => {
      leaveCurrentRoom(clientId);
      clients.delete(clientId);
    });

    ws.on('error', () => {
      // Errors are followed by 'close'; cleanup happens there.
    });
  });

  function roomJoinedPayload(room, keyHolderId, isOwner) {
    return {
      type: 'room_joined',
      roomId: room.id,
      name: room.name,
      // Null when the joiner is alone and must create the room key itself.
      keyHolderId,
      isOwner,
      members: [...room.members.values()].map((m) => memberPublicView(room, m)),
      history: room.messages,
      deletedMessageIds: [...room.deletedMessageIds],
      deletedMessageMode: room.deletedMessageMode,
      hasPassword: Boolean(room.passwordHash),
      encryptionEnabled: room.encryptionEnabled !== false,
      roomIcon: room.roomIcon,
      pinned: room.pinned ? [...room.pinned] : [],
      reactions: room.reactions
        ? Object.fromEntries([...room.reactions.entries()].map((e) => [e[0], e[1]]))
        : {},
    };
  }

  return wss;
}

module.exports = { createChatServer };

if (require.main === module) {
  const port = Number(process.env.PORT) || 8080;
  const host = process.env.HOST || '0.0.0.0';
  // Rooms and messages stay in memory. Only the list of deleted room ids is saved,
  // so a restarted server still refuses to restore rooms that were deleted.
  const tombstoneFile = process.env.TOMBSTONE_FILE || path.join(__dirname, 'data', 'deleted-rooms.json');
  createChatServer({ port, host, tombstoneFile });
  console.log(`Chat server listening on ws://${host}:${port} (messages in memory; deleted-room list in ${tombstoneFile})`);
}
