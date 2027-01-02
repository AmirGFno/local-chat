// The opponent: a small alpha-beta search over [ChessPosition].
//
// It searches a few plies with a capture-only quiescence extension, so it does
// not hang pieces at the horizon, and orders moves by capture value. Strength
// grows with [ChessDifficulty]; a node budget keeps a slow device responsive.
// Everything is deterministic except the deliberate jitter of the easier
// levels, so a test can check that the AI takes a free queen and avoids a
// blunder.

import 'dart:math';

import 'chess_engine.dart';

/// How hard the opponent thinks.
enum ChessDifficulty {
  easy,
  medium,
  hard,
  expert;

  /// Plies of the main search.
  int get depth => switch (this) {
        easy => 1,
        medium => 2,
        hard => 3,
        expert => 4,
      };

  /// Node budget for the whole move, so a slow device stays responsive.
  int get nodeBudget => switch (this) {
        easy => 20000,
        medium => 60000,
        hard => 200000,
        expert => 600000,
      };

  String get key => switch (this) {
        easy => 'chessDifficultyEasy',
        medium => 'chessDifficultyMedium',
        hard => 'chessDifficultyHard',
        expert => 'chessDifficultyExpert',
      };

  static ChessDifficulty fromName(String? raw) => switch (raw) {
        'easy' => easy,
        'hard' => hard,
        'expert' => expert,
        _ => medium,
      };
}

/// A chosen move and what the search thought of it (shown in the hint line).
class ChessAiChoice {
  const ChessAiChoice(this.move, {this.score = 0, this.nodes = 0, this.depth = 0});

  final ChessMove? move;
  final int score;
  final int nodes;
  final int depth;
}

/// Piece-square tables, from white's point of view, indexed `rank * 8 + file`
/// with rank 0 = rank 1 (the first array below is rank 1, the last is rank 8).
const List<List<int>> _pawnTable = [
  [0, 0, 0, 0, 0, 0, 0, 0],
  [5, 10, 10, -20, -20, 10, 10, 5],
  [5, -5, -10, 0, 0, -10, -5, 5],
  [0, 0, 0, 20, 20, 0, 0, 0],
  [5, 5, 10, 25, 25, 10, 5, 5],
  [10, 10, 20, 30, 30, 20, 10, 10],
  [50, 50, 50, 50, 50, 50, 50, 50],
  [0, 0, 0, 0, 0, 0, 0, 0],
];

const List<List<int>> _knightTable = [
  [-50, -40, -30, -30, -30, -30, -40, -50],
  [-40, -20, 0, 5, 5, 0, -20, -40],
  [-30, 5, 10, 15, 15, 10, 5, -30],
  [-30, 0, 15, 20, 20, 15, 0, -30],
  [-30, 5, 15, 20, 20, 15, 5, -30],
  [-30, 0, 10, 15, 15, 10, 0, -30],
  [-40, -20, 0, 0, 0, 0, -20, -40],
  [-50, -40, -30, -30, -30, -30, -40, -50],
];

const List<List<int>> _bishopTable = [
  [-20, -10, -10, -10, -10, -10, -10, -20],
  [-10, 5, 0, 0, 0, 0, 5, -10],
  [-10, 10, 10, 10, 10, 10, 10, -10],
  [-10, 0, 10, 10, 10, 10, 0, -10],
  [-10, 5, 5, 10, 10, 5, 5, -10],
  [-10, 0, 5, 10, 10, 5, 0, -10],
  [-10, 0, 0, 0, 0, 0, 0, -10],
  [-20, -10, -10, -10, -10, -10, -10, -20],
];

const List<List<int>> _rookTable = [
  [0, 0, 0, 5, 5, 0, 0, 0],
  [-5, 0, 0, 0, 0, 0, 0, -5],
  [-5, 0, 0, 0, 0, 0, 0, -5],
  [-5, 0, 0, 0, 0, 0, 0, -5],
  [-5, 0, 0, 0, 0, 0, 0, -5],
  [-5, 0, 0, 0, 0, 0, 0, -5],
  [5, 10, 10, 10, 10, 10, 10, 5],
  [0, 0, 0, 0, 0, 0, 0, 0],
];

