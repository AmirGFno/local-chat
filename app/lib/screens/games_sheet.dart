import 'package:flutter/material.dart';

import '../app/app_controller.dart';
import '../games/chess/chess_screen.dart';
import '../i18n/strings.dart';
import '../models/game_lobby.dart';
import '../services/game_lobby_controller.dart';
import '../theme/palette.dart';
import '../widgets/app_background.dart';

/// The sheet behind the gamepad icon in the chat header: the bundled games as a
/// responsive grid, and the lobbies that are active in this room.
///
/// No game ships yet, so the grid shows its empty state; the lobby list below it
/// already talks to the host, so the first game only has to add its entry to
/// [kBundledGames] and a screen of its own.
Future<void> showGamesSheet(
  BuildContext context, {
  required AppController app,
  required GameLobbyController controller,
  required String roomName,
  required String roomId,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => GamesSheet(
      app: app,
      controller: controller,
      roomName: roomName,
      roomId: roomId,
    ),
  );
}

/// Columns for the games grid: two on a phone, up to eight on a wide window,
/// shrinking as the window narrows so a cell never gets too small.
int gamesGridColumns(double width) {
  if (width < 600) return 2;
  final fitting = (width / 118).floor();
  return fitting.clamp(2, 8);
}

class GamesSheet extends StatelessWidget {
  const GamesSheet({
    super.key,
    required this.app,
    required this.controller,
    required this.roomName,
    required this.roomId,
  });

