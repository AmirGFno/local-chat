// One chess game: the board, the clocks, the result, and the three ways to
// play it (against the computer, two players on this device, two devices over
// the room's WebSocket).
//
// The controller is shared by the phone layout and the desktop layout; they only
// draw it differently.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../services/ws_service.dart';
import 'chess_ai.dart';
import 'chess_board.dart';
import 'chess_engine.dart';

/// How a game is being played.
enum ChessMode {
  /// The start screen: pick a mode.
  idle,

  /// Against the bundled opponent.
  vsComputer,

  /// Two people passing one device.
  local,

  /// Two devices in a room, through the host.
  online,

  /// Watching somebody else's game.
  spectate,
}

/// A time control. `initialMs == 0` means no clock at all.
class ChessTimeControl {
  const ChessTimeControl({required this.initialMs, this.incrementMs = 0});

  final int initialMs;
  final int incrementMs;

  bool get isUnlimited => initialMs <= 0;

  String get label {
    if (isUnlimited) return '∞';
    final minutes = initialMs ~/ 60000;
    final seconds = (initialMs % 60000) ~/ 1000;
    final base = seconds == 0 ? '$minutes' : '$minutes+${(seconds / 60).toStringAsFixed(0)}';
    return incrementMs == 0 ? base : '$base+${incrementMs ~/ 1000}';
  }

  /// The presets offered before a game.
  static const List<(String, ChessTimeControl)> presets = [
    ('chessTimeBullet', ChessTimeControl(initialMs: 60 * 1000, incrementMs: 1000)),
    ('chessTimeBlitz', ChessTimeControl(initialMs: 3 * 60 * 1000, incrementMs: 2000)),
    ('chessTimeRapid', ChessTimeControl(initialMs: 10 * 60 * 1000, incrementMs: 5000)),
    ('chessTimeClassical', ChessTimeControl(initialMs: 30 * 60 * 1000)),
    ('chessTimeUnlimited', ChessTimeControl(initialMs: 0)),
  ];

  static ChessTimeControl fromId(String? id) {
    for (final (key, control) in presets) {
      if (key == id) return control;
    }
    return presets[1].$2;
  }

  Map<String, dynamic> toJson() => {'initialMs': initialMs, 'incrementMs': incrementMs};

  static ChessTimeControl fromJson(Object? raw) {
    if (raw is! Map) return presets[1].$2;
    final initial = (raw['initialMs'] as num?)?.toInt() ?? 0;
    final increment = (raw['incrementMs'] as num?)?.toInt() ?? 0;
    return ChessTimeControl(
      initialMs: initial.clamp(0, 4 * 60 * 60 * 1000),
      incrementMs: increment.clamp(0, 120 * 1000),
    );
  }
}

/// Who won, and why.
class ChessResult {
  const ChessResult({this.winner, this.reason = ChessEndReason.none, this.by = ''});

  /// Null for a draw.
  final ChessColor? winner;
  final ChessEndReason reason;

  /// The id of the member who ended it (a resignation, an agreement, a flag).
  final String by;

  bool get isDraw => winner == null;

  /// I18n key of the sentence shown under the board.
  String get messageKey => switch (reason) {
        ChessEndReason.checkmate => 'chessResultCheckmate',
        ChessEndReason.stalemate => 'chessResultStalemate',
        ChessEndReason.fiftyMove => 'chessResultFifty',
        ChessEndReason.threefold => 'chessResultThreefold',
        ChessEndReason.insufficientMaterial => 'chessResultMaterial',
        ChessEndReason.timeout => 'chessResultTimeout',
        ChessEndReason.resignation => 'chessResultResign',
        ChessEndReason.agreement => 'chessResultAgreement',
        ChessEndReason.abandoned => 'chessResultAbandoned',
        ChessEndReason.none => 'chessResultNone',
      };

  Map<String, dynamic> toJson() => {
        'winner': winner?.letter,
        'reason': reason.name,
        if (by.isNotEmpty) 'by': by,
      };

  static ChessResult? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final reason = ChessEndReason.values.firstWhere(
      (value) => value.name == raw['reason'],
      orElse: () => ChessEndReason.none,
    );
    return ChessResult(
      winner: ChessColor.fromLetter(raw['winner']?.toString()),
      reason: reason,
      by: raw['by']?.toString() ?? '',
    );
  }
}

