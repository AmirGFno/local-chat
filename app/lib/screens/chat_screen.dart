import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app/app_controller.dart';
import '../i18n/strings.dart';
import '../models/room_icons.dart';
import '../models/chat_item.dart';
import '../services/game_lobby_controller.dart';
import '../services/room_controller.dart';
import '../services/search_service.dart';
import '../theme/identity.dart';
import '../theme/palette.dart';
import 'chat_room_menus.dart';
import 'games_sheet.dart';
import 'media_player_screen.dart';
import '../widgets/chat_backgrounds.dart';
import '../widgets/glass.dart';
import '../widgets/linked_text.dart';
import '../widgets/status_dot.dart';
import '../widgets/window_controls.dart';

/// Live, end-to-end encrypted chat inside one room.
class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.roomId,
    required this.roomName,
    this.focusMessageId,
    this.password,
  });

  final String roomId;
  final String roomName;

  /// Password of a protected room, when the user typed it before opening. It is
  /// kept in memory for this screen only; the room asks again when it is null
  /// and the host wants one.
  final String? password;

  /// Message to scroll to once the room is open (from search or a notification).
  final String? focusMessageId;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

/// Distance from the bottom (in logical pixels) still counted as "at the end".
const double _nearEnd = 160;

/// Text preview is capped so a large text file cannot freeze the dialog.
const int _previewChars = 20000;

