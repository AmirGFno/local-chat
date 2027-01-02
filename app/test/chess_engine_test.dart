// The chess rules engine. The perft counts are the standard ones, so any hole
// in the move generator (castling, en passant, promotions, pins) shows up here.
import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/games/chess/chess_ai.dart';
import 'package:local_chat/games/chess/chess_engine.dart';

int sq(String name) => ChessPosition.squareIndex(name)!;

/// Plays `e2e4` style moves, asserting each one is legal.
List<ChessMove> play(ChessPosition position, List<String> uciMoves) {
  final played = <ChessMove>[];
  for (final uci in uciMoves) {
    final from = sq(uci.substring(0, 2));
    final to = sq(uci.substring(2, 4));
    final promo = uci.length > 4 ? ChessPieceType.fromLetter(uci[4]) : null;
    final match = position
        .legalMoves()
        .where((move) => move.from == from && move.to == to && move.promotion == promo);
    expect(match, isNotEmpty, reason: 'legal move $uci');
    played.add(position.makeMove(match.first));
  }
  return played;
}

void main() {
  group('the starting position', () {
    test('has 20 moves for each side', () {
      final position = ChessPosition.initial();
      expect(position.legalMoves(), hasLength(20));
      expect(position.turn, ChessColor.white);
      expect(position.fen, ChessPosition.startFen);
      expect(position.isInCheck(), isFalse);
      expect(position.status().isOver, isFalse);
    });

    test('perft counts the whole tree', () {
      // The classic published values for the start position.
      final position = ChessPosition.initial();
      expect(position.perft(1), 20);
      expect(position.perft(2), 400);
      expect(position.perft(3), 8902);
    });
  });

  group('perft on tricky positions', () {
    test('Kiwipete (castling, pins, en passant)', () {
      final position = ChessPosition.fromFen(
        'r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1',
      );
      expect(position.perft(1), 48);
      expect(position.perft(2), 2039);
    });

    test('position 3 (promotions and en passant)', () {
      final position = ChessPosition.fromFen('8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1');
      expect(position.perft(1), 14);
      expect(position.perft(2), 191);
      expect(position.perft(3), 2812);
    });

    test('position 4 (promotion with check)', () {
      final position = ChessPosition.fromFen(
        'r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1',
      );
      expect(position.perft(1), 6);
      expect(position.perft(2), 264);
      expect(position.perft(3), 9467);
    });
  });

  group('the rules', () {
    test('a castle moves the rook and loses the right', () {
      final position = ChessPosition.fromFen('r3k2r/8/8/8/8/8/8/R3K2R w KQkq - 0 1');
      final castle = play(position, ['e1g1']).single;
      expect(castle.san, 'O-O');
      expect(position.pieceAt(sq('f1'))!.type, ChessPieceType.rook);
      expect(position.pieceAt(sq('h1')), isNull);
      expect(position.castling & Castling.whiteKingSide, 0);
      position.undo();
      expect(position.pieceAt(sq('h1'))!.type, ChessPieceType.rook);
      expect(position.pieceAt(sq('g1')), isNull);
      expect(position.castling & Castling.whiteKingSide, Castling.whiteKingSide);
    });

    test('castling through check is refused', () {
      final position = ChessPosition.fromFen('4kr2/8/8/8/8/8/8/R3K2R w KQ - 0 1');
      final moves = position.legalMoves();
      expect(moves.any((move) => move.san == 'O-O'), isFalse);
      expect(moves.any((move) => move.san == 'O-O-O'), isTrue);
    });

    test('en passant removes the pawn behind the target square', () {
      final position = ChessPosition.initial();
      play(position, ['e2e4', 'a7a6', 'e4e5', 'd7d5']);
      final capture = position
          .legalMoves()
          .firstWhere((move) => move.from == sq('e5') && move.to == sq('d6'));
      expect(capture.isEnPassant, isTrue);
      expect(capture.san, 'exd6');
      position.makeMove(capture);
      expect(position.pieceAt(sq('d5')), isNull);
      expect(position.pieceAt(sq('d6'))!.type, ChessPieceType.pawn);
    });

    test('a promotion offers four pieces and keeps the right one', () {
      final position = ChessPosition.fromFen('8/P6k/8/8/8/8/8/7K w - - 0 1');
      final promos = position.legalMoves().where((move) => move.from == sq('a7')).toList();
      expect(promos, hasLength(4));
      final queen = promos.firstWhere((move) => move.promotion == ChessPieceType.queen);
      expect(position.sanFor(queen), 'a8=Q');
      position.makeMove(queen);
      expect(position.pieceAt(sq('a8'))!.type, ChessPieceType.queen);
      expect(position.pieceAt(sq('a8'))!.color, ChessColor.white);
      position.undo();
      expect(position.pieceAt(sq('a7'))!.type, ChessPieceType.pawn);
    });

    test('a pinned piece may not move off the pin', () {
      // The white rook on e2 is pinned by the black rook on e8: sideways moves
      // would expose the king, moves along the file are fine.
      final pinned = ChessPosition.fromFen('4r3/8/8/8/8/8/4R3/4K3 w - - 0 1');
      final rookMoves = pinned.legalMovesFrom(sq('e2'));
      expect(rookMoves, isNotEmpty);
      expect(rookMoves.every((move) => (move.to & 7) == 4), isTrue);
      expect(
        pinned.legalMoves().any((move) => move.from == sq('e2') && move.to == sq('d2')),
        isFalse,
      );
      // A king may not step into check either.
      final king = ChessPosition.fromFen('4r3/8/8/8/8/8/8/4K3 w - - 0 1');
      expect(king.legalMoves().any((move) => move.to == sq('e2')), isFalse);
    });

    test('checkmate and stalemate are told apart', () {
      // Fool's mate.
      final mate = ChessPosition.initial();
      play(mate, ['f2f3', 'e7e5', 'g2g4', 'd8h4']);
      final status = mate.status();
      expect(status.isOver, isTrue);
      expect(status.reason, ChessEndReason.checkmate);
      expect(status.winner, ChessColor.black);
      expect(mate.sanHistory.last, 'Qh4#');

      // A lone king in front of a king with no legal move, not in check.
      final stalemate = ChessPosition.fromFen('7k/5Q2/6K1/8/8/8/8/8 b - - 0 1');
      final staleStatus = stalemate.status();
      expect(staleStatus.isOver, isTrue);
      expect(staleStatus.reason, ChessEndReason.stalemate);
      expect(staleStatus.winner, isNull);
    });

    test('threefold repetition and the fifty-move rule end the game', () {
      final position = ChessPosition.initial();
      play(position, [
        'g1f3', 'g8f6', 'f3g1', 'f6g8', // twice back to the start
        'g1f3', 'g8f6', 'f3g1', 'f6g8', // third occurrence
      ]);
      expect(position.repetitionCount, greaterThanOrEqualTo(3));
      expect(position.status().reason, ChessEndReason.threefold);

      final fifty = ChessPosition.fromFen('8/8/8/4k3/8/4K3/8/7R w - - 99 60');
      expect(fifty.status().isOver, isFalse);
      play(fifty, ['h1h2']);
      expect(fifty.halfmoveClock, 100);
      expect(fifty.status().reason, ChessEndReason.fiftyMove);
    });

    test('insufficient material is a draw', () {
      for (final fen in [
        '8/8/8/4k3/8/4K3/8/8 w - - 0 1',
        '8/8/8/4k3/8/4K3/8/5B2 w - - 0 1',
        '8/8/8/4k3/8/4K3/8/5N2 w - - 0 1',
      ]) {
        final position = ChessPosition.fromFen(fen);
        expect(position.status().reason, ChessEndReason.insufficientMaterial, reason: fen);
      }
      // Two bishops on opposite colours are enough to mate.
      final bishops = ChessPosition.fromFen('8/8/8/4k3/8/4K3/8/4BB2 w - - 0 1');
      expect(bishops.insufficientMaterial(), isFalse);
    });

    test('SAN disambiguates two identical pieces', () {
      final position = ChessPosition.fromFen('8/8/8/8/8/8/8/R6R w - - 0 1');
      final moves = position.legalMoves();
      final san = moves.map((move) => position.sanFor(move)).toSet();
      expect(san, contains('Rad1'));
      expect(san, contains('Rhd1'));
      // The king is on e1 in the real game, but this test only needs the files.
      expect(san.contains('Rd1'), isFalse);
    });
  });

  group('history', () {
    test('captured pieces are listed by the colour that lost them', () {
      final position = ChessPosition.initial();
      play(position, ['e2e4', 'd7d5', 'e4d5']);
      final captured = position.capturedPieces();
      expect(captured.byBlackLost, hasLength(1));
      expect(captured.byBlackLost.single.type, ChessPieceType.pawn);
      expect(captured.byBlackLost.single.color, ChessColor.black);
      expect(captured.byWhiteLost, isEmpty);
      // White is a pawn up.
      expect(position.materialBalance(), 100);
    });

    test('every move can be taken back, and the board is exactly restored', () {
      final position = ChessPosition.initial();
      final history = play(position, ['e2e4', 'e7e5', 'g1f3', 'b8c6', 'f1b5', 'g8f6']);
      final fenAfter = position.fen;
      final sans = position.sanHistory.toList();
      for (var i = 0; i < history.length; i++) {
        position.undo();
      }
      expect(position.fen, ChessPosition.startFen);
      // Replaying gives the same FEN and the same notation.
      final replay = ChessPosition.initial();
      for (final uci in ['e2e4', 'e7e5', 'g1f3', 'b8c6', 'f1b5', 'g8f6']) {
        final move = replay.legalMoves().firstWhere(
            (m) => m.uci == uci || m.uci.startsWith(uci));
        replay.makeMove(move);
      }
      expect(replay.fen, fenAfter);
      expect(replay.sanHistory, sans);
    });

    test('a position survives a FEN round trip', () {
      final position = ChessPosition.initial();
      play(position, ['d2d4', 'g8f6', 'c2c4', 'e7e6']);
      final copy = ChessPosition.fromFen(position.fen);
      expect(copy.fen, position.fen);
      expect(copy.legalMoves().length, position.legalMoves().length);
    });

    test('a move off the wire is matched to a legal move and validated', () {
      final position = ChessPosition.initial();
      final wire = ChessMove.fromJson({'from': sq('e2'), 'to': sq('e4')})!;
      expect(wire.promotion, isNull);
      final match = position.legalMoves().where((move) => move == wire).toList();
      expect(match, hasLength(1));
      expect(position.makeMove(match.single).san, 'e4');
      // A move through another piece is not in the list.
      final illegal = ChessMove(sq('e2'), sq('e5'));
      expect(position.legalMoves().where((move) => move == illegal), isEmpty);
      // Out-of-range squares are rejected outright.
      expect(ChessMove.fromJson({'from': -1, 'to': 64}), isNull);
      expect(ChessMove.fromJson({'from': 'a2', 'to': 4}), isNull);
    });
  });

  group('the opponent', () {
    test('takes a free queen', () {
      // The white queen on d5 is undecorated and the black knight on c7 can
      // take it.
      final position =
          ChessPosition.fromFen('4k3/2n5/8/3Q4/8/8/8/4K3 b - - 0 1');
      final choice = ChessAi(difficulty: ChessDifficulty.hard).choose(position);
      expect(choice.move, isNotNull);
      expect(choice.move!.to, sq('d5'));
    });

    test('finds mate in one', () {
      // Re8#: the black king on g8 is boxed in by its own pawns.
      final position = ChessPosition.fromFen('6k1/5ppp/8/8/8/8/5PPP/4R1K1 w - - 0 1');
      final choice = ChessAi(difficulty: ChessDifficulty.hard).choose(position);
      expect(choice.move, isNotNull);
      position.makeMove(choice.move!);
      expect(position.status().reason, ChessEndReason.checkmate);
      expect(position.sanHistory.last, 'Re8#');
    });

    test('never returns an illegal move, at any level', () {
      for (final difficulty in ChessDifficulty.values) {
        final position = ChessPosition.initial();
        final legal = position.legalMoves();
        final choice = ChessAi(difficulty: difficulty).choose(position);
        expect(legal, contains(choice.move), reason: difficulty.name);
      }
    });

    test('a finished game has no move', () {
      final mate = ChessPosition.fromFen('7k/5Q2/6K1/8/8/8/8/8 b - - 0 1');
      expect(ChessAi().choose(mate).move, isNull);
    });
  });
}
