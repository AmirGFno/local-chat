const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { randomBytes, hkdfSync, createCipheriv, createPrivateKey, createPublicKey, diffieHellman, webcrypto } = require('crypto');
const WebSocket = require('ws');
const { createChatServer } = require('../index.js');
const { buildGuestPage, dartSource, DART_OUT } = require('../scripts/build-guest-page.js');

const PORT = 18080 + Math.floor(Math.random() * 1000);
const URL = `ws://127.0.0.1:${PORT}`;
let server;
const openClients = [];

// Fake but well-formed encrypted fields (the server only validates shape).
const b64 = (n) => randomBytes(n).toString('base64');
const publicKey = () => b64(32);
const envelope = (extra = {}) => ({
  id: randomBytes(8).toString('hex'),
  iv: b64(12),
  ciphertext: b64(40),
  mac: b64(16),
  timestamp: Date.now(),
  ...extra,
});

before(() => {
  server = createChatServer({ port: PORT, host: '127.0.0.1' });
});

after(() => {
  // Terminate leftover sockets so a failing test cannot keep the process alive.
  for (const ws of openClients) ws.terminate();
  server.close();
});

/** Opens a client that buffers every incoming message. */
function connect(url = URL, options = {}) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url, options);
    openClients.push(ws);
    ws.inbox = [];
    ws.waiters = [];
    ws.on('message', (raw, isBinary) => {
      // Binary frames (file chunks) are kept as raw bytes.
      const msg = isBinary ? { type: '__binary', data: Buffer.from(raw) } : JSON.parse(raw.toString());
      // A message is either handed to a waiting call or kept in the inbox,
      // never both.
      const waiter = ws.waiters.find((w) => w.pred(msg));
      if (waiter) {
        ws.waiters = ws.waiters.filter((w) => w !== waiter);
        waiter.resolve(msg);
        return;
      }
      ws.inbox.push(msg);
    });
    ws.once('open', () => resolve(ws));
    ws.once('error', reject);
  });
}

/** Waits for the next message matching `type` (optionally with a predicate). */
function next(ws, type, pred = () => true) {
  const match = (m) => m.type === type && pred(m);
  const existing = ws.inbox.find(match);
  if (existing) {
    ws.inbox.splice(ws.inbox.indexOf(existing), 1);
    return Promise.resolve(existing);
  }
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`timeout waiting for ${type}`)), 2000);
    ws.waiters.push({
      pred: match,
      resolve: (m) => {
        clearTimeout(timer);
        resolve(m);
      },
    });
  });
}

/** Asserts that no message of `type` arrives within a short window. */
async function expectNone(ws, type) {
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(ws.inbox.some((m) => m.type === type), false, `unexpected ${type}`);
}

function send(ws, obj) {
  ws.send(JSON.stringify(obj));
}

async function joinAs(name, url = URL) {
  const ws = await connect(url);
  const pk = publicKey();
  send(ws, { type: 'join', name, publicKey: pk });
  const welcome = await next(ws, 'welcome');
  assert.ok(welcome.clientId);
  return { ws, clientId: welcome.clientId, publicKey: pk, name };
}

/** Creates a room with `creator` and returns its id. */
async function createRoom(creator, name = 'room') {
  send(creator.ws, { type: 'create_room', name });
  const { room } = await next(creator.ws, 'room_created');
  return room.id;
}

test('join requires a name and a valid X25519 public key', async () => {
  const ws = await connect();
  send(ws, { type: 'join', name: '   ', publicKey: publicKey() });
  assert.match((await next(ws, 'error')).message, /Name/);

  send(ws, { type: 'join', name: 'Ali', publicKey: 'not-a-key' });
  assert.match((await next(ws, 'error')).message, /public key/);

  send(ws, { type: 'join', name: 'Ali', publicKey: publicKey() });
  const welcome = await next(ws, 'welcome');
  assert.equal(typeof welcome.clientId, 'string');
  ws.close();
});

test('commands before join are rejected', async () => {
  const ws = await connect();
  send(ws, { type: 'list_rooms' });
  assert.match((await next(ws, 'error')).message, /Join first/);
  ws.close();
});

test('join_room returns members with public keys, keyHolderId and member_joined', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);

  // The creator is already a member (create_room). Its join_room answers with
  // the current state: alone, so it must create the room key.
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  const joinedA = await next(a.ws, 'room_joined');
  assert.equal(joinedA.keyHolderId, null);
  assert.equal(joinedA.members.length, 1);
  assert.equal(joinedA.members[0].clientId, a.clientId);
  assert.equal(joinedA.members[0].name, 'Ali');
  assert.equal(joinedA.members[0].publicKey, a.publicKey);
  assert.equal(joinedA.members[0].isOwner, true);
  assert.equal(joinedA.members[0].userCode, null);
  assert.equal(joinedA.members[0].avatarId, null);
  assert.ok(Number.isInteger(joinedA.members[0].colorIndex));
  assert.deepEqual(joinedA.history, []);

  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  const joinedB = await next(b.ws, 'room_joined');
  assert.equal(joinedB.keyHolderId, a.clientId, 'oldest member holds the key');
  assert.equal(joinedB.members.length, 2);

  const joinedMsg = await next(a.ws, 'member_joined');
  assert.equal(joinedMsg.member.clientId, b.clientId);
  assert.equal(joinedMsg.member.publicKey, b.publicKey);
  assert.equal(joinedMsg.keyHolderId, a.clientId);

  // Re-joining the same room returns the current state, not an error.
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  const again = await next(b.ws, 'room_joined');
  assert.equal(again.members.length, 2);

  a.ws.close();
  b.ws.close();
});

test('wrapped_key is routed only to the target member', async () => {
  const a = await joinAs('Holder');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  const b = await joinAs('Newbie');
  const c = await joinAs('Bystander');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  send(c.ws, { type: 'join_room', roomId, publicKey: c.publicKey });
  await next(c.ws, 'room_joined');

  const wrapped = { roomId, toId: b.clientId, iv: b64(12), ciphertext: b64(48), mac: b64(16) };
  send(a.ws, { type: 'wrapped_key', ...wrapped });

  const received = await next(b.ws, 'wrapped_key');
  assert.equal(received.fromId, a.clientId);
  assert.equal(received.toId, b.clientId);
  assert.equal(received.ciphertext, wrapped.ciphertext);
  assert.equal(received.iv, wrapped.iv);
  assert.equal(received.mac, wrapped.mac);
  await expectNone(c.ws, 'wrapped_key');

  // Targets outside the room are rejected.
  const outsider = await joinAs('Outsider');
  send(a.ws, { type: 'wrapped_key', ...wrapped, toId: outsider.clientId });
  assert.match((await next(a.ws, 'error')).message, /not a member/);

  [a, b, c, outsider].forEach((x) => x.ws.close());
});

test('messages are relayed as ciphertext and stored as ciphertext in history', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');

  const env = envelope({ id: 'm-1' });
  send(a.ws, { type: 'message', roomId, ...env });

  const got = await next(b.ws, 'message');
  assert.equal(got.senderId, a.clientId, 'server sets senderId');
  assert.equal(got.senderName, 'Ali');
  assert.equal(got.ciphertext, env.ciphertext);
  assert.equal(got.iv, env.iv);
  assert.equal(got.mac, env.mac);
  assert.equal(got.timestamp, env.timestamp);
  assert.equal('text' in got, false, 'no plaintext field');
  await next(a.ws, 'message'); // sender also receives its own message

  // A late joiner gets the stored envelope as history, still encrypted.
  const c = await joinAs('Reza');
  send(c.ws, { type: 'join_room', roomId, publicKey: c.publicKey });
  const joined = await next(c.ws, 'room_joined');
  assert.equal(joined.history.length, 1);
  assert.equal(joined.history[0].ciphertext, env.ciphertext);
  assert.equal('text' in joined.history[0], false);

  [a, b, c].forEach((x) => x.ws.close());
});

test('plaintext, malformed envelopes and non-members are rejected', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  send(a.ws, { type: 'message', roomId, id: 'x', text: 'hello', timestamp: Date.now() });
  assert.match((await next(a.ws, 'error')).message, /Plaintext/);

  send(a.ws, { type: 'message', roomId, ...envelope({ iv: 'short' }) });
  assert.match((await next(a.ws, 'error')).message, /Invalid encrypted/);

  const outsider = await joinAs('Nima');
  send(outsider.ws, { type: 'message', roomId, ...envelope() });
  assert.match((await next(outsider.ws, 'error')).message, /not in this room/);

  [a, outsider].forEach((x) => x.ws.close());
});

test('an emptied room is kept in memory and stays in the room list (memberCount 0)', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  await next(a.ws, 'member_joined');

  send(b.ws, { type: 'leave_room', roomId });
  const left = await next(a.ws, 'member_left');
  assert.equal(left.clientId, b.clientId);

  send(a.ws, { type: 'leave_room', roomId });
  await expectNone(a.ws, 'room_deleted');

  const watcher = await joinAs('Watcher');
  send(watcher.ws, { type: 'list_rooms' });
  const list = await next(watcher.ws, 'rooms');
  const room = list.rooms.find((r) => r.id === roomId);
  assert.ok(room, 'empty room is still listed');
  assert.equal(room.memberCount, 0);

  [a, b, watcher].forEach((x) => x.ws.close());
});

test('disconnect removes the member but keeps an empty room', async () => {
  const a = await joinAs('Solo');
  const roomId = await createRoom(a, 'tmp');
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  const watcher = await joinAs('Watcher');
  a.ws.close();
  await new Promise((r) => setTimeout(r, 100));
  await expectNone(watcher.ws, 'room_deleted');

  send(watcher.ws, { type: 'list_rooms' });
  const list = await next(watcher.ws, 'rooms');
  const room = list.rooms.find((r) => r.id === roomId);
  assert.ok(room);
  assert.equal(room.memberCount, 0);
  watcher.ws.close();
});

test('history is capped at 100 encrypted messages per room', async () => {
  const a = await joinAs('Spammer');
  const roomId = await createRoom(a, 'cap');
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  const ids = [];
  for (let i = 0; i < 105; i++) {
    const env = envelope({ id: `m${i}` });
    ids.push(env.id);
    send(a.ws, { type: 'message', roomId, ...env });
  }
  await next(a.ws, 'message', (m) => m.id === 'm104');

  const b = await joinAs('Reader');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  const joined = await next(b.ws, 'room_joined');
  assert.equal(joined.history.length, 100);
  assert.equal(joined.history[0].id, 'm5');
  assert.equal(joined.history.at(-1).id, 'm104');

  a.ws.close();
  b.ws.close();
});

test('create_room makes the creator the first member with a usable count', async () => {
  const a = await joinAs('Owner');
  send(a.ws, { type: 'create_room', name: 'solo' });
  const created = await next(a.ws, 'room_created');
  assert.equal(created.room.memberCount, 1);
  assert.equal(created.room.ownerId, a.clientId, 'creator is registered as the owner');
  send(a.ws, { type: 'join_room', roomId: created.room.id, publicKey: a.publicKey, ownerToken: created.ownerToken });
  const joined = await next(a.ws, 'room_joined');
  assert.equal(joined.members.length, 1);
  assert.equal(joined.isOwner, true);
  assert.equal(joined.keyHolderId, null, 'creator creates the room key');
  a.ws.close();
});