const List<List<int>> _queenTable = [
  [-20, -10, -10, -5, -5, -10, -10, -20],
  [-10, 0, 5, 0, 0, 0, 0, -10],
  [-10, 5, 5, 5, 5, 5, 0, -10],
  [0, 0, 5, 5, 5, 5, 0, -5],
  [-5, 0, 5, 5, 5, 5, 0, -5],
  [-10, 0, 5, 5, 5, 5, 0, -10],
  [-10, 0, 0, 0, 0, 0, 0, -10],
  [-20, -10, -10, -5, -5, -10, -10, -20],
];

const List<List<int>> _kingMidTable = [
  [20, 30, 10, 0, 0, 10, 30, 20],
  [20, 20, 0, 0, 0, 0, 20, 20],
  [-10, -20, -20, -20, -20, -20, -20, -10],
  [-20, -30, -30, -40, -40, -30, -30, -20],
  [-30, -40, -40, -50, -50, -40, -40, -30],
  [-30, -40, -40, -50, -50, -40, -40, -30],
  [-30, -40, -40, -50, -50, -40, -40, -30],
  [-30, -40, -40, -50, -50, -40, -40, -30],
];

const List<List<int>> _kingEndTable = [
  [-50, -30, -30, -30, -30, -30, -30, -50],
  [-30, -30, 0, 0, 0, 0, -30, -30],
  [-30, -10, 20, 30, 30, 20, -10, -30],
  [-30, -10, 30, 40, 40, 30, -10, -30],
  [-30, -10, 30, 40, 40, 30, -10, -30],
  [-30, -10, 20, 30, 30, 20, -10, -30],
  [-30, -20, -10, 0, 0, -10, -20, -30],
  [-50, -40, -30, -20, -20, -30, -40, -50],
];

/// Static evaluation in centipawns, positive when white is better.
int evaluate(ChessPosition position) {
  var score = 0;
  var material = 0;
  for (final piece in position.squares) {
    if (piece == null || piece.type == ChessPieceType.king) continue;
    material += piece.type.centipawns;
  }
  final endgame = material < 2600;
  for (var square = 0; square < 64; square++) {
    final piece = position.squares[square];
    if (piece == null) continue;
    final white = piece.color == ChessColor.white;
    // Mirror the table for black.
    final tableSquare = white ? square : (square ^ 56);
    final table = switch (piece.type) {
      ChessPieceType.pawn => _pawnTable,
      ChessPieceType.knight => _knightTable,
      ChessPieceType.bishop => _bishopTable,
      ChessPieceType.rook => _rookTable,
      ChessPieceType.queen => _queenTable,
      ChessPieceType.king => endgame ? _kingEndTable : _kingMidTable,
    };
    final positional = table[tableSquare >> 3][tableSquare & 7];
    final value = piece.type.centipawns + positional;
    score += white ? value : -value;
  }
  return score;
}

/// The search itself.
class ChessAi {
  ChessAi({ChessDifficulty difficulty = ChessDifficulty.medium, Random? random})
      : _difficulty = difficulty,
        _random = random ?? Random();

  final ChessDifficulty _difficulty;
  final Random _random;

  int _nodes = 0;
  int _budget = 0;
  bool _outOfBudget = false;

  /// Picks a move for the side to move, or null when the game is over.
  ChessAiChoice choose(ChessPosition position) {
    final legal = position.legalMoves();
    if (legal.isEmpty) return const ChessAiChoice(null);
    _nodes = 0;
    _budget = _difficulty.nodeBudget;
    _outOfBudget = false;

    // The easiest level plays a mostly random move, with a fondness for
    // captures, so a beginner can win.
    if (_difficulty == ChessDifficulty.easy) {
      final captures = legal.where((move) => move.captured != null).toList();
      final pick = captures.isNotEmpty && _random.nextDouble() < 0.45
          ? captures[_random.nextInt(captures.length)]
          : legal[_random.nextInt(legal.length)];
      return ChessAiChoice(pick, nodes: legal.length, depth: 1);
    }

    final maximizing = position.turn == ChessColor.white;
    _orderMoves(legal);
    var best = legal.first;
    var bestScore = maximizing ? -1000000.0 : 1000000.0;
    var completedDepth = 0;

    // Iterative deepening: a deeper result is kept only when it finished.
    for (var depth = 1; depth <= _difficulty.depth; depth++) {
      var depthBest = best;
      var depthScore = maximizing ? -1000000.0 : 1000000.0;
      for (final move in legal) {
        position.makeMove(move, annotate: false);
        final score = _search(position, depth - 1, -1000000, 1000000, !maximizing);
        position.undo();
        if (_outOfBudget) break;
        // A pinch of jitter keeps the easier levels from repeating themselves.
        final jitter = _difficulty == ChessDifficulty.medium
            ? (_random.nextDouble() - 0.5) * 24
            : (_random.nextDouble() - 0.5) * 8;
        final adjusted = score + jitter;
        if (maximizing ? adjusted > depthScore : adjusted < depthScore) {
          depthScore = adjusted;
          depthBest = move;
        }
      }
      if (_outOfBudget) break;
      best = depthBest;
      bestScore = depthScore;
      completedDepth = depth;
      if (bestScore.abs() > 500000) break; // a forced mate was found
    }
    return ChessAiChoice(best, score: bestScore.round(), nodes: _nodes, depth: completedDepth);
  }

