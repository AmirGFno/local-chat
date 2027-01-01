import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_controller.dart';
import '../i18n/strings.dart';
import '../models/chat_item.dart';
import '../models/room_icons.dart';
import '../models/room_list_diff.dart';
import '../theme/identity.dart';
import '../theme/palette.dart';
import '../widgets/app_background.dart';
import '../widgets/window_controls.dart';
import 'chat_room_menus.dart';
import 'chat_screen.dart';
import 'config_screen.dart';
import 'search_screen.dart';

/// Lists active rooms and lets the user create one or open one.
class RoomsScreen extends StatefulWidget {
  const RoomsScreen({super.key});

  @override
  State<RoomsScreen> createState() => _RoomsScreenState();
}

class _RoomsScreenState extends State<RoomsScreen> with WidgetsBindingObserver {
  /// How often the list asks the host for its rooms while the screen is shown.
  static const _refreshEvery = Duration(seconds: 5);

  List<Map<String, dynamic>> _rooms = [];
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _timer;
  late final AppController _app;
  bool _started = false;
  bool _visible = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _app = AppScope.read(context);
    _sub = _app.ws.messages.listen(_onMessage);
    _refresh();
    _startTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Stop polling while the app is in the background.
    _visible = state == AppLifecycleState.resumed;
    // A message in the room on screen is read already while the app is focused,
    // so it does not raise a notification.
    _app.appFocused = _visible;
    if (_visible) {
      _startTimer();
    } else {
      _stopTimer();
    }
  }

  /// Polls the host only while this screen is the visible route.
  void _startTimer() {
    _timer?.cancel();
    _timer = null;
    if (!mounted || !_visible) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _timer = Timer.periodic(_refreshEvery, (_) => _tick());
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _tick() {
    if (!mounted || !_visible) return;
    // A room is open on top of this list: pause until it is popped.
    if (ModalRoute.of(context)?.isCurrent != true) {
      _stopTimer();
      return;
    }
    if (_timer == null) _startTimer();
    // The Wi-Fi address can change while the host runs; re-read it each tick.
    unawaited(_app.refreshHostAddress());
    if (_app.phase != Phase.connected) return;
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopTimer();
    _sub?.cancel();
    super.dispose();
  }

  void _refresh() => _app.ws.send({'type': 'list_rooms'});

  /// Rooms this device still has but the host does not list (for example after
  /// a host restart). Opening one offers to restore it.
  Future<void> _addLocalRooms() async {
    final known = await _app.store.knownRooms();
    if (!mounted) return;
    setState(() {
      final listed = _rooms.map((r) => r['id']).toSet();
      for (final entry in known.entries) {
        if (listed.contains(entry.key)) continue;
        _rooms.add({'id': entry.key, 'name': entry.value, 'memberCount': 0, 'local': true});
      }
    });
  }

  void _onMessage(Map<String, dynamic> msg) {
    if (!mounted) return;
    switch (msg['type']) {
      case 'rooms':
        final next = (msg['rooms'] as List).cast<Map<String, dynamic>>().toList();
        // Rebuild only on a real change; an identical list keeps the screen still.
        if (roomListChanged(_rooms, next)) {
          setState(() => _rooms = next);
        }
        // The host reports when each room last moved; anything newer than this
        // device's read position is unread and gets a badge.
        for (final room in next) {
          final id = room['id'];
          if (id is! String) continue;
          final activity = (room['lastActivity'] as num?)?.toInt() ?? 0;
          unawaited(_app.unread.noteActivity(id, activity));
        }
        _addLocalRooms();
      case 'room_deleted':
        setState(() => _rooms.removeWhere((r) => r['id'] == msg['roomId']));
      case 'room_renamed':
        setState(() {
          for (final r in _rooms) {
            if (r['id'] == msg['roomId']) r['name'] = msg['name'];
          }
        });
      case 'room_created':
        // Only the creator gets this reply, so open the new room right away.
        final room = msg['room'] as Map<String, dynamic>;
        if (_app.ws.restoringRooms.contains(room['id'])) break;
        _openRoom(room['id'] as String, room['name'] as String);
      case 'error':
        _snack(msg['message']?.toString() ?? '');
    }
  }

  void _snack(String text) {
    if (text.isEmpty) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// Opens the global search (also on Ctrl+F, the shortcut a desktop user
  /// reaches for).
  void _openSearch() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const SearchScreen()),
    );
  }

  Future<void> _openRoom(String id, String name, {String? password}) async {
    if (!mounted) return;
    // Pause polling while the room is open; it restarts once we are back here.
    _stopTimer();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(roomId: id, roomName: name, password: password),
      ),
    );
    if (!mounted) return;
    // Member counts may have changed while we were inside.
    _refresh();
    _startTimer();
  }

  /// Opens a room, asking for its password first when the host reports one.
  /// Nothing is sent before the password is typed; a room without a password
  /// opens straight away.
  Future<void> _openRoomMaybeLocked(Map<String, dynamic> room) async {
    final id = room['id'];
    if (id is! String) return;
    final name = room['name'] is String ? room['name'] as String : '';
    String? password;
    if (room['hasPassword'] == true) {
      password = await showPasswordDialog(
        context,
        title: S.t('roomPassword'),
        hint: S.t('roomPasswordHint'),
      );
      if (password == null || !mounted) return;
    }
    await _openRoom(id, name, password: password);
  }

  /// Actions from the list ⋮ menu: open, leave (this device only), delete (owner).
  Future<void> _onRoomAction(String action, Map<String, dynamic> room) async {
    final id = room['id'] as String;
    final token = _app.ws.ownerTokens[id];
    switch (action) {
      case 'open':
        await _openRoomMaybeLocked(room);
      case 'leave':
        // Leaving only removes the room and its local copy from this device.
        await _app.store.deleteRoom(id);
        await _app.outbox.clear(id);
        await _app.unread.forget(id);
        if (mounted) {
          setState(() => _rooms.removeWhere((r) => r['id'] == id));
        }
      case 'delete':
        if (token == null) return;
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            content: Text(S.t('deleteRoomConfirm')),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: Text(S.t('cancel'))),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(S.t('deleteRoom'))),
            ],
          ),
        );
        if (ok == true) {
          _app.ws.send({'type': 'delete_room', 'roomId': id, 'ownerToken': token});
          await _app.store.deleteRoom(id);
          await _app.outbox.clear(id);
        }
      case 'clearHistory':
        final clear = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            content: Text(S.t('clearLocalHistoryConfirm')),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: Text(S.t('cancel'))),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(S.t('clearLocalHistory'))),
            ],
          ),
        );
        if (clear == true) {
          await _app.store.clearHistory(id);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(S.t('historyCleared'))));
          }
        }
    }
  }

  Future<void> _createRoom() async {
    final result = await showDialog<NewRoomRequest>(
      context: context,
      builder: (_) => const _NewRoomDialog(),
    );
    if (result == null) return;
    final trimmed = result.name.trim();
    if (trimmed.isEmpty) return;
    // The server answers with room_created (which also carries the owner
    // token, stored by WsService), and that opens the room.
    _app.ws.send({
      'type': 'create_room',
      'name': trimmed,
      if (result.password.isNotEmpty) 'password': result.password,
      'encryptionEnabled': result.encryptionEnabled,
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = app.palette;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): _openSearch,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _openSearch,
      },
      child: Focus(
        autofocus: true,
        child: _scaffold(app, p),
      ),
    );
  }

  Widget _scaffold(AppController app, Palette p) {
    return Scaffold(
      appBar: AppBar(
        flexibleSpace: GlassBar(palette: AppScope.of(context).palette),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // The device's own avatar, from the same palette as the rest.
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 8),
                  child: IdentityAvatar(
                    avatarId: app.avatarId,
                    colorIndex: app.ws.colorIndex,
                    size: 24,
                    name: app.name ?? '',
                  ),
                ),
                Flexible(
                  child: Text(S.t('roomsTitle'), maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                if (app.unread.totalUnread > 0) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                    decoration: BoxDecoration(
                      color: p.accent,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      localDigits(app.unread.totalUnread > 99 ? '99+' : '${app.unread.totalUnread}'),
                      style: TextStyle(color: p.onAccent, fontSize: 11, fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ],
            ),
            if (app.localAddress != null)
              Text(
                app.localAddress!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textDirection: TextDirection.ltr,
                style: TextStyle(fontSize: 12, color: p.textMuted),
              ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: S.t('search'),
            icon: const Icon(Icons.search),
            onPressed: _openSearch,
          ),
          IconButton(
            tooltip: S.t('refresh'),
            icon: const Icon(Icons.refresh),
            onPressed: _refresh,
          ),
          IconButton(
            tooltip: S.t('settings'),
            icon: const Icon(Icons.settings_outlined),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const ConfigScreen(isSetup: false)),
              );
            },
          ),
          IconButton(
            tooltip: S.t('disconnect'),
            icon: const Icon(Icons.logout),
            onPressed: app.disconnectByUser,
          ),
          WindowControls(palette: p),
        ],
      ),
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: () async => _refresh(),
          child: _rooms.isEmpty
              ? ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  children: [
                    const SizedBox(height: 160),
                    Center(
                      child: Text(
                        S.t('noRooms'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: p.textMuted),
                      ),
                    ),
                  ],
                )
              : ListView.builder(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
                  itemCount: _rooms.length,
                  itemBuilder: (context, i) {
                    final room = _rooms[i];
                    final count = room['memberCount'] as int? ?? 0;
                    final id = room['id'] as String;
                    final unread = _app.unread;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Panel(
                        padding: EdgeInsets.zero,
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                          leading: _BadgedIcon(
                            palette: p,
                            unreadText: unread.hasUnread(id) ? unread.badgeText(id) : null,
                            mentioned: unread.hasMention(id),
                            child: CircleAvatar(
                              backgroundColor: p.accent.withValues(alpha: 0.15),
                              child: Icon(roomIconFor(roomIconIdOf(room)), color: p.accent),
                            ),
                          ),
                          title: Text(
                            room['name'] as String,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: unread.hasUnread(id) ? FontWeight.w700 : FontWeight.w600,
                              color: p.text,
                            ),
                          ),
                          subtitle: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  room['local'] == true
                                      ? S.t('notOnServer')
                                      : S.t('members', {'n': '$count'}),
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(color: p.textMuted, fontSize: 12.5),
                                ),
                              ),
                              // Password (who may join) and encryption (who can
                              // read) get different icons on purpose.
                              if (room['hasPassword'] == true) ...[
                                const SizedBox(width: 6),
                                _RoomFlag(
                                  icon: Icons.key_outlined,
                                  label: S.t('roomPasswordProtected'),
                                  color: p.textMuted,
                                ),
                              ],
                              if (room['encryptionEnabled'] == false) ...[
                                const SizedBox(width: 6),
                                _RoomFlag(
                                  icon: Icons.lock_open,
                                  label: S.t('roomEncryptionOff'),
                                  color: p.danger,
                                ),
                              ],
                            ],
                          ),
                          trailing: PopupMenuButton<String>(
                            tooltip: S.t('menuMore'),
                            icon: Icon(Icons.more_vert, color: p.textMuted),
                            onSelected: (action) => _onRoomAction(action, room),
                            itemBuilder: (_) => [
                              PopupMenuItem(value: 'open', child: Text(S.t('menuOpen'))),
                              PopupMenuItem(value: 'leave', child: Text(S.t('leaveRoomList'))),
                              if (_app.ws.ownerTokens.containsKey(room['id']))
                                PopupMenuItem(value: 'delete', child: Text(S.t('deleteRoom'))),
                            ],
                          ),
                          onTap: () => _openRoomMaybeLocked(room),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _createRoom,
        icon: const Icon(Icons.add),
        label: Text(S.t('createRoom')),
      ),
    );
  }
}