test('key_request is relayed only to the other members of the room', async () => {
  const a = await joinAs('Holder');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');
  const b = await joinAs('Newcomer');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  await next(a.ws, 'member_joined');

  send(b.ws, { type: 'key_request', roomId });
  const req = await next(a.ws, 'key_request');
  assert.equal(req.fromId, b.clientId);
  assert.equal(req.publicKey, b.publicKey);
  a.ws.close();
  b.ws.close();
});

test('welcome carries the protocol version', async () => {
  const ws = await connect();
  send(ws, { type: 'join', name: 'Ver', publicKey: publicKey() });
  const welcome = await next(ws, 'welcome');
  assert.equal(welcome.protocol, 4);
  ws.close();
});

test('a file-sized encrypted envelope (10 MB) is relayed; anything larger is rejected', async () => {
  const a = await joinAs('Sender');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');
  const b = await joinAs('Receiver');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  await next(a.ws, 'member_joined');

  const iv = Buffer.alloc(12, 1).toString('base64');
  const mac = Buffer.alloc(16, 2).toString('base64');
  const big = 'A'.repeat(1900000); // valid base64 alphabet, under the cap
  send(a.ws, { type: 'message', roomId, id: 'big-1', iv, ciphertext: big, mac, timestamp: Date.now() });
  const got = await next(b.ws, 'message');
  assert.equal(got.ciphertext.length, 1900000);

  send(a.ws, { type: 'message', roomId, id: 'big-2', iv, ciphertext: 'A'.repeat(19000004), mac, timestamp: Date.now() });
  assert.match((await next(a.ws, 'error')).message, /Invalid encrypted message/);
  a.ws.close();
  b.ws.close();
});

/** Creates a room as `owner` (joined) and returns { roomId, ownerToken }. */
async function createOwnedRoom(owner, name = 'managed') {
  send(owner.ws, { type: 'create_room', name });
  const created = await next(owner.ws, 'room_created');
  send(owner.ws, { type: 'join_room', roomId: created.room.id, publicKey: owner.publicKey, ownerToken: created.ownerToken });
  await next(owner.ws, 'room_joined');
  return { roomId: created.room.id, ownerToken: created.ownerToken };
}

test('only the owner token can delete a room; others get a clear error', async () => {
  const owner = await joinAs('Boss');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  const guest = await joinAs('Guest');
  send(guest.ws, { type: 'join_room', roomId, publicKey: guest.publicKey });
  await next(guest.ws, 'room_joined');
  await next(owner.ws, 'member_joined');

  // Same public key as the owner is not enough: the token is the proof.
  const impostor = await joinAs('Impostor');
  send(impostor.ws, { type: 'delete_room', roomId, ownerToken: 'nope' });
  assert.match((await next(impostor.ws, 'error')).message, /Only the room owner/);
  send(guest.ws, { type: 'delete_room', roomId });
  assert.match((await next(guest.ws, 'error')).message, /Only the room owner/);

  send(owner.ws, { type: 'delete_room', roomId, ownerToken });
  await next(guest.ws, 'room_deleted', (m) => m.roomId === roomId);
  await next(owner.ws, 'room_deleted', (m) => m.roomId === roomId);

  send(impostor.ws, { type: 'list_rooms' });
  const list = await next(impostor.ws, 'rooms');
  assert.equal(list.rooms.some((r) => r.id === roomId), false);

  send(guest.ws, { type: 'message', roomId, id: 'after', iv: b64(12), ciphertext: b64(8), mac: b64(16), timestamp: Date.now() });
  assert.match((await next(guest.ws, 'error')).message, /not in this room/);

  [owner, guest, impostor].forEach((x) => x.ws.close());
});

test('the owner leaving without deleting keeps the room; owner reclaims it with the token', async () => {
  const owner = await joinAs('Keeper');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  const guest = await joinAs('Stays');
  send(guest.ws, { type: 'join_room', roomId, publicKey: guest.publicKey });
  await next(guest.ws, 'room_joined');
  await next(owner.ws, 'member_joined');

  send(owner.ws, { type: 'leave_room', roomId });
  const left = await next(guest.ws, 'member_left');
  assert.equal(left.clientId, owner.clientId);

  // Room is alive: a new join works and the owner can still manage it from outside.
  const back = await joinAs('Keeper');
  send(back.ws, { type: 'join_room', roomId, publicKey: back.publicKey, ownerToken });
  const joined = await next(back.ws, 'room_joined');
  assert.equal(joined.isOwner, true);
  const meAsMember = joined.members.find((m) => m.clientId === back.clientId);
  assert.equal(meAsMember.isOwner, true);
  const joinedEvent = await next(guest.ws, 'member_joined');
  assert.equal(joinedEvent.member.isOwner, true);

  send(back.ws, { type: 'leave_room', roomId });
  await next(guest.ws, 'member_left');
  send(back.ws, { type: 'rename_room', roomId, ownerToken, newName: 'From outside' });
  const renamed = await next(guest.ws, 'room_renamed');
  assert.equal(renamed.name, 'From outside');

  [owner, guest, back].forEach((x) => x.ws.close());
});

test('rename_room is owner only, validated and broadcast to everyone', async () => {
  const owner = await joinAs('Namer');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  const guest = await joinAs('Other');
  send(guest.ws, { type: 'rename_room', roomId, newName: 'Hacked' });
  assert.match((await next(guest.ws, 'error')).message, /Only the room owner/);

  send(owner.ws, { type: 'rename_room', roomId, ownerToken, newName: '   ' });
  assert.match((await next(owner.ws, 'error')).message, /Room name is required/);

  send(owner.ws, { type: 'rename_room', roomId, ownerToken, newName: 'Team' });
  const renamed = await next(guest.ws, 'room_renamed');
  assert.equal(renamed.roomId, roomId);
  assert.equal(renamed.name, 'Team');
  await next(owner.ws, 'room_renamed');
  [owner, guest].forEach((x) => x.ws.close());
});

test('kick_member is owner only; the target is told, others see member_kicked, and the owner stays', async () => {
  const owner = await joinAs('Host');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  const guest = await joinAs('Victim');
  send(guest.ws, { type: 'join_room', roomId, publicKey: guest.publicKey });
  await next(guest.ws, 'room_joined');
  await next(owner.ws, 'member_joined');
  const third = await joinAs('Bystander');
  send(third.ws, { type: 'join_room', roomId, publicKey: third.publicKey });
  await next(third.ws, 'room_joined');
  await next(owner.ws, 'member_joined');
  await next(guest.ws, 'member_joined');

  send(third.ws, { type: 'kick_member', roomId, targetClientId: guest.clientId });
  assert.match((await next(third.ws, 'error')).message, /Only the room owner/);

  send(owner.ws, { type: 'kick_member', roomId, ownerToken, targetClientId: owner.clientId });
  assert.match((await next(owner.ws, 'error')).message, /owner cannot be removed/);

  send(owner.ws, { type: 'kick_member', roomId, ownerToken, targetClientId: guest.clientId });
  const kickedForOwner = await next(owner.ws, 'member_kicked');
  assert.equal(kickedForOwner.clientId, guest.clientId);
  assert.equal((await next(guest.ws, 'member_kicked')).clientId, guest.clientId);
  assert.equal((await next(third.ws, 'member_kicked')).clientId, guest.clientId);

  send(guest.ws, { type: 'message', roomId, id: 'x1', iv: b64(12), ciphertext: b64(8), mac: b64(16), timestamp: Date.now() });
  assert.match((await next(guest.ws, 'error')).message, /not in this room/);

  [owner, guest, third].forEach((x) => x.ws.close());
});

test('per-room memory budget evicts the oldest encrypted messages first', async () => {
  const port2 = PORT + 2000;
  const url2 = `ws://127.0.0.1:${port2}`;
  const small = createChatServer({ port: port2, host: '127.0.0.1', roomCipherBudget: 3000000 });
  try {
    const a = await joinAs('Budget', url2);
    send(a.ws, { type: 'create_room', name: 'budget' });
    const { room } = await next(a.ws, 'room_created');
    send(a.ws, { type: 'join_room', roomId: room.id, publicKey: a.publicKey });
    await next(a.ws, 'room_joined');

    const iv = Buffer.alloc(12, 1).toString('base64');
    const mac = Buffer.alloc(16, 2).toString('base64');
    for (const id of ['m1', 'm2', 'm3']) {
      send(a.ws, { type: 'message', roomId: room.id, id, iv, ciphertext: 'A'.repeat(1200000), mac, timestamp: Date.now() });
      await next(a.ws, 'message', (m) => m.id === id);
    }

    const b = await joinAs('Later', url2);
    send(b.ws, { type: 'join_room', roomId: room.id, publicKey: b.publicKey });
    const joined = await next(b.ws, 'room_joined');
    assert.deepEqual(joined.history.map((m) => m.id), ['m2', 'm3']);
    a.ws.close();
    b.ws.close();
  } finally {
    small.close();
  }
});

test('history_request goes to the owner, or to the oldest online member when the owner is gone', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  send(owner.ws, { type: 'join_room', roomId, publicKey: owner.publicKey });
  await next(owner.ws, 'room_joined');

  const second = await joinAs('Second');
  send(second.ws, { type: 'join_room', roomId, publicKey: second.publicKey });
  await next(second.ws, 'room_joined');

  const newbie = await joinAs('Newbie');
  send(newbie.ws, { type: 'join_room', roomId, publicKey: newbie.publicKey });
  await next(newbie.ws, 'room_joined');

  // Owner online: owner answers, nobody else is asked.
  send(newbie.ws, { type: 'history_request', roomId });
  const asked = await next(owner.ws, 'history_request');
  assert.equal(asked.fromId, newbie.clientId);
  assert.equal(asked.publicKey, newbie.publicKey);
  await expectNone(second.ws, 'history_request');

  // Owner leaves the room: the oldest remaining online member answers.
  send(owner.ws, { type: 'leave_room', roomId });
  send(newbie.ws, { type: 'history_request', roomId });
  const fallback = await next(second.ws, 'history_request');
  assert.equal(fallback.fromId, newbie.clientId);

  [owner, second, newbie].forEach((x) => x.ws.close());
});

test('history_request with nobody else online answers history_unavailable', async () => {
  const solo = await joinAs('Solo');
  const roomId = await createRoom(solo);
  send(solo.ws, { type: 'join_room', roomId, publicKey: solo.publicKey });
  await next(solo.ws, 'room_joined');
  send(solo.ws, { type: 'history_request', roomId });
  assert.equal((await next(solo.ws, 'history_unavailable')).roomId, roomId);
  solo.ws.close();
});