class _ChatScreenState extends State<ChatScreen> {
  late final RoomController _room;
  late final GameLobbyController _lobbies;
  late final StreamSubscription<RoomEvent> _eventSub;
  final TextEditingController _input = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _scroll = ScrollController();
  final Map<String, GlobalKey> _itemKeys = {};
  ReplyRef? _replyTo;
  bool _popped = false;
  bool _showJump = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _inputFocus.addListener(_onInputFocus);
    final app = AppScope.read(context);
    _room = RoomController(
      ws: app.ws,
      crypto: app.crypto,
      store: app.store,
      roomId: widget.roomId,
      saveFilesLocally: () => app.saveFilesLocally,
      avatarId: app.avatarId,
      password: widget.password,
      outbox: app.outbox,
    );
    _lobbies = GameLobbyController(ws: app.ws, roomId: widget.roomId)..app = app;
    _room.onRead = (at) => app.markRoomRead(widget.roomId, at);
    _room.onMessageFromOther = _onForeignMessage;
    _room.addListener(_onRoomChanged);
    _eventSub = _room.events.listen(_onEvent);
    _scroll.addListener(_onScroll);
    if (widget.focusMessageId != null) {
      // The history loads after the join, so look for the message a few times.
      _focusTimer = Timer.periodic(const Duration(milliseconds: 400), (timer) {
        if (!mounted) {
          timer.cancel();
          return;
        }
        if (_room.messages.any((m) => m.id == widget.focusMessageId)) {
          timer.cancel();
          _jumpTo(widget.focusMessageId!);
        }
      });
    }
  }

  Timer? _focusTimer;
  DateTime _lastTypingSent = DateTime.fromMillisecondsSinceEpoch(0);

  /// The first message that arrived after this device last read the room. A
  /// divider sits above it for this session, so the user sees where they left.
  String? _unreadAnchor;
  bool _unreadAnchorDone = false;

  /// A message from another device: badge, notification, and read state when the
  /// user is looking at the room.
  void _onForeignMessage(ChatItem item) {
    if (!mounted) return;
    final app = AppScope.read(context);
    final roomName = _room.name.isEmpty ? widget.roomName : _room.name;
    app.onMessageFromOther(
      roomId: widget.roomId,
      roomName: roomName,
      senderName: item.senderName.isEmpty ? S.t('someoneTyping') : item.senderName,
      text: item.text,
      mentioned: _room.mentionsMe(item),
      roomVisible: true,
    );
    if (_nearBottom) _room.markRead();
  }

  @override
  void dispose() {
    _focusTimer?.cancel();
    _room.removeListener(_onRoomChanged);
    _eventSub.cancel();
    // Leaving the screen leaves the room and drops the room key from memory.
    _room.leave();
    _room.dispose();
    _lobbies.dispose();
    _inputFocus.removeListener(_onInputFocus);
    _inputFocus.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool get _nearBottom => !_scroll.hasClients || _scroll.position.extentAfter < _nearEnd;

  void _onScroll() {
    final away = !_nearBottom;
    if (away != _showJump && mounted) setState(() => _showJump = away);
    // Seeing the newest message means the room is read up to there.
    if (!away && _room.joined) _room.markRead();
  }

  void _onRoomChanged() {
    if (!mounted) return;
    final wasNear = _nearBottom;
    setState(() {});
    if (wasNear) _scrollToEnd();
    // Where the unread messages start, worked out once (markRead moves the
    // position, so this has to be captured before the room is read).
    if (!_unreadAnchorDone && _room.joined && _room.messages.isNotEmpty) {
      _unreadAnchorDone = true;
      final lastRead = _room.lastReadAt;
      if (lastRead > 0) {
        for (final item in _room.messages) {
          if (item.referenceTime > lastRead) {
            _unreadAnchor = item.id;
            break;
          }
        }
      }
    }
    // Opening a room reads it: the badge clears and the position is saved.
    if (_room.joined && wasNear) _room.markRead();
    if (_room.roomMissing && !_restorePrompted) {
      _restorePrompted = true;
      _askRestore();
    }
    // The host wants a password (or the one we had was wrong).
    if (_room.needsPassword && !_passwordPrompting) _askPassword();
  }

  bool _passwordPrompting = false;

  /// Asks for the room password. Only the salted hash stays on the host; the
  /// text lives in memory for this session. Cancelling leaves the room.
  Future<void> _askPassword() async {
    _passwordPrompting = true;
    final password = await showPasswordDialog(
      context,
      title: S.t('roomPassword'),
      hint: S.t('roomPasswordRequired'),
      initialError: _room.passwordError,
      confirmLabel: S.t('join'),
    );
    _passwordPrompting = false;
    if (!mounted) return;
    if (password == null) {
      _pop();
      return;
    }
    _room.submitPassword(password);
  }

  bool _restorePrompted = false;

  /// The host does not know this room (restart, or it was never recreated).
  /// Offers to recreate it with the same id and the key already on this device.
  Future<void> _askRestore() async {
    final roomName = _room.name.isEmpty ? widget.roomName : _room.name;
    final choice = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        content: Text(S.t('roomMissingRestore', {'name': roomName})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'delete'), child: Text(S.t('deleteFromDevice'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'restore'), child: Text(S.t('restoreRoom'))),
        ],
      ),
    );
    if (!mounted) return;
    if (choice == 'restore') {
      final result = await _room.restore(roomName);
      switch (result) {
        case RestoreResult.restored:
        case RestoreResult.joinExisting:
          _snack(S.t('roomRestored'));
        case RestoreResult.deleted:
          // The host deleted this chat on purpose: do not offer it again.
          _room.deleteFromDevice();
          _snack(S.t('roomDeletedByHost'));
          _pop();
        case RestoreResult.failed:
          _snack(S.t('restoreFailed'));
          _restorePrompted = false;
      }
      return;
    }
    if (choice == 'delete') {
      _room.deleteFromDevice();
      _pop();
    }
  }

  Future<void> _confirmDeleteLocal() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(S.t('deleteFromDeviceConfirm')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(S.t('deleteFromDevice'))),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    _room.deleteFromDevice();
    _pop();
  }

  void _onEvent(RoomEvent event) {
    if (!mounted) return;
    if (event.historyPrompt) {
      _askHistory();
      return;
    }
    _snack(event.message);
    if (event.roomClosed) _pop();
  }

  /// Shown when this device is missing older messages the host still holds.
  Future<void> _askHistory() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(S.t('historyPromptBody')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.t('historyNo'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(S.t('historyYes'))),
        ],
      ),
    );
    if (!mounted || yes != true) return;
    if (!_room.requestHistory()) _snack(S.t('historyUnavailable'));
  }

  Future<void> _confirmClearHistory() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(S.t('clearLocalHistoryConfirm')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(S.t('clearLocalHistory'))),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    await _room.clearLocalHistory();
    _snack(S.t('historyCleared'));
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  void _pop() {
    if (_popped) return;
    _popped = true;
    // Close any dialog open above this screen first, then this route.
    // Navigator.pop ignores PopScope, which blocks the system back gesture.
    final nav = Navigator.of(context);
    final route = ModalRoute.of(context);
    if (route != null) nav.popUntil((r) => r == route);
    nav.pop();
  }

  /// Back gesture or button. An owner gets a choice: delete the room or keep it open.
  Future<void> _onBackPressed() async {
    if (!_room.canManage) {
      _pop();
      return;
    }
    final choice = await showDialog<_LeaveChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.t('leaveRoomTitle')),
        content: Text(S.t('leaveRoomBody')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('cancel'))),
          TextButton(
            onPressed: () => Navigator.pop(ctx, _LeaveChoice.keep),
            child: Text(S.t('leaveKeep')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, _LeaveChoice.delete),
            child: Text(S.t('deleteAndLeave')),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == _LeaveChoice.delete && !_room.deleteRoom()) {
      _snack(S.t('notConnected'));
      return;
    }
    _pop();
  }

  /// Full room menu, opened by tapping the header. Role-based items.
  Future<void> _showRoomSheet() async {
    final p = AppScope.read(context).palette;
    final action = await showModalBottomSheet<RoomMenuAction>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final item in roomSheetItems(canManage: _room.canManage))
              ListTile(
                leading: Icon(item.icon, color: item.danger ? p.danger : p.textMuted),
                title: Text(
                  S.t(item.label),
                  style: TextStyle(color: item.danger ? p.danger : null),
                ),
                onTap: () => Navigator.pop(ctx, item.action),
              ),
            ListTile(
              leading: Icon(Icons.link_off, color: p.textMuted),
              title: Text(S.t('deleteFromDevice')),
              onTap: () => Navigator.pop(ctx, RoomMenuAction.deleteFromDevice),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case RoomMenuAction.members:
        _showMembers();
      case RoomMenuAction.rename:
        _renameRoom();
      case RoomMenuAction.logo:
        _pickLogo();
      case RoomMenuAction.deletedMode:
        _pickDeletedMode();
      case RoomMenuAction.roomPassword:
        _editRoomPassword();
      case RoomMenuAction.encryption:
        _editEncryption();
      case RoomMenuAction.deleteRoom:
        _confirmDelete();
      case RoomMenuAction.search:
        _searchInRoom();
      case RoomMenuAction.roomInfo:
        _showRoomInfo();
      case RoomMenuAction.requestHistory:
        if (!_room.requestHistory()) _snack(S.t('historyUnavailable'));
      case RoomMenuAction.clearHistory:
        _confirmClearHistory();
      case RoomMenuAction.deleteFromDevice:
        _confirmDeleteLocal();
      default:
        break;
    }
  }

  /// The waiting messages: retry them all, or drop one. They are saved encrypted
  /// on this device and leave by themselves once the host is back.
  void _showQueued() {
    final p = AppScope.read(context).palette;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListenableBuilder(
          listenable: _room,
          builder: (inner, _) {
            final queued = _room.queued;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        S.t('queuedTitle'),
                        style: TextStyle(color: p.text, fontSize: 15, fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        S.t('queuedHint'),
                        style: TextStyle(color: p.textMuted, fontSize: 11.5),
                      ),
                      if (queued.isNotEmpty)
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: TextButton(
                            onPressed: () => _room.retryQueued(),
                            child: Text(S.t('queuedRetry')),
                          ),
                        ),
                    ],
                  ),
                ),
                if (queued.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(S.t('queuedEmpty'), style: TextStyle(color: p.textMuted)),
                  )
                else
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final item in queued)
                          ListTile(
                            dense: true,
                            leading: Icon(Icons.cloud_off, color: p.textMuted, size: 18),
                            title: Text(
                              item.text ?? S.t('cannotDecrypt'),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: IconButton(
                              tooltip: S.t('queuedDelete'),
                              icon: Icon(Icons.delete_outline, color: p.danger, size: 18),
                              onPressed: () => _room.deleteQueued(item.id),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// The pinned messages of this room, newest first. Tapping one jumps to it.
  void _showPinned() {
    final p = AppScope.read(context).palette;
    final pinned = _room.messages.where((m) => _room.pinned.contains(m.id)).toList().reversed.toList();
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: pinned.isEmpty
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  S.t('pinnedEmpty'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: p.textMuted),
                ),
              )
            : ListView(
                shrinkWrap: true,
                children: [
                  for (final item in pinned)
                    ListTile(
                      leading: Icon(Icons.push_pin_outlined, color: p.accent),
                      title: Text(
                        item.text ?? S.t('cannotDecrypt'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        item.senderName.isEmpty ? S.t('lobbyYou') : item.senderName,
                        style: TextStyle(color: p.textMuted, fontSize: 11.5),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        _jumpTo(item.id);
                      },
                    ),
                ],
              ),
      ),
    );
  }

  /// Games and lobbies of this room (no game ships yet, so this is the empty
  /// state plus the active lobbies).
  void _showGames() {
    if (!_room.joined) return;
    _lobbies.requestList();
    showGamesSheet(
      context,
      app: AppScope.read(context),
      controller: _lobbies,
      roomName: _room.name.isEmpty ? widget.roomName : _room.name,
      roomId: widget.roomId,
    );
  }

  /// Owner only: set, change or remove the room password.
  Future<void> _editRoomPassword() async {
    if (!_room.canManage) return;
    if (_room.hasPassword) {
      final remove = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.t('clearRoomPassword')),
          content: Text(S.t('clearRoomPasswordConfirm')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('cancel'))),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.t('clearRoomPassword')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.t('changeRoomPassword')),
            ),
          ],
        ),
      );
      if (remove == null || !mounted) return;
      if (remove) {
        if (!_room.clearRoomPassword()) _snack(S.t('notConnected'));
        return;
      }
    }
    if (!mounted) return;
    final password = await showPasswordDialog(
      context,
      title: S.t('changeRoomPassword'),
      hint: S.t('roomPasswordHint'),
      confirmLabel: S.t('save'),
      minLength: 4,
    );
    if (password == null || !mounted) return;
    if (!_room.setRoomPassword(password)) _snack(S.t('notConnected'));
  }

  /// Owner only: turn end-to-end encryption for this room on or off. Turning it
  /// off is a deliberate, explained choice: the host can then read new messages.
  Future<void> _editEncryption() async {
    if (!_room.canManage) return;
    if (_room.encryptionEnabled) {
      final off = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.t('roomEncryption')),
          content: Text(S.t('roomEncryptionWarning')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('cancel'))),
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.t('roomEncryptionKeepOn')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.t('roomEncryptionTurnOff')),
            ),
          ],
        ),
      );
      if (off != true || !mounted) return;
      if (!_room.setEncryption(false)) _snack(S.t('notConnected'));
      return;
    }
    if (!_room.setEncryption(true)) _snack(S.t('notConnected'));
  }

  /// Owner only: choose the room logo. The host checks the owner token.
  Future<void> _pickLogo() async {
    if (!_room.canManage) return;
    final palette = AppScope.read(context).palette;
    final picked = await pickRoomIcon(context, current: _room.roomIcon, palette: palette);
    if (!mounted || picked == null || picked == _room.roomIcon) return;
    if (!_room.setRoomIcon(picked)) _snack(S.t('notConnected'));
  }

  void _showRoomInfo() {
    final p = AppScope.read(context).palette;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.t('menuRoomInfo')),
        content: ListenableBuilder(
          listenable: _room,
          builder: (_, child) => roomInfoBody(room: _room, palette: p, keyText: _keyText()),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('close')))],
      ),
    );
  }

  void _showMembers() {
    showDialog<void>(
      context: context,
      builder: (dialogCtx) => ListenableBuilder(
        listenable: _room,
        builder: (innerCtx, _) {
          final p = AppScope.read(context).palette;
          final list = _room.members.values.toList();
          return AlertDialog(
            title: Text(S.t('membersTitle')),
            content: SizedBox(
              width: 360,
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final m in list)
                    ListTile(
                      dense: true,
                      leading: isValidAvatarId(m.avatarId)
                          ? IdentityAvatar(
                              avatarId: m.avatarId,
                              colorIndex: m.colorIndex,
                              size: 34,
                              name: m.name,
                            )
                          : Icon(
                              m.isOwner ? Icons.workspace_premium_outlined : Icons.person_outline,
                              color: m.isOwner ? p.accent : p.textMuted,
                            ),
                      title: Row(
                        children: [
                          Flexible(
                            child: Text(
                              m.name.isEmpty ? '…' : m.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (m.isGuest) ...[
                            const SizedBox(width: 6),
                            Tooltip(
                              message: S.t('guestBadge'),
                              child: Icon(Icons.public, size: 13, color: p.textMuted),
                            ),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        [
                          m.isOwner ? S.t('ownerBadge') : S.t('memberOnline'),
                          if (m.userCode != null) m.userCode!,
                        ].join(' · '),
                        style: TextStyle(color: m.isOwner ? p.accent : p.textMuted, fontSize: 12),
                      ),
                      trailing: _room.canManage && !m.isOwner && m.clientId != _room.selfId
                          ? IconButton(
                              tooltip: S.t('kickMember'),
                              icon: const Icon(Icons.person_remove_outlined),
                              onPressed: () => _confirmKick(innerCtx, m),
                            )
                          : null,
                    ),
                ],
              ),
            ),
            actions: [
              if (_room.canManage)
                TextButton(
                  onPressed: () {
                    Navigator.pop(innerCtx);
                    _renameRoom();
                  },
                  child: Text(S.t('renameRoom')),
                ),
              if (_room.canManage)
                TextButton(
                  onPressed: () {
                    Navigator.pop(innerCtx);
                    _confirmDelete();
                  },
                  child: Text(S.t('deleteRoom')),
                ),
              TextButton(onPressed: () => Navigator.pop(innerCtx), child: Text(S.t('close'))),
            ],
          );
        },
      ),
    );
  }

  static String _deletedModeLabel(String mode) =>
      mode == 'hide' ? S.t('deletedRemove') : S.t('deletedPlaceholder');

  /// Owner only: how deleted messages look for everyone in this room.
  Future<void> _pickDeletedMode() async {
    final current = _room.deletedMessageMode;
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(S.t('deletedModeTitle')),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: Text(S.t('deletedModeHint')),
          ),
          for (final mode in const ['placeholder', 'hide'])
            SimpleDialogOption(
              onPressed: () => Navigator.of(ctx).pop(mode),
              child: Row(
                children: [
                  Icon(
                    mode == current ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                    size: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: Text(_deletedModeLabel(mode))),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked == null || picked == current) return;
    if (!_room.setDeletedMessageMode(picked)) _snack(S.t('notConnected'));
  }

  Future<void> _renameRoom() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NamePromptDialog(
        title: S.t('renameRoom'),
        initial: _room.name.isEmpty ? widget.roomName : _room.name,
        label: S.t('newRoomName'),
      ),
    );
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty) return;
    if (!_room.renameRoom(trimmed)) _snack(S.t('notConnected'));
  }

  Future<void> _confirmKick(BuildContext ctx, RoomMember member) async {
    final ok = await showDialog<bool>(
      context: ctx,
      builder: (c) => AlertDialog(
        content: Text(S.t('kickConfirm')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(S.t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(S.t('kickMember'))),
        ],
      ),
    );
    if (ok == true && !_room.kickMember(member.clientId)) _snack(S.t('notConnected'));
  }

  Future<void> _confirmDelete() async {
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
    if (ok != true || !mounted) return;
    if (!_room.deleteRoom()) {
      _snack(S.t('notConnected'));
      return;
    }
    _pop();
  }

  /// When the message field gets focus the keyboard opens and shrinks the list.
  /// Keep the newest message in view once the keyboard has finished animating.
  void _onInputFocus() {
    if (!_inputFocus.hasFocus) return;
    Future.delayed(const Duration(milliseconds: 350), () {
      if (mounted && _inputFocus.hasFocus) _scrollToEnd();
    });
  }

  void _scrollToEnd({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final target = _scroll.position.maxScrollExtent;
      if (animate) {
        _scroll.animateTo(target, duration: const Duration(milliseconds: 220), curve: Curves.easeOut);
      } else {
        _scroll.jumpTo(target);
      }
    });
  }

  void _send() {
    final text = _input.text.trim();
    if (text.isEmpty || !_room.canSend) return;
    final reply = _replyTo;
    _input.clear();
    setState(() => _replyTo = null);
    _room.send(text, replyTo: reply);
    _scrollToEnd();
  }

  Future<void> _pickFile() async {
    if (_busy || !_room.canSend) return;
    final result = await FilePicker.platform.pickFiles(withData: true, type: FileType.any);
    if (result == null || result.files.isEmpty || !mounted) return;
    final picked = result.files.single;
    // Check the size before reading the file into memory.
    if (picked.size > kMaxFileBytes) {
      _snack(S.t('fileTooLarge'));
      return;
    }
    final Uint8List? bytes = picked.bytes;
    if (bytes == null) {
      _snack(S.t('fileReadFailed'));
      return;
    }
    if (bytes.length > kMaxFileBytes) {
      _snack(S.t('fileTooLarge'));
      return;
    }
    // Warn before sending: show the name and size, optional caption, and confirm.
    final captionController = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(S.t('confirmSendFileTitle')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(S.t('confirmSendFileBody', {
              'name': _safeName(picked.name),
              'size': formatFileSize(bytes.length),
            })),
            const SizedBox(height: 12),
            TextField(
              controller: captionController,
              maxLength: kMaxCaptionChars,
              minLines: 1,
              maxLines: 3,
              decoration: InputDecoration(labelText: S.t('captionHint')),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(S.t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(S.t('confirmSend'))),
        ],
      ),
    );
    final caption = captionController.text;
    captionController.dispose();
    if (ok != true || !mounted) return;
    final reply = _replyTo;
    setState(() {
      _busy = true;
      _replyTo = null;
    });
    final error = await _room.sendFile(
      _safeName(picked.name),
      bytes,
      mimeForName(picked.name),
      replyTo: reply,
      caption: caption,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (error != null) _snack(error);
    _scrollToEnd();
  }

  /// Sends files dropped on the window (desktop). Each file is read into memory
  /// first: the drop only provides a path, and the bytes are what gets encrypted.
  Future<void> _sendDroppedFiles(List<String> paths) async {
    if (paths.isEmpty) return;
    if (!_room.canSend) {
      _snack(S.t('notConnected'));
      return;
    }
    setState(() => _busy = true);
    try {
      for (final path in paths) {
        final name = _safeName(p.basename(path));
        Uint8List bytes;
        try {
          bytes = await File(path).readAsBytes();
        } catch (_) {
          _snack(S.t('fileMissingLocally'));
          continue;
        }
        final error = await _room.sendFile(name, bytes, mimeForName(name));
        if (error != null) _snack(error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      _scrollToEnd();
    }
  }

  static String _safeName(String name) {
    final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    final short = String.fromCharCodes(cleaned.runes.take(120));
    return short.isEmpty ? 'file' : short;
  }

  bool get _isDesktop =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.macOS;

  /// Desktop: Enter sends, Shift+Enter adds a new line. Mobile uses the send button.
  KeyEventResult _onInputKey(FocusNode node, KeyEvent event) {
    if (_isDesktop &&
        event is KeyDownEvent &&
        (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
        !HardwareKeyboard.instance.isShiftPressed) {
      _send();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _snippetOf(ChatItem item) {
    final file = item.file;
    final raw = file != null ? '📎 ${file.name}' : (item.text ?? '');
    return String.fromCharCodes(raw.runes.take(100));
  }

  void _startReply(ChatItem item) {
    setState(() {
      _replyTo = ReplyRef(
        id: item.id,
        senderName: _room.isMine(item) ? S.t('you') : item.senderName,
        snippet: _snippetOf(item),
      );
    });
  }

  void _jumpTo(String id) {
    final target = _itemKeys[id]?.currentContext;
    if (target == null) {
      _snack(S.t('quotedMissing'));
      return;
    }
    Scrollable.ensureVisible(target, duration: const Duration(milliseconds: 260), alignment: 0.5);
  }

  // ------------------------------------------------------------ menu

  /// Small popup next to the pointer (right-click on desktop, long-press on mobile).
  Future<void> _showMenu(ChatItem item, Offset position) async {
    final p = AppScope.read(context).palette;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    // Removed messages have nothing left to act on.
    if (item.state == ItemState.deleted) return;
    final file = item.file;
    final canCopy = item.text != null;
    final canPreview = file != null && (_isImage(file) || _isText(file));
    // Deletion rights follow the session id, exactly as the host checks them. A
    // user code is public (anyone can show it), so it never grants rights.
    final mine = _room.isMine(item);
    final canDeleteAll = mine || _room.canManage;

    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(position & const Size(1, 1), Offset.zero & overlay.size),
      color: p.card,
      elevation: p.dark ? 0 : 10,
      shadowColor: p.glow,
      constraints: const BoxConstraints(minWidth: 210, maxWidth: 240),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: p.accent.withValues(alpha: p.dark ? 0.7 : 0.2)),
      ),
      items: [
        // Replies and forwards travel inside the envelope, so a room without
        // end-to-end encryption does not offer them.
        if (_room.encryptionEnabled) _menuItem('reply', Icons.reply, S.t('reply'), p),
        if (canCopy) _menuItem('copy', Icons.copy_rounded, S.t('copyText'), p),
        _menuItem('react', Icons.sentiment_satisfied_outlined, S.t('react'), p),
        if (canCopy) _menuItem('edit', Icons.edit_note, S.t('editMessage'), p),
        if (canCopy && _room.encryptionEnabled)
          _menuItem('forward', Icons.forward_rounded, S.t('forward'), p),
        _menuItem('pin', Icons.push_pin_outlined, S.t('pinMessage'), p),
        if (canPreview) _menuItem('preview', Icons.visibility_outlined, S.t('previewFile'), p),
        if (file != null) _menuItem('save', Icons.download_rounded, S.t('saveFile'), p),
        if (file != null) _menuItem('copyName', Icons.badge_outlined, S.t('copyFileName'), p),
        _menuItem('details', Icons.info_outline, S.t('details'), p),
        _menuItem('hide', Icons.visibility_off_outlined, S.t('hideHere'), p),
        _menuItem('deleteMe', Icons.delete_outline, S.t('deleteForMe'), p),
        if (canDeleteAll) _menuItem('deleteAll', Icons.delete_forever_outlined, S.t('deleteForEveryone'), p),
      ],
    );
    if (!mounted || choice == null) return;

    switch (choice) {
      case 'deleteMe':
        _room.deleteForMe(item);
      case 'deleteAll':
        await _confirmDeleteForEveryone(item);
      case 'reply':
        _startReply(item);
      case 'copy':
        await Clipboard.setData(ClipboardData(text: item.text!));
        _snack(S.t('copied'));
      case 'react':
        _toggleReaction(item);
      case 'edit':
        _editMessage(item);
      case 'forward':
        _forwardMessage(item);
      case 'pin':
        _togglePin(item);
      case 'preview':
        await _preview(file!);
      case 'save':
        await _saveFile(file!);
      case 'copyName':
        await Clipboard.setData(ClipboardData(text: file!.name));
        _snack(S.t('copied'));
      case 'details':
        _showDetails(item);
      case 'hide':
        setState(() => item.hiddenHere = true);
    }
  }

  /// Opens a small reaction picker and toggles the chosen glyph on the message.
  Future<void> _toggleReaction(ChatItem item) async {
    const glyphs = ['👍', '❤️', '😂', '😮', '😢', '😡'];
    final palette = AppScope.read(context).palette;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        child: Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
          for (final g in glyphs)
            GestureDetector(
              onTap: () => Navigator.pop(ctx, g),
              child: Container(
                width: 52,
                height: 52,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: palette.card,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: palette.border),
                ),
                child: Text(g, style: const TextStyle(fontSize: 26)),
              ),
            ),
        ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (!_room.toggleReaction(item, choice)) _snack(S.t('notConnected'));
  }

  /// Re-encrypts the message text with fresh text from a small editor sheet.
  Future<void> _editMessage(ChatItem item) async {
    final controller = TextEditingController(text: item.text ?? '');
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                maxLines: 6,
                minLines: 2,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => Navigator.pop(ctx, true),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(S.t('cancel')),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(S.t('save')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    controller.dispose();
    if (!mounted || ok != true) return;
    final text = controller.text.trim();
    if (text.isEmpty) return;
    if (!await _room.editMessage(item, text)) _snack(S.t('notConnected'));
  }

  /// Forward this message into the current room as a fresh message.
  Future<void> _forwardMessage(ChatItem item) async {
    if (!await _room.forwardMessage(item)) _snack(S.t('notConnected'));
  }

  /// Pins or unpins the message (only its sender or the room owner).
  Future<void> _togglePin(ChatItem item) async {
    final isPinned = _room.pinned.contains(item.id);
    if (!_room.setPin(item, !isPinned)) _snack(S.t('notConnected'));
  }

  Future<void> _confirmDeleteForEveryone(ChatItem item) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(S.t('deleteForEveryoneConfirm')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(S.t('deleteForEveryone'))),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    if (!_room.deleteForEveryone(item)) _snack(S.t('notConnected'));
  }

  PopupMenuItem<String> _menuItem(String value, IconData icon, String label, Palette p) {
    return PopupMenuItem<String>(
      value: value,
      height: 42,
      child: Row(
        children: [
          Icon(icon, size: 18, color: p.accent),
          const SizedBox(width: 12),
          Expanded(child: Text(label, style: TextStyle(color: p.text, fontSize: 14))),
        ],
      ),
    );
  }

  /// Drops the reply preview (Escape).
  void _clearReply() {
    if (_replyTo != null && mounted) setState(() => _replyTo = null);
  }

  /// Search inside this room's messages (already decrypted in memory) and jump
  /// to a hit. Nothing is read from disk and nothing is written.
  Future<void> _searchInRoom() async {
    final app = AppScope.read(context);
    final roomName = _room.name.isEmpty ? widget.roomName : _room.name;
    final id = await showDialog<String>(
      context: context,
      builder: (ctx) => _RoomSearchDialog(
        palette: app.palette,
        roomId: widget.roomId,
        roomName: roomName,
        items: _room.messages,
        selfCode: app.userCode,
        selfId: app.ws.clientId,
      ),
    );
    if (id != null && mounted) _jumpTo(id);
  }

  void _showDetails(ChatItem item) {
    final p = AppScope.read(context).palette;
    final file = item.file;
    final t = item.localTime;
    final stamp = localDigits(
      '${t.year}/${t.month.toString().padLeft(2, '0')}/${t.day.toString().padLeft(2, '0')} '
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}',
    );
    final rows = <(String, String)>[
      (S.t('detailSender'), item.senderName.isEmpty ? S.t('you') : item.senderName),
      (S.t('detailTime'), stamp),
      if (file != null) (S.t('detailSize'), _formatSize(file.size)),
      if (file != null) (S.t('detailType'), file.mime),
      (S.t('detailEncryption'), S.t('encryptionValue')),
    ];
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.solidCard,
        title: Text(S.t('details')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (label, value) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text.rich(TextSpan(children: [
                  TextSpan(text: '$label: ', style: TextStyle(color: p.textMuted)),
                  TextSpan(text: value, style: TextStyle(color: p.text)),
                ])),
              ),
          ],
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('close')))],
      ),
    );
  }

  // ------------------------------------------------------------ files

  static bool _isImage(FileRef f) => f.mime.startsWith('image/') || kImageExtensions.contains(f.extension);

  static bool _isAudio(FileRef f) => f.mime.startsWith('audio/') || kAudioExtensions.contains(f.extension);

  static bool _isVideo(FileRef f) => f.mime.startsWith('video/') || kVideoExtensions.contains(f.extension);

  static bool _isText(FileRef f) => f.mime.startsWith('text/') || kTextExtensions.contains(f.extension);

  Future<void> _saveFile(FileRef file) async {
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: S.t('saveFile'),
        fileName: file.name,
        bytes: file.bytes,
      );
      if (path == null) return; // The user cancelled the dialog.
      if (_isDesktop) {
        // Windows, Linux and macOS: the picker only returns the chosen path. Write
        // the bytes here so the file is really there, then report success.
        await File(path).writeAsBytes(file.bytes, flush: true);
      }
      _snack(S.t('fileSaved'));
    } catch (_) {
      _snack(S.t('fileSaveFailed'));
    }
  }

  Future<void> _preview(FileRef file) async {
    if (_isImage(file)) {
      _openLightbox(file);
      return;
    }
    final p = AppScope.read(context).palette;
    final text = _isText(file) ? _decodeText(file.bytes) : null;
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: p.solidCard,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640, maxHeight: 520),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(file.name, style: TextStyle(color: p.accent, fontWeight: FontWeight.bold)),
                const SizedBox(height: 10),
                Flexible(
                  child: text == null
                      ? Text(S.t('previewUnavailable'), style: TextStyle(color: p.textMuted))
                      : SingleChildScrollView(
                          child: SelectableText(text, style: TextStyle(color: p.text, fontSize: 13)),
                        ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('close'))),
                    FilledButton(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _saveFile(file);
                      },
                      child: Text(S.t('saveFile')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _decodeText(Uint8List bytes) {
    final text = utf8.decode(bytes, allowMalformed: true);
    return text.length > _previewChars ? '${text.substring(0, _previewChars)}\n…' : text;
  }

  /// The in-app media viewer: every image of this room, swipeable, pinch to
  /// zoom, with the name, the position in the set and a save button. Everything
  /// is drawn from the decrypted bytes in memory; nothing is written to disk
  /// unless the user taps save.
  void _openLightbox(FileRef file) {
    final images = <FileRef>[
      for (final item in _room.messages)
        if (item.file != null && _isImage(item.file!)) item.file!,
    ];
    var start = images.indexWhere((f) => f.name == file.name && f.size == file.size);
    if (start < 0) {
      images.insert(0, file);
      start = 0;
    }
    final p = AppScope.read(context).palette;
    showDialog<void>(
      context: context,
      barrierColor: p.scrim,
      builder: (ctx) => _MediaViewer(
        files: images,
        start: start,
        palette: p,
        onSave: _saveFile,
      ),
    );
  }

  void _openFileFromBubble(FileRef file) {
    if (_isImage(file)) {
      _openLightbox(file);
    } else if (_isAudio(file) || _isVideo(file)) {
      _playMedia(file);
    } else {
      _preview(file);
    }
  }

  /// Audio and video play inside the app: the decrypted bytes go to the temp
  /// cache for as long as the player is open, then they are deleted.
  Future<void> _playMedia(FileRef file) async {
    try {
      final dir = await getTemporaryDirectory();
      final safeName = file.name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final path = p.join(
        dir.path,
        'play_${DateTime.now().millisecondsSinceEpoch}_$safeName',
      );
      await File(path).writeAsBytes(file.bytes, flush: true);
      if (!mounted) {
        await File(path).delete();
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => MediaPlayerScreen(
            path: path,
            title: file.name,
            isVideo: _isVideo(file),
          ),
        ),
      );
    } catch (_) {
      _snack(S.t('mediaFailed'));
    }
  }

  static String _formatSize(int bytes) => formatFileSize(bytes);

  /// The chat itself (list, jump button and composer), split out so the desktop
  /// drop target can wrap it without changing the layout.
  Widget _bodyColumn(Palette p, List<Object> rows, AppController app) {
    return Column(
      children: [
            if (_room.joined && !_room.encryptionEnabled)
              Container(
                width: double.infinity,
                color: p.danger.withValues(alpha: 0.12),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  children: [
                    Icon(Icons.lock_open, size: 14, color: p.danger),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        S.t('roomEncryptionOffNotice'),
                        style: TextStyle(fontSize: 11.5, color: p.danger),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: _room.joinState == JoinState.failed
                  ? _JoinFailed(
                      message: _room.joinError ?? S.t('joinFailed'),
                      onRetry: _room.retryJoin,
                      palette: p,
                    )
                  : _room.joinState == JoinState.joining
                      ? Center(child: Text(S.t('joiningRoom'), style: TextStyle(color: p.textMuted)))
                      : rows.isEmpty
                          ? Center(child: Text(S.t('noMessages'), style: TextStyle(color: p.textMuted)))
                          : ListView.builder(
                              controller: _scroll,
                              padding: EdgeInsets.fromLTRB(
                                12,
                                12,
                                12,
                                12 + MediaQuery.viewInsetsOf(context).bottom,
                              ),
                              itemCount: rows.length,
                              itemBuilder: (context, i) {
                                final row = rows[i];
                                if (row is DateTime) {
                                  return _DateChip(label: _dayLabel(row), palette: p);
                                }
                                final item = row as ChatItem;
                                final key = _itemKeys.putIfAbsent(item.id, () => GlobalKey());
                                final bubble = KeyedSubtree(
                                  key: key,
                                  child: _EnteringBubble(
                                    index: i,
                                    child: _Bubble(
                                      item: item,
                                      mine: _room.isMine(item),
                                      filesSaved: _room.saveFilesLocally(),
                                      palette: p,
                                      onMenu: (pos) => _showMenu(item, pos),
                                      onQuoteTap: _jumpTo,
                                      onOpenFile: _openFileFromBubble,
                                      onRetryKey: () {
                                        if (!_room.requestKeyAgain()) _snack(S.t('keyNoOneOnline'));
                                      },
                                      onCancelTransfer: () => _room.cancelFile(item),
                                      mentionNames: _mentionNames(),
                                      showTicks: p.showTicks && app.deliveryTicks,
                                    ),
                                  ),
                                );
                                if (item.id != _unreadAnchor) return bubble;
                                return Column(
                                  key: ValueKey<String>('unread-${item.id}'),
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.symmetric(vertical: 8),
                                      child: Row(
                                        children: [
                                          Expanded(child: Divider(color: p.accent.withValues(alpha: 0.45))),
                                          Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 8),
                                            child: Text(
                                              S.t('newMessages'),
                                              style: TextStyle(
                                                color: p.accent,
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                          Expanded(child: Divider(color: p.accent.withValues(alpha: 0.45))),
                                        ],
                                      ),
                                    ),
                                    bubble,
                                  ],
                                );
                              },
                            ),
            ),
            _Composer(
              busy: _busy,
              replyTo: _replyTo,
              input: _input,
              focus: _inputFocus,
              onKey: _onInputKey,
              onSend: _send,
              onPickFile: _pickFile,
              canSend: _room.canSend,
              canAttach: _room.encryptionEnabled,
              joined: _room.joined,
              palette: p,
              typingName: _room.typingName,
              queuedCount: _room.queuedCount,
              onQueuedTap: _showQueued,
              onCloseReply: () => setState(() => _replyTo = null),
              onTyping: _notifyTyping,
            ),
          ],
    );
  }

  // ------------------------------------------------------------ build helpers

  /// Tells the room that this device is typing, at most every few seconds.
  void _notifyTyping() {
    if (!_room.canSend) return;
    final now = DateTime.now();
    if (now.difference(_lastTypingSent) < const Duration(seconds: 3)) return;
    _lastTypingSent = now;
    _room.notifyTyping();
  }

  /// Display names of the members of this room, for `@mention` highlighting.
  Set<String> _mentionNames() => {
        for (final member in _room.members.values)
          if (member.name.trim().isNotEmpty) member.name.trim(),
      };


  Color _keyColor(Palette p) {
    if (_room.joined && !_room.encryptionEnabled) return p.danger;
    return switch (_room.keyState) {
      KeyState.exchanging => p.accentSoft,
      KeyState.ready => p.accent,
      KeyState.failed => p.danger,
    };
  }

  String _keyText() {
    if (!_room.joined) {
      return _room.joinState == JoinState.failed ? S.t('joinFailed') : S.t('joiningRoom');
    }
    if (!_room.encryptionEnabled) return S.t('roomEncryptionOff');
    return switch (_room.keyState) {
      KeyState.exchanging => S.t('keyExchanging'),
      KeyState.ready => S.t('keyReady'),
      KeyState.failed => S.t('keyFailed'),
    };
  }

  /// Date separators, plus the visible messages in order.
  List<Object> _rows() {
    final rows = <Object>[];
    String? lastDay;
    final removeDeleted = _room.deletedMessageMode == 'hide';
    for (final item in _room.messages) {
      if (item.hiddenHere) continue;
      if (removeDeleted && item.state == ItemState.deleted) continue;
      final t = item.localTime;
      final day = '${t.year}-${t.month}-${t.day}';
      if (day != lastDay) {
        rows.add(t);
        lastDay = day;
      }
      rows.add(item);
    }
    return rows;
  }

  String _dayLabel(DateTime d) {
    final now = DateTime.now();
    if (d.year == now.year && d.month == now.month && d.day == now.day) return S.t('today');
    final mm = d.month.toString().padLeft(2, '0');
    final dd = d.day.toString().padLeft(2, '0');
    return localDigits('${d.year}/$mm/$dd');
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = app.palette;

    // The connection dropped while we were in the room: go back.
    if (app.phase != Phase.connected) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _pop());
    }

    final rows = _rows();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _onBackPressed();
      },
      // Ctrl+F / Cmd+F searches this room, Escape clears a pending reply.
      child: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): _searchInRoom,
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _searchInRoom,
          const SingleActivator(LogicalKeyboardKey.escape): _clearReply,
        },
        child: Scaffold(
      appBar: AppBar(
        flexibleSpace: GlassBar(palette: AppScope.of(context).palette),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              onTap: _showRoomSheet,
              borderRadius: BorderRadius.circular(8),
              child: Row(
              children: [
                Icon(roomIconFor(_room.roomIcon), size: 18, color: p.accent),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    _room.name.isEmpty ? widget.roomName : _room.name,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_room.isOwner) ...[
                  const SizedBox(width: 6),
                  Tooltip(
                    message: S.t('ownerBadge'),
                    child: Icon(Icons.workspace_premium_outlined, size: 16, color: p.accent),
                  ),
                ],
                // A password (access control) and encryption (secrecy) are two
                // different things, so they get two different icons.
                if (_room.hasPassword) ...[
                  const SizedBox(width: 6),
                  Tooltip(
                    message: S.t('roomPasswordProtected'),
                    child: Icon(Icons.key_outlined, size: 16, color: p.textMuted),
                  ),
                ],
                const SizedBox(width: 6),
                Tooltip(
                  message: _room.encryptionEnabled
                      ? S.t('roomEncryptionOn')
                      : S.t('roomEncryptionOff'),
                  child: Icon(
                    _room.encryptionEnabled ? Icons.lock_outline : Icons.lock_open,
                    size: 16,
                    color: _keyColor(p),
                  ),
                ),
              ],
              ),
            ),
            Row(
              children: [
                Flexible(
                  child: Text(
                    _keyText(),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: _keyColor(p)),
                  ),
                ),
                const SizedBox(width: 6),
                Icon(
                  _room.encryptionEnabled ? Icons.lock_outline : Icons.lock_open,
                  size: 12,
                  color: _keyColor(p),
                ),
                const SizedBox(width: 8),
                InkWell(
                  onTap: _showRoomSheet,
                  borderRadius: BorderRadius.circular(8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.people_outline, size: 13, color: p.textMuted),
                      const SizedBox(width: 3),
                      Text(
                        S.t('members', {'n': localDigits('${_room.memberCount}')}),
                        style: TextStyle(fontSize: 12, color: p.textMuted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          if (_room.keyState == KeyState.failed && _room.joined)
            TextButton(onPressed: _room.retryKeyExchange, child: Text(S.t('retry'))),
          IconButton(
            tooltip: S.t('pinnedTitle'),
            icon: Icon(Icons.push_pin_outlined, color: p.text),
            onPressed: _showPinned,
          ),
          IconButton(
            tooltip: S.t('gamesButton'),
            icon: Icon(Icons.sports_esports_outlined, color: p.text),
            onPressed: _showGames,
          ),
          PopupMenuButton<RoomMenuAction>(
            tooltip: S.t('menuMore'),
            icon: Icon(Icons.more_vert, color: p.text),
            onSelected: (action) {
              switch (action) {
                case RoomMenuAction.copyLink:
                  copyRoomLink(
                    context,
                    host: AppScope.read(context).host ?? '',
                    roomId: _room.roomId,
                    name: _room.name.isEmpty ? widget.roomName : _room.name,
                  );
                case RoomMenuAction.leave:
                  _onBackPressed();
                default:
                  break;
              }
            },
            itemBuilder: (_) => quickRoomMenuItems(p),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 16, left: 8),
            child: Center(child: StatusDot(color: _keyColor(p))),
          ),
          WindowControls(palette: p),
        ],
      ),
      body: ChatBackground(
        id: app.chatBackground,
        palette: p,
        // The composer is the last child of the body column, so with
        // resizeToAvoidBottomInset the keyboard pushes the whole column up and
        // the field always sits exactly above the keyboard. The extra bottom
        // padding keeps the last message clear of the composer while it is open.
        // On Windows (and the other desktop platforms) files can also be
        // dropped on the window; a phone has no such gesture, so this is skipped.
        child: _isDesktop && !kIsWeb
            ? _DropArea(
                palette: p,
                onFiles: _sendDroppedFiles,
                child: _bodyColumn(p, rows, app),
              )
            : _bodyColumn(p, rows, app),
      ),

      floatingActionButton: _showJump
          ? FloatingActionButton.small(
              tooltip: S.t('jumpToLatest'),
              onPressed: () => _scrollToEnd(),
              child: const Icon(Icons.arrow_downward),
            )
          : null,
      // The composer lives in the body column (see build): with this flag the
      // whole column is resized so the keyboard never covers the input field.
      resizeToAvoidBottomInset: true,
        ),
      ),
    );
  }
}

