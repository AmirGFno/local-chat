import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'local_store.dart';

/// What an import did, for the confirmation message.
class BackupReport {
  const BackupReport({
    required this.rooms,
    required this.messages,
    required this.keys,
    required this.skipped,
  });

  /// Rooms written (created or merged).
  final int rooms;

  /// Messages added (already known ones are skipped).
  final int messages;

  /// Room keys restored.
  final int keys;

  /// Messages that were already on this device.
  final int skipped;
}

/// Encrypted backup of everything this device holds.
///
/// The file leaves in one piece: a passphrase-derived key (PBKDF2-HMAC-SHA256,
/// 210 000 rounds) seals the whole payload with AES-256-GCM. Inside is only what
/// this device already stores: room names, the wrapped room keys and the
/// **encrypted** message records. No plaintext message, file name or caption is
/// ever written to the backup, so the file is useless without both the
/// passphrase and the room keys' history.
class BackupService {
  BackupService({required this.store});

  final LocalStore store;

  /// Container format version. Bumped only for an incompatible layout.
  static const int version = 1;

  /// PBKDF2 rounds. Enough to make guessing slow, still quick on a phone.
  static const int iterations = 210000;

  static const String fileExtension = 'lcbackup';

  /// Builds the encrypted backup bytes for [passphrase].
  Future<Uint8List> export({
    required String passphrase,
    List<String>? roomIds,
  }) async {
    if (passphrase.trim().length < 6) {
      throw const BackupError('weakPassphrase');
    }
    final known = await store.knownRooms();
    final ids = (roomIds ?? known.keys.toList()).where(known.containsKey).toList();

    final rooms = <Map<String, dynamic>>[];
    for (final id in ids) {
      final keys = await store.readRoomKeys(id).catchError((_) => <String>[]);
      final records = await store.readRecords(id).catchError((_) => <Map<String, dynamic>>[]);
      final lastRead = await store.readLastRead(id).catchError((_) => 0);
      rooms.add({
        'id': id,
        'name': known[id] ?? '',
        'lastRead': lastRead,
        'keys': keys,
        'records': records,
      });
    }

    final payload = <String, dynamic>{
      'v': 1,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'rooms': rooms,
    };

    return _seal(Uint8List.fromList(utf8.encode(jsonEncode(payload))), passphrase);
  }