/// The state the host keeps for one game and sends to everybody in the room.
class ChessWireState {
  const ChessWireState({
    required this.lobbyId,
    required this.fen,
    required this.moves,
    required this.whiteId,
    required this.blackId,
    required this.whiteMs,
    required this.blackMs,
    required this.incrementMs,
    required this.moveAt,
    this.result,
    this.drawOfferBy,
    this.rematchOfferBy,
    this.startedAt = 0,
  });

  final String lobbyId;
  final String fen;
  final List<ChessMove> moves;
  final String whiteId;
  final String blackId;
  final int whiteMs;
  final int blackMs;
  final int incrementMs;

  /// Host clock when the side to move started thinking.
  final int moveAt;
  final ChessResult? result;
  final String? drawOfferBy;
  final String? rematchOfferBy;
  final int startedAt;

  /// True when the host has closed the game out.
  bool get isOver => result != null;

  String? idOf(ChessColor color) => color == ChessColor.white ? whiteId : blackId;

  ChessColor? colorOf(String? clientId) {
    if (clientId == null) return null;
    if (clientId == whiteId) return ChessColor.white;
    if (clientId == blackId) return ChessColor.black;
    return null;
  }

  factory ChessWireState.fromJson(Map<String, dynamic> json) {
    final rawMoves = json['moves'];
    final clock = json['clock'];
    return ChessWireState(
      lobbyId: json['lobbyId']?.toString() ?? '',
      fen: json['fen']?.toString() ?? ChessPosition.startFen,
      moves: rawMoves is List
          ? [
              for (final item in rawMoves)
                if (ChessMove.fromJson(item) != null) ChessMove.fromJson(item)!,
            ]
          : const [],
      whiteId: json['whiteId']?.toString() ?? '',
      blackId: json['blackId']?.toString() ?? '',
      whiteMs: clock is Map ? (clock['w'] as num?)?.toInt() ?? 0 : 0,
      blackMs: clock is Map ? (clock['b'] as num?)?.toInt() ?? 0 : 0,
      incrementMs: clock is Map ? (clock['inc'] as num?)?.toInt() ?? 0 : 0,
      moveAt: (json['moveAt'] as num?)?.toInt() ?? 0,
      result: ChessResult.fromJson(json['result']),
      drawOfferBy: json['drawOfferBy']?.toString(),
      rematchOfferBy: json['rematchOfferBy']?.toString(),
      startedAt: (json['startedAt'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'lobbyId': lobbyId,
        'fen': fen,
        'moves': [for (final move in moves) move.toJson()],
        'whiteId': whiteId,
        'blackId': blackId,
        'clock': {'w': whiteMs, 'b': blackMs, 'inc': incrementMs},
        'moveAt': moveAt,
        if (result != null) 'result': result!.toJson(),
        if (drawOfferBy != null) 'drawOfferBy': drawOfferBy,
        if (rematchOfferBy != null) 'rematchOfferBy': rematchOfferBy,
        'startedAt': startedAt,
      };
}

/// The game in front of you.
class ChessGameController extends ChangeNotifier {
  ChessGameController({WsService? ws, this.roomId}) : _ws = ws {
    _sub = _ws?.messages.listen(_onMessage);
  }

  final WsService? _ws;
  final String? roomId;

  /// The table this device sits at, once it joins one (or watches one).
  String? lobbyId;
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _clock;
  bool _disposed = false;

  // ------------------------------------------------------------------ state

  ChessPosition position = ChessPosition.initial();
  ChessMode mode = ChessMode.idle;

  /// The side this device plays (online), or the side at the bottom of the
  /// board when only one person is looking (against the computer).
  ChessColor myColor = ChessColor.white;

  ChessDifficulty difficulty = ChessDifficulty.medium;
  ChessTimeControl timeControl = ChessTimeControl.presets[1].$2;
  ChessBoardThemeId boardId = ChessBoardThemeId.walnut;

  /// Remaining time on each clock in milliseconds (0 when there is no clock).
  int whiteMs = 0;
  int blackMs = 0;

  /// Host-clock time when the current turn started.
  int turnStartedAt = 0;

  bool thinking = false;
  bool showCoordinates = true;
  bool autoFlip = true;

  /// The result, once the game is over.
  ChessResult? result;

  /// The last move that produced the position, for the highlight.
  ChessMove? get lastMove => position.lastMove;

  /// Every played move, for the move list.
  List<ChessMove> get moves => position.playedMoves;

  /// Checkmate / stalemate / draws, computed on the board.
  ChessStatus get status => position.status();

  /// True when the game is over: the host closed it out, or the board is
  /// finished (a position that came over the wire can be mate already).
  bool get isOver => result != null || position.status().isOver;

  /// True when the game is timed (an online game takes it from the host).
  bool get hasClock {
    final wire = _wire;
    if (mode == ChessMode.online || mode == ChessMode.spectate) {
      if (wire == null) return false;
      return wire.whiteMs > 0 || wire.blackMs > 0;
    }
    return !timeControl.isUnlimited;
  }

  /// True when this device may move the piece right now.
  bool get canMove {
    switch (mode) {
      case ChessMode.idle:
        return false;
      case ChessMode.spectate:
        return false;
      case ChessMode.vsComputer:
        return !isOver && !thinking && position.turn == myColor;
      case ChessMode.local:
        return !isOver;
      case ChessMode.online:
        return !isOver && position.turn == myColor;
    }
  }

  /// The side at the bottom of the board.
  bool get flipped {
    if (mode == ChessMode.local && autoFlip) return position.turn == ChessColor.black;
    return myColor == ChessColor.black;
  }

  // Online bookkeeping.
  ChessWireState? _wire;
  ChessWireState? get wire => _wire;
  String? drawOfferBy;
  String? rematchOfferBy;

  /// A message for the status line ("waiting for the host", "your opponent
  /// offered a draw", …), already localised by the screen.
  String? noticeKey;

  // ------------------------------------------------------------- starting

  /// A game against the bundled opponent.
  void startVsComputer({
    ChessDifficulty? level,
    ChessColor? side,
    ChessTimeControl? control,
    ChessBoardThemeId? board,
  }) {
    _resetBoard();
    mode = ChessMode.vsComputer;
    difficulty = level ?? difficulty;
    myColor = side ?? ChessColor.white;
    timeControl = control ?? timeControl;
    boardId = board ?? boardId;
    _startClocks();
    notifyListeners();
    if (myColor == ChessColor.black) _scheduleAiMove();
  }

  /// Two players on this device: no undo, and the board may turn round after
  /// every move so each player reads it from their own side.
  void startLocal({ChessTimeControl? control, ChessBoardThemeId? board, bool? flip}) {
    _resetBoard();
    mode = ChessMode.local;
    timeControl = control ?? timeControl;
    boardId = board ?? boardId;
    autoFlip = flip ?? autoFlip;
    _startClocks();
    notifyListeners();
  }

  /// Joins an online game as a player or a watcher.
  void attachOnline(ChessWireState state, {required bool spectate}) {
    mode = spectate ? ChessMode.spectate : ChessMode.online;
    lobbyId = state.lobbyId;
    _applyWire(state);
    notifyListeners();
  }

  /// Sits at (or watches) a table. The host answers with the game state, which
  /// arrives through [WsService] and is applied by [_onMessage].
  void enterTable(String tableId, {required bool spectate}) {
    lobbyId = tableId;
    mode = spectate ? ChessMode.spectate : ChessMode.online;
    notifyListeners();
  }

  /// Back to the start screen.
  void leaveTable() {
    if (mode == ChessMode.online) abort();
    mode = ChessMode.idle;
    lobbyId = null;
    position = ChessPosition.initial();
    result = null;
    noticeKey = null;
    _wire = null;
    _clock?.cancel();
    _clock = null;
    notifyListeners();
  }

  void setBoard(ChessBoardThemeId id) {
    boardId = id;
    notifyListeners();
  }

  void setDifficulty(ChessDifficulty level) {
    difficulty = level;
    notifyListeners();
  }

  void setTimeControl(ChessTimeControl control) {
    timeControl = control;
    notifyListeners();
  }

  void setShowCoordinates(bool value) {
    showCoordinates = value;
    notifyListeners();
  }

  void setAutoFlip(bool value) {
    autoFlip = value;
    notifyListeners();
  }

  void _resetBoard() {
    position = ChessPosition.initial();
    result = null;
    noticeKey = null;
    drawOfferBy = null;
    rematchOfferBy = null;
    _wire = null;
    whiteMs = timeControl.initialMs;
    blackMs = timeControl.initialMs;
    turnStartedAt = 0;
  }

  void _startClocks() {
    if (timeControl.isUnlimited) {
      whiteMs = 0;
      blackMs = 0;
      _clock?.cancel();
      _clock = null;
      return;
    }
    whiteMs = timeControl.initialMs;
    blackMs = timeControl.initialMs;
    turnStartedAt = DateTime.now().millisecondsSinceEpoch;
    _clock?.cancel();
    _clock = Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
  }

  int get _now => _ws?.referenceNow() ?? DateTime.now().millisecondsSinceEpoch;

  bool _timeoutClaimed = false;

  void _tick() {
    if (_disposed) return;
    if (isOver) {
      _clock?.cancel();
      _clock = null;
      return;
    }
    if (!hasClock) return;
    final side = position.turn;
    final left = remainingMs(side);
    if (left > 0) {
      // Only the clock text changes; a redraw every quarter second is cheap.
      notifyListeners();
      return;
    }
    if (mode == ChessMode.online) {
      // The host decides: claim the flag, once.
      if (_timeoutClaimed) return;
      _timeoutClaimed = true;
      _send({
        'action': 'finish',
        'winner': side.other.letter,
        'reason': ChessEndReason.timeout.name,
      });
      notifyListeners();
      return;
    }
    _flag(side);
    notifyListeners();
  }

  /// Milliseconds left on [color]'s clock, ticking down for the side to move.
  int remainingMs(ChessColor color) {
    final wire = _wire;
    if ((mode == ChessMode.online || mode == ChessMode.spectate) && wire != null) {
      final base = color == ChessColor.white ? wire.whiteMs : wire.blackMs;
      if (base <= 0) return 0;
      final elapsed = position.turn == color ? _now - wire.moveAt : 0;
      return (base - elapsed).clamp(0, base);
    }
    if (!hasClock) return 0;
    if (isOver) return color == ChessColor.white ? whiteMs : blackMs;
    final base = color == ChessColor.white ? whiteMs : blackMs;
    if (base <= 0) return 0;
    final elapsed = position.turn == color && turnStartedAt > 0 ? _now - turnStartedAt : 0;
    return (base - elapsed).clamp(0, base);
  }

  void _flag(ChessColor loser) {
    whiteMs = loser == ChessColor.white ? 0 : remainingMs(ChessColor.white);
    blackMs = loser == ChessColor.black ? 0 : remainingMs(ChessColor.black);
    result = ChessResult(winner: loser.other, reason: ChessEndReason.timeout);
    _clock?.cancel();
    _clock = null;
  }

  // -------------------------------------------------------------- playing

  /// Plays [move] if it is legal and it is this device's turn. Returns false
  /// when it was refused.
  bool play(ChessMove move) {
    if (!canMove) return false;
    final legal = position.legalMoves();
    ChessMove? match;
    for (final candidate in legal) {
      if (candidate.from == move.from &&
          candidate.to == move.to &&
          (move.promotion == null || candidate.promotion == move.promotion)) {
        match = candidate;
        break;
      }
    }
    if (match == null) return false;
    _apply(match);
    if (mode == ChessMode.online) _sendMove(match);
    if (mode == ChessMode.vsComputer) _scheduleAiMove();
    notifyListeners();
    return true;
  }

  /// Applies a move locally, updating the clocks and the result.
  void _apply(ChessMove move) {
    // Give the mover their increment, then start the opponent's clock.
    if (!timeControl.isUnlimited && turnStartedAt > 0) {
      final spent = (_now - turnStartedAt).clamp(0, 1 << 40);
      final left = ((position.turn == ChessColor.white ? whiteMs : blackMs) - spent + timeControl.incrementMs)
          .clamp(0, timeControl.initialMs + timeControl.incrementMs * 200);
      if (position.turn == ChessColor.white) {
        whiteMs = left;
      } else {
        blackMs = left;
      }
      turnStartedAt = _now;
    }
    position.makeMove(move);
    _refreshResult(fromBoard: true);
  }

  void _refreshResult({bool fromBoard = false}) {
    final state = position.status();
    if (state.isOver) {
      result = ChessResult(winner: state.winner, reason: state.reason);
      _clock?.cancel();
      _clock = null;
    } else if (fromBoard) {
      result = null;
    }
  }

  /// The AI answers for the side it plays.
  void _scheduleAiMove() {
    if (mode != ChessMode.vsComputer) return;
    if (isOver) return;
    if (position.turn == myColor) return;
    thinking = true;
    notifyListeners();
    // Let the frame that shows "thinking" paint before the search blocks.
    Future<void>.delayed(const Duration(milliseconds: 30), () {
      if (_disposed || !thinking) return;
      final ai = ChessAi(difficulty: difficulty);
      final choice = ai.choose(position.copy());
      thinking = false;
      if (choice.move == null) {
        _refreshResult(fromBoard: true);
        notifyListeners();
        return;
      }
      _apply(choice.move!);
      notifyListeners();
    });
  }

  /// Takes back the last move. Only against the computer, and only while it is
  /// your turn: a local game has no undo (as asked for), and an online game
  /// belongs to both players.
  bool undo() {
    if (mode != ChessMode.vsComputer) return false;
    if (thinking || isOver) return false;
    if (position.playedMoves.isEmpty) return false;
    if (position.turn == myColor) {
      // Undo the opponent's answer and your own move.
      position.undo();
      if (position.playedMoves.isNotEmpty && position.turn != myColor) position.undo();
    } else {
      position.undo();
    }
    _refreshResult(fromBoard: true);
    notifyListeners();
    return true;
  }

  /// A move suggestion for the side to move.
  ChessMove? hint() {
    if (isOver) return null;
    final choice = ChessAi(difficulty: ChessDifficulty.hard).choose(position.copy());
    return choice.move;
  }

  // --------------------------------------------------------------- endings

  void resign() {
    if (isOver) return;
    result = ChessResult(winner: position.turn.other, reason: ChessEndReason.resignation);
    _clock?.cancel();
    _clock = null;
    if (mode == ChessMode.online) {
      _send({'action': 'resign'});
    }
    notifyListeners();
  }

  void offerDraw() {
    if (isOver) return;
    if (mode == ChessMode.online) {
      _send({'action': 'draw_offer'});
      noticeKey = 'chessDrawOffered';
    } else {
      // Against the computer or on one device, the offer is only accepted by
      // agreement: the screen asks the other person, and a computer never
      // agrees to a draw it is winning.
      noticeKey = 'chessDrawOfferLocal';
    }
    notifyListeners();
  }

  void acceptDraw({bool send = true}) {
    if (isOver) return;
    result = const ChessResult(reason: ChessEndReason.agreement);
    _clock?.cancel();
    _clock = null;
    if (mode == ChessMode.online && send) _send({'action': 'draw_accept'});
    notifyListeners();
  }

  void declineDraw({bool send = true}) {
    drawOfferBy = null;
    noticeKey = null;
    if (mode == ChessMode.online && send) _send({'action': 'draw_decline'});
    notifyListeners();
  }

  /// Starts the next game with the same opponent (and the colours swapped).
  void requestRematch() {
    if (mode != ChessMode.online) {
      // Locally the screen simply starts a new game.
      if (mode == ChessMode.vsComputer) {
        startVsComputer(side: myColor == ChessColor.white ? ChessColor.black : ChessColor.white);
      } else {
        startLocal();
      }
      return;
    }
    _send({'action': 'rematch'});
    noticeKey = 'chessRematchAsked';
    notifyListeners();
  }

  /// Gives up the game (leaving the room, closing the screen).
  void abort() {
    if (mode == ChessMode.online && !isOver) _send({'action': 'abort'});
  }

  /// The finished game as text, for the copy button (a minimal PGN).
  String pgn() {
    final buffer = StringBuffer();
    final resultText = switch (result?.winner) {
      ChessColor.white => '1-0',
      ChessColor.black => '0-1',
      null => result != null ? '1/2-1/2' : '*',
    };
    buffer.writeln('[Event "L Chat"]');
    buffer.writeln('[Site "LAN"]');
    buffer.writeln('[Date "${DateTime.now().toIso8601String().substring(0, 10)}"]');
    buffer.writeln('[White "${myColor == ChessColor.white ? 'me' : 'opponent'}"]');
    buffer.writeln('[Black "${myColor == ChessColor.black ? 'me' : 'opponent'}"]');
    buffer.writeln('[Result "$resultText"]');
    buffer.writeln();
    final sans = position.sanHistory;
    for (var i = 0; i < sans.length; i += 2) {
      final number = i ~/ 2 + 1;
      final white = sans[i];
      final black = i + 1 < sans.length ? ' ${sans[i + 1]}' : '';
      buffer.write('$number. $white$black ');
    }
    buffer.write(resultText);
    return buffer.toString();
  }

  // ---------------------------------------------------------------- online

  void _send(Map<String, dynamic> body) {
    final ws = _ws;
    if (ws == null || roomId == null || lobbyId == null) return;
    ws.send({
      'type': 'chess_command',
      'roomId': roomId,
      'lobbyId': lobbyId,
      ...body,
    });
  }

  void _sendMove(ChessMove move) {
    final ws = _ws;
    if (ws == null || roomId == null || lobbyId == null) return;
    ws.send({
      'type': 'chess_move',
      'roomId': roomId,
      'lobbyId': lobbyId,
      'from': move.from,
      'to': move.to,
      if (move.promotion != null) 'promo': move.promotion!.letter.toLowerCase(),
      'san': move.san ?? position.sanFor(move),
      'fen': position.fen,
      if (position.status().isOver)
        'result': {'reason': '${position.status().reason.name}'},
    });
  }

  void _onMessage(Map<String, dynamic> msg) {
    if (_disposed) return;
    final type = msg['type'];
    if (type != 'chess_state' && type != 'game_lobby_state') return;
    if (msg['roomId'] != null && roomId != null && msg['roomId'] != roomId) return;
    // `chess_state` carries the game; `game_lobby_state` carries it inside the
    // lobby when the host includes it.
    Map<String, dynamic>? raw;
    if (type == 'chess_state') {
      final state = msg['chess'];
      if (state is Map) raw = state.cast<String, dynamic>();
    } else {
      final lobby = msg['lobby'];
      if (lobby is Map) {
        final chess = lobby['chess'];
        if (chess is Map) raw = chess.cast<String, dynamic>();
      }
    }
    if (raw == null) return;
    final state = ChessWireState.fromJson(raw);
    if (lobbyId != null && state.lobbyId.isNotEmpty && state.lobbyId != lobbyId) return;
    _applyWire(state);
    notifyListeners();
  }

  /// One repeating timer is enough to animate the clock of an online game.
  void _ensureTick() {
    if (_clock != null && _clock!.isActive) return;
    _clock = Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
  }

  void _applyWire(ChessWireState state) {
    _wire = state;
    // Rebuild the board from the move list, so both devices agree exactly.
    final rebuilt = ChessPosition.initial();
    for (final move in state.moves) {
      final legal = rebuilt.legalMoves();
      ChessMove? match;
      for (final candidate in legal) {
        if (candidate.from == move.from && candidate.to == move.to) {
          if (move.promotion == null || candidate.promotion == move.promotion) {
            match = candidate;
            break;
          }
        }
      }
      if (match == null) break;
      rebuilt.makeMove(match);
    }
    position = rebuilt;
    whiteMs = state.whiteMs;
    blackMs = state.blackMs;
    turnStartedAt = state.moveAt;
    _timeoutClaimed = false;
    myColor = state.colorOf(_ws?.clientId) ?? myColor;
    drawOfferBy = state.drawOfferBy;
    rematchOfferBy = state.rematchOfferBy;
    result = state.result;
    _refreshResult();
    if (result != null) {
      _clock?.cancel();
      _clock = null;
    } else if (mode == ChessMode.online || mode == ChessMode.spectate) {
      _ensureTick();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _clock?.cancel();
    _sub?.cancel();
    super.dispose();
  }
}

/// The board sets, as an enum so the picker and the settings survive a restart.
enum ChessBoardThemeId {
  walnut,
  midnight,
  mint;

  ChessBoardTheme get theme => switch (this) {
        ChessBoardThemeId.walnut => ChessBoardTheme.walnut,
        ChessBoardThemeId.midnight => ChessBoardTheme.midnight,
        ChessBoardThemeId.mint => ChessBoardTheme.mint,
      };

  String get labelKey => 'chessBoard${name[0].toUpperCase()}${name.substring(1)}';

  static ChessBoardThemeId fromName(String? raw) => switch (raw) {
        'midnight' => midnight,
        'mint' => mint,
        _ => walnut,
      };
}

/// Small helpers shared by the screens.
String formatChessClock(int milliseconds) {
  final clamped = milliseconds < 0 ? 0 : milliseconds;
  final totalSeconds = clamped ~/ 1000;
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  if (clamped < 20000) {
    // Under twenty seconds the tenth of a second matters.
    final tenths = (clamped % 1000) ~/ 100;
    return '$minutes:${seconds.toString().padLeft(2, '0')}.$tenths';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// The JSON body of a lobby that plays chess (used when creating one).
Map<String, dynamic> chessLobbyOptions(ChessTimeControl control) => {
      'timeControl': control.toJson(),
    };

/// Debug helper: the state as one line, for the tests.
String describeChessState(ChessWireState state) => jsonEncode(state.toJson());