/// The message composer: the reply bar, the attach button, the field and the
/// send button. It is the last child of the body column, so with
/// `resizeToAvoidBottomInset` the keyboard pushes it (and the list above it)
/// up, keeping the field exactly above the keyboard on Android.
class _Composer extends StatelessWidget {
  const _Composer({
    required this.busy,
    required this.replyTo,
    required this.input,
    required this.focus,
    required this.onKey,
    required this.onSend,
    required this.onPickFile,
    required this.canSend,
    required this.joined,
    required this.palette,
    required this.onCloseReply,
    this.canAttach = true,
    this.typingName,
    this.onTyping,
    this.queuedCount = 0,
    this.onQueuedTap,
  });

  final bool busy;
  final ReplyRef? replyTo;
  final TextEditingController input;
  final FocusNode focus;
  final KeyEventResult Function(FocusNode, KeyEvent) onKey;
  final VoidCallback onSend;
  final Future<void> Function() onPickFile;
  final bool canSend;
  final bool joined;
  /// False in a room without end-to-end encryption: files need the envelope.
  final bool canAttach;
  final Palette palette;
  final VoidCallback onCloseReply;

  /// Name of the member who is typing right now, if any.
  final String? typingName;

  /// Called while the user types, so the others see "typing…".
  final VoidCallback? onTyping;