  /// Restores [bytes]. Throws [BackupError] when the passphrase is wrong or the
  /// file is not a backup. Existing messages are kept: only new ones are added.
  Future<BackupReport> import({
    required String passphrase,
    required Uint8List bytes,
  }) async {
    final plain = await _open(bytes, passphrase);
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(plain));
    } catch (_) {
      throw const BackupError('notABackup');
    }
    if (decoded is! Map || decoded['v'] != 1 || decoded['rooms'] is! List) {
      throw const BackupError('notABackup');
    }

    var rooms = 0;
    var messages = 0;
    var keys = 0;
    var skipped = 0;

    for (final raw in decoded['rooms'] as List) {
      if (raw is! Map) continue;
      final id = raw['id'];
      if (id is! String || id.isEmpty) continue;
      final name = raw['name']?.toString() ?? '';
      await store.rememberRoom(id, name.isEmpty ? id : name);
      rooms++;

      final saved = raw['keys'];
      if (saved is List) {
        final current = await store.readRoomKeys(id).catchError((_) => <String>[]);
        final seen = current.toSet();
        final merged = <String>[...current];
        var added = 0;
        for (final key in saved) {
          if (key is String && key.isNotEmpty && seen.add(key)) {
            merged.add(key);
            added++;
          }
        }
        if (added > 0) {
          await store.writeRoomKeys(id, merged);
          keys += added;
        }
      }

      final lastRead = raw['lastRead'];
      if (lastRead is int && lastRead > 0) {
        final current = await store.readLastRead(id).catchError((_) => 0);
        if (lastRead > current) await store.writeLastRead(id, lastRead);
      }

      final records = raw['records'];
      if (records is! List) continue;
      final have = {
        for (final record in await store.readRecords(id).catchError((_) => <Map<String, dynamic>>[]))
          record['id']?.toString() ?? '',
      };
      final fresh = <Map<String, dynamic>>[];
      for (final record in records) {
        if (record is! Map) continue;
        final map = record.map((key, value) => MapEntry(key.toString(), value));
        final recordId = map['id']?.toString() ?? '';
        if (recordId.isEmpty || have.contains(recordId)) {
          skipped++;
          continue;
        }
        have.add(recordId);
        fresh.add(map);
      }
      if (fresh.isNotEmpty) {
        await store.appendRecords(id, fresh);
        messages += fresh.length;
      }
    }

    return BackupReport(rooms: rooms, messages: messages, keys: keys, skipped: skipped);
  }

  // ------------------------------------------------------------- container

  Future<Uint8List> _seal(Uint8List plain, String passphrase) async {
    final random = Random.secure();
    final salt = Uint8List.fromList(List<int>.generate(16, (_) => random.nextInt(256)));
    final key = await _deriveKey(passphrase, salt);
    final nonce = Uint8List.fromList(List<int>.generate(12, (_) => random.nextInt(256)));
    final box = await AesGcm.with256bits().encrypt(
      plain,
      secretKey: key,
      nonce: nonce,
      aad: _aad(iterations),
    );
    final container = <String, dynamic>{
      'format': 'local-chat-backup',
      'v': version,
      'kdf': 'pbkdf2-hmac-sha256',
      'iter': iterations,
      'salt': base64Encode(salt),
      'nonce': base64Encode(nonce),
      'mac': base64Encode(box.mac.bytes),
      'data': base64Encode(box.cipherText),
    };
    return Uint8List.fromList(utf8.encode(jsonEncode(container)));
  }

  Future<Uint8List> _open(Uint8List bytes, String passphrase) async {
    Map<String, dynamic> container;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) throw const FormatException();
      container = decoded.map((key, value) => MapEntry(key.toString(), value));
    } catch (_) {
      throw const BackupError('notABackup');
    }
    if (container['format'] != 'local-chat-backup' || container['v'] != version) {
      throw const BackupError('notABackup');
    }
    final salt = _bytesOf(container['salt']);
    final nonce = _bytesOf(container['nonce']);
    final mac = _bytesOf(container['mac']);
    final data = _bytesOf(container['data']);
    final rounds = container['iter'];
    if (salt == null || nonce == null || mac == null || data == null || rounds is! int) {
      throw const BackupError('notABackup');
    }
    final key = await _deriveKey(passphrase, salt, rounds: rounds);
    try {
      final clear = await AesGcm.with256bits().decrypt(
        SecretBox(data, nonce: nonce, mac: Mac(mac)),
        secretKey: key,
        aad: _aad(rounds),
      );
      return Uint8List.fromList(clear);
    } catch (_) {
      // A wrong passphrase and a damaged file look the same here on purpose.
      throw const BackupError('wrongPassphrase');
    }
  }

  static List<int> _aad(int rounds) => utf8.encode('local-chat-backup:$version:$rounds');

  static Uint8List? _bytesOf(Object? value) {
    if (value is! String) return null;
    try {
      return base64Decode(value);
    } catch (_) {
      return null;
    }
  }

  static Future<SecretKey> _deriveKey(String passphrase, List<int> salt, {int rounds = iterations}) async {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: rounds,
      bits: 256,
    );
    return pbkdf2.deriveKey(
      secretKey: SecretKey(utf8.encode(passphrase)),
      nonce: salt,
    );
  }
}

/// A backup failure with a code the UI turns into a localized message.
class BackupError implements Exception {
  const BackupError(this.code);

  /// `weakPassphrase`, `wrongPassphrase` or `notABackup`.
  final String code;

  @override
  String toString() => 'BackupError($code)';
}