test('history frames are routed only to the named member and reject oversized chunks', async () => {
  const a = await joinAs('Sender');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');
  const b = await joinAs('Target');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  const c = await joinAs('Bystander');
  send(c.ws, { type: 'join_room', roomId, publicKey: c.publicKey });
  await next(c.ws, 'room_joined');

  send(a.ws, { type: 'history_start', roomId, toId: b.clientId, count: 2 });
  send(a.ws, { type: 'history_chunk', roomId, toId: b.clientId, seq: 0, records: [{ id: 'h1', ciphertext: b64(48), iv: b64(12), mac: b64(16) }] });
  send(a.ws, { type: 'history_end', roomId, toId: b.clientId });
  const start = await next(b.ws, 'history_start');
  assert.equal(start.fromId, a.clientId);
  assert.equal(start.toId, undefined);
  assert.equal((await next(b.ws, 'history_chunk')).seq, 0);
  await next(b.ws, 'history_end');
  await expectNone(c.ws, 'history_chunk');

  send(a.ws, { type: 'history_chunk', roomId, toId: 'nobody', seq: 1, records: [] });
  assert.match((await next(a.ws, 'error')).message, /not in this room/);

  send(a.ws, { type: 'history_chunk', roomId, toId: b.clientId, seq: 2, records: [{ id: 'big', ciphertext: 'A'.repeat(19000004) }] });
  assert.match((await next(a.ws, 'error')).message, /too large/);

  send(a.ws, { type: 'history_chunk', roomId, toId: b.clientId, seq: 3, ciphertext: 'AAAA' });
  assert.match((await next(a.ws, 'error')).message, /malformed/);

  // Many records whose total is over the chunk limit are refused as a whole.
  const big = Array.from({ length: 2 }, (_, i) => ({ id: `r${i}`, ciphertext: 'A'.repeat(15000000) }));
  send(a.ws, { type: 'history_chunk', roomId, toId: b.clientId, seq: 4, records: big });
  assert.match((await next(a.ws, 'error')).message, /chunk too large/);

  [a, b, c].forEach((x) => x.ws.close());
});

test('history file blobs are relayed to the named member only and size-checked', async () => {
  const a = await joinAs('Sender');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');
  const b = await joinAs('Target');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');

  const record = { id: 'f1', ciphertext: b64(48), iv: b64(12), mac: b64(16), transferId: 'a'.repeat(32), blob: 'QUJDRA==' };
  send(a.ws, { type: 'history_chunk', roomId, toId: b.clientId, seq: 0, records: [record] });
  const got = await next(b.ws, 'history_chunk');
  assert.equal(got.records[0].blob, 'QUJDRA==', 'blob arrives unchanged');

  send(a.ws, { type: 'history_chunk', roomId, toId: b.clientId, seq: 1, records: [{ ...record, blob: 'A'.repeat(19000001) }] });
  assert.match((await next(a.ws, 'error')).message, /too large/);

  send(a.ws, { type: 'history_chunk', roomId, toId: b.clientId, seq: 2, records: [{ ...record, blob: 42 }] });
  assert.match((await next(a.ws, 'error')).message, /malformed/);

  [a, b].forEach((x) => x.ws.close());
});

test('a deleted room is announced on connect and list_rooms, and cannot be restored', async () => {
  const owner = await joinAs('Gone');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  send(owner.ws, { type: 'delete_room', roomId, ownerToken });
  await next(owner.ws, 'room_deleted');

  // A client that was offline still learns about the deletion when it connects.
  const late = await connect();
  send(late, { type: 'join', name: 'Late', publicKey: publicKey() });
  const welcome = await next(late, 'welcome');
  assert.ok(welcome.deletedRoomIds.includes(roomId));

  send(late, { type: 'list_rooms' });
  const list = await next(late, 'rooms');
  assert.ok(list.deletedRoomIds.includes(roomId));
  assert.ok(!list.rooms.some((r) => r.id === roomId));

  send(late, { type: 'create_room', name: 'back', restoreRoomId: roomId });
  assert.match((await next(late, 'error')).message, /was deleted/);

  [owner, late].forEach((x) => (x.close ? x.close() : x.ws.close()));
});

test('a room can be restored with its old id by a new owner, but only while it is missing', async () => {
  const first = await joinAs('Founder');
  const roomId = await createRoom(first, 'restorable');
  // The room is still live: restoring it is refused.
  const other = await joinAs('Other');
  send(other.ws, { type: 'create_room', name: 'dup', restoreRoomId: roomId });
  assert.match((await next(other.ws, 'error')).message, /already exists/);

  // A never-seen id is accepted and the restorer becomes its owner.
  const fresh = '6f1c2b9e-1a2b-4c3d-8e4f-0123456789ab';
  send(other.ws, { type: 'create_room', name: 'restored', restoreRoomId: fresh });
  const { room, ownerToken } = await next(other.ws, 'room_created');
  assert.equal(room.id, fresh);
  assert.equal(room.ownerId, other.clientId);
  assert.ok(ownerToken);

  send(other.ws, { type: 'create_room', name: 'bad', restoreRoomId: 'not-a-uuid' });
  assert.match((await next(other.ws, 'error')).message, /Invalid room id/);

  [first, other].forEach((x) => x.ws.close());
});

test('delete_message: the sender or the owner can remove a message; others cannot', async () => {
  const owner = await joinAs('Owner2');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  send(owner.ws, { type: 'join_room', roomId, publicKey: owner.publicKey, ownerToken });
  await next(owner.ws, 'room_joined');

  const guest = await joinAs('Writer');
  send(guest.ws, { type: 'join_room', roomId, publicKey: guest.publicKey });
  await next(guest.ws, 'room_joined');
  await next(owner.ws, 'member_joined');

  const iv = Buffer.alloc(12, 1).toString('base64');
  const mac = Buffer.alloc(16, 2).toString('base64');
  for (const id of ['g1', 'g2']) {
    send(guest.ws, { type: 'message', roomId, id, iv, ciphertext: b64(40), mac, timestamp: Date.now() });
    await next(guest.ws, 'message', (m) => m.id === id);
    await next(owner.ws, 'message', (m) => m.id === id);
  }

  // Another guest cannot delete the writer's message.
  const bystander = await joinAs('Bystander2');
  send(bystander.ws, { type: 'join_room', roomId, publicKey: bystander.publicKey });
  await next(bystander.ws, 'room_joined');
  send(bystander.ws, { type: 'delete_message', roomId, messageId: 'g1' });
  assert.match((await next(bystander.ws, 'error')).message, /Only the sender or the room owner/);

  // The sender deletes their own message: everyone in the room sees it go.
  send(guest.ws, { type: 'delete_message', roomId, messageId: 'g1' });
  const gone = await next(owner.ws, 'message_deleted');
  assert.equal(gone.messageId, 'g1');
  assert.equal(gone.roomId, roomId);
  await next(bystander.ws, 'message_deleted');
  assert.equal((await next(guest.ws, 'message_deleted')).messageId, 'g1');

  // The owner deletes someone else's message with the owner token.
  send(owner.ws, { type: 'delete_message', roomId, messageId: 'g2', ownerToken });
  assert.equal((await next(guest.ws, 'message_deleted')).messageId, 'g2');

  // Deleting something already gone is an error.
  send(owner.ws, { type: 'delete_message', roomId, messageId: 'g2', ownerToken });
  assert.match((await next(owner.ws, 'error')).message, /Message not found/);

  // A newcomer does not get the deleted messages in the history, and the join
  // carries the tombstones so the client can drop local copies.
  const late = await joinAs('Newcomer');
  send(late.ws, { type: 'join_room', roomId, publicKey: late.publicKey });
  const joined = await next(late.ws, 'room_joined');
  assert.deepEqual(joined.history.map((m) => m.id), []);
  assert.deepEqual(joined.deletedMessageIds.sort(), ['g1', 'g2']);

  [owner, guest, bystander, late].forEach((x) => x.ws.close());
});

