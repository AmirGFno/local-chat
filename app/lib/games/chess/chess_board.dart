// The board itself: squares, highlights, pieces and the gestures that move
// them. It is one widget for both platforms — the phone and the desktop screens
// only differ in what sits around it.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chess_engine.dart';
import 'chess_pieces.dart';

/// Colours of the board, from the app palette (one set for the dark themes and
/// one for the light ones).
class ChessBoardTheme {
  const ChessBoardTheme({
    required this.lightSquare,
    required this.darkSquare,
    required this.lastMove,
    required this.selected,
    required this.check,
    required this.hint,
    required this.pieceStyle,
    this.frame,
    this.labelInLight = true,
  });

  final Color lightSquare;
  final Color darkSquare;
  final Color lastMove;
  final Color selected;
  final Color check;
  final Color hint;
  final ChessPieceStyle pieceStyle;
  final Color? frame;

  /// Coordinates are printed in the opposite colour of the square they sit on.
  final bool labelInLight;

  static const ChessBoardTheme walnut = ChessBoardTheme(
    lightSquare: Color(0xFFEAD7B7),
    darkSquare: Color(0xFF9C6B44),
    lastMove: Color(0x66F3C969),
    selected: Color(0x992AABEE),
    check: Color(0x99E5484D),
    hint: Color(0x55101420),
    pieceStyle: ChessPieceStyle.classic,
    frame: Color(0xFF4A3324),
  );

  static const ChessBoardTheme midnight = ChessBoardTheme(
    lightSquare: Color(0xFF6E7B8F),
    darkSquare: Color(0xFF2C3648),
    lastMove: Color(0x6680D4FF),
    selected: Color(0x9938BDF8),
    check: Color(0x99F15E5E),
    hint: Color(0x66000000),
    pieceStyle: ChessPieceStyle(
      whiteBody: Color(0xFFFFFDF7),
      whiteEdge: Color(0xFF1B2029),
      blackBody: Color(0xFF161B24),
      blackEdge: Color(0xFF8FA3BF),
    ),
    frame: Color(0xFF141A24),
  );

  static const ChessBoardTheme mint = ChessBoardTheme(
    lightSquare: Color(0xFFEFF6EE),
    darkSquare: Color(0xFF7FA98B),
    lastMove: Color(0x66FFD166),
    selected: Color(0x9914B8A6),
    check: Color(0x99EF4444),
    hint: Color(0x55101420),
    pieceStyle: ChessPieceStyle.classic,
    frame: Color(0xFF3F5D4A),
  );

  /// The three bundled sets, by id.
  static const List<(String, ChessBoardTheme)> sets = [
    ('walnut', walnut),
    ('midnight', midnight),
    ('mint', mint),
  ];

  static ChessBoardTheme byId(String? id) {
    for (final (name, theme) in sets) {
      if (name == id) return theme;
    }
    return walnut;
  }
}

/// An 8x8 board that can be tapped or dragged.
///
/// [onMove] is called with the chosen move; the parent decides whether it is
/// allowed (online games only accept the moves of the side you play, and the
/// opponent's move arrives from the network).
class ChessBoardView extends StatefulWidget {
  const ChessBoardView({
    super.key,
    required this.position,
    required this.theme,
    this.flipped = false,
    this.interactive = true,
    this.showCoordinates = true,
    this.hintMove,
    this.onMove,
    this.onTapSquare,
    this.promotionColor,
    this.boardPadding = 6,
  });

  final ChessPosition position;
  final ChessBoardTheme theme;

  /// Black at the bottom.
  final bool flipped;

  /// False for a spectator, or while the AI thinks.
  final bool interactive;

  final bool showCoordinates;

  /// A move to point at (a hint from the AI, or a puzzle line).
  final ChessMove? hintMove;

  final ValueChanged<ChessMove>? onMove;
  final ValueChanged<int>? onTapSquare;

  /// Which side's promotion dialog to show; defaults to the side to move.
  final ChessColor? promotionColor;

  final double boardPadding;

  @override
  State<ChessBoardView> createState() => _ChessBoardViewState();
}

class _ChessBoardViewState extends State<ChessBoardView> {
  int? _selected;
  List<ChessMove> _legal = const [];
  int? _dragFrom;
  Offset? _dragAt;

  ChessPosition get _position => widget.position;

  /// The square under a local point, or null when the point is outside.
  int? _squareAt(Offset point, Size size) {
    final inner = size.width - widget.boardPadding * 2;
    if (inner <= 0) return null;
    final file = ((point.dx - widget.boardPadding) / (inner / 8)).floor();
    final rankFromTop = ((point.dy - widget.boardPadding) / (inner / 8)).floor();
    if (file < 0 || file > 7 || rankFromTop < 0 || rankFromTop > 7) return null;
    final rank = widget.flipped ? rankFromTop : 7 - rankFromTop;
    final col = widget.flipped ? 7 - file : file;
    return rank * 8 + col;
  }

