import 'package:flutter/services.dart';

/// A room link: `localchat://room?host=…&id=…&name=…`.
///
/// The parameters are the three things another device needs to open the same
/// room: the host address (optional: a device that already knows a host keeps
/// it), the room id and, for display only, the room name.
class RoomLink {
  const RoomLink({required this.roomId, this.host, this.name});

  final String roomId;
  final String? host;
  final String? name;
}

/// The scheme the app answers to. Kept in one place so the Android manifest
/// filter and the code cannot drift apart.
const String kDeepLinkScheme = 'localchat';

/// Builds the link for [roomId]. `host` is left out when it is unknown, so a
/// link from a phone without a host address still works on a device that has
/// one.
String roomDeepLink({String? host, required String roomId, String? name}) {
  final query = <String>[
    if (host != null && host.trim().isNotEmpty) 'host=${Uri.encodeQueryComponent(host.trim())}',
    'id=${Uri.encodeQueryComponent(roomId)}',
    if (name != null && name.trim().isNotEmpty) 'name=${Uri.encodeQueryComponent(name.trim())}',
  ];
  return '$kDeepLinkScheme://room?${query.join('&')}';
}

/// Reads a link (or plain text containing one) back into a [RoomLink].
/// Returns null for anything that is not a room link with an id.
RoomLink? parseRoomLink(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final at = text.indexOf('$kDeepLinkScheme://');
  final candidate = at >= 0 ? text.substring(at) : text;
  Uri? uri;
  try {
    uri = Uri.parse(candidate.split(RegExp(r'\s')).first);
  } catch (_) {
    return null;
  }
  if (uri.scheme != kDeepLinkScheme || uri.host != 'room') return null;
  final id = uri.queryParameters['id']?.trim() ?? '';
  if (id.isEmpty) return null;
  final host = uri.queryParameters['host']?.trim();
  final name = uri.queryParameters['name']?.trim();
  return RoomLink(
    roomId: id,
    host: host == null || host.isEmpty ? null : host,
    name: name == null || name.isEmpty ? null : name,
  );
}

/// Receives room links from the platform.
///
/// Android sends them over `local_chat/links` (`link` with the raw URI), both
/// when the app is started by a link and when it is already running. Any other
/// platform has no handler, so [init] simply does nothing there.
class DeepLinkService {
  DeepLinkService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('local_chat/links');

  final MethodChannel _channel;
  bool _ready = false;

  Future<void> init(void Function(RoomLink link) onLink) async {
    if (_ready) return;
    _ready = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'link') return null;
      final raw = call.arguments is String ? call.arguments as String : '';
      final link = parseRoomLink(raw);
      if (link != null) onLink(link);
      return null;
    });
    try {
      // Asks the platform for the link that started the app, if any.
      final pending = await _channel.invokeMethod<String>('initial');
      final link = pending == null ? null : parseRoomLink(pending);
      if (link != null) onLink(link);
    } on PlatformException {
      // No native side (desktop, tests): links are not available.
    } on MissingPluginException {
      // Same.
    }
  }
}
