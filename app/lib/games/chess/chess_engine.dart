// A complete chess rules engine (move generation, checks, checkmate, draws,
// FEN, SAN) in plain Dart: no dependency on Flutter, so it is unit-testable and
// can also run on the host side.
//
// Squares are 0..63, a1 = 0, h8 = 63 (`rank * 8 + file`, rank 0 = rank 1). White
// moves towards higher indices.
//
// The rules implemented here are validated by the perft tests in
// app/test/chess_engine_test.dart (start position and the classic "Kiwipete"
// and endgame positions), so a wrong generator shows up immediately.

/// Which side a piece belongs to.
enum ChessColor {
  white,
  black;

  ChessColor get other => this == white ? black : white;

  /// `w` or `b`, as FEN and the wire protocol use.
  String get letter => this == white ? 'w' : 'b';

  static ChessColor? fromLetter(String? raw) => switch (raw) {
        'w' || 'W' => white,
        'b' || 'B' => black,
        _ => null,
      };
}

/// The six piece types.
enum ChessPieceType {
  pawn,
  knight,
  bishop,
  rook,
  queen,
  king;

  /// Upper-case type letter: P N B R Q K.
  String get letter => switch (this) {
        pawn => 'P',
        knight => 'N',
        bishop => 'B',
        rook => 'R',
        queen => 'Q',
        king => 'K',
      };

  /// The value used by the evaluation, in centipawns (the king is priceless).
  int get centipawns => switch (this) {
        pawn => 100,
        knight => 320,
        bishop => 330,
        rook => 500,
        queen => 900,
        king => 20000,
      };

  static ChessPieceType? fromLetter(String letter) {
    for (final type in ChessPieceType.values) {
      if (type.letter == letter.toUpperCase()) return type;
    }
    return null;
  }
}

/// One piece on the board.
class ChessPiece {
  const ChessPiece(this.color, this.type);

  final ChessColor color;
  final ChessPieceType type;

  /// `P` for a white pawn, `p` for a black one (FEN style).
  String get fenChar => color == ChessColor.white ? type.letter : type.letter.toLowerCase();

  @override
  bool operator ==(Object other) =>
      other is ChessPiece && other.color == color && other.type == type;

  @override
  int get hashCode => Object.hash(color, type);

  @override
  String toString() => fenChar;

  static ChessPiece? fromFenChar(String char) {
    final type = ChessPieceType.fromLetter(char);
    if (type == null) return null;
    final white = char == char.toUpperCase();
    return ChessPiece(white ? ChessColor.white : ChessColor.black, type);
  }
}

/// Castling rights, as bits.
abstract final class Castling {
  static const int whiteKingSide = 1;
  static const int whiteQueenSide = 2;
  static const int blackKingSide = 4;
  static const int blackQueenSide = 8;
  static const int all = 15;

  static int forColor(ChessColor color) => color == ChessColor.white
      ? whiteKingSide | whiteQueenSide
      : blackKingSide | blackQueenSide;
}

/// One move. The generator fills in the derived fields; a move that arrives
/// from the network only carries `from`, `to` and `promotion` and is matched
/// against the generated legal moves (which is how the receiving device
/// validates it).
class ChessMove {
  const ChessMove(
    this.from,
    this.to, {
    this.promotion,
    this.piece,
    this.captured,
    this.isEnPassant = false,
    this.isCastle = false,
    this.isDoublePush = false,
    this.san,
  });

  final int from;
  final int to;
  final ChessPieceType? promotion;

  /// The moving piece (null on a move that only came off the wire).
  final ChessPiece? piece;

  /// The piece removed from the board, if any.
  final ChessPiece? captured;

  final bool isEnPassant;
  final bool isCastle;
  final bool isDoublePush;

  /// Standard algebraic notation, when the engine produced the move.
  final String? san;

  bool get isPromotion => promotion != null;
  bool get isCapture => captured != null;

  /// The same move as it travels over the network: squares and promotion only.
  Map<String, dynamic> toJson() => {
        'from': from,
        'to': to,
        if (promotion != null) 'promo': promotion!.letter.toLowerCase(),
      };

  static ChessMove? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final from = raw['from'];
    final to = raw['to'];
    if (from is! int || to is! int) return null;
    if (from < 0 || from > 63 || to < 0 || to > 63) return null;
    final promo = raw['promo'];
    return ChessMove(
      from,
      to,
      promotion: promo is String && promo.isNotEmpty
          ? ChessPieceType.fromLetter(promo.substring(0, 1))
          : null,
    );
  }

  /// `e2e4` / `e7e8q`, the compact form used by the game record.
  String get uci =>
      '${ChessPosition.squareName(from)}${ChessPosition.squareName(to)}'
      '${promotion == null ? '' : promotion!.letter.toLowerCase()}';

  @override
  bool operator ==(Object other) =>
      other is ChessMove &&
      other.from == from &&
      other.to == to &&
      other.promotion == promotion;

  @override
  int get hashCode => Object.hash(from, to, promotion);

  @override
  String toString() => san ?? uci;
}