  /// Own messages waiting for the connection (offline outbox).
  final int queuedCount;

  /// Opens the list of waiting messages (retry one, retry all, delete one).
  final VoidCallback? onQueuedTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return GlassFill(
      palette: p,
      color: p.surface,
      border: Border.all(color: p.border),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 8),
                      Text(S.t('sendingFile'), style: TextStyle(color: p.textMuted, fontSize: 12)),
                    ],
                  ),
                ),
              if (queuedCount > 0)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6, left: 4),
                  child: InkWell(
                    onTap: onQueuedTap,
                    borderRadius: BorderRadius.circular(8),
                    child: Row(
                      children: [
                        Icon(Icons.cloud_off, size: 14, color: p.textMuted),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            S.t('queuedCount', {'n': localDigits('$queuedCount')}),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: p.textMuted, fontSize: 12),
                          ),
                        ),
                        if (onQueuedTap != null) ...[
                          const SizedBox(width: 6),
                          Icon(Icons.expand_less, size: 14, color: p.textMuted),
                        ],
                      ],
                    ),
                  ),
                ),
              if (typingName != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6, left: 4),
                  child: Row(
                    children: [
                      _TypingDots(palette: p),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          S.t('isTyping', {'name': typingName!}),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: p.textMuted, fontSize: 12, fontStyle: FontStyle.italic),
                        ),
                      ),
                    ],
                  ),
                ),
              if (replyTo != null)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.only(right: 4, top: 4, bottom: 4),
                  decoration: BoxDecoration(color: p.card, borderRadius: BorderRadius.circular(10)),
                  child: Row(
                    children: [
                      Container(width: 3, height: 34, color: p.accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              S.t('replyingTo', {'name': replyTo!.senderName}),
                              style: TextStyle(color: p.accent, fontSize: 12, fontWeight: FontWeight.bold),
                            ),
                            Text(
                              replyTo!.snippet,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: p.textMuted, fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: onCloseReply,
                      ),
                    ],
                  ),
                ),
              Row(
                children: [
                  IconButton(
                    tooltip: canAttach ? S.t('attachFile') : S.t('roomEncryptionOnlyText'),
                    onPressed: canSend && canAttach && !busy ? onPickFile : null,
                    icon: const Icon(Icons.attach_file),
                  ),
                  Expanded(
                    child: Focus(
                      onKeyEvent: onKey,
                      child: TextField(
                        controller: input,
                        focusNode: focus,
                        enabled: canSend,
                        minLines: 1,
                        maxLines: 4,
                        maxLength: 1000,
                        textInputAction: TextInputAction.send,
                        onChanged: (_) => onTyping?.call(),
                        onSubmitted: (_) => onSend(),
                        decoration: InputDecoration(
                          hintText: canSend
                              ? S.t('typeMessage')
                              : (joined ? S.t('keyExchanging') : S.t('joiningRoom')),
                          counterText: '',
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    tooltip: S.t('typeMessage'),
                    onPressed: canSend && !busy ? onSend : null,
                    icon: const Icon(Icons.send),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shown when joining the room failed: the reason and a retry button.
enum _LeaveChoice { delete, keep }

/// Single-line text prompt that owns its controller (so it is not disposed during the close animation).
class _NamePromptDialog extends StatefulWidget {
  const _NamePromptDialog({required this.title, required this.initial, required this.label});

  final String title;
  final String initial;
  final String label;

  @override
  State<_NamePromptDialog> createState() => _NamePromptDialogState();
}

class _NamePromptDialogState extends State<_NamePromptDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 50,
        decoration: InputDecoration(labelText: widget.label),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(S.t('cancel'))),
        FilledButton(onPressed: () => Navigator.pop(context, _controller.text), child: Text(S.t('save'))),
      ],
    );
  }
}

class _JoinFailed extends StatelessWidget {
  const _JoinFailed({required this.message, required this.onRetry, required this.palette});

  final String message;
  final VoidCallback onRetry;
  final Palette palette;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, color: palette.danger, size: 40),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center, style: TextStyle(color: palette.text)),
            const SizedBox(height: 16),
            FilledButton(onPressed: onRetry, child: Text(S.t('retry'))),
          ],
        ),
      ),
    );
  }
}