/// What the create-room dialog asks for: a name, an optional password, and
/// whether the new room is end-to-end encrypted (on unless turned off).
class NewRoomRequest {
  const NewRoomRequest({
    required this.name,
    this.password = '',
    this.encryptionEnabled = true,
  });

  final String name;
  final String password;
  final bool encryptionEnabled;
}

/// Dialog that asks for a room name, an optional password and the encryption
/// switch. It owns its controllers so they are not disposed while the dialog is
/// still animating out.
class _NewRoomDialog extends StatefulWidget {
  const _NewRoomDialog();

  @override
  State<_NewRoomDialog> createState() => _NewRoomDialogState();
}

class _NewRoomDialogState extends State<_NewRoomDialog> {
  late final TextEditingController _controller = TextEditingController();
  late final TextEditingController _password = TextEditingController();
  bool _encryption = true;
  bool _showPassword = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    _password.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = S.t('roomNameLabel'));
      return;
    }
    final password = _password.text;
    // The same rule as the host: four characters at least.
    if (password.isNotEmpty && password.length < 4) {
      setState(() => _error = S.t('roomPasswordTooShort'));
      return;
    }
    Navigator.pop(
      context,
      NewRoomRequest(name: name, password: password, encryptionEnabled: _encryption),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    return AlertDialog(
      title: Text(S.t('createRoom')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _controller,
              autofocus: true,
              maxLength: 50,
              decoration: InputDecoration(labelText: S.t('roomNameLabel')),
              onSubmitted: (_) => _submit(),
            ),
            TextField(
              controller: _password,
              obscureText: !_showPassword,
              enableSuggestions: false,
              autocorrect: false,
              maxLength: 64,
              decoration: InputDecoration(
                labelText: S.t('roomPasswordOptional'),
                suffixIcon: IconButton(
                  icon: Icon(_showPassword ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                  onPressed: () => setState(() => _showPassword = !_showPassword),
                ),
              ),
            ),
            Text(
              S.t('roomPasswordHint'),
              style: TextStyle(fontSize: 11.5, color: p.textMuted),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _encryption,
              onChanged: (v) => setState(() => _encryption = v),
              title: Text(S.t('roomEncryption'), style: const TextStyle(fontSize: 14)),
              subtitle: Text(
                _encryption ? S.t('roomEncryptionOn') : S.t('roomEncryptionOff'),
                style: TextStyle(fontSize: 11.5, color: _encryption ? p.textMuted : p.danger),
              ),
            ),
            if (!_encryption)
              Text(
                S.t('roomEncryptionWarning'),
                style: TextStyle(fontSize: 11.5, color: p.danger),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(fontSize: 12, color: p.danger)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(S.t('cancel')),
        ),
        FilledButton(onPressed: _submit, child: Text(S.t('create'))),
      ],
    );
  }
}

