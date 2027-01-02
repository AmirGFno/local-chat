import 'package:flutter/material.dart';

import '../i18n/strings.dart';

/// A game the app ships with. The list is bundled so the games grid and the
/// lobby protocol are ready the day the first game lands; today it is empty.
class GameInfo {
  const GameInfo({
    required this.id,
    required this.name,
    required this.icon,
    this.minPlayers = 2,
    this.maxPlayers = 8,
  });

  /// Stable id the host stores in a lobby (`gameId`).
  final String id;
  final String name;
  final IconData icon;
  final int minPlayers;
  final int maxPlayers;
}

/// Every game bundled with this build.
const List<GameInfo> kBundledGames = <GameInfo>[
  GameInfo(
    id: 'chess',
    name: 'Chess',
    icon: Icons.grid_on_rounded,
    minPlayers: 2,
    maxPlayers: 2,
  ),
];

/// The game list entry for [id], or null when this build does not know it (an
/// older build, or a game that has not shipped).
GameInfo? gameInfoFor(String id) {
  for (final game in kBundledGames) {
    if (game.id == id) return game;
  }
  return null;
}

/// Lifecycle of one lobby, as the host keeps it.
enum GameLobbyStatus { waiting, full, playing, finished, cancelled }

/// Reads a status from the host. An unknown value is treated as [waiting].
GameLobbyStatus gameLobbyStatusFrom(Object? raw) => switch (raw) {
      'full' => GameLobbyStatus.full,
      'playing' => GameLobbyStatus.playing,
      'finished' => GameLobbyStatus.finished,
      'cancelled' => GameLobbyStatus.cancelled,
      _ => GameLobbyStatus.waiting,
    };

/// I18n key of a status label.
String gameLobbyStatusKey(GameLobbyStatus status) => switch (status) {
      GameLobbyStatus.waiting => 'lobbyWaiting',
      GameLobbyStatus.full => 'lobbyFull',
      GameLobbyStatus.playing => 'lobbyPlaying',
      GameLobbyStatus.finished => 'lobbyFinished',
      GameLobbyStatus.cancelled => 'lobbyCancelled',
    };

/// A member sitting in a lobby: a player, a queued player or a spectator.
class GameLobbySeat {
  const GameLobbySeat({required this.clientId, this.name});

  factory GameLobbySeat.fromJson(Map<String, dynamic> json) {
    return GameLobbySeat(
      clientId: json['clientId']?.toString() ?? '',
      name: json['name']?.toString(),
    );
  }

  final String clientId;
  final String? name;

  String get label => (name == null || name!.isEmpty) ? '…' : name!;
}

/// One lobby of a room, in the shape the host sends.
class GameLobby {
  const GameLobby({
    required this.lobbyId,
    required this.roomId,
    required this.gameId,
    required this.adminId,
    required this.minPlayers,
    required this.maxPlayers,
    required this.status,
    required this.players,
    required this.queue,
    required this.spectators,
    this.options = const {},
    this.createdAt = 0,
  });

  factory GameLobby.fromJson(Map<String, dynamic> json) {
    List<GameLobbySeat> seats(Object? raw) => raw is List
        ? [
            for (final item in raw)
              if (item is Map) GameLobbySeat.fromJson(item.cast<String, dynamic>()),
          ]
        : <GameLobbySeat>[];
    return GameLobby(
      lobbyId: json['lobbyId']?.toString() ?? '',
      roomId: json['roomId']?.toString() ?? '',
      gameId: json['gameId']?.toString() ?? '',
      adminId: json['adminId']?.toString() ?? '',
      minPlayers: (json['minPlayers'] as num?)?.toInt() ?? 2,
      maxPlayers: (json['maxPlayers'] as num?)?.toInt() ?? 8,
      status: gameLobbyStatusFrom(json['status']),
      players: seats(json['players']),
      queue: seats(json['queue']),
      spectators: seats(json['spectators']),
      options: json['options'] is Map
          ? (json['options'] as Map).map((key, value) => MapEntry(key.toString(), value))
          : const {},
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
    );
  }

  final String lobbyId;
  final String roomId;
  final String gameId;
  /// The member who created the lobby and starts or deletes it.
  final String adminId;
  final int minPlayers;
  final int maxPlayers;
  final GameLobbyStatus status;
  final List<GameLobbySeat> players;
  /// Members waiting for a free seat; the head is promoted when one frees up.
  final List<GameLobbySeat> queue;
  /// Members who watch: those who joined a running game, and the queue when the
  /// game starts.
  final List<GameLobbySeat> spectators;

  /// Game specific settings the table was created with (a time control, for
  /// chess). The host passes them straight through.
  final Map<String, dynamic> options;
  final int createdAt;

  /// Name of the game for this build, or the raw id when it is unknown.
  String get gameLabel {
    // A shipped game has a localised name; an unknown one falls back to its id.
    if (gameId == 'chess') return S.t('chessTitle');
    return gameInfoFor(gameId)?.name ?? gameId;
  }

  bool get isFull => players.length >= maxPlayers;

  /// 'player', 'queue', 'spectator' or null (not in this lobby).
  String? seatOf(String? clientId) {
    if (clientId == null) return null;
    if (players.any((p) => p.clientId == clientId)) return 'player';
    if (queue.any((p) => p.clientId == clientId)) return 'queue';
    if (spectators.any((p) => p.clientId == clientId)) return 'spectator';
    return null;
  }

  bool isAdmin(String? clientId) => clientId != null && adminId == clientId;

  /// True when somebody may still take a seat (or ask for one).
  bool get joinable => status == GameLobbyStatus.waiting || status == GameLobbyStatus.full;
}