/// A centered pill with the day, between messages of different days.
class _DateChip extends StatelessWidget {
  const _DateChip({required this.label, required this.palette});

  final String label;
  final Palette palette;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: palette.card,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: palette.border),
          ),
          child: Text(label, style: TextStyle(color: palette.textMuted, fontSize: 12)),
        ),
      ),
    );
  }
}

/// One message bubble (text or file) with a short entrance animation.
class _Bubble extends StatelessWidget {
  const _Bubble({
    required this.item,
    required this.mine,
    required this.filesSaved,
    required this.palette,
    required this.onMenu,
    required this.onQuoteTap,
    required this.onOpenFile,
    required this.onRetryKey,
    required this.onCancelTransfer,
    this.mentionNames = const <String>{},
    this.showTicks = true,
  });

  final ChatItem item;
  final bool mine;
  /// Whether this device keeps file data (the "save files locally" setting).
  final bool filesSaved;
  final Palette palette;
  final void Function(Offset globalPosition) onMenu;
  final void Function(String id) onQuoteTap;
  final void Function(FileRef file) onOpenFile;
  final void Function() onRetryKey;
  final void Function() onCancelTransfer;

  /// Member names: `@them` is highlighted in the text.
  final Set<String> mentionNames;

  /// Show delivery/read ticks on this device's own messages.
  final bool showTicks;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final file = item.file;
    final progress = item.transferProgress;

