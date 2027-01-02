import 'dart:async';

import 'package:flutter/foundation.dart';

import '../app/app_controller.dart';
import '../models/game_lobby.dart';
import 'ws_service.dart';

/// The lobbies of one room, kept in step with the host.
///
/// No game logic lives here: this only creates, joins, queues, leaves, starts
/// and deletes lobbies, and mirrors what the host answers. The host enforces
/// every rule (capacity, admin rights, promotion from the queue), so a client
/// can never cheat its way into a seat.
class GameLobbyController extends ChangeNotifier {
  GameLobbyController({required this.ws, required this.roomId}) {
    _sub = ws.messages.listen(_onMessage);
    requestList();
  }

  final WsService ws;
  final String roomId;

  /// The app controller that owns [ws]; a game screen needs it for the palette
  /// and the settings.
  AppController? app;

  /// Lobbies of this room, oldest first.
  List<GameLobby> lobbies = const [];

  /// True once the host has answered a list request.
  bool loaded = false;

  StreamSubscription<Map<String, dynamic>>? _sub;
  bool _disposed = false;

  GameLobby? lobbyById(String lobbyId) {
    for (final lobby in lobbies) {
      if (lobby.lobbyId == lobbyId) return lobby;
    }
    return null;
  }

  void _onMessage(Map<String, dynamic> msg) {
    if (_disposed) return;
    final type = msg['type'];
    if (type == 'game_lobbies') {
      if (msg['roomId'] != roomId) return;
      final raw = msg['lobbies'];
      lobbies = raw is List
          ? [
              for (final item in raw)
                if (item is Map) GameLobby.fromJson(item.cast<String, dynamic>()),
            ]
          : const [];
      loaded = true;
      notifyListeners();
      return;
    }
    if (type == 'game_lobby_state' || type == 'game_lobby_created') {
      final raw = msg['lobby'];
      if (raw is! Map) return;
      final lobby = GameLobby.fromJson(raw.cast<String, dynamic>());
      if (lobby.roomId != roomId) return;
      final next = List<GameLobby>.of(lobbies);
      final index = next.indexWhere((l) => l.lobbyId == lobby.lobbyId);
      if (index < 0) {
        next.add(lobby);
      } else {
        next[index] = lobby;
      }
      lobbies = next;
      notifyListeners();
      return;
    }
    if (type == 'game_lobby_closed') {
      if (msg['roomId'] != roomId) return;
      lobbies = lobbies.where((l) => l.lobbyId != msg['lobbyId']).toList();
      notifyListeners();
    }
  }

  /// Asks the host for the current list (also called after a reconnect).
  bool requestList() => ws.send({'type': 'game_lobby_list', 'roomId': roomId});

  /// Creates a lobby for [gameId]; the creator becomes its admin and first
  /// player. Returns false when there is no connection.
  bool create(
    String gameId, {
    int? minPlayers,
    int? maxPlayers,
    Map<String, dynamic>? options,
  }) {
    return ws.send({
      'type': 'game_lobby_create',
      'roomId': roomId,
      'gameId': gameId,
      if (minPlayers != null) 'minPlayers': minPlayers,
      if (maxPlayers != null) 'maxPlayers': maxPlayers,
      if (options != null && options.isNotEmpty) 'options': options,
    });
  }

  /// Watches a table without taking a seat (chess spectators).
  bool watch(String lobbyId) =>
      ws.send({'type': 'game_lobby_watch', 'roomId': roomId, 'lobbyId': lobbyId});

  /// Takes a seat (or a place in the queue when the lobby is full).
  bool join(String lobbyId) =>
      ws.send({'type': 'game_lobby_join', 'roomId': roomId, 'lobbyId': lobbyId});

  /// Asks for a seat explicitly; the host queues when there is none free.
  bool queue(String lobbyId) =>
      ws.send({'type': 'game_lobby_queue', 'roomId': roomId, 'lobbyId': lobbyId});

  bool leave(String lobbyId) =>
      ws.send({'type': 'game_lobby_leave', 'roomId': roomId, 'lobbyId': lobbyId});

  /// Admin only; the host refuses everybody else.
  bool start(String lobbyId) =>
      ws.send({'type': 'game_lobby_start', 'roomId': roomId, 'lobbyId': lobbyId});

  /// Admin only; the host refuses everybody else.
  bool delete(String lobbyId) =>
      ws.send({'type': 'game_lobby_delete', 'roomId': roomId, 'lobbyId': lobbyId});

  @override
  void dispose() {
    _disposed = true;
    _sub?.cancel();
    super.dispose();
  }
}