/// Why a game ended.
enum ChessEndReason {
  checkmate,
  stalemate,
  fiftyMove,
  threefold,
  insufficientMaterial,
  timeout,
  resignation,
  agreement,
  abandoned,
  none,
}

/// The state of a position after the last move.
class ChessStatus {
  const ChessStatus({
    required this.isOver,
    required this.inCheck,
    this.winner,
    this.reason = ChessEndReason.none,
  });

  final bool isOver;
  final bool inCheck;

  /// White or black, or null for a draw.
  final ChessColor? winner;
  final ChessEndReason reason;

  bool get isDraw => isOver && winner == null;

  @override
  String toString() => 'ChessStatus(over: $isOver, check: $inCheck, '
      'winner: ${winner?.letter ?? '-'}, reason: $reason)';
}

/// One reversible step, so [ChessPosition.undo] restores everything exactly.
class _Undo {
  _Undo({
    required this.move,
    required this.captured,
    required this.capturedSquare,
    required this.castling,
    required this.epSquare,
    required this.halfmoveClock,
    required this.fullmoveNumber,
    required this.positionKey,
    required this.repetitionCount,
    required this.counted,
  });

  final ChessMove move;
  final ChessPiece? captured;
  final int capturedSquare;
  final int castling;
  final int? epSquare;
  final int halfmoveClock;
  final int fullmoveNumber;

  /// The repetition key that was current *before* the move.
  final String positionKey;

  /// How often that position had occurred (the count [ChessPosition.undo]
  /// restores).
  final int repetitionCount;

  /// False for a search-only move that never touched the repetition table.
  final bool counted;
}

/// A full chess position plus its move history.
class ChessPosition {
  ChessPosition._(
    this.squares,
    this.turn,
    this.castling,
    this.epSquare,
    this.halfmoveClock,
    this.fullmoveNumber,
  );

  /// The standard starting position.
  factory ChessPosition.initial() =>
      ChessPosition.fromFen(startFen);

  /// Reads a FEN string. Throws [FormatException] on nonsense.
  factory ChessPosition.fromFen(String fen) {
    final parts = fen.trim().split(RegExp(r'\s+'));
    if (parts.length < 4) throw const FormatException('FEN needs at least 4 fields');
    final rows = parts[0].split('/');
    if (rows.length != 8) throw const FormatException('FEN needs 8 ranks');
    final squares = List<ChessPiece?>.filled(64, null);
    for (var row = 0; row < 8; row++) {
      var file = 0;
      for (final char in rows[row].split('')) {
        final digit = int.tryParse(char);
        if (digit != null) {
          file += digit;
          if (file > 8) throw const FormatException('FEN rank too long');
          continue;
        }
        final piece = ChessPiece.fromFenChar(char);
        if (piece == null) throw FormatException('Bad FEN piece "$char"');
        if (file > 7) throw const FormatException('FEN rank too long');
        // FEN writes rank 8 first; index 0 is rank 1.
        squares[(7 - row) * 8 + file] = piece;
        file++;
      }
      if (file != 8) throw const FormatException('FEN rank too short');
    }
    final turn = ChessColor.fromLetter(parts[1]);
    if (turn == null) throw const FormatException('Bad FEN side to move');
    var castling = 0;
    if (parts[2] != '-') {
      for (final char in parts[2].split('')) {
        castling |= switch (char) {
          'K' => Castling.whiteKingSide,
          'Q' => Castling.whiteQueenSide,
          'k' => Castling.blackKingSide,
          'q' => Castling.blackQueenSide,
          _ => 0,
        };
      }
    }
    int? ep;
    if (parts[3] != '-') {
      final square = squareIndex(parts[3]);
      if (square == null) throw const FormatException('Bad FEN en passant square');
      ep = square;
    }
    final halfmove = parts.length > 4 ? (int.tryParse(parts[4]) ?? 0) : 0;
    final fullmove = parts.length > 5 ? (int.tryParse(parts[5]) ?? 1) : 1;
    final position = ChessPosition._(
      squares,
      turn,
      castling,
      ep,
      halfmove < 0 ? 0 : halfmove,
      fullmove < 1 ? 1 : fullmove,
    );
    position._repeatCounts[position.positionKey] = 1;
    return position;
  }

  /// The FEN of the starting position.
  static const String startFen =
      'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1';

  /// 64 squares, a1 first.
  final List<ChessPiece?> squares;

  ChessColor turn;

  /// Castling rights bits ([Castling]).
  int castling;

  /// En passant target square, or null.
  int? epSquare;

  int halfmoveClock;
  int fullmoveNumber;

