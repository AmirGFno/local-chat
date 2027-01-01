import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../i18n/strings.dart';
import '../models/room_icons.dart';
import '../services/deep_links.dart';
import '../services/room_controller.dart';
import '../theme/palette.dart';

/// Actions the chat screen handles when a menu item is chosen.
enum RoomMenuAction {
  leave,
  copyLink,
  search,
  members,
  rename,
  logo,
  deletedMode,
  roomPassword,
  encryption,
  deleteRoom,
  roomInfo,
  clearHistory,
  requestHistory,
  deleteFromDevice,
}

/// The quick `⋮` menu in the chat header: only leave and copy link.
List<PopupMenuEntry<RoomMenuAction>> quickRoomMenuItems(Palette p) => [
      PopupMenuItem(
        value: RoomMenuAction.copyLink,
        child: Text(S.t('copyRoomLink')),
      ),
      PopupMenuItem(
        value: RoomMenuAction.leave,
        child: Text(S.t('leaveRoomMenu')),
      ),
    ];

/// Text shared by "copy link": a room link followed by the readable address,
/// so it still makes sense when pasted into a chat that does not linkify it.
String roomLinkText({required String host, required String roomId, required String name}) {
  final link = roomDeepLink(host: host, roomId: roomId, name: name);
  return '$link\n$host\n$roomId ($name)';
}

Future<void> copyRoomLink(BuildContext context, {required String host, required String roomId, required String name}) async {
  await Clipboard.setData(ClipboardData(text: roomLinkText(host: host, roomId: roomId, name: name)));
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(S.t('roomLinkCopied'))));
}

/// Full room menu, opened by tapping the header. Items depend on the role:
/// every member sees members and info; only the owner sees the settings.
class RoomSheetItem {
  const RoomSheetItem(this.action, this.icon, this.label, {this.danger = false});

  final RoomMenuAction action;
  final IconData icon;
  final String label;
  final bool danger;
}

/// The items for the full room menu, by role. Pure so it can be tested.
List<RoomSheetItem> roomSheetItems({required bool canManage}) => [
      const RoomSheetItem(RoomMenuAction.search, Icons.search, 'searchInRoom'),
      const RoomSheetItem(RoomMenuAction.members, Icons.people_outline, 'membersTitle'),
      if (canManage) ...[
        const RoomSheetItem(RoomMenuAction.rename, Icons.edit_outlined, 'renameRoom'),
        const RoomSheetItem(RoomMenuAction.logo, Icons.palette_outlined, 'roomLogo'),
        const RoomSheetItem(RoomMenuAction.deletedMode, Icons.auto_delete_outlined, 'deletedModeMenu'),
        const RoomSheetItem(RoomMenuAction.roomPassword, Icons.key_outlined, 'changeRoomPassword'),
        const RoomSheetItem(RoomMenuAction.encryption, Icons.lock_outline, 'roomEncryption'),
        const RoomSheetItem(RoomMenuAction.deleteRoom, Icons.delete_forever_outlined, 'deleteRoom', danger: true),
      ],
      const RoomSheetItem(RoomMenuAction.roomInfo, Icons.info_outline, 'menuRoomInfo'),
      const RoomSheetItem(RoomMenuAction.requestHistory, Icons.history, 'requestHistory'),
      const RoomSheetItem(RoomMenuAction.clearHistory, Icons.cleaning_services, 'clearLocalHistory'),
    ];

/// Logo picker: a grid of the preset icons, with the current one selected.
Future<String?> pickRoomIcon(BuildContext context, {required String current, required Palette palette}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(S.t('roomLogo')),
      content: SizedBox(
        width: 320,
        child: GridView.count(
          shrinkWrap: true,
          crossAxisCount: 4,
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          children: [
            for (final id in kRoomIconIds)
              InkWell(
                onTap: () => Navigator.pop(ctx, id),
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: id == current ? palette.accent : palette.border,
                      width: id == current ? 2 : 1,
                    ),
                    color: palette.accent.withValues(alpha: id == current ? 0.18 : 0.06),
                  ),
                  child: Icon(roomIconFor(id), color: palette.accent),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('cancel'))),
      ],
    ),
  );
}

/// Room info for everyone: id, member count, and the key status.
Widget roomInfoBody({
  required RoomController room,
  required Palette palette,
  required String keyText,
}) {
  TextStyle label() => TextStyle(color: palette.textMuted, fontSize: 12);
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(S.t('roomIdLabel'), style: label()),
      SelectableText(room.roomId, style: const TextStyle(fontFamily: 'monospace')),
      const SizedBox(height: 12),
      Text(S.t('membersCountLabel'), style: label()),
      Text('${room.memberCount}'),
      const SizedBox(height: 12),
      Text(S.t('securityLabel'), style: label()),
      Text(keyText),
      const SizedBox(height: 12),
      Text(S.t('roomPassword'), style: label()),
      Text(room.hasPassword ? S.t('roomPasswordProtected') : S.t('none')),
      const SizedBox(height: 12),
      Text(S.t('roomEncryption'), style: label()),
      Text(room.encryptionEnabled ? S.t('roomEncryptionOn') : S.t('roomEncryptionOff')),
    ],
  );
}

/// Asks for a room password. Returns the typed password, or null when the user
/// cancelled. The dialog validates the length itself, so the host never has to
/// answer a request it would refuse anyway.
Future<String?> showPasswordDialog(
  BuildContext context, {
  required String title,
  String? hint,
  String? initialError,
  String confirmLabel = 'join',
  int minLength = 1,
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _PasswordDialog(
      title: title,
      hint: hint,
      initialError: initialError,
      confirmLabel: confirmLabel,
      minLength: minLength,
    ),
  );
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({
    required this.title,
    required this.hint,
    required this.initialError,
    required this.confirmLabel,
    required this.minLength,
  });

  final String title;
  final String? hint;
  final String? initialError;
  final String confirmLabel;
  final int minLength;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  late final TextEditingController _controller = TextEditingController();
  late String? _error = widget.initialError;
  bool _obscure = true;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text;
    if (value.length < widget.minLength) {
      setState(() => _error = S.t('roomPasswordTooShort'));
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            obscureText: _obscure,
            enableSuggestions: false,
            autocorrect: false,
            maxLength: 64,
            decoration: InputDecoration(
              labelText: S.t('roomPassword'),
              suffixIcon: IconButton(
                tooltip: S.t('details'),
                icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
            onSubmitted: (_) => _submit(),
          ),
          if (widget.hint != null)
            Text(widget.hint!, style: const TextStyle(fontSize: 12)),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, style: const TextStyle(fontSize: 12, color: Colors.redAccent)),
            ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(S.t('cancel'))),
        FilledButton(onPressed: _submit, child: Text(S.t(widget.confirmLabel))),
      ],
    );
  }
}
