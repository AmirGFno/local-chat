/// Clock skew between this device and the chat host.
///
/// Every device keeps its own clock, and those clocks drift. The host sends its
/// clock in the welcome (`serverTime`) and stamps every message with the time it
/// received it (`receivedAt`), so the client can:
///
/// - compute `skew = serverTime - localNow` and keep it (also across restarts,
///   so an offline session still uses the last known skew),
/// - show and order messages by that reference time instead of the raw sender
///   clock. A message from a device whose clock runs behind therefore still
///   appears after the messages that arrived before it.
class ClockSync {
  const ClockSync({this.skewMs = 0});

  /// Host clock minus this device's clock, in milliseconds.
  final int skewMs;

  /// The skew implied by a welcome that carries [serverTimeMs].
  static int skewFrom({required int serverTimeMs, required int localTimeMs}) =>
      serverTimeMs - localTimeMs;

  /// This device's clock corrected to the host's clock.
  static int referenceNow(int localTimeMs, int skewMs) => localTimeMs + skewMs;

  /// Time used to display and order one message.
  ///
  /// [receivedAt] is the host clock (exact, no correction needed). Messages from
  /// older hosts have only the sender's [timestamp], which is corrected by the
  /// skew we know about so it lands on the same timeline as the rest.
  static int referenceTime({required int timestamp, int? receivedAt, int skewMs = 0}) =>
      receivedAt ?? timestamp + skewMs;

  /// Orders message times; equal times keep their arrival order.
  static int compare({required int a, required int b}) => a.compareTo(b);
}