  final List<_Undo> _history = [];
  final Map<String, int> _repeatCounts = {};

  /// Every played move, oldest first, with the same objects [undo] restores.
  List<ChessMove> get playedMoves => [for (final undo in _history) undo.move];

  /// The SAN of every played move (moves produced on this device carry one).
  List<String> get sanHistory => [for (final move in playedMoves) move.san ?? move.uci];

  ChessMove? get lastMove => _history.isEmpty ? null : _history.last.move;

  bool get isWhiteToMove => turn == ChessColor.white;

  /// `a1` style name of a square index.
  static String squareName(int square) =>
      '${String.fromCharCode(97 + (square & 7))}${(square >> 3) + 1}';

  /// The index of `e4` style square names, or null.
  static int? squareIndex(String name) {
    if (name.length != 2) return null;
    final file = name.codeUnitAt(0) - 97;
    final rank = name.codeUnitAt(1) - 49;
    if (file < 0 || file > 7 || rank < 0 || rank > 7) return null;
    return rank * 8 + file;
  }

  ChessPiece? pieceAt(int square) =>
      square < 0 || square > 63 ? null : squares[square];

  int fileOf(int square) => square & 7;
  int rankOf(int square) => square >> 3;

  /// The repetition + castling + en-passant key used for threefold detection.
  String get positionKey {
    final buffer = StringBuffer();
    for (var rank = 7; rank >= 0; rank--) {
      var empty = 0;
      for (var file = 0; file < 8; file++) {
        final piece = squares[rank * 8 + file];
        if (piece == null) {
          empty++;
        } else {
          if (empty > 0) buffer.write(empty);
          empty = 0;
          buffer.write(piece.fenChar);
        }
      }
      if (empty > 0) buffer.write(empty);
      if (rank > 0) buffer.write('/');
    }
    buffer.write(' ${turn.letter} ');
    if (castling == 0) {
      buffer.write('-');
    } else {
      if (castling & Castling.whiteKingSide != 0) buffer.write('K');
      if (castling & Castling.whiteQueenSide != 0) buffer.write('Q');
      if (castling & Castling.blackKingSide != 0) buffer.write('k');
      if (castling & Castling.blackQueenSide != 0) buffer.write('q');
    }
    buffer.write(' ${epSquare == null ? '-' : squareName(epSquare!)}');
    return buffer.toString();
  }

  /// The position as a FEN string.
  String get fen {
    final buffer = StringBuffer();
    for (var rank = 7; rank >= 0; rank--) {
      var empty = 0;
      for (var file = 0; file < 8; file++) {
        final piece = squares[rank * 8 + file];
        if (piece == null) {
          empty++;
        } else {
          if (empty > 0) buffer.write(empty);
          empty = 0;
          buffer.write(piece.fenChar);
        }
      }
      if (empty > 0) buffer.write(empty);
      if (rank > 0) buffer.write('/');
    }
    buffer.write(' ${turn.letter} ');
    if (castling == 0) {
      buffer.write('-');
    } else {
      if (castling & Castling.whiteKingSide != 0) buffer.write('K');
      if (castling & Castling.whiteQueenSide != 0) buffer.write('Q');
      if (castling & Castling.blackKingSide != 0) buffer.write('k');
      if (castling & Castling.blackQueenSide != 0) buffer.write('q');
    }
    buffer.write(' ${epSquare == null ? '-' : squareName(epSquare!)}');
    buffer.write(' $halfmoveClock $fullmoveNumber');
    return buffer.toString();
  }

  /// How often this exact position has occurred in the game (1 or more).
  int get repetitionCount => _repeatCounts[positionKey] ?? 1;

  // --------------------------------------------------------------- attacks

  /// True when [square] is attacked by any piece of [by].
  bool isAttacked(int square, ChessColor by, [List<ChessPiece?>? board]) {
    final b = board ?? squares;
    final file = square & 7;
    final rank = square >> 3;

    // Pawns: a white pawn attacks upwards (+rank), a black one downwards.
    final pawnRank = by == ChessColor.white ? rank - 1 : rank + 1;
    if (pawnRank >= 0 && pawnRank < 8) {
      for (final df in [-1, 1]) {
        final f = file + df;
        if (f < 0 || f > 7) continue;
        final piece = b[pawnRank * 8 + f];
        if (piece != null && piece.color == by && piece.type == ChessPieceType.pawn) {
          return true;
        }
      }
    }

    // Knights.
    for (final delta in _knightDeltas) {
      final target = _offset(square, delta, file, rank);
      if (target == null) continue;
      final piece = b[target];
      if (piece != null && piece.color == by && piece.type == ChessPieceType.knight) {
        return true;
      }
    }

    // King.
    for (final delta in _kingDeltas) {
      final target = _offset(square, delta, file, rank);
      if (target == null) continue;
      final piece = b[target];
      if (piece != null && piece.color == by && piece.type == ChessPieceType.king) {
        return true;
      }
    }

    // Sliding pieces: diagonals (bishop, queen) and lines (rook, queen).
    for (final ray in _bishopDeltas) {
      final target = _walk(b, square, ray, by, ChessPieceType.bishop, ChessPieceType.queen);
      if (target) return true;
    }
    for (final ray in _rookDeltas) {
      final target = _walk(b, square, ray, by, ChessPieceType.rook, ChessPieceType.queen);
      if (target) return true;
    }
    return false;
  }

