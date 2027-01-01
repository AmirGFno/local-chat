import 'package:flutter/widgets.dart';

import 'dart:async';
import 'dart:io';

import '../i18n/strings.dart';
import '../services/crypto_service.dart';
import '../services/host_address.dart';
import '../services/local_host.dart';
import '../services/local_store.dart';
import '../services/outbox_store.dart';
import '../services/notifications.dart';
import '../services/unread_tracker.dart';
import '../services/settings_store.dart';
import '../services/ws_service.dart';
import '../theme/identity.dart';
import '../theme/palette.dart';

/// Where the app is in its lifecycle.
enum Phase { loading, idle, connecting, connected, failed }

/// Exposes the [AppController] to the widget tree. Widgets that call
/// [AppScope.of] rebuild whenever the controller notifies.
class AppScope extends InheritedNotifier<AppController> {
  const AppScope({super.key, required AppController controller, required super.child})
      : super(notifier: controller);

  /// Reads the controller and subscribes to its changes.
  static AppController of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope is missing above this widget');
    return scope!.notifier!;
  }

  /// Reads the controller without subscribing. Use in initState only.
  static AppController read(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope is missing above this widget');
    return scope!.notifier!;
  }
}

/// App-wide state: saved settings, the shared connection, theme and language.
class AppController extends ChangeNotifier {
  final WsService ws = WsService();
  final CryptoService crypto = CryptoService();
  /// Room keys and local history on this device.
  final LocalStore store = LocalStore();

  /// The offline queue of every room, encrypted with this device's key.
  final OutboxStore outbox = OutboxStore();
  final LocalHost localHost = LocalHost();
  final SettingsStore _store = SettingsStore();

  /// New-message notifications (Android system notification, desktop banner).
  final NotificationService notifications = NotificationService();

  /// Unread badges per room, kept next to the read position of every room.
  late final UnreadTracker unread = UnreadTracker(store);

  /// Settings: notifications on/off and whether the decrypted text may appear.
  bool notificationsEnabled = true;
  bool notificationsShowText = false;

  /// Advanced mode: shows technical identifiers. Off by default.
  bool advancedMode = false;

  /// Show delivered/read ticks on own messages.
  bool deliveryTicks = true;

  /// True while the app window has focus (desktop) or is in the foreground.
  bool appFocused = true;

  Phase phase = Phase.loading;

  /// Message for the failed or disconnected state.
  String? error;

  /// Short progress text while connecting (e.g. starting the local server).
  String? progress;

  /// Saved server address. Null until the first successful connection.
  String? host;
  String? name;

  /// One of 'hacker', 'clean', 'bluepink', 'mono', 'normaldark', 'neonlight',
  /// 'glass' or 'telegram'.
  String theme = 'clean';
  String language = 'fa';

  /// Font choice: 'auto' follows the theme and language.
  String font = 'auto';

  /// Chat background per theme (ids are listed in chat_backgrounds.dart).
  final Map<String, String> chatBackgrounds = {};

  /// Windows only: this machine's address for other devices, e.g. ws://192.168.1.50:8080.
  String? localAddress;

  /// This device's current LAN IP, read from the network interfaces. Used to
  /// warn when a saved address still points at an old IP.
  String? lanIp;

  /// The same host as a web page for guests: http://192.168.1.50:8080 (null when not hosting).
  String? localWebAddress;

  /// The chat host on this device: the port it answers on, or null when it is off.
  int? hostPort;

  /// The user wants the host on (kept across restarts on Android).
  bool hostEnabled = false;

  /// Permanent identity of this device (see SettingsStore.loadOrCreateUserCode).
  String userCode = '';

  /// This device's chosen bundled avatar id (null means identity circle).
  String? avatarId;

  /// True while the host is starting or stopping.
  bool hostBusy = false;

  /// Why the host could not start or stop (shown in settings), or null.
  String? hostError;

  bool get hostRunning => hostPort != null;

  Palette get palette => Palette.of(theme);
  bool get isHacker => theme == 'hacker';