  final AppController app;
  final GameLobbyController controller;
  final String roomName;
  final String roomId;

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    final height = MediaQuery.sizeOf(context).height;
    return Container(
      constraints: BoxConstraints(maxHeight: height * 0.86),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
        border: Border.all(color: p.border),
      ),
      child: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: controller,
          builder: (ctx, _) => ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
            children: [
              Row(
                children: [
                  Icon(Icons.sports_esports_outlined, color: p.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          S.t('gamesTitle'),
                          style: TextStyle(color: p.text, fontSize: 16, fontWeight: FontWeight.w700),
                        ),
                        Text(roomName, style: TextStyle(color: p.textMuted, fontSize: 12)),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: S.t('close'),
                    icon: Icon(Icons.close, color: p.textMuted),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              LayoutBuilder(
                builder: (inner, constraints) {
                  final columns = gamesGridColumns(constraints.maxWidth);
                  return GridView.count(
                    crossAxisCount: columns,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    childAspectRatio: 1,
                    children: [
                      for (final game in kBundledGames) _GameCell(game: game, palette: p),
                    ],
                  );
                },
              ),
              if (kBundledGames.isNotEmpty)
                LayoutBuilder(
                  builder: (ctx, constraints) {
                    final columns = gamesGridColumns(constraints.maxWidth);
                    const gap = 8.0;
                    final width =
                        (constraints.maxWidth - gap * (columns - 1)) / columns;
                    return Wrap(
                      spacing: gap,
                      runSpacing: gap,
                      children: [
                        for (final game in kBundledGames)
                          SizedBox(
                            width: width,
                            height: 96,
                            child: _GameCell(
                              game: game,
                              palette: p,
                              onTap: () {
                                Navigator.of(ctx).pop();
                                if (game.id == 'chess') {
                                  showChessScreen(context, app: app, roomId: roomId);
                                }
                              },
                            ),
                          ),
                      ],
                    );
                  },
                ),
              if (kBundledGames.isEmpty) _EmptyBlock(
                palette: p,
                icon: Icons.videogame_asset_off_outlined,
                title: S.t('gamesEmpty'),
                hint: S.t('gamesEmptyHint'),
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  Icon(Icons.meeting_room_outlined, size: 16, color: p.textMuted),
                  const SizedBox(width: 6),
                  Text(
                    S.t('lobbiesTitle'),
                    style: TextStyle(color: p.text, fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (controller.lobbies.isEmpty)
                _EmptyBlock(
                  palette: p,
                  icon: Icons.hourglass_empty,
                  title: S.t('lobbiesEmpty'),
                  hint: S.t('lobbiesEmptyHint'),
                )
              else
                for (final lobby in controller.lobbies)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _LobbyTile(
                      lobby: lobby,
                      controller: controller,
                      palette: p,
                      app: app,
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GameCell extends StatelessWidget {
  const _GameCell({required this.game, required this.palette, this.onTap});

  final GameInfo game;
  final Palette palette;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Panel(
      padding: const EdgeInsets.all(8),
      radius: 16,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(game.icon, color: palette.accent, size: 28),
          const SizedBox(height: 6),
          Text(
            game.id == 'chess' ? S.t('chessTitle') : game.name,
            maxLines: 2,
            textAlign: TextAlign.center,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: palette.text, fontSize: 12),
          ),
        ],
      ),
      ),
    );
  }
}

class _EmptyBlock extends StatelessWidget {
  const _EmptyBlock({
    required this.palette,
    required this.icon,
    required this.title,
    required this.hint,
  });

  final Palette palette;
  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      radius: 16,
      child: Column(
        children: [
          Icon(icon, color: palette.textMuted, size: 26),
          const SizedBox(height: 8),
          Text(title, style: TextStyle(color: palette.text, fontSize: 13, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(
            hint,
            textAlign: TextAlign.center,
            style: TextStyle(color: palette.textMuted, fontSize: 11.5),
          ),
        ],
      ),
    );
  }
}

/// One active lobby: game name, status, seats and the actions this member can
/// take. The host decides what actually happens; a refused action shows up as a
/// snackbar from the chat screen's error handling.
class _LobbyTile extends StatelessWidget {
  const _LobbyTile({
    required this.lobby,
    required this.controller,
    required this.palette,
    required this.app,
  });

  final GameLobby lobby;
  final GameLobbyController controller;
  final Palette palette;
  final AppController app;

  @override
  Widget build(BuildContext context) {
    final me = controller.ws.clientId;
    final seat = lobby.seatOf(me);
    final admin = lobby.isAdmin(me);
    final canStart = admin && seat == 'player' && lobby.status == GameLobbyStatus.waiting &&
        lobby.players.length >= lobby.minPlayers;
    return Panel(
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
      radius: 16,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.sports_esports_outlined, size: 18, color: palette.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  lobby.gameLabel,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: palette.text, fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
              ),
              _StatusChip(status: lobby.status, palette: palette),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            [
              S.t('lobbyPlayers', {'n': '${lobby.players.length}/${lobby.maxPlayers}'}),
              if (lobby.queue.isNotEmpty) S.t('lobbyQueue', {'n': '${lobby.queue.length}'}),
              if (lobby.spectators.isNotEmpty)
                S.t('lobbySpectators', {'n': '${lobby.spectators.length}'}),
            ].join(' · '),
            style: TextStyle(color: palette.textMuted, fontSize: 11.5),
          ),
          const SizedBox(height: 4),
          Text(
            lobby.players.map((s) => s.clientId == me ? '${s.label} (${S.t('lobbyYou')})' : s.label).join(', '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: palette.text, fontSize: 11.5),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (lobby.gameId == 'chess')
                TextButton(
                  onPressed: () => showChessScreen(
                    context,
                    app: app,
                    roomId: lobby.roomId,
                    lobbyId: lobby.lobbyId,
                    spectate: seat == 'spectator',
                  ),
                  child: Text(S.t('chessTitle')),
                ),
              if (seat == null && lobby.joinable)
                TextButton(
                  onPressed: () {
                    if (lobby.isFull) {
                      controller.queue(lobby.lobbyId);
                    } else {
                      controller.join(lobby.lobbyId);
                    }
                  },
                  child: Text(lobby.isFull ? S.t('lobbyQueueJoin') : S.t('lobbyJoin')),
                ),
              if (seat != null)
                TextButton(
                  onPressed: () => controller.leave(lobby.lobbyId),
                  child: Text(S.t('lobbyLeave')),
                ),
              if (canStart)
                TextButton(
                  onPressed: () => controller.start(lobby.lobbyId),
                  child: Text(S.t('lobbyStart')),
                ),
              if (admin)
                TextButton(
                  onPressed: () => controller.delete(lobby.lobbyId),
                  child: Text(
                    S.t('lobbyDelete'),
                    style: TextStyle(color: palette.danger),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.status, required this.palette});

  final GameLobbyStatus status;
  final Palette palette;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      GameLobbyStatus.waiting => palette.accentSoft,
      GameLobbyStatus.full => palette.accent,
      GameLobbyStatus.playing => palette.accent,
      GameLobbyStatus.finished => palette.textMuted,
      GameLobbyStatus.cancelled => palette.danger,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(S.t(gameLobbyStatusKey(status)), style: TextStyle(color: color, fontSize: 10.5)),
    );
  }
}