  /// Walks one direction from [square] until a piece is found; true when it is
  /// a [sliding] or [other] piece of colour [by].
  bool _walk(List<ChessPiece?> board, int square, (int, int) delta, ChessColor by,
      ChessPieceType sliding, ChessPieceType other) {
    var file = square & 7;
    var rank = square >> 3;
    for (var step = 0; step < 7; step++) {
      file += delta.$1;
      rank += delta.$2;
      if (file < 0 || file > 7 || rank < 0 || rank > 7) return false;
      final piece = board[rank * 8 + file];
      if (piece == null) continue;
      return piece.color == by && (piece.type == sliding || piece.type == other);
    }
    return false;
  }

  int? _offset(int square, (int, int) delta, int file, int rank) {
    final f = file + delta.$1;
    final r = rank + delta.$2;
    if (f < 0 || f > 7 || r < 0 || r > 7) return null;
    return r * 8 + f;
  }

  static const List<(int, int)> _knightDeltas = [
    (-2, -1), (-2, 1), (-1, -2), (-1, 2), (1, -2), (1, 2), (2, -1), (2, 1),
  ];
  static const List<(int, int)> _kingDeltas = [
    (-1, -1), (-1, 0), (-1, 1), (0, -1), (0, 1), (1, -1), (1, 0), (1, 1),
  ];
  static const List<(int, int)> _bishopDeltas = [(-1, -1), (-1, 1), (1, -1), (1, 1)];
  static const List<(int, int)> _rookDeltas = [(-1, 0), (1, 0), (0, -1), (0, 1)];

  /// The square of the king of [color], or null (a test may be missing one).
  int? kingSquare(ChessColor color, [List<ChessPiece?>? board]) {
    final b = board ?? squares;
    for (var square = 0; square < 64; square++) {
      final piece = b[square];
      if (piece != null && piece.color == color && piece.type == ChessPieceType.king) {
        return square;
      }
    }
    return null;
  }

  /// True when [color]'s king is attacked.
  bool isInCheck([ChessColor? color, List<ChessPiece?>? board]) {
    final side = color ?? turn;
    final king = kingSquare(side, board);
    if (king == null) return false;
    return isAttacked(king, side.other, board);
  }

  // ------------------------------------------------------- move generation

  /// Every legal move of the side to move.
  List<ChessMove> legalMoves() {
    final side = turn;
    final legal = <ChessMove>[];
    for (final move in pseudoLegalMoves(side)) {
      final captured = _apply(move);
      final king = kingSquare(side);
      final inCheck = king != null && isAttacked(king, side.other);
      _revert(move, captured);
      if (!inCheck) legal.add(move);
    }
    return legal;
  }

  /// The legal moves that start on [square] (for the UI: what a tap can do).
  List<ChessMove> legalMovesFrom(int square) =>
      [for (final move in legalMoves()) if (move.from == square) move];

  /// Pseudo-legal moves: they ignore whether they leave the own king in check.
  List<ChessMove> pseudoLegalMoves([ChessColor? color]) {
    final side = color ?? turn;
    final moves = <ChessMove>[];
    for (var square = 0; square < 64; square++) {
      final piece = squares[square];
      if (piece == null || piece.color != side) continue;
      switch (piece.type) {
        case ChessPieceType.pawn:
          _pawnMoves(square, piece, moves);
        case ChessPieceType.knight:
          _stepMoves(square, piece, _knightDeltas, moves);
        case ChessPieceType.bishop:
          _slideMoves(square, piece, _bishopDeltas, moves);
        case ChessPieceType.rook:
          _slideMoves(square, piece, _rookDeltas, moves);
        case ChessPieceType.queen:
          _slideMoves(square, piece, _bishopDeltas, moves);
          _slideMoves(square, piece, _rookDeltas, moves);
        case ChessPieceType.king:
          _stepMoves(square, piece, _kingDeltas, moves);
          _castleMoves(square, piece, moves);
      }
    }
    return moves;
  }

