import 'dart:typed_data';

import '../i18n/strings.dart';

/// Decryption state of one message in the chat.
/// `deleted`: removed for everyone or for this device (placeholder or hidden).
/// `unavailable`: a file that is not kept on this device.
enum ItemState { pending, ready, failed, deleted, unavailable }

/// Delivery state of a message this device sent.
enum SendStatus { sending, sent, failed }

/// A short quote of the message being replied to. Lives inside the encrypted
/// envelope, so the server never sees it.
class ReplyRef {
  const ReplyRef({required this.id, required this.senderName, required this.snippet});

  factory ReplyRef.fromJson(Map<String, dynamic> json) {
    return ReplyRef(
      id: json['id']?.toString() ?? '',
      senderName: json['senderName']?.toString() ?? '',
      snippet: json['snippet']?.toString() ?? '',
    );
  }

  final String id;
  final String senderName;
  final String snippet;

  Map<String, dynamic> toJson() => {'id': id, 'senderName': senderName, 'snippet': snippet};
}

/// A file sent inside a message. Bytes live only in memory.
class FileRef {
  const FileRef({required this.name, required this.mime, required this.size, required this.bytes});

  final String name;
  final String mime;
  final int size;
  final Uint8List bytes;

  String get extension {
    final dot = name.lastIndexOf('.');
    return dot < 0 || dot == name.length - 1 ? '' : name.substring(dot + 1).toLowerCase();
  }
}

/// One encrypted message as received from the host, plus its decrypted text.
class ChatItem {
  ChatItem({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.timestamp,
    required this.iv,
    required this.ciphertext,
    required this.mac,
    this.senderCode,
    this.avatarId,
    this.colorIndex = 0,
    this.forwarded = false,
    this.receivedAt,
    this.encrypted = true,
    this.senderGuest = false,
    this.senderOwner = false,
  });

  factory ChatItem.fromJson(Map<String, dynamic> json) {
    // A room with end-to-end encryption turned off carries plain text instead
    // of an envelope. The flag travels with every message, so older encrypted
    // messages in the same room still decode.
    final plain = json['encrypted'] == false && json['text'] is String;
    final item = ChatItem(
      id: json['id'] as String,
      senderId: json['senderId'] as String,
      senderName: json['senderName'] as String,
      timestamp: json['timestamp'] as int,
      iv: plain ? '' : json['iv'] as String,
      ciphertext: plain ? '' : json['ciphertext'] as String,
      mac: plain ? '' : json['mac'] as String,
      senderCode: json['senderCode'] as String?,
      avatarId: json['avatarId'] as String?,
      colorIndex: (json['colorIndex'] as num?)?.toInt() ?? 0,
      forwarded: json['forwarded'] == true,
      receivedAt: (json['receivedAt'] as num?)?.toInt(),
      encrypted: !plain,
      senderGuest: json['senderGuest'] == true,
      senderOwner: json['senderOwner'] == true,
    )..transferId = json['transferId'] as String?;
    if (plain) {
      item
        ..state = ItemState.ready
        ..text = json['text'] as String;
    }
    return item;
  }

  /// The record as saved on this device. Encrypted rooms save the envelope only
  /// (no plain text); rooms with encryption deliberately turned off save their
  /// text in the clear, and the UI says so.
  Map<String, dynamic> toJson() => {
        'id': id,
        'senderId': senderId,
        'senderName': senderName,
        'timestamp': timestamp,
        if (receivedAt != null) 'receivedAt': receivedAt,
        if (encrypted) ...{
          'iv': iv,
          'ciphertext': ciphertext,
          'mac': mac,
        } else ...{
          'encrypted': false,
          'text': text ?? '',
        },
        if (senderCode != null) 'senderCode': senderCode,
        if (avatarId != null) 'avatarId': avatarId,
        'colorIndex': colorIndex,
        if (transferId != null) 'transferId': transferId,
        if (forwarded) 'forwarded': true,
        // Badges are part of the record so saved history keeps them.
        if (senderGuest) 'senderGuest': true,
        if (senderOwner) 'senderOwner': true,
      };

  final String id;
  /// Not final: a message that waited offline is sealed again with the sender id
  /// of the new session (the id is part of the encryption binding).
  String senderId;
  /// The sender's permanent user code (null for messages from older apps).
  final String? senderCode;
  final String senderName;
  /// Not final: editing a message stores a new encrypted payload here.
  int timestamp;

  /// Server clock when the host received the message. Null for messages from
  /// older hosts (or saved before this field existed); the room controller then
  /// fills it with the sender time corrected by the known clock skew, so every
  /// message has one reference time for ordering and display.
  int? receivedAt;
  String iv;
  String ciphertext;
  String mac;