  /// Font family actually used by the app.
  String get resolvedFont {
    if (font != 'auto') return font;
    if (isHacker) return 'JetBrainsMono';
    return language == 'fa' ? 'Vazirmatn' : 'Inter';
  }

  /// Background id for the current theme.
  String get chatBackground => chatBackgrounds[theme] ?? defaultChatBackground(theme);

  static String defaultChatBackground(String theme) {
    switch (theme) {
      case 'hacker':
        return 'matrix';
      case 'bluepink':
        return 'gradient';
      case 'mono':
        return 'grid';
      case 'normaldark':
        return 'gradient';
      case 'neonlight':
        return 'circuit';
      case 'glass':
        return 'aurora';
      case 'telegram':
        return 'tg_sky';
      default:
        return 'dots';
    }
  }

  /// Keep file contents on this device (chat settings). Default: on.
  bool saveFilesLocally = true;

  Future<void> init() async {
    final saved = await _store.load();
    theme = saved.theme;
    language = saved.language;
    S.setLanguage(language);
    font = await _store.loadFont();
    saveFilesLocally = await _store.loadSaveFilesLocally();
    userCode = await _store.loadOrCreateUserCode();
    avatarId = await store.readAvatar();
    for (final t in const ['hacker', 'clean', 'bluepink', 'mono', 'normaldark', 'neonlight', 'glass', 'telegram']) {
      final bg = await _store.loadChatBackground(t);
      if (bg != null) chatBackgrounds[t] = bg;
    }
    host = saved.host;
    name = saved.name;
    notificationsEnabled = await _store.loadNotificationsEnabled();
    notificationsShowText = await _store.loadNotificationsShowText();
    advancedMode = await _store.loadAdvancedMode();
    deliveryTicks = await _store.loadDeliveryTicks();
    // The clock offset of the last session: correct ordering also offline,
    // until the next welcome re-measures it.
    ws.restoreSkew(await _store.loadClockSkew());
    ws.clockSkew.addListener(_onSkewChanged);
    unread.selfCode = userCode;
    await notifications.init();
    NotificationService.bannerHandler = (notification) => showBanner(notification);
    ws.status.addListener(_onWsStatus);

    try {
      await crypto.init();
    } catch (_) {
      error = S.t('keyStoreFailed');
      phase = Phase.failed;
      notifyListeners();
      return;
    }

    final known = await store.knownRooms().catchError((_) => <String, String>{});
    unread.selfCode = userCode;
    unread.selfId = ws.clientId;
    await unread.load(known.keys);
    unread.addListener(_onUnreadChanged);

    hostEnabled = await _store.loadPhoneHost();
    if (hostEnabled && LocalHost.isAndroid) {
      await startHost();
    }
    await refreshHostStatus();
    await refreshLanIp();
    if (hostPort != null) _watchHostAddress();

    if (host != null && name != null) {
      await connectWith(host!, name!);
    } else {
      phase = Phase.idle;
      notifyListeners();
    }
  }

  void _onWsStatus() {
    // The connection dropped after we were connected: show it and fall back.
    if (phase == Phase.connected && ws.status.value == ConnStatus.disconnected) {
      error = S.t('connectionLost');
      phase = Phase.failed;
      notifyListeners();
    }
  }

  /// Address other devices should use to reach this machine's server.
  /// The address exists only while this device hosts the chat. Same rule on
  /// Windows and Android: `ws://<Wi-Fi IP>:<port>`.
  Future<void> _refreshLocalAddress() async {
    if (!LocalHost.supported) return;
    final ip = await localHost.preferredLanIp();
    if (ip != lanIp) {
      lanIp = ip;
      notifyListeners();
    }
    final port = hostPort;
    if (port == null) {
      localAddress = null;
      localWebAddress = null;
      return;
    }
    localAddress = ip == null ? null : 'ws://$ip:$port';
    localWebAddress = ip == null ? null : 'http://$ip:$port';
  }

  /// Checks whether a host answers on this device (it may be from an earlier run).
  Future<void> refreshHostStatus() async {
    if (!LocalHost.supported) return;
    hostPort = await localHost.findRunningPort();
    await _refreshLocalAddress();
    notifyListeners();
  }