  void _pawnMoves(int square, ChessPiece piece, List<ChessMove> moves) {
    final file = square & 7;
    final rank = square >> 3;
    final forward = piece.color == ChessColor.white ? 1 : -1;
    final startRank = piece.color == ChessColor.white ? 1 : 6;
    final lastRank = piece.color == ChessColor.white ? 7 : 0;
    final oneRank = rank + forward;
    if (oneRank < 0 || oneRank > 7) return;

    final oneSquare = oneRank * 8 + file;
    if (squares[oneSquare] == null) {
      _addPawnMove(square, oneSquare, piece, null, oneRank == lastRank, moves);
      final twoRank = rank + forward * 2;
      if (rank == startRank) {
        final twoSquare = twoRank * 8 + file;
        if (squares[twoSquare] == null) {
          moves.add(ChessMove(square, twoSquare,
              piece: piece, isDoublePush: true, san: _pawnSan(square, twoSquare, piece, null)));
        }
      }
    }

    for (final df in [-1, 1]) {
      final f = file + df;
      if (f < 0 || f > 7) continue;
      final target = oneRank * 8 + f;
      final victim = squares[target];
      if (victim != null && victim.color != piece.color) {
        _addPawnMove(square, target, piece, victim, oneRank == lastRank, moves);
      } else if (victim == null && epSquare == target) {
        final victimSquare = rank * 8 + f;
        final pawn = squares[victimSquare];
        if (pawn != null && pawn.color != piece.color && pawn.type == ChessPieceType.pawn) {
          moves.add(ChessMove(square, target,
              piece: piece,
              captured: pawn,
              isEnPassant: true,
              san: _pawnSan(square, target, piece, pawn)));
        }
      }
    }
  }

  void _addPawnMove(int from, int to, ChessPiece piece, ChessPiece? captured, bool promotes,
      List<ChessMove> moves) {
    if (!promotes) {
      moves.add(ChessMove(from, to,
          piece: piece, captured: captured, san: _pawnSan(from, to, piece, captured)));
      return;
    }
    for (final type in const [
      ChessPieceType.queen,
      ChessPieceType.rook,
      ChessPieceType.bishop,
      ChessPieceType.knight,
    ]) {
      moves.add(ChessMove(from, to,
          piece: piece,
          captured: captured,
          promotion: type,
          san: '${_pawnSan(from, to, piece, captured)}=${type.letter}'));
    }
  }

  /// The SAN of a pawn move without the check marker (`e4`, `exd5`, `e8=Q`).
  String _pawnSan(int from, int to, ChessPiece piece, ChessPiece? captured) {
    final target = squareName(to);
    if (captured == null) return target;
    return '${String.fromCharCode(97 + (from & 7))}x$target';
  }

  void _stepMoves(int square, ChessPiece piece, List<(int, int)> deltas, List<ChessMove> moves) {
    final file = square & 7;
    final rank = square >> 3;
    for (final delta in deltas) {
      final target = _offset(square, delta, file, rank);
      if (target == null) continue;
      final victim = squares[target];
      if (victim != null && victim.color == piece.color) continue;
      moves.add(ChessMove(square, target, piece: piece, captured: victim));
    }
  }

  void _slideMoves(int square, ChessPiece piece, List<(int, int)> deltas, List<ChessMove> moves) {
    final file = square & 7;
    final rank = square >> 3;
    for (final delta in deltas) {
      var f = file;
      var r = rank;
      for (var step = 0; step < 7; step++) {
        f += delta.$1;
        r += delta.$2;
        if (f < 0 || f > 7 || r < 0 || r > 7) break;
        final target = r * 8 + f;
        final victim = squares[target];
        if (victim == null) {
          moves.add(ChessMove(square, target, piece: piece));
        } else {
          if (victim.color != piece.color) {
            moves.add(ChessMove(square, target, piece: piece, captured: victim));
          }
          break;
        }
      }
    }
  }

  void _castleMoves(int square, ChessPiece piece, List<ChessMove> moves) {
    final white = piece.color == ChessColor.white;
    final homeRank = white ? 0 : 7;
    if (square != homeRank * 8 + 4) return;
    if (isAttacked(square, piece.color.other)) return;
    final kingSideRight = white ? Castling.whiteKingSide : Castling.blackKingSide;
    final queenSideRight = white ? Castling.whiteQueenSide : Castling.blackQueenSide;

    if (castling & kingSideRight != 0) {
      final f5 = homeRank * 8 + 5;
      final g6 = homeRank * 8 + 6;
      final h7 = homeRank * 8 + 7;
      final rook = squares[h7];
      if (squares[f5] == null &&
          squares[g6] == null &&
          rook != null &&
          rook.color == piece.color &&
          rook.type == ChessPieceType.rook &&
          !isAttacked(f5, piece.color.other) &&
          !isAttacked(g6, piece.color.other)) {
        moves.add(ChessMove(square, g6, piece: piece, isCastle: true, san: 'O-O'));
      }
    }

    if (castling & queenSideRight != 0) {
      final b1 = homeRank * 8 + 1;
      final c1 = homeRank * 8 + 2;
      final d1 = homeRank * 8 + 3;
      final a1 = homeRank * 8;
      final rook = squares[a1];
      if (squares[b1] == null &&
          squares[c1] == null &&
          squares[d1] == null &&
          rook != null &&
          rook.color == piece.color &&
          rook.type == ChessPieceType.rook &&
          !isAttacked(c1, piece.color.other) &&
          !isAttacked(d1, piece.color.other)) {
        moves.add(ChessMove(square, c1, piece: piece, isCastle: true, san: 'O-O-O'));
      }
    }
  }