    final Widget body = progress != null
        ? _TransferBody(
            name: item.fileName ?? '',
            progress: progress,
            palette: p,
            onCancel: mine ? onCancelTransfer : null,
          )
        : switch (item.state) {
      ItemState.pending => Text(
          S.t('waitingKey'),
          style: TextStyle(color: p.textMuted, fontStyle: FontStyle.italic),
        ),
      ItemState.failed => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(S.t('needOldKey'), style: TextStyle(color: p.danger)),
            TextButton(onPressed: onRetryKey, child: Text(S.t('requestKeyAgain'))),
          ],
        ),
      ItemState.ready when file != null => _FileBody(
          file: file,
          palette: p,
          onOpen: () => onOpenFile(file),
        ),
      ItemState.deleted => Text(
          S.t('messageDeleted'),
          style: TextStyle(color: p.textMuted, fontStyle: FontStyle.italic),
        ),
      ItemState.unavailable => Text(
          S.t('fileNotSaved'),
          style: TextStyle(color: p.textMuted, fontStyle: FontStyle.italic),
        ),
      // A file record whose data is not here. With saving on, the data should be
      // here, so say it is missing; with saving off, it was never kept.
      ItemState.ready when item.transferId != null => Text(
          S.t(filesSaved ? 'fileMissingLocally' : 'fileNotSaved'),
          style: TextStyle(color: p.textMuted, fontStyle: FontStyle.italic),
        ),
      ItemState.ready => LinkedText(
          text: item.text ?? '',
          style: TextStyle(color: p.bubbleText(mine)),
          linkColor: p.bubbleText(mine),
          // `@name` of a member is highlighted, and a mention of this device
          // gets the accent colour.
          mentionNames: mentionNames,
          mentionColor: mine ? p.bubbleText(mine) : p.accent,
        ),
    };

    final reply = item.replyTo;

    final bubble = Align(
      alignment: mine ? AlignmentDirectional.centerEnd : AlignmentDirectional.centerStart,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPressStart: (d) => onMenu(d.globalPosition),
        onSecondaryTapDown: (d) => onMenu(d.globalPosition),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.75),
          decoration: BoxDecoration(
            color: mine ? p.bubbleMine : p.bubbleOther,
            borderRadius: p.bubbleRadius(mine),
            border: Border.all(
              color: mine ? p.accent.withValues(alpha: 0.4) : p.border,
            ),
            boxShadow: p.dark || p.blur > 0
                ? [BoxShadow(color: p.glow.withValues(alpha: 0.35), blurRadius: 12, offset: const Offset(0, 4))]
                : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                // The sender's picture sits *next to* the name, for every
                // message: a bundled avatar when the sender chose one, or a
                // circle of the sender's stable identity colour. It never
                // stands in for the name, and it is never used to work out who
                // wrote a message (only the user code is).
                IdentityAvatar(
                  avatarId: item.avatarId,
                  colorIndex: item.colorIndex,
                  size: 18,
                  name: item.senderName,
                ),
                const SizedBox(width: 4),
                // The name is always visible, on your own messages too; a
                // small tag says which of them are yours.
                Flexible(
                  child: Text(
                    item.senderName.isEmpty ? (mine ? S.t('you') : '…') : item.senderName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: p.accent, fontWeight: FontWeight.bold, fontSize: 12),
                  ),
                ),
                if (mine) ...[
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 0.5),
                    decoration: BoxDecoration(
                      color: p.accent.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      S.t('you'),
                      style: TextStyle(color: p.accent, fontSize: 9.5, fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
                // The owner and a guest get two different badges.
                if (item.senderOwner) ...[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: S.t('ownerBadge'),
                    child: Icon(Icons.workspace_premium_outlined, size: 12, color: p.accent),
                  ),
                ],
                if (item.senderGuest) ...[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: S.t('guestBadge'),
                    child: Icon(Icons.public, size: 12, color: p.textMuted),
                  ),
                ],
                const SizedBox(width: 6),
                Tooltip(
                  message: item.encrypted ? S.t('encrypted') : S.t('roomEncryptionOff'),
                  child: Icon(
                    item.encrypted ? Icons.lock_outline : Icons.lock_open,
                    size: 12,
                    color: p.textMuted,
                  ),
                ),
                if (item.edited) ...[const SizedBox(width: 4), Icon(Icons.edit_note, size: 11, color: p.textMuted)],
              ],
              ),
              if (reply != null) ...[
                const SizedBox(height: 4),
                InkWell(
                  onTap: () => onQuoteTap(reply.id),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.only(right: 6, top: 4, bottom: 4),
                    decoration: BoxDecoration(
                      color: p.accent.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(width: 3, color: p.accent),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  reply.senderName,
                                  style: TextStyle(
                                    color: p.bubbleText(mine),
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                Text(
                                  reply.snippet,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: p.bubbleText(mine).withValues(alpha: 0.7),
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 4),
              body,
              if (item.caption != null) ...[
                const SizedBox(height: 4),
                LinkedText(
                  text: item.caption!,
                  style: TextStyle(color: p.bubbleText(mine)),
                  linkColor: p.bubbleText(mine),
                ),
              ],
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.timeLabel,
                    style: TextStyle(
                      color: (p.bubbleMineText != null && mine)
                          ? p.bubbleMineText!.withValues(alpha: 0.85)
                          : p.textMuted,
                      fontSize: 11,
                    ),
                  ),
                  if (mine && item.sendStatus != null && showTicks) ...[
                    const SizedBox(width: 4),
                    // sent = one tick, read by the other side = two accent ticks.
                    _StatusIcon(
                      status: item.sendStatus!,
                      palette: p,
                      read: item.seenByMe,
                      queued: item.queued,
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );

    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: 1),
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      builder: (context, value, child) {
        return Opacity(
          opacity: value,
          child: Transform.translate(offset: Offset(0, 8 * (1 - value)), child: child),
        );
      },
      child: bubble,
    );
  }
}

