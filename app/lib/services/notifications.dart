import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One notification shown to the user.
class AppNotification {
  const AppNotification({
    required this.title,
    required this.body,
    this.roomId,
    this.roomName,
  });

  /// Room name (or the app name when there is none).
  final String title;

  /// Short line: "New message" by default. The message text only when the user
  /// allowed it in the settings, because it is decrypted content.
  final String body;

  /// The room a tap should open.
  final String? roomId;
  final String? roomName;
}

/// New-message notifications.
///
/// - Android: a real system notification (the channel is created by the app's
///   own `MainActivity`, see `scripts/generate_platforms.sh`).
/// - Windows: an in-app banner (registered by the widget tree) plus a taskbar
///   hint, which needs no packaged app identity.
/// - Anything else: nothing.
///
/// The service never stores plaintext: the body handed to it is either a fixed
/// label or text the user explicitly allowed, and it is not written anywhere.
class NotificationService {
  NotificationService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('local_chat/notify');

  final MethodChannel _channel;

  /// Set by the app: shows the in-app banner on desktop.
  static void Function(AppNotification notification)? bannerHandler;

  /// Set by the app: opens a room when a notification is tapped.
  static void Function(String roomId)? tapHandler;

  /// True once [init] ran.
  bool _ready = false;

  bool get supported => Platform.isAndroid || Platform.isWindows;

  /// Creates the Android channel and listens for taps. Safe to call twice.
  Future<void> init() async {
    if (_ready) return;
    _ready = true;
    if (!Platform.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'tap') {
        final roomId = call.arguments is String ? call.arguments as String : null;
        if (roomId != null && roomId.isNotEmpty) tapHandler?.call(roomId);
      }
      return null;
    });
    try {
      await _channel.invokeMethod<void>('init');
    } on PlatformException {
      // No native side (for example a unit test): notifications stay off.
    } on MissingPluginException {
      // Same.
    }
  }

  /// Shows [notification]. Silently does nothing when unsupported.
  Future<void> show(AppNotification notification) async {
    if (Platform.isAndroid) {
      try {
        await _channel.invokeMethod<void>('show', {
          'title': notification.title,
          'body': notification.body,
          if (notification.roomId != null) 'roomId': notification.roomId,
        });
        return;
      } on PlatformException {
        // Fall through to the in-app banner below.
      } on MissingPluginException {
        // Fall through.
      }
    }
    bannerHandler?.call(notification);
  }

  /// Removes every notification this app showed (called when a room is opened).
  Future<void> clear() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('clear');
    } on PlatformException {
      // Nothing to clear.
    } on MissingPluginException {
      // Nothing to clear.
    }
  }
}

/// Detects `@name` mentions in a decrypted message.
///
/// Only names known in the room are matched, longest first, so `@Sara` does not
/// also match a member called `Sa`. The result is the set of matched names.
Set<String> mentionsIn(String text, Iterable<String> knownNames) {
  if (!text.contains('@')) return <String>{};
  final names = knownNames.where((n) => n.trim().isNotEmpty).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  final found = <String>{};
  for (final name in names) {
    final needle = '@$name';
    var start = text.indexOf(needle);
    while (start >= 0) {
      final end = start + needle.length;
      final after = end >= text.length ? ' ' : text[end];
      final before = start == 0 ? ' ' : text[start - 1];
      // A mention must not be glued to other letters (`@SaraX` is not `@Sara`).
      final atBoundary = !_isWordChar(after) && !_isWordChar(before);
      if (atBoundary) found.add(name);
      start = text.indexOf(needle, start + 1);
    }
  }
  return found;
}

bool _isWordChar(String ch) {
  if (ch.isEmpty) return false;
  final code = ch.codeUnitAt(0);
  final isDigit = code >= 0x30 && code <= 0x39;
  final isUpper = code >= 0x41 && code <= 0x5A;
  final isLower = code >= 0x61 && code <= 0x7A;
  final isPersian = code >= 0x0600 && code <= 0x06FF;
  return isDigit || isUpper || isLower || isPersian || ch == '_';
}

/// Small helper for the UI: the standard "attention" haptic on mobile.
Future<void> attentionHaptic() async {
  if (!kIsWeb && Platform.isAndroid) {
    await HapticFeedback.mediumImpact();
  }
}