  /// False only for messages of a room whose end-to-end encryption is off: they
  /// travel and are saved as plain text (see [toJson]).
  final bool encrypted;
  /// The sender's bundled avatar id (null means the identity-colour circle).
  final String? avatarId;
  /// The sender's stable identity colour index (0 when the sender is unknown).
  final int colorIndex;

  /// The sender is a browser guest: chat and files only, badged as a guest.
  final bool senderGuest;

  /// The sender was the room owner when the message was sent.
  final bool senderOwner;
  /// True when this message is a forward of another message.
  final bool forwarded;

  ItemState state = ItemState.pending;
  String? text;
  FileRef? file;
  ReplyRef? replyTo;

  /// Hidden only on this device (not sent anywhere).
  bool hiddenHere = false;

  /// Only set on messages this device sent.
  SendStatus? sendStatus;

  /// Chunked files: the transfer the bytes arrive under.
  String? transferId;

  /// Chunked files: name, type and size, from the encrypted envelope.
  String? fileName;
  String? fileMime;
  int fileSize = 0;

  /// Optional text sent with a file or image. Kept inside the encrypted envelope.
  String? caption;

  /// True when this message has been read by the other side (a read receipt).
  bool seenByMe = false;

  /// True when this message has been edited by its sender.
  bool edited = false;

  /// Reactions on this message (glyph -> list of sender names). Synced by the
  /// server; the content stays encrypted, only the glyphs travel openly.
  final Map<String, List<String>> reactions = {};

  /// Names mentioned in this message's text (set after decryption).
  final Set<String> mentions = {};

  /// Progress of a chunked transfer still in progress (0..1). Null when none.
  double? transferProgress;

  /// True while the message waits for the connection (offline outbox). In memory
  /// only: the record is written once it has actually been sent.
  bool queued = false;

  /// Reference time of this message: the host clock when known, otherwise the
  /// sender clock. This is what the chat displays and orders by.
  int get referenceTime => receivedAt ?? timestamp;

  DateTime get localTime => DateTime.fromMillisecondsSinceEpoch(referenceTime).toLocal();

  /// `HH:MM`, with Persian digits when the app language is Persian.
  String get timeLabel {
    final t = localTime;
    final h = t.hour.toString().padLeft(2, '0');
    final m = t.minute.toString().padLeft(2, '0');
    return localDigits('$h:$m');
  }
}

/// Converts ASCII digits to Persian digits when the app runs in Persian.
String localDigits(String value) {
  if (S.language != 'fa') return value;
  const latin = '0123456789';
  const persian = '۰۱۲۳۴۵۶۷۸۹';
  var out = value;
  for (var i = 0; i < 10; i++) {
    out = out.replaceAll(latin[i], persian[i]);
  }
  return out;
}

/// Best-effort MIME type from a file name (used only for display and preview).
String mimeForName(String name) {
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  return switch (ext) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'bmp' => 'image/bmp',
    'pdf' => 'application/pdf',
    'txt' || 'log' || 'csv' => 'text/plain',
    'md' => 'text/markdown',
    'json' => 'application/json',
    'zip' => 'application/zip',
    'mp3' => 'audio/mpeg',
    'wav' => 'audio/wav',
    'ogg' => 'audio/ogg',
    'mp4' => 'video/mp4',
    'mkv' => 'video/x-matroska',
    _ => 'application/octet-stream',
  };
}

/// Extensions shown as text in the preview dialog.
const Set<String> kTextExtensions = {
  'txt', 'md', 'log', 'csv', 'json', 'xml', 'yaml', 'yml', 'ini', 'cfg', 'html', 'css', 'js', 'ts', 'py', 'dart', 'sh', 'bat',
};

/// Extensions shown as an image in the bubble and lightbox.
const Set<String> kImageExtensions = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'};

/// Audio the app plays inside itself (see MediaPlayerScreen).
const Set<String> kAudioExtensions = {'mp3', 'm4a', 'aac', 'ogg', 'oga', 'opus', 'wav', 'flac', 'weba'};

/// Video the app plays inside itself.
const Set<String> kVideoExtensions = {'mp4', 'm4v', 'mov', 'webm', 'mkv', 'avi', '3gp'};

/// Human-readable size: `512 B`, `12.5 KB`, `1.00 MB` (Persian digits in fa).
String formatFileSize(int bytes) {
  if (bytes < 1024) return localDigits('$bytes B');
  if (bytes < 1024 * 1024) return localDigits('${(bytes / 1024).toStringAsFixed(1)} KB');
  return localDigits('${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB');
}