/// Body of a file message: a thumbnail for images, otherwise a file card.
class _FileBody extends StatelessWidget {
  const _FileBody({required this.file, required this.palette, required this.onOpen});

  final FileRef file;
  final Palette palette;
  final VoidCallback onOpen;

  static IconData iconFor(String ext, String mime) {
    if (mime.startsWith('image/') || kImageExtensions.contains(ext)) return Icons.image_outlined;
    if (mime.startsWith('audio/')) return Icons.audiotrack_outlined;
    if (mime.startsWith('video/')) return Icons.movie_outlined;
    return switch (ext) {
      'pdf' => Icons.picture_as_pdf_outlined,
      'zip' || 'rar' || '7z' || 'tar' || 'gz' => Icons.folder_zip_outlined,
      'doc' || 'docx' || 'odt' || 'rtf' => Icons.description_outlined,
      'xls' || 'xlsx' || 'csv' || 'ods' => Icons.table_chart_outlined,
      'ppt' || 'pptx' => Icons.slideshow_outlined,
      _ => kTextExtensions.contains(ext) ? Icons.article_outlined : Icons.insert_drive_file_outlined,
    };
  }

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final isImage = file.mime.startsWith('image/') || kImageExtensions.contains(file.extension);

    if (isImage) {
      return GestureDetector(
        onTap: onOpen,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 240, maxHeight: 260),
            child: Image.memory(file.bytes, fit: BoxFit.contain, gaplessPlayback: true),
          ),
        ),
      );
    }

    final size = formatFileSize(file.size);
    return InkWell(
      onTap: onOpen,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: 240,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: p.accent.withValues(alpha: 0.07),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: p.accent.withValues(alpha: 0.25)),
        ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: p.accent.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(iconFor(file.extension, file.mime), color: p.accent),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: p.text)),
                  Text(
                    '${file.extension.isEmpty ? '—' : file.extension.toUpperCase()} · $size',
                    style: TextStyle(color: p.textMuted, fontSize: 11),
                  ),
                  Text(S.t('fileCardHint'), style: TextStyle(color: p.textMuted, fontSize: 10)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusIcon extends StatelessWidget {
  const _StatusIcon({
    required this.status,
    required this.palette,
    this.read = false,
    this.queued = false,
  });

  final SendStatus status;
  final Palette palette;

  /// The other side reported reading this message.
  final bool read;

  /// Waiting for the connection (offline outbox).
  final bool queued;

  @override
  Widget build(BuildContext context) {
    final (icon, color, label) = switch (status) {
      SendStatus.sending when queued => (Icons.cloud_off, palette.textMuted, S.t('waitingConnection')),
      SendStatus.sending => (Icons.schedule, palette.textMuted, S.t('sending')),
      SendStatus.sent when read => (Icons.done_all, palette.accent, S.t('read')),
      SendStatus.sent => (Icons.done, palette.textMuted, S.t('sent')),
      SendStatus.failed => (Icons.error_outline, palette.danger, S.t('sendFailed')),
    };
    return Tooltip(message: label, child: Icon(icon, size: 13, color: color));
  }
}

/// Progress of a chunked file being sent or received, with cancel for the sender.
class _TransferBody extends StatelessWidget {
  const _TransferBody({required this.name, required this.progress, required this.palette, this.onCancel});

  final String name;
  final double progress;
  final Palette palette;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final value = progress.clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          name.isEmpty ? S.t('fileTransferring') : name,
          style: TextStyle(color: p.text, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        SizedBox(
          width: 220,
          child: LinearProgressIndicator(
            value: value,
            color: p.accent,
            backgroundColor: p.accent.withValues(alpha: 0.15),
          ),
        ),
        Row(
          children: [
            Text(localDigits('${(value * 100).round()}%'), style: TextStyle(color: p.textMuted, fontSize: 12)),
            const Spacer(),
            if (onCancel != null) TextButton(onPressed: onCancel, child: Text(S.t('cancel'))),
          ],
        ),
      ],
    );
  }
}