  // --------------------------------------------------------- making moves

  /// Applies [move] (which must be legal) and returns it with its flags and its
  /// SAN filled in, so the caller can show it and send it.
  ///
  /// A move that arrives from the network only carries squares and a promotion
  /// piece: the flags are worked out from the board here.
  ChessMove makeMove(ChessMove raw, {bool annotate = true}) {
    final piece = squares[raw.from];
    if (piece == null) throw StateError('No piece on ${squareName(raw.from)}');

    final fromFile = raw.from & 7;
    final toFile = raw.to & 7;
    final isCastle = piece.type == ChessPieceType.king && (toFile - fromFile).abs() == 2;
    final isDoublePush = piece.type == ChessPieceType.pawn && (raw.to - raw.from).abs() == 16;
    final intoEmpty = squares[raw.to] == null;
    final isEnPassant = piece.type == ChessPieceType.pawn &&
        fromFile != toFile &&
        intoEmpty &&
        raw.to == epSquare;
    final captured = isEnPassant
        ? squares[(raw.from & ~7) | toFile]
        : squares[raw.to];
    final isCapture = captured != null;

    final move = ChessMove(
      raw.from,
      raw.to,
      promotion: raw.promotion,
      piece: piece,
      captured: captured,
      isEnPassant: isEnPassant,
      isCastle: isCastle,
      isDoublePush: isDoublePush,
    );

    // SAN uses the board *before* the move, for the disambiguation. The search
    // skips it (and never counts repetitions) to stay fast.
    final base = annotate
        ? (isCastle
            ? ((toFile == 6) ? 'O-O' : 'O-O-O')
            : _sanFor(move, captured))
        : '';

    final undo = _Undo(
      move: move,
      captured: captured,
      capturedSquare: isEnPassant ? (raw.from & ~7) | toFile : raw.to,
      castling: castling,
      epSquare: epSquare,
      halfmoveClock: halfmoveClock,
      fullmoveNumber: fullmoveNumber,
      positionKey: annotate ? positionKey : '',
      repetitionCount: repetitionCount,
      counted: annotate,
    );

    // The board.
    squares[raw.to] = raw.promotion == null ? piece : ChessPiece(piece.color, raw.promotion!);
    squares[raw.from] = null;
    if (isEnPassant) squares[(raw.from & ~7) | toFile] = null;
    if (isCastle) {
      final rank = raw.from & ~7;
      final kingSide = toFile == 6;
      final rookFrom = rank | (kingSide ? 7 : 0);
      final rookTo = rank | (kingSide ? 5 : 3);
      squares[rookTo] = squares[rookFrom];
      squares[rookFrom] = null;
    }

    // Rights, en passant target, clocks.
    if (piece.type == ChessPieceType.king) castling &= ~Castling.forColor(piece.color);
    if (piece.type == ChessPieceType.rook) castling &= ~_rookRight(raw.from);
    if (isCapture && captured.type == ChessPieceType.rook) {
      castling &= ~_rookRight(undo.capturedSquare);
    }
    epSquare = isDoublePush ? (raw.from + raw.to) ~/ 2 : null;
    halfmoveClock = (piece.type == ChessPieceType.pawn || isCapture) ? 0 : halfmoveClock + 1;
    if (turn == ChessColor.black) fullmoveNumber++;
    turn = turn.other;

    final key = positionKey;
    _repeatCounts[key] = (_repeatCounts[key] ?? 0) + 1;

    // The check and mate markers are read from the position after the move.
    final suffix = isInCheck() ? (legalMoves().isEmpty ? '#' : '+') : '';
    final played = ChessMove(
      move.from,
      move.to,
      promotion: move.promotion,
      piece: move.piece,
      captured: move.captured,
      isEnPassant: move.isEnPassant,
      isCastle: move.isCastle,
      isDoublePush: move.isDoublePush,
      san: annotate ? '$base$suffix' : null,
    );
    _history.add(_Undo(
      move: played,
      captured: captured,
      capturedSquare: undo.capturedSquare,
      castling: undo.castling,
      epSquare: undo.epSquare,
      halfmoveClock: undo.halfmoveClock,
      fullmoveNumber: undo.fullmoveNumber,
      positionKey: undo.positionKey,
      repetitionCount: undo.repetitionCount,
      counted: undo.counted,
    ));
    return played;
  }