  /// Re-reads the Wi-Fi address, which can change while the host runs.
  Future<void> refreshHostAddress() async {
    final before = localAddress;
    await _refreshLocalAddress();
    if (before != localAddress) notifyListeners();
  }

  Timer? _addressTimer;

  /// While the host is on, re-read the address every few seconds so that a
  /// network change (Wi-Fi joined, hotspot switched on) shows up at once, on
  /// any screen, not only on the rooms screen.
  void _watchHostAddress() {
    _addressTimer?.cancel();
    _addressTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (hostPort != null) unawaited(refreshHostAddress());
    });
  }

  void _stopWatchingHostAddress() {
    _addressTimer?.cancel();
    _addressTimer = null;
  }

  /// Adds the ws:// scheme when the user typed only host:port.
  static String normalizeUrl(String raw) => HostAddress.normalize(raw);

  /// The address a reset (and the "use this address" button) offers: the
  /// loopback address on Windows, this device's current LAN address elsewhere.
  String get suggestedHost => HostAddress.platformDefault(lanIp);

  /// Reads this device's LAN IP again (it changes when the Wi-Fi does).
  Future<void> refreshLanIp() async {
    final ip = LocalHost.supported ? await localHost.preferredLanIp() : null;
    if (ip == lanIp) return;
    lanIp = ip;
    notifyListeners();
  }

  /// Connects and joins. Saves the address and name only on success.
  /// Returns the error message, or null on success.
  Future<String?> connectWith(String rawHost, String userName) async {
    // A port outside 1..65535 or an unreadable host cannot be dialled: say what
    // is wrong and offer the current address instead of a raw socket error.
    final check = HostAddress.check(rawHost, lanIp: lanIp);
    if (check.isBlocking) {
      final problem = check.issue == HostIssue.empty ? S.t('hostRequired') : S.t('hostInvalid');
      error = '$problem\n${S.t('hostHintWithSuggestion', {'suggest': check.suggestion ?? suggestedHost})}';
      phase = Phase.failed;
      progress = null;
      notifyListeners();
      return error;
    }
    var url = check.target ?? normalizeUrl(rawHost);
    phase = Phase.connecting;
    error = null;
    progress = null;
    notifyListeners();
    try {
      // On Android a local address only starts the host when the switch is on.
      final startsHost = LocalHost.isAndroid ? hostEnabled : LocalHost.supported;
      if (startsHost && await localHost.isThisMachine(url)) {
        progress = S.t('startingLocalServer');
        notifyListeners();
        // The local server may run on another port (busy default port).
        final port = await localHost.ensureRunning();
        hostPort = port;
        url = Uri.parse(url).replace(port: port).toString();
        await _refreshLocalAddress();
      }
      progress = null;
      await ws.connect(url, userName, crypto.publicKeyB64,
          userCode: userCode, avatarId: avatarId);
      // Rooms deleted on the host while this device was away: drop them here.
      await _dropDeletedRooms(ws.deletedRoomIds);
      _watchTombstones();
      host = url;
      name = userName;
      await _store.saveConnection(url, userName);
      phase = Phase.connected;
      error = null;
      notifyListeners();
      return null;
    } catch (e) {
      final reason = e is LocalHostException ? e.message : (ws.lastError ?? S.t('connectFailed'));
      // The usual causes (wrong port, host not running) go with the error, so
      // the user does not have to guess what to fix.
      error = '$reason\n\n${S.t('connectHint', {'suggest': suggestedHost})}';
      progress = null;
      phase = Phase.failed;
      notifyListeners();
      return error;
    }
  }

  StreamSubscription<Map<String, dynamic>>? _tombSub;

  /// Rooms the host has deleted lose their local data on this device. Checked
  /// against the rooms this device knows, since the host's list can be long.
  void _watchTombstones() {
    _tombSub?.cancel();
    _tombSub = ws.messages.listen((msg) {
      final ids = <String>{};
      if (msg['type'] == 'room_deleted' && msg['roomId'] is String) {
        ids.add(msg['roomId'] as String);
      }
      final list = msg['deletedRoomIds'];
      if (list is List) ids.addAll(list.whereType<String>());
      _dropDeletedRooms(ids);
    });
  }

  /// Removes the local data of the rooms the host has deleted (only those known here).
  Future<void> _dropDeletedRooms(Iterable<String> ids) async {
    if (ids.isEmpty) return;
    final known = await store.knownRooms();
    for (final id in ids) {
      if (known.containsKey(id)) await store.deleteRoom(id).catchError((_) {});
    }
  }

  /// Applies the settings form. Returns an error message, or null on success.
  Future<String?> submitConfig({
    required String host,
    required String name,
    required String theme,
    required String language,
  }) async {
    await setTheme(theme);
    await setLanguage(language);

    final trimmedName = name.trim();
    if (trimmedName.isEmpty) return S.t('nameRequired');
    if (host.trim().isEmpty) return S.t('hostRequired');

    final url = normalizeUrl(host);
    // Nothing changed on the connection: just keep the current session.
    if (phase == Phase.connected && url == this.host && trimmedName == this.name) {
      return null;
    }
    return connectWith(url, trimmedName);
  }

  /// Resets the server address to the address *this device* has right now:
  /// while the host runs, exactly the address it shows to other devices
  /// (`ws://<lan ip>:<port>`); otherwise `ws://<lan ip>:8080` from the current
  /// network interface, and loopback when no LAN address exists. The address
  /// is saved immediately and returned for the settings field.
  Future<String> resetHostAddress() async {
    lanIp = LocalHost.supported ? await localHost.preferredLanIp() : null;
    if (hostPort != null) await _refreshLocalAddress();
    final target = localAddress ?? HostAddress.platformDefault(lanIp);
    host = target;
    await _store.saveHost(target);
    notifyListeners();
    return target;
  }

  void retry() {
    final h = host;
    final n = name;
    if (h != null && n != null) {
      connectWith(h, n);
    }
  }

  /// User pressed "disconnect". Keeps saved settings and shows the reconnect screen.
  Future<void> disconnectByUser() async {
    phase = Phase.failed;
    error = S.t('disconnectedByUser');
    notifyListeners();
    await ws.disconnect();
  }

  /// Starts the chat host on this device. Returns the error, or null.
  Future<String?> startHost() async {
    if (!LocalHost.supported || hostBusy) return hostError;
    hostBusy = true;
    hostError = null;
    notifyListeners();
    try {
      hostPort = await localHost.ensureRunning();
      hostEnabled = true;
      await _refreshLocalAddress();
      _watchHostAddress();
      if (localAddress == null) hostError = S.t('hostNoWifi');
    } on LocalHostException catch (e) {
      hostEnabled = false;
      hostError = e.message;
    } catch (_) {
      hostEnabled = false;
      hostError = S.t('hostStartFailed');
    } finally {
      hostBusy = false;
    }
    await _store.savePhoneHost(hostEnabled);
    notifyListeners();
    return hostError;
  }

  /// Stops the chat host on this device and checks that its port is free.
  /// Returns the error, or null. On failure the host is shown as still running.
  Future<String?> stopHost() async {
    if (!LocalHost.supported || hostBusy) return hostError;
    hostBusy = true;
    hostError = null;
    notifyListeners();
    try {
      await localHost.stop();
      hostPort = null;
      hostEnabled = false;
      localAddress = null;
      localWebAddress = null;
      _stopWatchingHostAddress();
    } on LocalHostException catch (e) {
      hostError = e.message;
      hostPort = await localHost.findRunningPort();
      hostEnabled = hostPort != null;
      await _refreshLocalAddress();
    } catch (_) {
      hostError = S.t('hostStopFailed');
      hostPort = await localHost.findRunningPort();
      hostEnabled = hostPort != null;
      await _refreshLocalAddress();
    } finally {
      hostBusy = false;
    }
    await _store.savePhoneHost(hostEnabled);
    notifyListeners();
    return hostError;
  }

  // ------------------------------------------------- notifications, unread

  /// The desktop banner is shown by the widget tree; this forwards it.
  void Function(AppNotification notification)? bannerSink;

  void showBanner(AppNotification notification) => bannerSink?.call(notification);

  void _onSkewChanged() {
    unawaited(_store.saveClockSkew(ws.clockSkew.value).catchError((_) {}));
  }

  void _onUnreadChanged() => notifyListeners();

  /// Marks every message up to [readAt] as read, so the badge clears and the
  /// position survives a restart.
  Future<void> markRoomRead(String roomId, int readAt) async {
    await unread.markRead(roomId, readAt);
    await notifications.clear();
  }

  /// Called for a message that arrived from another device: a badge and, when
  /// the user allowed them, a notification.
  void onMessageFromOther({
    required String roomId,
    required String roomName,
    required String senderName,
    required String? text,
    required bool mentioned,
    required bool roomVisible,
  }) {
    unread.noteMessage(roomId, mentioned: mentioned);
    if (!notificationsEnabled) return;
    // Nothing to announce while the user is looking at that very room.
    if (roomVisible && appFocused) return;
    final title = roomName.trim().isEmpty ? S.t('appTitle') : roomName;
    final body = mentioned
        ? S.t('notificationMention', {'name': senderName})
        : S.t('notificationNewMessage');
    final shown = notificationsShowText && text != null && text.trim().isNotEmpty
        ? '${S.t('notificationFrom', {'name': senderName})}: ${_shorten(text.trim(), 120)}'
        : body;
    unawaited(notifications.show(AppNotification(
      title: title,
      body: shown,
      roomId: roomId,
      roomName: roomName,
    )));
  }

  static String _shorten(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…';

  /// Name of a room this device knows, or the id when it is unknown.
  Future<String> knownRoomName(String roomId) async {
    final known = await store.knownRooms().catchError((_) => <String, String>{});
    return known[roomId] ?? roomId;
  }

  Future<void> setNotificationsEnabled(bool value) async {
    notificationsEnabled = value;
    await _store.saveNotificationsEnabled(value);
    if (!value) await notifications.clear();
    notifyListeners();
  }

  Future<void> setNotificationsShowText(bool value) async {
    notificationsShowText = value;
    await _store.saveNotificationsShowText(value);
    notifyListeners();
  }

  Future<void> setAdvancedMode(bool value) async {
    advancedMode = value;
    await _store.saveAdvancedMode(value);
    notifyListeners();
  }

  Future<void> setDeliveryTicks(bool value) async {
    deliveryTicks = value;
    await _store.saveDeliveryTicks(value);
    notifyListeners();
  }

  Future<void> setTheme(String value) async {
    theme = value;
    await _store.saveTheme(value);
    notifyListeners();
  }

  /// Saves the chosen bundled avatar (or null for the identity circle) and
  /// redraws every place that shows it. An unknown id is stored as "no avatar",
  /// so a bad value can never break the join or the drawing.
  Future<void> setAvatar(String? id) async {
    final next = isValidAvatarId(id) ? id : null;
    await store.writeAvatar(next);
    avatarId = next;
    notifyListeners();
  }

  Future<void> setFont(String value) async {
    font = value;
    await _store.saveFont(value);
    notifyListeners();
  }

  Future<void> setSaveFilesLocally(bool value) async {
    saveFilesLocally = value;
    await _store.saveSaveFilesLocally(value);
    notifyListeners();
  }

  Future<void> setChatBackground(String id) async {
    chatBackgrounds[theme] = id;
    await _store.saveChatBackground(theme, id);
    notifyListeners();
  }

  Future<void> setLanguage(String value) async {
    language = value;
    S.setLanguage(value);
    await _store.saveLanguage(value);
    notifyListeners();
  }

  @override
  void dispose() {
    ws.status.removeListener(_onWsStatus);
    ws.clockSkew.removeListener(_onSkewChanged);
    unread.removeListener(_onUnreadChanged);
    unread.dispose();
    _stopWatchingHostAddress();
    ws.disconnect();
    // Closing the app ends the Node host this device started, so the next
    // launch never meets a leftover process (or a stale lock) on the port.
    if (Platform.isWindows) {
      unawaited(localHost.stop().catchError((_) {}));
    }
    super.dispose();
  }
}