test('deleted-room tombstones survive a server restart when a tombstone file is set', async () => {
  const fs = require('fs');
  const os = require('os');
  const path = require('path');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'tomb-'));
  const file = path.join(dir, 'deleted-rooms.json');
  const port1 = PORT + 3000;
  const url1 = `ws://127.0.0.1:${port1}`;

  let first = createChatServer({ port: port1, host: '127.0.0.1', tombstoneFile: file });
  let deletedId;
  try {
    const owner = await joinAs('Persist', url1);
    const { roomId, ownerToken } = await createOwnedRoom(owner);
    deletedId = roomId;
    send(owner.ws, { type: 'delete_room', roomId, ownerToken });
    await next(owner.ws, 'room_deleted');
    owner.ws.close();
  } finally {
    await new Promise((resolve) => first.close(resolve));
  }
  assert.ok(fs.readFileSync(file, 'utf8').includes(deletedId));

  // A fresh server (empty RAM) reads the file and still refuses the old room id.
  const second = createChatServer({ port: port1, host: '127.0.0.1', tombstoneFile: file });
  try {
    const client = await joinAs('AfterRestart', url1);
    send(client.ws, { type: 'list_rooms' });
    const list = await next(client.ws, 'rooms');
    assert.ok(list.deletedRoomIds.includes(deletedId));
    send(client.ws, { type: 'create_room', name: 'again', restoreRoomId: deletedId });
    assert.match((await next(client.ws, 'error')).message, /was deleted/);
    client.ws.close();
  } finally {
    await new Promise((resolve) => second.close(resolve));
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

/** A member of a room, joined and ready to send. */
async function joinRoomAs(name, roomId) {
  const member = await joinAs(name);
  send(member.ws, { type: 'join_room', roomId, publicKey: member.publicKey });
  await next(member.ws, 'room_joined');
  return member;
}

const CHUNK = 256 * 1024;
const frame = (transferIdHex, index, bytes) => {
  const header = Buffer.alloc(21);
  header[0] = 0x46;
  Buffer.from(transferIdHex, 'hex').copy(header, 1);
  header.writeUInt32BE(index, 17);
  return Buffer.concat([header, bytes]);
};
const fileEnvelope = (transferId, extra = {}) => ({
  type: 'file_end',
  id: randomBytes(8).toString('hex'),
  timestamp: Date.now(),
  iv: b64(12),
  mac: b64(16),
  ciphertext: b64(120),
  transferId,
  ...extra,
});

test('a chunked file is relayed as binary frames, acknowledged, and ends as one message', async () => {
  const owner = await joinAs('owner');
  const roomId = (await createOwnedRoom(owner)).roomId;
  const member = await joinRoomAs('member', roomId);
  const sender = owner;
  const transferId = randomBytes(16).toString('hex');
  const size = 600 * 1024; // 256 + 256 + 88 KB
  const sizes = [CHUNK, CHUNK, size - 2 * CHUNK];

  send(sender.ws, { type: 'file_start', roomId, transferId, size, chunkSize: CHUNK, chunks: 3 });
  const start = await next(member.ws, 'file_start');
  assert.equal(start.fromId, sender.clientId);
  assert.equal(start.chunks, 3);

  for (let i = 0; i < 3; i++) {
    const bytes = randomBytes(sizes[i] + 28);
    sender.ws.send(frame(transferId, i, bytes));
    await next(sender.ws, 'file_ack', (m) => m.index === i);
    const got = await next(member.ws, '__binary');
    assert.equal(got.data.readUInt32BE(17), i);
    assert.ok(got.data.subarray(21).equals(bytes), 'chunk bytes must arrive unchanged');
  }

  send(sender.ws, fileEnvelope(transferId, { roomId }));
  const stored = await next(member.ws, 'message', (m) => m.transferId === transferId);
  assert.equal(stored.senderId, sender.clientId);
});

test('file chunks are refused when out of order, from a non-sender, too large, or over the size limit', async () => {
  const owner = await joinAs('owner2');
  const roomId = (await createOwnedRoom(owner)).roomId;
  const other = await joinRoomAs('other', roomId);
  const transferId = randomBytes(16).toString('hex');

  send(owner.ws, { type: 'file_start', roomId, transferId, size: 2 * CHUNK, chunkSize: CHUNK, chunks: 2 });
  await next(other.ws, 'file_start');

  // Only the sender may send chunks.
  other.ws.send(frame(transferId, 0, randomBytes(64)));
  assert.equal((await next(other.ws, 'error')).message, 'Unknown file transfer');

  // Index 1 before index 0.
  owner.ws.send(frame(transferId, 1, randomBytes(64)));
  assert.equal((await next(owner.ws, 'error')).message, 'Chunk out of order');

  // A chunk bigger than the announced chunk size.
  owner.ws.send(frame(transferId, 0, randomBytes(CHUNK + 100)));
  assert.equal((await next(owner.ws, 'error')).message, 'Chunk too large');

  // Files over 10 MB, and mismatched chunk counts.
  send(owner.ws, { type: 'file_start', roomId, transferId: randomBytes(16).toString('hex'), size: 11 * 1024 * 1024, chunkSize: CHUNK, chunks: 44 });
  assert.match((await next(owner.ws, 'error')).message, /10 MB/);
  send(owner.ws, { type: 'file_start', roomId, transferId: randomBytes(16).toString('hex'), size: 2 * CHUNK, chunkSize: CHUNK, chunks: 5 });
  assert.equal((await next(owner.ws, 'error')).message, 'Invalid chunk count');

  // Ending an incomplete file is refused.
  send(owner.ws, fileEnvelope(transferId, { roomId }));
  assert.equal((await next(owner.ws, 'error')).message, 'File is incomplete');
});

test('a file transfer can be cancelled, and ends when its sender leaves', async () => {
  const owner = await joinAs('owner3');
  const roomId = (await createOwnedRoom(owner)).roomId;
  const member = await joinRoomAs('member3', roomId);

  const cancelled = randomBytes(16).toString('hex');
  send(owner.ws, { type: 'file_start', roomId, transferId: cancelled, size: CHUNK, chunkSize: CHUNK, chunks: 1 });
  await next(member.ws, 'file_start');
  send(owner.ws, { type: 'file_cancel', roomId, transferId: cancelled });
  const c = await next(member.ws, 'file_cancel');
  assert.equal(c.transferId, cancelled);

  const orphan = randomBytes(16).toString('hex');
  send(owner.ws, { type: 'file_start', roomId, transferId: orphan, size: CHUNK, chunkSize: CHUNK, chunks: 1 });
  await next(member.ws, 'file_start');
  send(owner.ws, { type: 'leave_room', roomId });
  const left = await next(member.ws, 'file_cancel', (m) => m.transferId === orphan);
  assert.equal(left.reason, 'sender left');
});

test('deleted message mode: starts as placeholder, only the owner can change it, and everyone is told', async () => {
  const owner = await joinAs('ModeOwner');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  const guest = await joinAs('ModeGuest');
  send(guest.ws, { type: 'join_room', roomId, publicKey: guest.publicKey });
  const joined = await next(guest.ws, 'room_joined');
  assert.equal(joined.deletedMessageMode, 'placeholder');
  await next(owner.ws, 'member_joined');

  // A member cannot change it, and gets a clear error.
  send(guest.ws, { type: 'set_room_settings', roomId, deletedMessageMode: 'hide' });
  assert.match((await next(guest.ws, 'error')).message, /Only the room owner/);

  // The owner token is required even from the owner's own connection.
  send(owner.ws, { type: 'set_room_settings', roomId, deletedMessageMode: 'hide' });
  assert.match((await next(owner.ws, 'error')).message, /Only the room owner/);

  // Unknown values are refused.
  send(owner.ws, { type: 'set_room_settings', roomId, ownerToken, deletedMessageMode: 'shred' });
  assert.match((await next(owner.ws, 'error')).message, /Invalid deleted message mode/);

  // The owner's change reaches every member of the room.
  send(owner.ws, { type: 'set_room_settings', roomId, ownerToken, deletedMessageMode: 'hide' });
  const toGuest = await next(guest.ws, 'room_settings_updated');
  assert.equal(toGuest.type, 'room_settings_updated');
  assert.equal(toGuest.roomId, roomId);
  assert.equal(toGuest.deletedMessageMode, 'hide');
  assert.equal(toGuest.roomIcon, 'chat');
  await next(owner.ws, 'room_settings_updated');

  // New joiners and the room list see the new value.
  const late = await joinAs('ModeLate');
  send(late.ws, { type: 'join_room', roomId, publicKey: late.publicKey });
  assert.equal((await next(late.ws, 'room_joined')).deletedMessageMode, 'hide');
  send(late.ws, { type: 'list_rooms' });
  const list = await next(late.ws, 'rooms');
  assert.equal(list.rooms.find((r) => r.id === roomId).deletedMessageMode, 'hide');

  [owner, guest, late].forEach((x) => x.ws.close());
});

test('deleted message mode is kept per room: another room is not changed', async () => {
  const owner = await joinAs('PerRoomOwner');
  const first = await createOwnedRoom(owner, 'first');
  // Change it while the owner is still in this room (creating another room leaves it).
  send(owner.ws, { type: 'set_room_settings', roomId: first.roomId, ownerToken: first.ownerToken, deletedMessageMode: 'hide' });
  await next(owner.ws, 'room_settings_updated');
  const second = await createOwnedRoom(owner, 'second');

  const other = await joinAs('PerRoomOther');
  send(other.ws, { type: 'join_room', roomId: second.roomId, publicKey: other.publicKey });
  assert.equal((await next(other.ws, 'room_joined')).deletedMessageMode, 'placeholder');
  [owner, other].forEach((x) => x.ws.close());
});

test('room logo: new rooms start with chat, only the owner changes it, and members are told', async () => {
  const owner = await joinAs('IconOwner');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  const guest = await joinAs('IconGuest');
  send(guest.ws, { type: 'join_room', roomId, publicKey: guest.publicKey });
  assert.equal((await next(guest.ws, 'room_joined')).roomIcon, 'chat');
  await next(owner.ws, 'member_joined');

  send(guest.ws, { type: 'set_room_settings', roomId, roomIcon: 'star' });
  assert.match((await next(guest.ws, 'error')).message, /Only the room owner/);

  send(owner.ws, { type: 'set_room_settings', roomId, ownerToken, roomIcon: 'dragon' });
  assert.match((await next(owner.ws, 'error')).message, /Invalid room icon/);

  send(owner.ws, { type: 'set_room_settings', roomId, ownerToken });
  assert.match((await next(owner.ws, 'error')).message, /Nothing to change/);

  send(owner.ws, { type: 'set_room_settings', roomId, ownerToken, roomIcon: 'rocket' });
  const toGuest = await next(guest.ws, 'room_settings_updated');
  assert.equal(toGuest.roomIcon, 'rocket');
  assert.equal(toGuest.deletedMessageMode, 'placeholder');
  await next(owner.ws, 'room_settings_updated');

  const late = await joinAs('IconLate');
  send(late.ws, { type: 'join_room', roomId, publicKey: late.publicKey });
  assert.equal((await next(late.ws, 'room_joined')).roomIcon, 'rocket');
  send(late.ws, { type: 'list_rooms' });
  const list = await next(late.ws, 'rooms');
  assert.equal(list.rooms.find((r) => r.id === roomId).roomIcon, 'rocket');

  // A combined change keeps the logo and changes the mode together.
  send(owner.ws, { type: 'set_room_settings', roomId, ownerToken, roomIcon: 'moon', deletedMessageMode: 'hide' });
  const both = await next(late.ws, 'room_settings_updated');
  assert.equal(both.roomIcon, 'moon');
  assert.equal(both.deletedMessageMode, 'hide');
  [owner, guest, late].forEach((x) => x.ws.close());
});

async function joinWithCode(name, userCode) {
  const ws = await connect();
  const pk = publicKey();
  send(ws, { type: 'join', name, publicKey: pk, userCode });
  const welcome = await next(ws, 'welcome');
  return { ws, clientId: welcome.clientId, publicKey: pk, name };
}

test('user code: same code after reconnect; messages and members carry it', async () => {
  const owner = await joinWithCode('Ali', 'U-ABC123');
  const roomId = await createRoom(owner);
  send(owner.ws, { type: 'join_room', roomId, publicKey: owner.publicKey });
  await next(owner.ws, 'room_joined');

  // New session (reconnect) with the same code.
  owner.ws.close();
  const again = await joinWithCode('Ali', 'U-ABC123');
  send(again.ws, { type: 'join_room', roomId, publicKey: again.publicKey });
  const joined = await next(again.ws, 'room_joined');
  assert.equal(joined.members[0].userCode, 'U-ABC123');
  assert.notEqual(again.clientId, owner.clientId, 'session id changes, user code does not');

  const watcher = await joinAs('Sara');
  send(watcher.ws, { type: 'join_room', roomId, publicKey: watcher.publicKey });
  await next(watcher.ws, 'room_joined');
  await next(again.ws, 'member_joined');

  send(again.ws, { type: 'message', roomId, ...envelope({ id: 'uc-1' }) });
  const got = await next(watcher.ws, 'message', (m) => m.id === 'uc-1');
  assert.equal(got.senderCode, 'U-ABC123');
  assert.equal(got.senderId, again.clientId);
  [again, watcher].forEach((x) => x.ws.close());
});

test('user code: invalid values are ignored', async () => {
  for (const bad of ['', 'U-abc', 'X-ABC123', 'U-ABC 123', 42, 'U-' + 'A'.repeat(17)]) {
    const client = await joinWithCode('Ali', bad);
    const roomId = await createRoom(client);
    send(client.ws, { type: 'join_room', roomId, publicKey: client.publicKey });
    const joined = await next(client.ws, 'room_joined');
    assert.equal(joined.members[0].userCode, null, `rejected: ${JSON.stringify(bad)}`);
    client.ws.close();
  }
});

test('welcome carries serverTime and a stable identity colour', async () => {
  const raw = await connect();
  send(raw, { type: 'join', name: 'Probe', publicKey: publicKey() });
  const welcome = await next(raw, 'welcome');
  assert.ok(welcome.serverTime > 0);
  assert.ok(Number.isInteger(welcome.colorIndex));
  assert.ok(welcome.colorIndex >= 0);
  raw.close();
});

test('identity colour is stable across reconnects and shown on members and messages', async () => {
  // Join with a fixed user code, reconnect with the same code: the colour holds.
  const ws1 = await connect();
  send(ws1, { type: 'join', name: 'Ali', publicKey: publicKey(), userCode: 'U-COLOR01' });
  const w1 = await next(ws1, 'welcome');
  ws1.close();
  const ws2 = await connect();
  send(ws2, { type: 'join', name: 'Ali', publicKey: publicKey(), userCode: 'U-COLOR01' });
  const w2 = await next(ws2, 'welcome');
  assert.equal(w2.colorIndex, w1.colorIndex, 'same user code keeps colour');

  // The colour is shown on members and messages.
  const a = { ws: ws2, clientId: w2.clientId, publicKey: publicKey(), name: 'Ali' };
  const roomId = await createRoom(a);
  send(ws2, { type: 'join_room', roomId, publicKey: publicKey() });
  const joined = await next(ws2, 'room_joined');
  assert.equal(joined.members[0].colorIndex, w2.colorIndex);

  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  const joinedMsg = await next(ws2, 'member_joined');
  assert.equal(joinedMsg.member.colorIndex, b.welcome ? b.welcome.colorIndex : joinedMsg.member.colorIndex);
  assert.ok(Number.isInteger(joinedMsg.member.colorIndex));

  send(b.ws, { type: 'message', roomId, ...envelope({ id: 'col-1' }) });
  const got = await next(ws2, 'message', (m) => m.id === 'col-1');
  assert.equal(got.colorIndex, joinedMsg.member.colorIndex);
  ws2.close();
  b.ws.close();
});

test('avatar id is accepted on join and shown on members', async () => {
  const raw = await connect();
  send(raw, { type: 'join', name: 'Ali', publicKey: publicKey(), avatarId: 'av_07' });
  const welcome = await next(raw, 'welcome');
  const creator = { ws: raw, clientId: welcome.clientId, publicKey: publicKey(), name: 'Ali' };
  const roomId = await createRoom(creator);
  send(raw, { type: 'join_room', roomId, publicKey: publicKey() });
  const joined = await next(raw, 'room_joined');
  assert.equal(joined.members[0].avatarId, 'av_07');
  raw.close();
});

test('avatar id: a malformed value becomes null, never an error', async () => {
  const bad = await connect();
  send(bad, { type: 'join', name: 'Bad', publicKey: publicKey(), avatarId: 'nope' });
  const badWelcome = await next(bad, 'welcome');
  assert.ok(badWelcome.clientId, 'join still succeeds with a bad avatar id');
  send(bad, { type: 'create_room', name: 'room' });
  const { room } = await next(bad, 'room_created');
  send(bad, { type: 'join_room', roomId: room.id, publicKey: publicKey() });
  const badJoined = await next(bad, 'room_joined');
  assert.equal(badJoined.members[0].avatarId, null);
  bad.close();
});

test('avatar id is carried on messages', async () => {
  const raw = await connect();
  send(raw, { type: 'join', name: 'Ali', publicKey: publicKey(), avatarId: 'av_07' });
  const welcome = await next(raw, 'welcome');
  const creator = { ws: raw, clientId: welcome.clientId, publicKey: publicKey(), name: 'Ali' };
  const roomId = await createRoom(creator);
  send(raw, { type: 'join_room', roomId, publicKey: publicKey() });
  await next(raw, 'room_joined');

  send(raw, { type: 'message', roomId, ...envelope({ id: 'av-1' }) });
  const echo = await next(raw, 'message', (m) => m.id === 'av-1');
  assert.equal(echo.avatarId, 'av_07');
  raw.close();
});

test('edit_message: the sender replaces the envelope; others cannot', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  send(a.ws, { type: 'message', roomId, ...envelope({ id: 'edit-1' }) });
  const got = await next(a.ws, 'message', (m) => m.id === 'edit-1');

  const edited = { ...got, iv: b64(12), ciphertext: b64(60), mac: b64(16), timestamp: Date.now() };
  send(a.ws, { type: 'edit_message', roomId, messageId: 'edit-1', iv: edited.iv, ciphertext: edited.ciphertext, mac: edited.mac, timestamp: edited.timestamp });
  const ev = await next(a.ws, 'message_edited', (m) => m.messageId === 'edit-1');
  assert.equal(ev.message.ciphertext, edited.ciphertext);

  // A second member cannot edit ali's message.
  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  send(b.ws, { type: 'edit_message', roomId, messageId: 'edit-1', iv: b64(12), ciphertext: b64(40), mac: b64(16), timestamp: Date.now() });
  assert.match((await next(b.ws, 'error')).message, /Only the sender or the room owner can edit/);
  [a, b].forEach((x) => x.ws.close());
});