  void _select(int square) {
    final piece = _position.pieceAt(square);
    if (piece == null) {
      _clear();
      widget.onTapSquare?.call(square);
      return;
    }
    setState(() {
      _selected = square;
      _legal = _position.legalMovesFrom(square);
    });
    widget.onTapSquare?.call(square);
    HapticFeedback.selectionClick();
  }

  void _clear() {
    setState(() {
      _selected = null;
      _legal = const [];
    });
  }

  void _tap(int square) {
    if (!widget.interactive) {
      widget.onTapSquare?.call(square);
      return;
    }
    // A second tap on a highlighted square plays the move.
    if (_selected != null && square != _selected) {
      final candidates = _legal.where((move) => move.to == square).toList();
      if (candidates.isNotEmpty) {
        _chose(candidates);
        return;
      }
    }
    if (_selected == square) {
      _clear();
      return;
    }
    final piece = _position.pieceAt(square);
    final mine = piece != null &&
        piece.color == (widget.promotionColor ?? _position.turn) &&
        widget.interactive;
    if (mine) {
      _select(square);
    } else {
      _clear();
      widget.onTapSquare?.call(square);
    }
  }

  /// One destination can have several moves (promotions): ask which piece.
  Future<void> _chose(List<ChessMove> candidates) async {
    if (candidates.length == 1) {
      _play(candidates.first);
      return;
    }
    final piece = await _askPromotion(candidates);
    if (piece == null) return;
    final chosen = candidates.firstWhere((move) => move.promotion == piece);
    _play(chosen);
  }

  void _play(ChessMove move) {
    _clear();
    widget.onMove?.call(move);
  }