  /// The SAN of [move] without the check marker, for a move that is legal in
  /// this position but has not been played yet (the move list, a hint).
  ///
  /// A played move carries its own SAN, check and mate markers included; see
  /// [makeMove].
  String sanFor(ChessMove move) {
    final piece = squares[move.from];
    if (piece == null) return move.uci;
    final captured = move.isEnPassant
        ? squares[(move.from & ~7) | (move.to & 7)]
        : squares[move.to];
    if (piece.type == ChessPieceType.king && ((move.to & 7) - (move.from & 7)).abs() == 2) {
      return (move.to & 7) == 6 ? 'O-O' : 'O-O-O';
    }
    return _sanFor(move, captured);
  }

  /// SAN without the check marker, computed on the board before the move.
  String _sanFor(ChessMove move, ChessPiece? captured) {
    final piece = move.piece!;
    final target = squareName(move.to);
    if (piece.type == ChessPieceType.pawn) {
      final promo = move.promotion == null ? '' : '=${move.promotion!.letter}';
      if (captured == null) return '$target$promo';
      return '${String.fromCharCode(97 + (move.from & 7))}x$target$promo';
    }
    // A second piece of the same type that could also reach the square needs a
    // file, a rank or both to say which one moved.
    final sameType = <ChessMove>[];
    for (final candidate in legalMoves()) {
      if (candidate.to != move.to) continue;
      if (candidate.from == move.from) continue;
      final other = squares[candidate.from];
      if (other != null && other.type == piece.type && other.color == piece.color) {
        sameType.add(candidate);
      }
    }
    var text = piece.type.letter;
    if (sameType.isNotEmpty) {
      final sameFile = sameType.any((other) => (other.from & 7) == (move.from & 7));
      final sameRank = sameType.any((other) => (other.from >> 3) == (move.from >> 3));
      if (!sameFile) {
        text += String.fromCharCode(97 + (move.from & 7));
      } else if (!sameRank) {
        text += '${(move.from >> 3) + 1}';
      } else {
        text += squareName(move.from);
      }
    }
    if (captured != null) text += 'x';
    return '$text$target';
  }

  int _rookRight(int square) {
    if (square == 0) return Castling.whiteQueenSide;
    if (square == 7) return Castling.whiteKingSide;
    if (square == 56) return Castling.blackQueenSide;
    if (square == 63) return Castling.blackKingSide;
    return 0;
  }

  /// Takes back the last move. Returns it, or null when there is nothing to
  /// undo.
  ChessMove? undo() {
    if (_history.isEmpty) return null;
    final undo = _history.removeLast();
    final move = undo.move;

    // Drop this position from the repetition count (annotated moves only).
    if (undo.counted) {
      final current = positionKey;
      final count = (_repeatCounts[current] ?? 1) - 1;
      if (count <= 0) {
        _repeatCounts.remove(current);
      } else {
        _repeatCounts[current] = count;
      }
    }

    turn = turn.other;
    squares[move.from] =
        move.promotion == null ? move.piece : ChessPiece(move.piece!.color, ChessPieceType.pawn);
    squares[move.to] = null;
    if (undo.captured != null) squares[undo.capturedSquare] = undo.captured;
    if (move.isCastle) {
      final rank = move.from & ~7;
      final kingSide = (move.to & 7) == 6;
      final rookFrom = rank | (kingSide ? 7 : 0);
      final rookTo = rank | (kingSide ? 5 : 3);
      squares[rookFrom] = squares[rookTo];
      squares[rookTo] = null;
    }
    castling = undo.castling;
    epSquare = undo.epSquare;
    halfmoveClock = undo.halfmoveClock;
    fullmoveNumber = undo.fullmoveNumber;
    return move;
  }

  /// Cheap make/unmake used by the generator and the search: no SAN, no
  /// history bookkeeping beyond what [undo] needs.
  ChessPiece? _apply(ChessMove move) {
    final piece = squares[move.from]!;
    final captured = move.isEnPassant
        ? squares[(move.from & ~7) | (move.to & 7)]
        : squares[move.to];
    squares[move.to] = move.promotion == null ? piece : ChessPiece(piece.color, move.promotion!);
    squares[move.from] = null;
    if (move.isEnPassant) squares[(move.from & ~7) | (move.to & 7)] = null;
    if (move.isCastle) {
      final rank = move.from & ~7;
      final kingSide = (move.to & 7) == 6;
      final rookFrom = rank | (kingSide ? 7 : 0);
      final rookTo = rank | (kingSide ? 5 : 3);
      squares[rookTo] = squares[rookFrom];
      squares[rookFrom] = null;
    }
    return captured;
  }

