/// Deciding whether a message came from this device.
///
/// The host gives every *connection* a fresh id, so a message written before
/// the app was closed carries the id of a connection that no longer exists. The
/// permanent per-device user code (stored in secure storage, `U-…`) is what
/// survives a restart, so it decides ownership; the connection id is only the
/// fallback, for a message from a browser guest or an older host that sends no
/// code.
///
/// It is a plain function so the rule can be tested without a server.
bool isMessageFromMe({
  String? senderCode,
  String? myCode,
  String? senderId,
  String? myId,
}) {
  final code = senderCode?.trim() ?? '';
  final mine = myCode?.trim() ?? '';
  if (code.isNotEmpty && mine.isNotEmpty) return code == mine;
  final sender = senderId ?? '';
  final me = myId ?? '';
  if (sender.isEmpty || me.isEmpty) return false;
  return sender == me;
}
