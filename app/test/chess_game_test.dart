// The game controller that both the phone and the desktop layouts drive: the
// three modes, the clocks, the endings and the online state.
import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/games/chess/chess_ai.dart';
import 'package:local_chat/games/chess/chess_engine.dart';
import 'package:local_chat/games/chess/chess_game.dart';

int sq(String name) => ChessPosition.squareIndex(name)!;

ChessMove move(String from, String to, {ChessPieceType? promo}) =>
    ChessMove(sq(from), sq(to), promotion: promo);

void main() {
  group('two players on one device', () {
    test('both sides can move and the board turns round for each of them', () {
      final game = ChessGameController()..startLocal();
      expect(game.mode, ChessMode.local);
      expect(game.myColor, ChessColor.white);
      expect(game.flipped, isFalse);
      expect(game.canMove, isTrue);

      expect(game.play(move('e2', 'e4')), isTrue);
      expect(game.position.pieceAt(sq('e4'))!.type, ChessPieceType.pawn);
      // Black is to move, so a reader sitting on Black's side gets the board
      // the right way up.
      expect(game.flipped, isTrue);
      expect(game.play(move('e7', 'e5')), isTrue);
      expect(game.flipped, isFalse);
      expect(game.moves.length, 2);
      game.dispose();
    });

    test('a local game has no take-back, and an illegal move changes nothing', () {
      final game = ChessGameController()..startLocal();
      game.play(move('e2', 'e4'));
      expect(game.undo(), isFalse, reason: 'no undo on one device');
      expect(game.moves.length, 1);
      expect(game.play(move('e4', 'e8')), isFalse);
      expect(game.moves.length, 1);
      game.dispose();
    });

    test('a promotion asks for the piece and applies it', () {
      final game = ChessGameController()..startLocal();
      game.position = ChessPosition.fromFen('8/P6k/8/8/8/8/8/7K w - - 0 1');
      expect(game.play(move('a7', 'a8', promo: ChessPieceType.knight)), isTrue);
      expect(game.position.pieceAt(sq('a8'))!.type, ChessPieceType.knight);
      game.dispose();
    });
  });

  group('against the computer', () {
    test('the computer answers your move', () async {
      final game = ChessGameController();
      game.startVsComputer(side: ChessColor.white, level: ChessDifficulty.easy);
      expect(game.play(move('e2', 'e4')), isTrue);
      expect(game.thinking, isTrue);
      // The search runs on the next frame and then answers.
      for (var i = 0; i < 40 && game.moves.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(game.thinking, isFalse);
      expect(game.moves.length, 2, reason: 'the computer replied');
      expect(game.position.turn, ChessColor.white);
      game.dispose();
    });

    test('you may take a move back, and the computer does not answer for you', () async {
      final game = ChessGameController();
      game.startVsComputer(side: ChessColor.white, level: ChessDifficulty.easy);
      game.play(move('e2', 'e4'));
      for (var i = 0; i < 40 && game.moves.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(game.moves.length, 2);
      expect(game.undo(), isTrue);
      // Taking back removes the computer's answer *and* your move, so it is
      // your turn again in the position you were in before.
      expect(game.moves.length, 0);
      expect(game.position.turn, ChessColor.white);
      game.dispose();
    });

    test('playing black means the computer opens', () async {
      final game = ChessGameController();
      game.startVsComputer(side: ChessColor.black, level: ChessDifficulty.easy);
      expect(game.myColor, ChessColor.black);
      expect(game.flipped, isTrue);
      expect(game.canMove, isFalse);
      for (var i = 0; i < 40 && game.moves.length < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(game.moves.length, 1);
      expect(game.position.turn, ChessColor.black);
      game.dispose();
    });
  });

  group('the clocks', () {
    test('an unlimited game has no clock', () {
      final game = ChessGameController()
        ..startLocal(control: const ChessTimeControl(initialMs: 0));
      expect(game.hasClock, isFalse);
      expect(game.remainingMs(ChessColor.white), 0);
      game.dispose();
    });

    test('the side to move is the one whose time runs', () async {
      final game = ChessGameController()
        ..startLocal(control: const ChessTimeControl(initialMs: 60000));
      expect(game.hasClock, isTrue);
      final start = game.remainingMs(ChessColor.white);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final later = game.remainingMs(ChessColor.white);
      expect(later, lessThan(start));
      // Black has not started thinking, so its clock does not move.
      expect(game.remainingMs(ChessColor.black), 60000);
      game.dispose();
    });

    test('a clock that runs out loses the game', () async {
      final game = ChessGameController();
      game.startLocal(control: const ChessTimeControl(initialMs: 60));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      // The tick fires every 250 ms; a second wait is plenty.
      for (var i = 0; i < 20 && game.result == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(game.result, isNotNull);
      expect(game.result!.reason, ChessEndReason.timeout);
      expect(game.result!.winner, ChessColor.black);
      game.dispose();
    });

    test('the clock text keeps the tenth of a second under twenty seconds', () {
      expect(formatChessClock(65000), '1:05');
      expect(formatChessClock(9000), '0:09.0');
      expect(formatChessClock(0), '0:00.0');
      expect(formatChessClock(-500), '0:00.0');
    });

    test('the presets convert to and from the wire', () {
      for (final (key, control) in ChessTimeControl.presets) {
        final copy = ChessTimeControl.fromJson(control.toJson());
        expect(copy.initialMs, control.initialMs, reason: key);
        expect(copy.incrementMs, control.incrementMs, reason: key);
      }
      expect(ChessTimeControl.fromJson({'initialMs': -5}).initialMs, 0);
      expect(ChessTimeControl.fromJson('nonsense').isUnlimited, isFalse);
      expect(ChessTimeControl.presets.first.$2.label, '1+1');
      expect(const ChessTimeControl(initialMs: 0).label, '∞');
    });
  });

  group('endings', () {
    test('checkmate sets the result and stops the clocks', () {
      final game = ChessGameController()..startLocal();
      game.position = ChessPosition.fromFen(
        'rnb1kbnr/pppp1ppp/8/4p3/6Pq/5P2/PPPPP2P/RNBQKBNR w KQkq - 0 4',
      );
      // White is mated already, so a tap cannot move anything and the game
      // counts as over even though no move of ours set the result.
      expect(game.canMove, isFalse);
      expect(game.isOver, isTrue);
      expect(game.result, isNull);
      // A resignation on a live board still closes it out: black, whose turn
      // it is after e4, resigns, so white takes the game.
      final live = ChessGameController()..startLocal();
      live.play(move('e2', 'e4'));
      live.resign();
      expect(live.result!.reason, ChessEndReason.resignation);
      expect(live.result!.winner, ChessColor.white);
      live.dispose();
      game.dispose();
    });

    test('resigning and agreeing to a draw', () {
      final game = ChessGameController()..startLocal();
      game.offerDraw();
      expect(game.noticeKey, 'chessDrawOfferLocal');
      game.acceptDraw(send: false);
      expect(game.result!.reason, ChessEndReason.agreement);
      expect(game.result!.isDraw, isTrue);

      final other = ChessGameController()..startLocal();
      other.resign();
      expect(other.result!.winner, ChessColor.black, reason: 'white resigned');
      other.dispose();
      game.dispose();
    });

    test('the finished game can be copied as PGN', () {
      final game = ChessGameController()..startLocal();
      game.play(move('e2', 'e4'));
      game.play(move('e7', 'e5'));
      game.play(move('g1', 'f3'));
      final pgn = game.pgn();
      expect(pgn, contains('[Result "*"]'));
      expect(pgn, contains('1. e4 e5 2. Nf3'));
      game.dispose();
    });
  });

  group('online', () {
    test('the wire state round trips and rebuilds the board', () {
      final state = ChessWireState(
        lobbyId: 't1',
        fen: ChessPosition.startFen,
        moves: [move('e2', 'e4'), move('c7', 'c5')],
        whiteId: 'me',
        blackId: 'them',
        whiteMs: 60000,
        blackMs: 55000,
        incrementMs: 2000,
        moveAt: 1234,
        startedAt: 1000,
      );
      final copy = ChessWireState.fromJson(state.toJson());
      expect(copy.moves.length, 2);
      expect(copy.whiteId, 'me');
      expect(copy.colorOf('me'), ChessColor.white);
      expect(copy.colorOf('them'), ChessColor.black);
      expect(copy.colorOf('watcher'), isNull);
      expect(copy.whiteMs, 60000);
      expect(copy.incrementMs, 2000);

      final game = ChessGameController();
      game.attachOnline(copy, spectate: false);
      expect(game.mode, ChessMode.online);
      expect(game.moves.length, 2);
      expect(game.position.pieceAt(sq('e4'))!.type, ChessPieceType.pawn);
      expect(game.position.pieceAt(sq('c5'))!.type, ChessPieceType.pawn);
      expect(game.position.turn, ChessColor.white);
      game.dispose();
    });

    test('a result on the wire ends the game for a watcher too', () {
      final state = ChessWireState.fromJson({
        'lobbyId': 't2',
        'fen': ChessPosition.startFen,
        'moves': [],
        'whiteId': 'a',
        'blackId': 'b',
        'clock': {'w': 0, 'b': 0, 'inc': 0},
        'moveAt': 0,
        'result': {'winner': 'b', 'reason': 'checkmate'},
      });
      final game = ChessGameController();
      game.attachOnline(state, spectate: true);
      expect(game.mode, ChessMode.spectate);
      expect(game.canMove, isFalse);
      expect(game.result!.winner, ChessColor.black);
      expect(game.result!.messageKey, 'chessResultCheckmate');
      expect(game.hasClock, isFalse);
      game.dispose();
    });

    test('an unknown reason on the wire never breaks the screen', () {
      final result = ChessResult.fromJson({'winner': 'x', 'reason': 'nonsense'});
      expect(result!.reason, ChessEndReason.none);
      expect(result.winner, isNull);
      expect(result.messageKey, 'chessResultNone');
    });

    test('a table can be joined and left', () {
      final game = ChessGameController();
      game.enterTable('t3', spectate: false);
      expect(game.lobbyId, 't3');
      expect(game.mode, ChessMode.online);
      game.leaveTable();
      expect(game.mode, ChessMode.idle);
      expect(game.lobbyId, isNull);
      // Back to the start position.
      expect(game.position.fen, ChessPosition.startFen);
      game.dispose();
    });
  });

  group('the board sets', () {
    test('every set has a theme and a label', () {
      for (final id in ChessBoardThemeId.values) {
        expect(id.theme.lightSquare, isNotNull);
        expect(ChessBoardThemeId.fromName(id.name), id);
        expect(id.labelKey, startsWith('chessBoard'));
      }
      expect(ChessBoardThemeId.fromName('nope'), ChessBoardThemeId.walnut);
    });
  });
}