/// A small icon with a tooltip, used for the password and encryption flags in
/// the room list.
class _RoomFlag extends StatelessWidget {
  const _RoomFlag({required this.icon, required this.label, required this.color});

  final IconData icon;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      child: Icon(icon, size: 14, color: color),
    );
  }
}

/// An avatar with the unread badge over its corner: the number of new messages,
/// an accent ring for a room that has messages but no history on this device,
/// and an accent dot when the newest of them mentions this device.
class _BadgedIcon extends StatelessWidget {
  const _BadgedIcon({
    required this.palette,
    required this.unreadText,
    required this.mentioned,
    required this.child,
  });

  final Palette palette;
  final String? unreadText;
  final bool mentioned;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final ring = unreadText == '•';
    return SizedBox(
      width: 46,
      height: 46,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(child: Center(child: child)),
          if (unreadText != null)
            Positioned(
              right: 0,
              top: 0,
              child: ring
                  ? Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: p.accent,
                        shape: BoxShape.circle,
                        border: Border.all(color: p.dark ? p.surface : Colors.white, width: 2),
                      ),
                    )
                  : Container(
                      constraints: const BoxConstraints(minWidth: 20),
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: p.accent,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: p.dark ? p.surface : Colors.white, width: 2),
                      ),
                      child: Text(
                        localDigits(unreadText!),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: p.onAccent,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          height: 1.3,
                        ),
                      ),
                    ),
            ),
          if (mentioned)
            Positioned(
              left: 0,
              top: 0,
              child: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: p.danger,
                  shape: BoxShape.circle,
                  border: Border.all(color: p.dark ? p.surface : Colors.white, width: 1.5),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