  Future<ChessPieceType?> _askPromotion(List<ChessMove> candidates) {
    final color = candidates.first.piece!.color;
    final p = widget.theme;
    return showDialog<ChessPieceType>(
      context: context,
      barrierColor: Colors.black54,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.frame ?? p.darkSquare,
        contentPadding: const EdgeInsets.all(12),
        title: const Text('♛ ♜ ♝ ♞', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: Wrap(
          spacing: 10,
          children: [
            for (final type in const [
              ChessPieceType.queen,
              ChessPieceType.rook,
              ChessPieceType.bishop,
              ChessPieceType.knight,
            ])
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.of(ctx).pop(type),
                child: Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  padding: const EdgeInsets.all(6),
                  child: ChessPieceIcon(
                    piece: ChessPiece(color, type),
                    size: 44,
                    style: p.pieceStyle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final position = _position;
    final lastMove = position.lastMove;
    final checkSquare = position.isInCheck() ? position.kingSquare(position.turn) : null;
    final hint = widget.hintMove;

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size.square(math.min(constraints.maxWidth, constraints.maxHeight));
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) {
            final square = _squareAt(details.localPosition, size);
            if (square != null) _tap(square);
          },
          onLongPressStart: (details) {
            final square = _squareAt(details.localPosition, size);
            if (square == null || !widget.interactive) return;
            final piece = position.pieceAt(square);
            if (piece == null || piece.color != (widget.promotionColor ?? position.turn)) return;
            _select(square);
            setState(() => _dragFrom = square);
          },
          onLongPressMoveUpdate: (details) {
            if (_dragFrom == null) return;
            setState(() => _dragAt = details.localPosition);
          },
          onLongPressEnd: (details) {
            final from = _dragFrom;
            final to = _squareAt(details.localPosition, size);
            setState(() {
              _dragFrom = null;
              _dragAt = null;
            });
            if (from == null || to == null || from == to) return;
            final candidates = _legal.where((move) => move.to == to).toList();
            if (candidates.isNotEmpty) _chose(candidates);
          },
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: Stack(
              children: [
                Positioned.fill(
                  child: CustomPaint(
                    painter: _BoardPainter(
                      theme: widget.theme,
                      flipped: widget.flipped,
                      lastMove: lastMove,
                      selected: _selected,
                      checkSquare: checkSquare,
                      hint: hint,
                      legalTargets: {for (final move in _legal) move.to},
                      captureTargets: {
                        for (final move in _legal)
                          if (move.captured != null) move.to,
                      },
                      padding: widget.boardPadding,
                      showCoordinates: widget.showCoordinates,
                    ),
                  ),
                ),
                // The pieces, each in its own box so a drag can lift one.
                for (var square = 0; square < 64; square++)
                  if (position.pieceAt(square) != null && square != _dragFrom)
                    _pieceAt(square, position, size),
                if (_dragFrom != null)
                  Positioned(
                    left: (_dragAt?.dx ?? 0) - (size.width - widget.boardPadding * 2) / 16,
                    top: (_dragAt?.dy ?? 0) - (size.width - widget.boardPadding * 2) / 16,
                    child: IgnorePointer(
                      child: SizedBox(
                        width: (size.width - widget.boardPadding * 2) / 8,
                        height: (size.width - widget.boardPadding * 2) / 8,
                        child: Opacity(
                          opacity: 0.9,
                          child: CustomPaint(
                            painter: ChessPiecePainter(
                              piece: position.pieceAt(_dragFrom!)!,
                              style: widget.theme.pieceStyle,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _pieceAt(int square, ChessPosition position, Size size) {
    final inner = size.width - widget.boardPadding * 2;
    final cell = inner / 8;
    final file = square & 7;
    final rank = square >> 3;
    final col = widget.flipped ? 7 - file : file;
    final row = widget.flipped ? rank : 7 - rank;
    final piece = position.pieceAt(square)!;
    return Positioned(
      left: widget.boardPadding + col * cell,
      top: widget.boardPadding + row * cell,
      width: cell,
      height: cell,
      child: IgnorePointer(
        child: Padding(
          padding: EdgeInsets.all(cell * 0.03),
          child: CustomPaint(
            painter: ChessPiecePainter(piece: piece, style: widget.theme.pieceStyle),
          ),
        ),
      ),
    );
  }
}

class _BoardPainter extends CustomPainter {
  _BoardPainter({
    required this.theme,
    required this.flipped,
    required this.lastMove,
    required this.selected,
    required this.checkSquare,
    required this.hint,
    required this.legalTargets,
    required this.captureTargets,
    required this.padding,
    required this.showCoordinates,
  });

  final ChessBoardTheme theme;
  final bool flipped;
  final ChessMove? lastMove;
  final int? selected;
  final int? checkSquare;
  final ChessMove? hint;
  final Set<int> legalTargets;
  final Set<int> captureTargets;
  final double padding;
  final bool showCoordinates;

  @override
  void paint(Canvas canvas, Size size) {
    final inner = size.width - padding * 2;
    final cell = inner / 8;
    final frame = theme.frame;
    if (frame != null) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)),
        Paint()..color = frame,
      );
    }
    for (var square = 0; square < 64; square++) {
      final file = square & 7;
      final rank = square >> 3;
      final col = flipped ? 7 - file : file;
      final row = flipped ? rank : 7 - rank;
      final rect = Rect.fromLTWH(padding + col * cell, padding + row * cell, cell, cell);
      final isLight = (file + rank).isEven;
      canvas.drawRect(
        rect,
        Paint()..color = isLight ? theme.lightSquare : theme.darkSquare,
      );

      void tint(Color color, {bool circle = false, bool ring = false}) {
        if (circle) {
          canvas.drawCircle(rect.center, cell * 0.14, Paint()..color = color);
        } else if (ring) {
          canvas.drawCircle(
            rect.center,
            cell * 0.42,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = cell * 0.07
              ..color = color,
          );
        } else {
          canvas.drawRect(rect, Paint()..color = color);
        }
      }

      if (lastMove != null && (lastMove!.from == square || lastMove!.to == square)) {
        tint(theme.lastMove);
      }
      if (hint != null && (hint!.from == square || hint!.to == square)) {
        tint(theme.hint.withValues(alpha: 0.9));
      }
      if (selected == square) tint(theme.selected);
      if (checkSquare == square) tint(theme.check, circle: true);

      if (legalTargets.contains(square)) {
        if (captureTargets.contains(square)) {
          tint(theme.hint, ring: true);
        } else {
          tint(theme.hint, circle: true);
        }
      }

      if (showCoordinates) {
        final labelColor = isLight ? theme.darkSquare : theme.lightSquare;
        final textStyle = TextStyle(
          color: labelColor.withValues(alpha: 0.85),
          fontSize: cell * 0.2,
          fontWeight: FontWeight.w700,
        );
        // Files along the bottom row, ranks along the left column.
        if (row == 7) {
          final name = String.fromCharCode(97 + file);
          _text(canvas, name, Offset(rect.right - cell * 0.22, rect.bottom - cell * 0.24),
              textStyle, TextAlign.right);
        }
        if (col == 0) {
          _text(canvas, '${rank + 1}', Offset(rect.left + cell * 0.1, rect.top + cell * 0.06),
              textStyle, TextAlign.left);
        }
      }
    }
  }

  void _text(Canvas canvas, String value, Offset at, TextStyle style, TextAlign align) {
    final painter = TextPainter(
      text: TextSpan(text: value, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    final dx = align == TextAlign.right ? at.dx - painter.width : at.dx;
    painter.paint(canvas, Offset(dx, at.dy));
  }

  @override
  bool shouldRepaint(_BoardPainter old) =>
      old.lastMove != lastMove ||
      old.selected != selected ||
      old.checkSquare != checkSquare ||
      old.flipped != flipped ||
      old.hint != hint ||
      old.theme != theme ||
      old.captureTargets != captureTargets ||
      old.legalTargets != legalTargets;
}