  void _revert(ChessMove move, ChessPiece? captured) {
    final piece = squares[move.to]!;
    squares[move.from] = move.promotion == null
        ? piece
        : ChessPiece(piece.color, ChessPieceType.pawn);
    squares[move.to] = null;
    if (move.isEnPassant) {
      squares[(move.from & ~7) | (move.to & 7)] = captured;
    } else if (captured != null) {
      squares[move.to] = captured;
    }
    if (move.isCastle) {
      final rank = move.from & ~7;
      final kingSide = (move.to & 7) == 6;
      final rookFrom = rank | (kingSide ? 7 : 0);
      final rookTo = rank | (kingSide ? 5 : 3);
      squares[rookFrom] = squares[rookTo];
      squares[rookTo] = null;
    }
  }

  // ------------------------------------------------------------ game state

  /// Checkmate, stalemate and the three automatic draws.
  ChessStatus status() {
    final moves = legalMoves();
    if (moves.isEmpty) {
      if (isInCheck()) {
        return ChessStatus(
          isOver: true,
          inCheck: true,
          winner: turn.other,
          reason: ChessEndReason.checkmate,
        );
      }
      return const ChessStatus(isOver: true, inCheck: false, reason: ChessEndReason.stalemate);
    }
    if (halfmoveClock >= 100) {
      return const ChessStatus(isOver: true, inCheck: false, reason: ChessEndReason.fiftyMove);
    }
    if (repetitionCount >= 3) {
      return const ChessStatus(isOver: true, inCheck: false, reason: ChessEndReason.threefold);
    }
    if (insufficientMaterial()) {
      return const ChessStatus(
        isOver: true,
        inCheck: false,
        reason: ChessEndReason.insufficientMaterial,
      );
    }
    return ChessStatus(isOver: false, inCheck: isInCheck());
  }

  /// K vs K, K+B vs K, K+N vs K, and K+B vs K+B with the bishops on the same
  /// colour.
  bool insufficientMaterial() {
    final pieces = <(ChessColor, ChessPieceType, int)>[];
    for (var square = 0; square < 64; square++) {
      final piece = squares[square];
      if (piece == null) continue;
      if (piece.type == ChessPieceType.pawn ||
          piece.type == ChessPieceType.rook ||
          piece.type == ChessPieceType.queen) {
        return false;
      }
      pieces.add((piece.color, piece.type, square));
    }
    final minor = pieces.where((p) => p.$2 != ChessPieceType.king).toList();
    if (minor.isEmpty) return true;
    if (minor.length == 1) return true;
    if (minor.length == 2 &&
        minor.every((p) => p.$2 == ChessPieceType.bishop) &&
        minor[0].$1 != minor[1].$1) {
      final darkA = ((minor[0].$3 & 7) + (minor[0].$3 >> 3)).isEven;
      final darkB = ((minor[1].$3 & 7) + (minor[1].$3 >> 3)).isEven;
      return darkA == darkB;
    }
    return false;
  }

  /// Pieces captured so far, split by the colour that lost them, for the
  /// "captured pieces" strips.
  ({List<ChessPiece> byWhiteLost, List<ChessPiece> byBlackLost}) capturedPieces() {
    final white = <ChessPiece>[];
    final black = <ChessPiece>[];
    for (final undo in _history) {
      final captured = undo.captured;
      if (captured == null) continue;
      (captured.color == ChessColor.white ? white : black).add(captured);
    }
    // Heaviest first, so two boards look the same.
    int order(ChessPiece p) => switch (p.type) {
          ChessPieceType.queen => 0,
          ChessPieceType.rook => 1,
          ChessPieceType.bishop => 2,
          ChessPieceType.knight => 3,
          ChessPieceType.pawn => 4,
          ChessPieceType.king => 5,
        };
    white.sort((a, b) => order(a).compareTo(order(b)));
    black.sort((a, b) => order(a).compareTo(order(b)));
    return (byWhiteLost: white, byBlackLost: black);
  }

  /// Material balance in centipawns, from white's point of view.
  int materialBalance() {
    var total = 0;
    for (final piece in squares) {
      if (piece == null || piece.type == ChessPieceType.king) continue;
      final value = piece.type.centipawns;
      total += piece.color == ChessColor.white ? value : -value;
    }
    return total;
  }

  /// A deep copy, for an AI isolate or a what-if analysis.
  ChessPosition copy() {
    final clone = ChessPosition._(
      List<ChessPiece?>.of(squares),
      turn,
      castling,
      epSquare,
      halfmoveClock,
      fullmoveNumber,
    );
    clone._repeatCounts[clone.positionKey] = repetitionCount;
    return clone;
  }

  /// The number of leaf nodes in the move tree of [depth] plies. The tests use
  /// it to prove the generator is exactly right.
  int perft(int depth) {
    if (depth == 0) return 1;
    var nodes = 0;
    for (final move in legalMoves()) {
      makeMove(move, annotate: false);
      nodes += perft(depth - 1);
      undo();
    }
    return nodes;
  }
}