test('reaction: add, toggle off, and relay to everyone', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');
  send(a.ws, { type: 'message', roomId, ...envelope({ id: 're-1' }) });
  await next(a.ws, 'message', (m) => m.id === 're-1');

  send(a.ws, { type: 'reaction', roomId, messageId: 're-1', glyph: '👍' });
  let ev = await next(a.ws, 'reaction', (m) => m.messageId === 're-1');
  assert.equal(ev.reactions.length, 1);
  assert.equal(ev.reactions[0].glyph, '👍');

  // Same reaction again removes it.
  send(a.ws, { type: 'reaction', roomId, messageId: 're-1', glyph: '👍' });
  ev = await next(a.ws, 'reaction', (m) => m.messageId === 're-1');
  assert.equal(ev.reactions.length, 0);

  // An invalid glyph is rejected.
  send(a.ws, { type: 'reaction', roomId, messageId: 're-1', glyph: 'x'.repeat(20) });
  assert.match((await next(a.ws, 'error')).message, /Invalid reaction/);
  a.ws.close();
});

test('read_receipt is relayed only to the target sender', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');
  send(a.ws, { type: 'message', roomId, ...envelope({ id: 'rr-1' }) });
  await next(a.ws, 'message', (m) => m.id === 'rr-1');

  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  send(b.ws, { type: 'read_receipt', roomId, messageId: 'rr-1', targetClientId: a.clientId });
  const got = await next(a.ws, 'read_receipt', (m) => m.messageId === 'rr-1');
  assert.equal(got.byId, b.clientId);
  [a, b].forEach((x) => x.ws.close());
});

test('pin: sender or owner pins/unpins; everyone is told; capped at 10', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');
  send(a.ws, { type: 'message', roomId, ...envelope({ id: 'pin-1' }) });
  await next(a.ws, 'message', (m) => m.id === 'pin-1');

  send(a.ws, { type: 'pin', roomId, messageId: 'pin-1' });
  let ev = await next(a.ws, 'pin_updated', (m) => m.roomId === roomId);
  assert.deepEqual(ev.pinned, ['pin-1']);

  send(a.ws, { type: 'pin', roomId, messageId: 'pin-1', action: 'unpin' });
  ev = await next(a.ws, 'pin_updated', (m) => m.roomId === roomId);
  assert.deepEqual(ev.pinned, []);

  // A non-sender non-owner cannot pin someone else's message.
  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');
  send(b.ws, { type: 'pin', roomId, messageId: 'pin-1' });
  assert.match((await next(b.ws, 'error')).message, /Only the sender or the room owner can pin/);
  [a, b].forEach((x) => x.ws.close());
});

test('forward: relays an encrypted envelope marked as forwarded', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  send(a.ws, { type: 'forward', roomId, id: 'fwd-1', iv: b64(12), ciphertext: b64(40), mac: b64(16), timestamp: Date.now() });
  const got = await next(a.ws, 'message', (m) => m.id === 'fwd-1');
  assert.equal(got.forwarded, true);
  assert.equal(got.senderId, a.clientId);
  a.ws.close();
});

// ---------------------------------------------------------------- guest web page

test('guest page: plain HTTP on the same port; other paths are 404', async () => {
  const res = await fetch(`http://127.0.0.1:${PORT}/`);
  assert.equal(res.status, 200);
  assert.match(res.headers.get('content-type'), /text\/html/);
  assert.match(res.headers.get('content-security-policy'), /connect-src 'self' ws: wss:/);
  const html = await res.text();
  assert.match(html, /L Chat/);
  assert.equal((await fetch(`http://127.0.0.1:${PORT}/nope`)).status, 404);
});

test('guest page: a missing page answers 503 and the chat keeps working', async () => {
  const port = PORT + 7;
  const bare = createChatServer({ port, host: '127.0.0.1', guestPageHtml: null });
  try {
    const res = await fetch(`http://127.0.0.1:${port}/`);
    // The server is up: only the browser page is missing (no crash).
    assert.equal(res.status, 503);
    const html = await res.text();
    assert.match(html, /build-guest-page\.js/);
    assert.equal((await fetch(`http://127.0.0.1:${port}/nope`)).status, 404);

    // The protocol does not depend on the page: join still works.
    const ws = await connect(`ws://127.0.0.1:${port}`);
    send(ws, { type: 'join', name: 'NoPage', publicKey: publicKey() });
    const welcome = await next(ws, 'welcome');
    assert.equal(welcome.type, 'welcome');
    ws.close();
  } finally {
    await new Promise((resolve) => bare.close(resolve));
  }
});

test('guest page: the bundled avatars are served, anything else is 404', async () => {
  const res = await fetch(`http://127.0.0.1:${PORT}/avatars/av_01.png`);
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('content-type'), 'image/png');
  const bytes = Buffer.from(await res.arrayBuffer());
  // A real PNG signature, not an HTML error page.
  assert.deepEqual([...bytes.subarray(0, 4)], [0x89, 0x50, 0x4e, 0x47]);
  assert.ok(bytes.length > 1000);
  // Only bundled ids are served.
  assert.equal((await fetch(`http://127.0.0.1:${PORT}/avatars/av_51.png`)).status, 404);
  assert.equal((await fetch(`http://127.0.0.1:${PORT}/avatars/..%2Fguest.html`)).status, 404);
  // The security policy now allows the page's own avatar images.
  const page = await fetch(`http://127.0.0.1:${PORT}/`);
  assert.match(page.headers.get('content-security-policy'), /img-src 'self'/);
});

test('guest page: the committed guest.html and the Dart copy match the sources', () => {
  const html = buildGuestPage();
  const served = fs.readFileSync(path.join(__dirname, '..', 'web', 'guest.html'), 'utf8');
  assert.equal(served, html, 'run: node scripts/build-guest-page.js');
  const dart = fs.readFileSync(DART_OUT, 'utf8');
  assert.equal(dart, dartSource(html), 'run: node scripts/build-guest-page.js');
});