/// Fades and lifts a message into place the first time it is built, so a new
/// message arrives instead of appearing.
class _EnteringBubble extends StatefulWidget {
  const _EnteringBubble({required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  State<_EnteringBubble> createState() => _EnteringBubbleState();
}

class _EnteringBubbleState extends State<_EnteringBubble> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  late final Animation<double> _curve = CurvedAnimation(parent: _controller, curve: Curves.easeOut);

  @override
  void initState() {
    super.initState();
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _curve,
      child: SlideTransition(
        position: Tween<Offset>(begin: const Offset(0, 0.06), end: Offset.zero).animate(_curve),
        child: widget.child,
      ),
    );
  }
}

/// The three bouncing dots of the typing indicator.
class _TypingDots extends StatefulWidget {
  const _TypingDots({required this.palette});

  final Palette palette;

  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < 3; i++)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 1.5),
                child: Transform.translate(
                  offset: Offset(0, -2 * _bounce(i)),
                  child: Container(
                    width: 5,
                    height: 5,
                    decoration: BoxDecoration(
                      color: widget.palette.textMuted.withValues(alpha: 0.4 + 0.6 * _bounce(i)),
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  /// A phase-shifted sine per dot, in 0..1.
  double _bounce(int index) {
    final t = (_controller.value + index * 0.18) % 1.0;
    final value = (t < 0.5 ? t : 1 - t) * 2; // triangle wave 0..1..0
    return value;
  }
}

/// Full-screen image viewer for one room: swipe through the images, pinch to
/// zoom, see where you are in the set, and save the one on screen.
class _MediaViewer extends StatefulWidget {
  const _MediaViewer({
    required this.files,
    required this.start,
    required this.palette,
    required this.onSave,
  });

  final List<FileRef> files;
  final int start;
  final Palette palette;
  final Future<void> Function(FileRef file) onSave;

  @override
  State<_MediaViewer> createState() => _MediaViewerState();
}

class _MediaViewerState extends State<_MediaViewer> {
  late final PageController _pages = PageController(initialPage: widget.start);
  late int _index = widget.start;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final file = widget.files[_index.clamp(0, widget.files.length - 1)];
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: EdgeInsets.zero,
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
              child: Row(
                children: [
                  IconButton(
                    tooltip: S.t('close'),
                    icon: Icon(Icons.close, color: p.onScrim),
                    onPressed: () => Navigator.pop(context),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          file.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: p.onScrim, fontWeight: FontWeight.w600),
                        ),
                        Text(
                          '${localDigits('${_index + 1}')} / ${localDigits('${widget.files.length}')}',
                          style: TextStyle(color: p.onScrim.withValues(alpha: 0.7), fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: S.t('saveFile'),
                    icon: Icon(Icons.download_rounded, color: p.onScrim),
                    onPressed: () => widget.onSave(file),
                  ),
                ],
              ),
            ),
            Expanded(
              child: PageView.builder(
                controller: _pages,
                itemCount: widget.files.length,
                onPageChanged: (value) => setState(() => _index = value),
                itemBuilder: (context, i) {
                  final current = widget.files[i];
                  return InteractiveViewer(
                    minScale: 0.6,
                    maxScale: 6,
                    child: Center(
                      child: Image.memory(
                        current.bytes,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The desktop drop target: files dragged onto the window are sent to the room.
/// While a drag hovers, a soft overlay says what will happen, so a drop is never
/// a surprise.
class _DropArea extends StatefulWidget {
  const _DropArea({
    required this.palette,
    required this.onFiles,
    required this.child,
  });

  final Palette palette;
  final Future<void> Function(List<String> paths) onFiles;
  final Widget child;

  @override
  State<_DropArea> createState() => _DropAreaState();
}

class _DropAreaState extends State<_DropArea> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    return DropTarget(
      onDragEntered: (_) {
        if (!_hovering) setState(() => _hovering = true);
      },
      onDragExited: (_) {
        if (_hovering) setState(() => _hovering = false);
      },
      onDragDone: (details) async {
        setState(() => _hovering = false);
        // Only the paths are needed: the bytes are read (and encrypted) inside.
        await widget.onFiles([for (final file in details.files) file.path]);
      },
      child: Stack(
        children: [
          widget.child,
          IgnorePointer(
            child: AnimatedOpacity(
              opacity: _hovering ? 1 : 0,
              duration: const Duration(milliseconds: 140),
              child: Container(
                color: p.accent.withValues(alpha: 0.10),
                alignment: Alignment.center,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
                  decoration: BoxDecoration(
                    color: p.card,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: p.accent.withValues(alpha: 0.6)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.file_upload_outlined, color: p.accent, size: 30),
                      const SizedBox(height: 8),
                      Text(
                        S.t('dropToSend'),
                        style: TextStyle(color: p.text, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Search over the messages of the open room: the text is already decrypted
/// here, so matches are instant and exact, and tapping one jumps to it.
class _RoomSearchDialog extends StatefulWidget {
  const _RoomSearchDialog({
    required this.palette,
    required this.roomId,
    required this.roomName,
    required this.items,
    required this.selfCode,
    required this.selfId,
  });

  final Palette palette;
  final String roomId;
  final String roomName;
  final List<ChatItem> items;
  final String selfCode;
  final String? selfId;

  @override
  State<_RoomSearchDialog> createState() => _RoomSearchDialogState();
}

class _RoomSearchDialogState extends State<_RoomSearchDialog> {
  final TextEditingController _input = TextEditingController();
  late final SearchService _service = SearchService(
    store: AppScope.read(context).store,
    crypto: AppScope.read(context).crypto,
    selfCode: widget.selfCode,
    selfId: widget.selfId,
  );
  List<SearchHit> _hits = const [];
  String _query = '';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _run(String value) {
    final query = value.trim();
    setState(() {
      _query = query;
      _hits = query.isEmpty
          ? const []
          : _service.searchInRoom(widget.roomId, widget.roomName, widget.items, query);
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    return AlertDialog(
      backgroundColor: p.solidCard,
      title: Text(S.t('searchInRoom')),
      content: SizedBox(
        width: 460,
        height: 420,
        child: Column(
          children: [
            TextField(
              controller: _input,
              autofocus: true,
              onChanged: _run,
              decoration: InputDecoration(
                hintText: S.t('searchHint'),
                prefixIcon: const Icon(Icons.search, size: 20),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _query.isEmpty
                  ? Center(child: Text(S.t('searchHint'), style: TextStyle(color: p.textMuted)))
                  : _hits.isEmpty
                      ? Center(child: Text(S.t('searchNoResults'), style: TextStyle(color: p.textMuted)))
                      : ListView.builder(
                          itemCount: _hits.length,
                          itemBuilder: (context, i) {
                            final hit = _hits[i];
                            final time = DateTime.fromMillisecondsSinceEpoch(hit.timeMs).toLocal();
                            final stamp = localDigits(
                              '${time.day.toString().padLeft(2, '0')}/${time.month.toString().padLeft(2, '0')} '
                              '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}',
                            );
                            return ListTile(
                              dense: true,
                              title: Text(
                                hit.text,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: p.text, fontSize: 13.5),
                              ),
                              subtitle: Text(
                                '${hit.mine ? S.t('you') : hit.senderName} • $stamp',
                                style: TextStyle(color: p.textMuted, fontSize: 11.5),
                              ),
                              onTap: () => Navigator.pop(context, hit.messageId),
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(S.t('close'))),
      ],
    );
  }
}
