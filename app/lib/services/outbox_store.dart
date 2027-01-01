import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// One message that was written while the host was away and still has to go out.
class PendingMessage {
  const PendingMessage({required this.id, required this.timestamp, required this.text});

  factory PendingMessage.fromJson(Map<String, dynamic> json) {
    return PendingMessage(
      id: json['id']?.toString() ?? '',
      timestamp: (json['timestamp'] as num?)?.toInt() ?? 0,
      text: json['text']?.toString() ?? '',
    );
  }

  final String id;
  final int timestamp;
  final String text;

  Map<String, dynamic> toJson() => {'id': id, 'timestamp': timestamp, 'text': text};
}

/// The offline outbox, encrypted on disk with a per-device key.
///
/// The key is 32 random bytes in secure storage (never in a file); the queue of
/// each room is one AES-256-GCM sealed JSON blob under `<support>/outbox/`. Even
/// for a room whose end-to-end encryption is off, the queue is not written in
/// the clear: the device key protects it.
class OutboxStore {
  OutboxStore({
    FlutterSecureStorage? storage,
    Directory? directory,
    List<int>? deviceKey,
  })  : _storage = storage ?? const FlutterSecureStorage(),
        _baseOverride = directory,
        _keyOverride = deviceKey;

  final FlutterSecureStorage _storage;
  final Directory? _baseOverride;
  /// Fixed key for tests only; the app always reads it from secure storage.
  final List<int>? _keyOverride;
  final Random _random = Random.secure();

  static const String _keyName = 'localchat.outboxKey';
  static final RegExp _safeId = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  SecretKey? _key;
  Directory? _base;
  Future<void> _queue = Future<void>.value();

  /// Runs file operations one after another, so two saves never interleave.
  Future<T> _serial<T>(Future<T> Function() action) {
    final run = _queue.then((_) => action());
    _queue = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<SecretKey> _deviceKey() async {
    final override = _keyOverride;
    if (override != null) return SecretKey(override);
    final cached = _key;
    if (cached != null) return cached;
    final stored = await _storage.read(key: _keyName);
    final bytes = stored == null ? null : base64Decode(stored);
    if (bytes != null && bytes.length == 32) {
      return _key = SecretKey(bytes);
    }
    final fresh = List<int>.generate(32, (_) => _random.nextInt(256));
    await _storage.write(key: _keyName, value: base64Encode(fresh));
    return _key = SecretKey(fresh);
  }

  Future<Directory> _dir() async {
    var dir = _base;
    if (dir == null) {
      final support = _baseOverride ?? await getApplicationSupportDirectory();
      dir = Directory(p.join(support.path, 'outbox'));
      if (!await dir.exists()) await dir.create(recursive: true);
      _base = dir;
    }
    return dir;
  }

  Future<File?> _file(String roomId) async {
    if (!_safeId.hasMatch(roomId)) return null;
    return File(p.join((await _dir()).path, '$roomId.bin'));
  }

  AesGcm get _aead => AesGcm.with256bits();

  /// The queued messages of one room, oldest first. An unreadable file is
  /// treated as an empty queue: a broken outbox must never block the chat.
  Future<List<PendingMessage>> load(String roomId) async {
    try {
      final file = await _file(roomId);
      if (file == null || !await file.exists()) return <PendingMessage>[];
      final raw = await file.readAsString();
      if (raw.isEmpty) return <PendingMessage>[];
      final box = jsonDecode(raw);
      if (box is! Map) return <PendingMessage>[];
      final secret = await _deviceKey();
      final clear = await _aead.decrypt(
        SecretBox(
          base64Decode(box['ciphertext'] as String),
          nonce: base64Decode(box['nonce'] as String),
          mac: Mac(base64Decode(box['mac'] as String)),
        ),
        secretKey: secret,
        aad: utf8.encode('outbox|$roomId'),
      );
      final decoded = jsonDecode(utf8.decode(clear));
      if (decoded is! List) return <PendingMessage>[];
      return [
        for (final item in decoded)
          if (item is Map) PendingMessage.fromJson(item.cast<String, dynamic>()),
      ];
    } catch (_) {
      return <PendingMessage>[];
    }
  }

  /// Replaces the queue of [roomId]. An empty list removes the file, so nothing
  /// lingers once everything is sent.
  Future<void> save(String roomId, List<PendingMessage> pending) {
    return _serial(() async {
      final file = await _file(roomId);
      if (file == null) return;
      if (pending.isEmpty) {
        if (await file.exists()) await file.delete();
        return;
      }
      final secret = await _deviceKey();
      final box = await _aead.encrypt(
        utf8.encode(jsonEncode([for (final m in pending) m.toJson()])),
        secretKey: secret,
        aad: utf8.encode('outbox|$roomId'),
      );
      await file.writeAsString(jsonEncode({
        'v': 1,
        'nonce': base64Encode(box.nonce),
        'ciphertext': base64Encode(box.cipherText),
        'mac': base64Encode(box.mac.bytes),
      }));
    });
  }

  /// Drops the queue of [roomId] (used when the room is deleted on this device).
  Future<void> clear(String roomId) => save(roomId, const <PendingMessage>[]);

  /// The device key itself, for tests and for a full wipe.
  Future<Uint8List> deviceKeyBytes() async {
    final key = await _deviceKey();
    final bytes = await key.extractBytes();
    return Uint8List.fromList(bytes);
  }
}