test('guest web client: browser connections may chat but not manage rooms', async () => {
  const owner = await joinAs('WebOwner');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  const guest = await connect(URL, { headers: { Origin: 'http://192.168.1.5:8080' } });
  send(guest, { type: 'join', name: 'WebGuest', publicKey: publicKey() });
  const guestWelcome = await next(guest, 'welcome');
  send(guest, { type: 'join_room', roomId, publicKey: publicKey() });
  await next(guest, 'room_joined');
  await next(owner.ws, 'member_joined');

  const blocked = [
    { type: 'delete_room', roomId, ownerToken },
    { type: 'rename_room', roomId, name: 'x' },
    { type: 'set_room_settings', roomId, ownerToken, roomIcon: 'star' },
    { type: 'kick_member', roomId, clientId: owner.clientId },
    { type: 'delete_message', roomId, messageId: 'x' },
  ];
  for (const msg of blocked) {
    send(guest, msg);
    assert.match((await next(guest, 'error')).message, /Guests cannot manage rooms/, msg.type);
  }

  // Chat still works for the guest.
  send(guest, { type: 'message', roomId, ...envelope({ id: 'web-1' }) });
  const got = await next(owner.ws, 'message', (m) => m.id === 'web-1');
  assert.equal(got.senderId, guestWelcome.clientId);
  guest.close();
  owner.ws.close();
});

test('guest web client: the app (no Origin) can still delete its room', async () => {
  const owner = await joinAs('NoOriginOwner');
  const { roomId, ownerToken } = await createOwnedRoom(owner);
  send(owner.ws, { type: 'delete_room', roomId, ownerToken });
  assert.equal((await next(owner.ws, 'room_deleted')).roomId, roomId);
  owner.ws.close();
});

test('guest crypto: X25519, HKDF-SHA256 and AES-256-GCM match Node\'s standard implementations', () => {
  const src = fs.readFileSync(path.join(__dirname, '..', 'web', 'vendor.js'), 'utf8');
  const sandbox = { crypto: webcrypto };
  vm.runInNewContext(src, sandbox);
  const C = sandbox.LocalChatCrypto;

  const seed = new Uint8Array(randomBytes(32));
  const peerPub = C.x25519.getPublicKey(new Uint8Array(randomBytes(32)));
  const shared = C.x25519.getSharedSecret(seed, peerPub);

  // The same keys through Node's own X25519 (PKCS#8 / SPKI wrappers around the raw bytes).
  const priv = createPrivateKey({
    key: Buffer.concat([Buffer.from('302e020100300506032b656e04220420', 'hex'), Buffer.from(seed)]),
    format: 'der',
    type: 'pkcs8',
  });
  const pub = createPublicKey({
    key: Buffer.concat([Buffer.from('302a300506032b656e032100', 'hex'), Buffer.from(peerPub)]),
    format: 'der',
    type: 'spki',
  });
  const nodeShared = diffieHellman({ privateKey: priv, publicKey: pub });
  assert.deepEqual(Buffer.from(shared), nodeShared);

  // HKDF with the info string the app uses. An empty salt means zeros, the same in both.
  const info = Buffer.from('local-chat/room-key-wrap/v1|room-1');
  const nodeKey = Buffer.from(hkdfSync('sha256', nodeShared, Buffer.alloc(0), info, 32));
  const key = C.hkdf(C.sha256, shared, undefined, new Uint8Array(info), 32);
  assert.deepEqual(Buffer.from(key), nodeKey);

  // AES-256-GCM with a 12-byte IV, AAD bound to the message, 16-byte tag at the end.
  const iv = randomBytes(12);
  const aad = Buffer.from('msg|room-1|sender|123');
  const plain = Buffer.from('{"v":1,"text":"hi"}');
  const cipher = createCipheriv('aes-256-gcm', nodeKey, iv);
  cipher.setAAD(aad);
  const ct = Buffer.concat([cipher.update(plain), cipher.final()]);
  const tag = cipher.getAuthTag();
  const out = C.gcm(key, new Uint8Array(iv), new Uint8Array(aad)).encrypt(new Uint8Array(plain));
  assert.deepEqual(Buffer.from(out), Buffer.concat([ct, tag]));
  const back = C.gcm(key, new Uint8Array(iv), new Uint8Array(aad)).decrypt(new Uint8Array(Buffer.concat([ct, tag])));
  assert.deepEqual(Buffer.from(back), plain);
});

test('message carries the server clock (receivedAt) and the room reports activity', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  const before = Date.now();
  // The sender's clock is deliberately far in the past: the server clock is
  // what clients order by, so a slow sender never jumps to the top.
  send(a.ws, { type: 'message', roomId, ...envelope({ id: 'clock-1', timestamp: 1000 }) });
  const got = await next(a.ws, 'message', (m) => m.id === 'clock-1');
  assert.equal(got.timestamp, 1000);
  assert.ok(typeof got.receivedAt === 'number');
  assert.ok(got.receivedAt >= before && got.receivedAt <= Date.now() + 1000);

  send(a.ws, { type: 'list_rooms' });
  const rooms = await next(a.ws, 'rooms');
  const summary = rooms.rooms.find((r) => r.id === roomId);
  assert.equal(summary.lastActivity, got.receivedAt);
  assert.ok(summary.messageCount >= 1);
  a.ws.close();
});

test('typing is relayed to the other members only and is never stored', async () => {
  const a = await joinAs('Ali');
  const roomId = await createRoom(a);
  send(a.ws, { type: 'join_room', roomId, publicKey: a.publicKey });
  await next(a.ws, 'room_joined');

  const b = await joinAs('Sara');
  send(b.ws, { type: 'join_room', roomId, publicKey: b.publicKey });
  await next(b.ws, 'room_joined');

  send(a.ws, { type: 'typing', roomId });
  const got = await next(b.ws, 'typing', (m) => m.byId === a.clientId);
  assert.equal(got.name, 'Ali');

  // Never written to the history: the next join sees nothing about it.
  send(b.ws, { type: 'list_rooms' });
  const rooms = await next(b.ws, 'rooms');
  assert.equal(rooms.rooms.find((r) => r.id === roomId).messageCount, 0);
  [a, b].forEach((x) => x.ws.close());
});

// ------------------------------------------------- room password + encryption

/** Creates a room with extra options and returns the room_created payload. */
async function createRoomWith(creator, options = {}) {
  send(creator.ws, { type: 'create_room', name: options.name || 'room', ...options });
  return next(creator.ws, 'room_created');
}

test('a room password is checked on join and never sent back to anyone', async () => {
  const owner = await joinAs('Owner');
  const { room } = await createRoomWith(owner, { password: 'pass1234' });
  assert.equal(room.hasPassword, true);
  assert.equal(room.password, undefined);
  assert.equal(room.passwordHash, undefined);
  assert.equal(room.passwordSalt, undefined);

  // The public room list only says that a password exists.
  const guest = await joinAs('Guest');
  send(guest.ws, { type: 'list_rooms' });
  const list = await next(guest.ws, 'rooms');
  const entry = list.rooms.find((r) => r.id === room.id);
  assert.equal(entry.hasPassword, true);
  assert.equal(JSON.stringify(entry).includes('pass1234'), false);
  assert.equal('passwordHash' in entry, false);

  // No password: refused, and nothing about the room leaks.
  send(guest.ws, { type: 'join_room', roomId: room.id, publicKey: guest.publicKey });
  const needed = await next(guest.ws, 'error');
  assert.equal(needed.code, 'ROOM_PASSWORD_REQUIRED');

  // Wrong password: refused with its own code.
  send(guest.ws, { type: 'join_room', roomId: room.id, password: 'nope', publicKey: guest.publicKey });
  const wrong = await next(guest.ws, 'error');
  assert.equal(wrong.code, 'ROOM_PASSWORD_INVALID');

  // Right password: in, and the room still only reports hasPassword.
  send(guest.ws, { type: 'join_room', roomId: room.id, password: 'pass1234', publicKey: guest.publicKey });
  const joined = await next(guest.ws, 'room_joined');
  assert.equal(joined.hasPassword, true);
  assert.equal(JSON.stringify(joined).includes('pass1234'), false);
  guest.ws.close();
  owner.ws.close();
});

test('create_room rejects passwords shorter than 4 and longer than 64', async () => {
  const owner = await joinAs('Owner');
  send(owner.ws, { type: 'create_room', name: 'short', password: 'abc' });
  assert.equal((await next(owner.ws, 'error')).code, 'PASSWORD_TOO_SHORT');
  send(owner.ws, { type: 'create_room', name: 'long', password: 'x'.repeat(65) });
  assert.equal((await next(owner.ws, 'error')).code, 'PASSWORD_TOO_LONG');
  owner.ws.close();
});

test('only the owner changes or clears the password, and members are not kicked', async () => {
  const owner = await joinAs('Owner');
  const { room, ownerToken } = await createRoomWith(owner, { password: 'first-pass' });
  assert.ok(ownerToken);

  const guest = await joinAs('Guest');
  send(guest.ws, { type: 'join_room', roomId: room.id, password: 'first-pass', publicKey: guest.publicKey });
  await next(guest.ws, 'room_joined');

  // A member without the owner token cannot change the password.
  send(guest.ws, { type: 'set_room_password', roomId: room.id, ownerToken: 'wrong-token', password: 'hijack1' });
  assert.match((await next(guest.ws, 'error')).message, /owner/i);
  send(guest.ws, { type: 'clear_room_password', roomId: room.id, ownerToken: 'wrong-token' });
  assert.match((await next(guest.ws, 'error')).message, /owner/i);

  // The owner can, too short is refused first.
  send(owner.ws, { type: 'set_room_password', roomId: room.id, ownerToken, password: 'abc' });
  assert.equal((await next(owner.ws, 'error')).code, 'PASSWORD_TOO_SHORT');

  send(owner.ws, { type: 'set_room_password', roomId: room.id, ownerToken, password: 'second-pass' });
  const changed = await next(owner.ws, 'room_password_changed');
  assert.equal(changed.hasPassword, true);
  // The member inside hears the change but keeps its place.
  assert.equal((await next(guest.ws, 'room_password_changed')).hasPassword, true);
  assert.equal(JSON.stringify(guest.ws.inbox.concat([changed])).includes('second-pass'), false);

  // The old password no longer opens the room; the new one does.
  const late = await joinAs('Late');
  send(late.ws, { type: 'join_room', roomId: room.id, password: 'first-pass', publicKey: late.publicKey });
  assert.equal((await next(late.ws, 'error')).code, 'ROOM_PASSWORD_INVALID');

  // Clearing makes the room open again.
  send(owner.ws, { type: 'clear_room_password', roomId: room.id, ownerToken });
  assert.equal((await next(owner.ws, 'room_password_changed')).hasPassword, false);
  send(late.ws, { type: 'join_room', roomId: room.id, publicKey: late.publicKey });
  assert.equal((await next(late.ws, 'room_joined')).hasPassword, false);

  // Leaving and coming back asks again once a password is set anew.
  send(owner.ws, { type: 'set_room_password', roomId: room.id, ownerToken, password: 'third-pass' });
  await next(owner.ws, 'room_password_changed');
  send(late.ws, { type: 'leave_room', roomId: room.id });
  await new Promise((r) => setTimeout(r, 100));
  // Coming back needs the password again.
  send(late.ws, { type: 'join_room', roomId: room.id, publicKey: late.publicKey });
  assert.equal((await next(late.ws, 'error')).code, 'ROOM_PASSWORD_REQUIRED');

  guest.ws.close();
  late.ws.close();
  owner.ws.close();
});