  int _search(ChessPosition position, int depth, int alpha, int beta, bool maximizing) {
    _nodes++;
    if (_nodes > _budget) {
      _outOfBudget = true;
      return evaluate(position);
    }

    // A fifty-move draw scores as zero from either side, so the search avoids
    // it when it is better and seeks it when it is worse. (The repetition
    // table is not maintained inside the search, see makeMove.)
    if (position.halfmoveClock >= 100) return 0;

    final legal = position.legalMoves();
    if (legal.isEmpty) {
      if (position.isInCheck()) return maximizing ? -900000 - depth : 900000 + depth;
      return 0;
    }
    if (depth <= 0) return _quiescence(position, alpha, beta, maximizing, 3);

    _orderMoves(legal);
    if (maximizing) {
      var best = -1000000;
      for (final move in legal) {
        position.makeMove(move, annotate: false);
        final score = _search(position, depth - 1, alpha, beta, false);
        position.undo();
        if (score > best) best = score;
        if (best > alpha) alpha = best;
        if (alpha >= beta) break;
        if (_outOfBudget) break;
      }
      return best;
    }
    var best = 1000000;
    for (final move in legal) {
      position.makeMove(move, annotate: false);
      final score = _search(position, depth - 1, alpha, beta, true);
      position.undo();
      if (score < best) best = score;
      if (best < beta) beta = best;
      if (alpha >= beta) break;
      if (_outOfBudget) break;
    }
    return best;
  }

  /// Searches only captures (and promotions) for a few more plies, so the
  /// evaluation does not see a half-finished exchange.
  int _quiescence(ChessPosition position, int alpha, int beta, bool maximizing, int plies) {
    _nodes++;
    if (_nodes > _budget) {
      _outOfBudget = true;
      return evaluate(position);
    }
    final standPat = evaluate(position);
    if (plies <= 0) return standPat;
    if (maximizing) {
      if (standPat >= beta) return standPat;
      var best = standPat;
      if (best > alpha) alpha = best;
      for (final move in _captures(position)) {
        position.makeMove(move, annotate: false);
        final score = _quiescence(position, alpha, beta, false, plies - 1);
        position.undo();
        if (score > best) best = score;
        if (best > alpha) alpha = best;
        if (alpha >= beta) break;
        if (_outOfBudget) break;
      }
      return best;
    }
    if (standPat <= alpha) return standPat;
    var best = standPat;
    if (best < beta) beta = best;
    for (final move in _captures(position)) {
      position.makeMove(move, annotate: false);
      final score = _quiescence(position, alpha, beta, true, plies - 1);
      position.undo();
      if (score < best) best = score;
      if (best < beta) beta = best;
      if (alpha >= beta) break;
      if (_outOfBudget) break;
    }
    return best;
  }

  List<ChessMove> _captures(ChessPosition position) {
    final moves = [
      for (final move in position.legalMoves())
        if (move.captured != null || move.promotion != null) move,
    ];
    _orderMoves(moves);
    return moves;
  }

  /// Captures first, then promotions: the search finds the good moves sooner.
  void _orderMoves(List<ChessMove> moves) {
    int score(ChessMove move) {
      var value = 0;
      if (move.captured != null) {
        value += 10 * move.captured!.type.centipawns -
            (move.piece?.type.centipawns ?? 0);
      }
      if (move.promotion != null) value += 800;
      if (move.isCastle) value += 60;
      return value;
    }

    moves.sort((a, b) => score(b).compareTo(score(a)));
  }
}
