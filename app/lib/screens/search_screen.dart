import 'dart:async';

import 'package:flutter/material.dart';

import '../app/app_controller.dart';
import '../i18n/strings.dart';
import '../models/chat_item.dart';
import '../services/search_service.dart';
import '../theme/palette.dart';
import '../widgets/app_background.dart';
import 'chat_screen.dart';

/// Global search: room names, people and message text.
///
/// Everything runs on this device. Stored messages are decrypted for the
/// duration of the query only (see [SearchService]); nothing is written back.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final TextEditingController _input = TextEditingController();
  final FocusNode _focus = FocusNode();
  Timer? _debounce;

  SearchService? _service;
  String _query = '';
  bool _busy = false;
  List<RoomHit> _rooms = const [];
  List<PersonHit> _people = const [];
  List<SearchHit> _messages = const [];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.read(context);
    _service ??= SearchService(
      store: app.store,
      crypto: app.crypto,
      selfCode: app.userCode,
      selfId: app.ws.clientId,
    );
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _input.dispose();
    _focus.dispose();
    // The results (snippets of decrypted text) are dropped here.
    _messages = const [];
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 220), () => _run(value));
  }

  Future<void> _run(String value) async {
    final service = _service;
    if (service == null) return;
    final query = value.trim();
    setState(() {
      _query = query;
      if (query.isEmpty) {
        _rooms = const [];
        _people = const [];
        _messages = const [];
      }
      _busy = query.isNotEmpty;
    });
    if (query.isEmpty) return;
    final result = await service.search(query);
    if (!mounted || _query != query) return;
    setState(() {
      _rooms = result.rooms;
      _people = result.people;
      _messages = result.messages;
      _busy = false;
    });
  }

  void _openRoom(String roomId, String roomName, {String? messageId}) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(
          roomId: roomId,
          roomName: roomName,
          focusMessageId: messageId,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = app.palette;
    final total = _rooms.length + _people.length + _messages.length;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: TextField(
          controller: _input,
          focusNode: _focus,
          autofocus: true,
          textInputAction: TextInputAction.search,
          style: TextStyle(color: p.text, fontSize: 16),
          cursorColor: p.accent,
          decoration: InputDecoration(
            hintText: S.t('searchHint'),
            hintStyle: TextStyle(color: p.textMuted, fontSize: 15),
            border: InputBorder.none,
          ),
          onChanged: _onChanged,
          onSubmitted: _run,
        ),
        actions: [
          if (_input.text.isNotEmpty)
            IconButton(
              tooltip: S.t('dismiss'),
              icon: Icon(Icons.close, color: p.textMuted),
              onPressed: () {
                _input.clear();
                _run('');
              },
            ),
        ],
      ),
      body: AppBackground(
        child: _query.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.search, size: 44, color: p.textMuted),
                      const SizedBox(height: 12),
                      Text(
                        S.t('searchHint'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: p.textMuted),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        S.t('searchHintLocal'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: p.textMuted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
              )
            : _busy && total == 0
                ? const Center(child: CircularProgressIndicator())
                : total == 0
                    ? Center(child: Text(S.t('searchNoResults'), style: TextStyle(color: p.textMuted)))
                    : ContentColumn(
                        child: ListView(
                          padding: const EdgeInsets.only(top: 12, bottom: 24),
                          children: [
                            if (_rooms.isNotEmpty) _section(p, S.t('searchRooms'), [
                              for (final room in _rooms)
                                _row(
                                  p,
                                  icon: Icons.meeting_room_outlined,
                                  title: room.name,
                                  subtitle: '',
                                  onTap: () => _openRoom(room.roomId, room.name),
                                ),
                            ]),
                            if (_people.isNotEmpty) _section(p, S.t('searchPeople'), [
                              for (final person in _people)
                                _row(
                                  p,
                                  icon: Icons.person_outline,
                                  title: person.name,
                                  subtitle: person.roomName,
                                  onTap: () => _openRoom(person.roomId, person.roomName),
                                ),
                            ]),
                            if (_messages.isNotEmpty) _section(p, S.t('searchMessages'), [
                              for (final hit in _messages)
                                _messageRow(p, hit),
                            ]),
                          ],
                        ),
                      ),
      ),
    );
  }

  Widget _section(Palette p, String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 10, 6, 6),
            child: Text(
              title,
              style: TextStyle(color: p.accent, fontWeight: FontWeight.w700, fontSize: 13),
            ),
          ),
          Panel(padding: const EdgeInsets.symmetric(vertical: 4), child: Column(children: children)),
        ],
      ),
    );
  }

  Widget _row(
    Palette p, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return ListTile(
      dense: true,
      leading: Icon(icon, color: p.accent, size: 20),
      title: Text(title, style: TextStyle(color: p.text, fontWeight: FontWeight.w600)),
      subtitle: subtitle.isEmpty ? null : Text(subtitle, style: TextStyle(color: p.textMuted, fontSize: 12)),
      onTap: onTap,
    );
  }

  Widget _messageRow(Palette p, SearchHit hit) {
    final time = DateTime.fromMillisecondsSinceEpoch(hit.timeMs).toLocal();
    final when = '${time.year}/${time.month.toString().padLeft(2, '0')}/${time.day.toString().padLeft(2, '0')} '
        '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    return ListTile(
      dense: true,
      leading: Icon(Icons.chat_bubble_outline, color: p.accent, size: 20),
      title: _highlighted(p, hit.text),
      subtitle: Text(
        '${hit.roomName} • ${hit.senderName} • ${localDigits(when)}',
        style: TextStyle(color: p.textMuted, fontSize: 11.5),
      ),
      onTap: () => _openRoom(hit.roomId, hit.roomName, messageId: hit.messageId),
    );
  }

  /// The result text with the query highlighted, so a long snippet is readable.
  Widget _highlighted(Palette p, String text) {
    final needle = _query.toLowerCase();
    if (needle.isEmpty) return Text(text, style: TextStyle(color: p.text, fontSize: 14));
    final spans = <TextSpan>[];
    final lower = text.toLowerCase();
    var cursor = 0;
    while (true) {
      final at = lower.indexOf(needle, cursor);
      if (at < 0) break;
      if (at > cursor) spans.add(TextSpan(text: text.substring(cursor, at)));
      spans.add(TextSpan(
        text: text.substring(at, at + needle.length),
        style: TextStyle(
          color: p.onAccent,
          backgroundColor: p.accent.withValues(alpha: 0.85),
          fontWeight: FontWeight.w700,
        ),
      ));
      cursor = at + needle.length;
    }
    if (cursor < text.length) spans.add(TextSpan(text: text.substring(cursor)));
    return Text.rich(
      TextSpan(style: TextStyle(color: p.text, fontSize: 14), children: spans),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }
}