test('a room encrypts by default and takes only envelopes until encryption is turned off', async () => {
  const owner = await joinAs('Owner');
  const { room, ownerToken } = await createRoomWith(owner);
  // Encryption is on unless the owner says otherwise.
  assert.equal(room.encryptionEnabled, true);

  send(owner.ws, { type: 'message', roomId: room.id, ...envelope() });
  const echoed = await next(owner.ws, 'message');
  assert.equal(echoed.encrypted, true);

  // Plain text is refused while the room is encrypted.
  send(owner.ws, { type: 'message', roomId: room.id, id: 'p1', text: 'hello', timestamp: Date.now() });
  assert.match((await next(owner.ws, 'error')).message, /Plaintext|not accepted/i);

  // The owner turns end-to-end encryption off.
  send(owner.ws, { type: 'set_room_settings', roomId: room.id, ownerToken, encryptionEnabled: false });
  const updated = await next(owner.ws, 'room_settings_updated');
  assert.equal(updated.encryptionEnabled, false);

  // Now plain text is the only accepted shape, and it is echoed as plain text.
  send(owner.ws, { type: 'message', roomId: room.id, id: 'p2', text: 'hello', timestamp: Date.now() });
  const plain = await next(owner.ws, 'message', (m) => m.id === 'p2');
  assert.equal(plain.text, 'hello');
  assert.equal(plain.encrypted, false);
  assert.equal(plain.ciphertext, undefined);

  send(owner.ws, { type: 'message', roomId: room.id, ...envelope() });
  assert.match((await next(owner.ws, 'error')).message, /not encrypted|send text/i);

  // Turning it back on restores the envelope-only rule; old plaintext stays as it was.
  send(owner.ws, { type: 'set_room_settings', roomId: room.id, ownerToken, encryptionEnabled: true });
  assert.equal((await next(owner.ws, 'room_settings_updated')).encryptionEnabled, true);
  send(owner.ws, { type: 'join_room', roomId: room.id, publicKey: owner.publicKey });
  const joined = await next(owner.ws, 'room_joined');
  const history = joined.history;
  assert.equal(history.some((m) => m.id === 'p2' && m.encrypted === false && m.text === 'hello'), true);
  assert.equal(history.some((m) => m.encrypted === true && typeof m.ciphertext === 'string'), true);
  owner.ws.close();
});

test('guests cannot touch the room password', async () => {
  const owner = await joinAs('Owner');
  const { room, ownerToken } = await createRoomWith(owner, { password: 'pass4321' });
  // A browser connection is a guest (it sends an Origin header).
  const guest = await connect(URL, { origin: 'http://localhost' });
  send(guest, { type: 'join', name: 'Web', publicKey: publicKey() });
  await next(guest, 'welcome');
  send(guest, { type: 'join_room', roomId: room.id, password: 'pass4321', publicKey: publicKey() });
  await next(guest, 'room_joined');
  send(guest, { type: 'set_room_password', roomId: room.id, ownerToken, password: 'nope1' });
  assert.match((await next(guest, 'error')).message, /Guests/);
  guest.close();
  owner.ws.close();
});

// ------------------------------------------------------------ game lobbies

/** Creates a lobby in `roomId` and returns its view. */
async function createLobby(member, roomId, extra = {}) {
  send(member.ws, { type: 'game_lobby_create', roomId, gameId: 'demo', ...extra });
  return (await next(member.ws, 'game_lobby_created')).lobby;
}

test('a lobby starts with its creator as admin and one player seat', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  const lobby = await createLobby(owner, roomId, { minPlayers: 2, maxPlayers: 3 });
  assert.equal(lobby.gameId, 'demo');
  assert.equal(lobby.adminId, owner.clientId);
  assert.deepEqual(lobby.players.map((p) => p.clientId), [owner.clientId]);
  assert.equal(lobby.status, 'waiting');
  assert.equal(lobby.minPlayers, 2);
  assert.equal(lobby.maxPlayers, 3);
  assert.deepEqual(lobby.queue, []);
  assert.deepEqual(lobby.spectators, []);

  // The room hears about it through the list too.
  send(owner.ws, { type: 'game_lobby_list', roomId });
  const list = await next(owner.ws, 'game_lobbies');
  assert.equal(list.lobbies.length, 1);
  assert.equal(list.lobbies[0].lobbyId, lobby.lobbyId);
  owner.ws.close();
});

test('a lobby fills up, then sends the next members to the queue', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  const lobby = await createLobby(owner, roomId, { maxPlayers: 2 });

  const second = await joinAs('Second');
  send(second.ws, { type: 'join_room', roomId, publicKey: second.publicKey });
  await next(second.ws, 'room_joined');

  send(second.ws, { type: 'game_lobby_join', lobbyId: lobby.lobbyId });
  const filled = await next(second.ws, 'game_lobby_state');
  assert.equal(filled.lobby.players.length, 2);
  // Two of two seats taken: the status says so.
  assert.equal(filled.lobby.status, 'full');

  const third = await joinAs('Third');
  send(third.ws, { type: 'join_room', roomId, publicKey: third.publicKey });
  await next(third.ws, 'room_joined');
  send(third.ws, { type: 'game_lobby_join', lobbyId: lobby.lobbyId });
  const queued = await next(third.ws, 'game_lobby_state');
  assert.deepEqual(queued.lobby.queue.map((p) => p.clientId), [third.clientId]);
  assert.equal(queued.lobby.players.length, 2);

  // A player leaves: the head of the queue takes the free seat.
  send(second.ws, { type: 'game_lobby_leave', lobbyId: lobby.lobbyId });
  const promoted = await next(third.ws, 'game_lobby_state');
  assert.deepEqual(promoted.lobby.players.map((p) => p.clientId), [owner.clientId, third.clientId]);
  assert.deepEqual(promoted.lobby.queue, []);
  third.ws.close();
  second.ws.close();
  owner.ws.close();
});

test('queue members become spectators when the game starts', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  const lobby = await createLobby(owner, roomId, { minPlayers: 1, maxPlayers: 1 });

  const extra = await joinAs('Extra');
  send(extra.ws, { type: 'join_room', roomId, publicKey: extra.publicKey });
  await next(extra.ws, 'room_joined');
  send(extra.ws, { type: 'game_lobby_join', lobbyId: lobby.lobbyId });
  assert.equal((await next(extra.ws, 'game_lobby_state')).lobby.queue.length, 1);

  send(owner.ws, { type: 'game_lobby_start', lobbyId: lobby.lobbyId });
  const playing = await next(owner.ws, 'game_lobby_state', (m) => m.lobby.status === 'playing');
  assert.equal(playing.lobby.status, 'playing');
  assert.deepEqual(playing.lobby.queue, []);
  assert.deepEqual(playing.lobby.spectators.map((s) => s.clientId), [extra.clientId]);

  // Joining a game in progress is watching, never playing.
  const late = await joinAs('Late');
  send(late.ws, { type: 'join_room', roomId, publicKey: late.publicKey });
  await next(late.ws, 'room_joined');
  send(late.ws, { type: 'game_lobby_join', lobbyId: lobby.lobbyId });
  const watching = await next(late.ws, 'game_lobby_state');
  assert.deepEqual(watching.lobby.players.map((p) => p.clientId), [owner.clientId]);
  assert.equal(watching.lobby.spectators.length, 2);
  late.ws.close();
  extra.ws.close();
  owner.ws.close();
});

test('only the admin starts or deletes, and only as a player', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  const lobby = await createLobby(owner, roomId, { minPlayers: 1, maxPlayers: 2 });

  const member = await joinAs('Member');
  send(member.ws, { type: 'join_room', roomId, publicKey: member.publicKey });
  await next(member.ws, 'room_joined');
  send(member.ws, { type: 'game_lobby_join', lobbyId: lobby.lobbyId });
  await next(member.ws, 'game_lobby_state');

  // A plain player is not the admin.
  send(member.ws, { type: 'game_lobby_start', lobbyId: lobby.lobbyId });
  assert.match((await next(member.ws, 'error')).message, /admin/i);
  send(member.ws, { type: 'game_lobby_delete', lobbyId: lobby.lobbyId });
  assert.match((await next(member.ws, 'error')).message, /admin/i);

  // Not enough players yet? The host says so.
  const lonely = await createLobby(owner, roomId, { minPlayers: 3, maxPlayers: 4 });
  send(owner.ws, { type: 'game_lobby_start', lobbyId: lonely.lobbyId });
  assert.match((await next(owner.ws, 'error')).message, /enough players/i);

  // An unknown lobby is refused.
  send(owner.ws, { type: 'game_lobby_join', lobbyId: 'nope' });
  assert.match((await next(owner.ws, 'error')).message, /Lobby not found/);

  // Deleting tells the room the lobby is gone.
  send(owner.ws, { type: 'game_lobby_delete', lobbyId: lobby.lobbyId });
  const closed = await next(member.ws, 'game_lobby_closed');
  assert.equal(closed.lobbyId, lobby.lobbyId);
  assert.equal(closed.reason, 'deleted');
  member.ws.close();
  owner.ws.close();
});

test('lobbies reject bad capacity, wrong rooms and empty seats', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  send(owner.ws, { type: 'game_lobby_create', roomId, gameId: 'demo', minPlayers: 5, maxPlayers: 2 });
  assert.match((await next(owner.ws, 'error')).message, /capacity/i);
  send(owner.ws, { type: 'game_lobby_create', roomId, gameId: 'demo', maxPlayers: 99 });
  assert.match((await next(owner.ws, 'error')).message, /capacity/i);
  send(owner.ws, { type: 'game_lobby_create', roomId, gameId: '' });
  assert.match((await next(owner.ws, 'error')).message, /game id/i);

  // A lobby disappears when its last player leaves.
  const lobby = await createLobby(owner, roomId);
  send(owner.ws, { type: 'game_lobby_leave', lobbyId: lobby.lobbyId });
  const closed = await next(owner.ws, 'game_lobby_closed');
  assert.equal(closed.reason, 'empty');
  owner.ws.close();
});

test('a member who leaves the room leaves its lobbies too', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  const lobby = await createLobby(owner, roomId, { maxPlayers: 2 });

  const guest = await joinAs('Guest');
  send(guest.ws, { type: 'join_room', roomId, publicKey: guest.publicKey });
  await next(guest.ws, 'room_joined');
  send(guest.ws, { type: 'game_lobby_join', lobbyId: lobby.lobbyId });
  assert.equal((await next(guest.ws, 'game_lobby_state')).lobby.players.length, 2);

  send(guest.ws, { type: 'leave_room', roomId });
  const after = await next(owner.ws, 'game_lobby_state', (m) => m.lobby.players.length === 1);
  assert.deepEqual(after.lobby.players.map((p) => p.clientId), [owner.clientId]);
  guest.ws.close();
  owner.ws.close();
});

// ------------------------------------------------- guests: chat and files only

test('a guest may chat and send files but cannot create or manage rooms', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);

  const guest = await connect(URL, { origin: 'http://localhost' });
  send(guest, { type: 'join', name: 'Web', publicKey: publicKey() });
  await next(guest, 'welcome');
  send(guest, { type: 'join_room', roomId, publicKey: publicKey() });
  await next(guest, 'room_joined');

  // No room of its own, no management: only chat (and files) for a guest.
  send(guest, { type: 'create_room', name: 'guest room' });
  assert.match((await next(guest, 'error')).message, /Guests/);
  send(guest, { type: 'rename_room', roomId, ownerToken: 'x', newName: 'renamed' });
  assert.match((await next(guest, 'error')).message, /Guests/);

  // Chatting still works.
  send(guest, { type: 'message', roomId, ...envelope() });
  const echoed = await next(guest, 'message');
  assert.equal(echoed.senderName, 'Web');
  guest.close();
  owner.ws.close();
});

test('members and messages carry the guest and owner badges', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);

  const guest = await connect(URL, { origin: 'http://localhost' });
  send(guest, { type: 'join', name: 'Web', publicKey: publicKey() });
  await next(guest, 'welcome');
  send(guest, { type: 'join_room', roomId, publicKey: publicKey() });
  await next(guest, 'room_joined');

  // The owner sees the guest as a guest in the member list.
  const joined = await next(owner.ws, 'member_joined');
  assert.equal(joined.member.isGuest, true);
  assert.equal(joined.member.isOwner, false);

  // A message from the guest is badged as a guest message.
  send(guest, { type: 'message', roomId, ...envelope() });
  const fromGuest = await next(owner.ws, 'message');
  assert.equal(fromGuest.senderGuest, true);
  assert.equal(fromGuest.senderOwner, false);

  // A message from the owner is badged as the owner.
  send(owner.ws, { type: 'message', roomId, ...envelope() });
  const fromOwner = await next(owner.ws, 'message');
  assert.equal(fromOwner.senderOwner, true);
  assert.equal(fromOwner.senderGuest, false);
  guest.close();
  owner.ws.close();
});

// ------------------------------------------------------------------- chess

/** A room with two members and a chess table the owner has started. */
async function chessTable(control = { initialMs: 0, incrementMs: 0 }) {
  const white = await joinAs('White');
  const roomId = await createRoom(white);
  const black = await joinAs('Black');
  send(black.ws, { type: 'join_room', roomId, publicKey: black.publicKey });
  await next(black.ws, 'room_joined');
  send(white.ws, {
    type: 'game_lobby_create',
    roomId,
    gameId: 'chess',
    minPlayers: 2,
    maxPlayers: 2,
    options: { timeControl: control },
  });
  const lobby = (await next(white.ws, 'game_lobby_created')).lobby;
  send(black.ws, { type: 'game_lobby_join', lobbyId: lobby.lobbyId });
  await next(black.ws, 'game_lobby_state');
  send(white.ws, { type: 'game_lobby_start', lobbyId: lobby.lobbyId });
  const chess = (await next(white.ws, 'chess_state')).chess;
  await next(black.ws, 'chess_state');
  return { white, black, roomId, lobby, lobbyId: lobby.lobbyId, chess };
}

test('a chess table starts with the two seats, the option and no moves', async () => {
  const { white, black, chess, lobby } = await chessTable({ initialMs: 60000, incrementMs: 1000 });
  assert.equal(lobby.options.timeControl.initialMs, 60000);
  assert.equal(chess.whiteId, white.clientId);
  assert.equal(chess.blackId, black.clientId);
  assert.deepEqual(chess.moves, []);
  assert.equal(chess.turn, 'w');
  assert.equal(chess.clock.w, 60000);
  assert.equal(chess.clock.b, 60000);
  assert.equal(chess.clock.inc, 1000);
  assert.equal(chess.fen, 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1');
  assert.equal(chess.result, null);
  white.ws.close();
  black.ws.close();
});

test('moves are relayed in turn order and both players see them', async () => {
  const { white, black, lobbyId } = await chessTable();
  send(white.ws, { type: 'chess_move', lobbyId, from: 12, to: 28, san: 'e4', promo: undefined });
  const afterWhite = await next(black.ws, 'chess_state', (m) => m.chess.moves.length === 1);
  assert.equal(afterWhite.chess.moves[0].from, 12);
  assert.equal(afterWhite.chess.moves[0].to, 28);
  assert.equal(afterWhite.chess.moves[0].san, 'e4');
  assert.equal(afterWhite.chess.turn, 'b');
  send(black.ws, { type: 'chess_move', lobbyId, from: 52, to: 36, san: 'e5' });
  const afterBlack = await next(white.ws, 'chess_state', (m) => m.chess.moves.length === 2);
  assert.equal(afterBlack.chess.moves[1].san, 'e5');
  assert.equal(afterBlack.chess.turn, 'w');
  white.ws.close();
  black.ws.close();
});

test('a move out of turn, from a watcher, or with a bad square is refused', async () => {
  const { white, black, roomId, lobbyId } = await chessTable();
  const watcher = await joinAs('Watcher');
  send(watcher.ws, { type: 'join_room', roomId, publicKey: watcher.publicKey });
  await next(watcher.ws, 'room_joined');

  send(black.ws, { type: 'chess_move', lobbyId, from: 52, to: 36 });
  assert.match((await next(black.ws, 'error')).message, /not your turn/i);

  send(watcher.ws, { type: 'game_lobby_watch', lobbyId });
  await next(watcher.ws, 'chess_state');
  send(watcher.ws, { type: 'chess_move', lobbyId, from: 12, to: 28 });
  assert.match((await next(watcher.ws, 'error')).message, /Only the players/i);

  send(white.ws, { type: 'chess_move', lobbyId, from: -1, to: 99 });
  assert.match((await next(white.ws, 'error')).message, /Invalid move/i);

  send(white.ws, { type: 'chess_move', lobbyId, from: 12, to: 28, promo: 'k' });
  assert.match((await next(white.ws, 'error')).message, /Invalid promotion/i);

  // A watcher does see the moves.
  send(white.ws, { type: 'chess_move', lobbyId, from: 12, to: 28, san: 'e4' });
  const watched = await next(watcher.ws, 'chess_state', (m) => m.chess.moves.length === 1);
  assert.equal(watched.chess.moves[0].san, 'e4');
  white.ws.close();
  black.ws.close();
  watcher.ws.close();
});

test('a claimed checkmate ends the game once, with the mover as the winner', async () => {
  const { white, black, lobbyId } = await chessTable();
  send(white.ws, {
    type: 'chess_move',
    lobbyId,
    from: 20,
    to: 4,
    san: 'Qh4#',
    result: { reason: 'checkmate' },
  });
  const finished = await next(black.ws, 'chess_state', (m) => m.chess.result !== null);
  assert.equal(finished.chess.result.reason, 'checkmate');
  assert.equal(finished.chess.result.winner, 'w');
  const lobbyState = await next(black.ws, 'game_lobby_state', (m) => m.lobby.status === 'finished');
  assert.equal(lobbyState.lobby.status, 'finished');
  // No more moves.
  send(black.ws, { type: 'chess_move', lobbyId, from: 52, to: 36 });
  assert.match((await next(black.ws, 'error')).message, /over/i);
  white.ws.close();
  black.ws.close();
});

test('a draw offer, its acceptance and the rematch handshake', async () => {
  const { white, black, lobbyId } = await chessTable();
  send(black.ws, { type: 'chess_command', lobbyId, action: 'draw_offer' });
  const offered = await next(white.ws, 'chess_state', (m) => m.chess.drawOfferBy === black.clientId);
  assert.equal(offered.chess.drawOfferBy, black.clientId);

  send(white.ws, { type: 'chess_command', lobbyId, action: 'draw_accept' });
  const drawn = await next(
    black.ws,
    'chess_state',
    (m) => m.chess.result !== null && m.chess.result.reason === 'agreement',
  );
  assert.equal(drawn.chess.result.reason, 'agreement');
  assert.equal(drawn.chess.result.winner, null);

  // Both players asking for a rematch starts a new game, colours swapped.
  send(white.ws, { type: 'chess_command', lobbyId, action: 'rematch' });
  await next(white.ws, 'chess_state', (m) => m.chess.rematchOfferBy !== null);
  send(black.ws, { type: 'chess_command', lobbyId, action: 'rematch' });
  const rematch = await next(
    white.ws,
    'chess_state',
    (m) => m.chess.moves.length === 0 && m.chess.result === null,
  );
  assert.equal(rematch.chess.whiteId, black.clientId);
  assert.equal(rematch.chess.blackId, white.clientId);

  // Resigning gives the game to the other side.
  send(white.ws, { type: 'chess_command', lobbyId, action: 'resign' });
  const resigned = await next(
    black.ws,
    'chess_state',
    (m) => m.chess.result !== null && m.chess.result.reason === 'resignation',
  );
  assert.equal(resigned.chess.result.reason, 'resignation');
  // After the swap the first device plays black, so its resignation gives the
  // white colour the game.
  assert.equal(resigned.chess.result.winner, 'w');
  white.ws.close();
  black.ws.close();
});

test('the clocks belong to the host and a flag is only accepted when it fell', async () => {
  const { white, black, lobbyId } = await chessTable({ initialMs: 30000, incrementMs: 0 });
  send(white.ws, { type: 'chess_move', lobbyId, from: 12, to: 28, san: 'e4' });
  const state = await next(black.ws, 'chess_state', (m) => m.chess.moves.length === 1);
  assert.ok(state.chess.clock.w <= 30000);
  assert.ok(state.chess.clock.w > 0);
  assert.equal(state.chess.clock.b, 30000);
  assert.ok(state.chess.moveAt > 0);

  // Black claims white's flag while white still has time: refused.
  send(black.ws, {
    type: 'chess_command', lobbyId, action: 'finish', winner: 'b', reason: 'timeout',
  });
  assert.match((await next(black.ws, 'error')).message, /time left/i);
  white.ws.close();
  black.ws.close();
});

test('a player leaving ends a live game', async () => {
  const { white, black, roomId, lobbyId } = await chessTable();
  void lobbyId;
  send(white.ws, { type: 'leave_room', roomId });
  white.ws.close();
  const abandoned = await next(
    black.ws,
    'chess_state',
    (m) => m.chess.result !== null && m.chess.result.reason === 'abandoned',
  );
  assert.equal(abandoned.chess.result.reason, 'abandoned');
  assert.equal(abandoned.chess.result.winner, 'b');
  black.ws.close();
});

test('a guest may not play or watch chess', async () => {
  const owner = await joinAs('Owner');
  const roomId = await createRoom(owner);
  const guest = await connect(URL, { origin: 'http://localhost' });
  send(guest, { type: 'join', name: 'Web', publicKey: publicKey() });
  await next(guest, 'welcome');
  send(guest, { type: 'join_room', roomId, publicKey: publicKey() });
  await next(guest, 'room_joined');
  send(guest, { type: 'game_lobby_create', roomId, gameId: 'chess' });
  assert.match((await next(guest, 'error')).message, /Guests/);
  send(guest, { type: 'chess_move', lobbyId: 'x', from: 1, to: 2 });
  assert.match((await next(guest, 'error')).message, /Guests/);
  guest.close();
  owner.ws.close();
});
