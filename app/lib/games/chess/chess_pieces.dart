// The chess pieces, drawn with plain canvas shapes.
//
// They are original artwork (no bundled pictures, no font glyphs), so the set
// looks the same on Android and Windows and scales to any square size without
// blurring: a flat, friendly "Staunton" look with a light body and a dark
// outline for white, and a dark body with a light rim for black.

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'chess_engine.dart';

/// Colours of one board set.
class ChessPieceStyle {
  const ChessPieceStyle({
    required this.whiteBody,
    required this.whiteEdge,
    required this.blackBody,
    required this.blackEdge,
  });

  final Color whiteBody;
  final Color whiteEdge;
  final Color blackBody;
  final Color blackEdge;

  static const ChessPieceStyle classic = ChessPieceStyle(
    whiteBody: Color(0xFFFDFCF8),
    whiteEdge: Color(0xFF3A3A45),
    blackBody: Color(0xFF2C2C36),
    blackEdge: Color(0xFF101018),
  );

  Color bodyFor(ChessColor color) => color == ChessColor.white ? whiteBody : blackBody;
  Color edgeFor(ChessColor color) => color == ChessColor.white ? whiteEdge : blackEdge;
}

/// Paints one piece, centred in the given box.
class ChessPiecePainter extends CustomPainter {
  const ChessPiecePainter({
    required this.piece,
    this.style = ChessPieceStyle.classic,
    this.highlight = false,
  });

  final ChessPiece piece;
  final ChessPieceStyle style;

  /// A soft glow, used for the piece that was moved last.
  final bool highlight;

  @override
  void paint(Canvas canvas, Size size) {
    final side = math.min(size.width, size.height);
    final body = Paint()
      ..style = PaintingStyle.fill
      ..color = style.bodyFor(piece.color)
      ..isAntiAlias = true;
    final edge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = side * 0.045
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..color = style.edgeFor(piece.color)
      ..isAntiAlias = true;

    canvas.save();
    // Every shape is designed in a 100x100 box; scale to the square.
    canvas.translate((size.width - side) / 2, (size.height - side) / 2);
    canvas.scale(side / 100);

    if (highlight) {
      final glow = Paint()
        ..color = style.edgeFor(piece.color).withValues(alpha: 0.18)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6);
      canvas.drawCircle(const Offset(50, 52), 34, glow);
    }

    switch (piece.type) {
      case ChessPieceType.pawn:
        _pawn(canvas, body, edge);
      case ChessPieceType.rook:
        _rook(canvas, body, edge);
      case ChessPieceType.knight:
        _knight(canvas, body, edge);
      case ChessPieceType.bishop:
        _bishop(canvas, body, edge);
      case ChessPieceType.queen:
        _queen(canvas, body, edge);
      case ChessPieceType.king:
        _king(canvas, body, edge);
    }
    canvas.restore();
  }

  // --------------------------------------------------------------- shapes

  /// The wide foot every piece stands on.
  void _base(Canvas canvas, Paint body, Paint edge) {
    final base = RRect.fromRectAndRadius(
      const Rect.fromLTWH(22, 78, 56, 13),
      const Radius.circular(6),
    );
    canvas.drawRRect(base, body);
    canvas.drawRRect(base, edge);
  }

  /// A rounded body that tapers from [topY] to the base.
  Path _bodyPath(double topY, double topHalfWidth, double bottomHalfWidth) {
    final path = Path()
      ..moveTo(50 - topHalfWidth, topY)
      ..cubicTo(
        50 - topHalfWidth - 2,
        topY + 22,
        50 - bottomHalfWidth,
        62,
        50 - bottomHalfWidth,
        79,
      )
      ..lineTo(50 + bottomHalfWidth, 79)
      ..cubicTo(
        50 + bottomHalfWidth,
        62,
        50 + topHalfWidth + 2,
        topY + 22,
        50 + topHalfWidth,
        topY,
      )
      ..close();
    return path;
  }

  void _pawn(Canvas canvas, Paint body, Paint edge) {
    _base(canvas, body, edge);
    final path = _bodyPath(40, 12, 20);
    canvas.drawPath(path, body);
    canvas.drawPath(path, edge);
    canvas.drawCircle(const Offset(50, 33), 13, body);
    canvas.drawCircle(const Offset(50, 33), 13, edge);
  }

  void _rook(Canvas canvas, Paint body, Paint edge) {
    _base(canvas, body, edge);
    // The tower.
    final tower = Path()
      ..moveTo(31, 30)
      ..lineTo(33, 76)
      ..lineTo(67, 76)
      ..lineTo(69, 30)
      ..close();
    canvas.drawPath(tower, body);
    canvas.drawPath(tower, edge);
    // The crenellated top: three notches.
    final top = Path()
      ..moveTo(28, 30)
      ..lineTo(28, 18)
      ..lineTo(37, 18)
      ..lineTo(37, 24)
      ..lineTo(45.5, 24)
      ..lineTo(45.5, 18)
      ..lineTo(54.5, 18)
      ..lineTo(54.5, 24)
      ..lineTo(63, 24)
      ..lineTo(63, 18)
      ..lineTo(72, 18)
      ..lineTo(72, 30)
      ..close();
    canvas.drawPath(top, body);
    canvas.drawPath(top, edge);
    // A band under the top.
    canvas.drawLine(const Offset(31, 38), const Offset(69, 38), edge);
  }

  void _knight(Canvas canvas, Paint body, Paint edge) {
    _base(canvas, body, edge);
    final head = Path()
      // Muzzle and jaw.
      ..moveTo(64, 24)
      ..cubicTo(72, 28, 74, 40, 71, 50)
      ..cubicTo(69, 60, 70, 70, 70, 78)
      ..lineTo(34, 78)
      ..cubicTo(34, 68, 38, 60, 46, 54)
      // Cheek and ear.
      ..cubicTo(40, 50, 36, 44, 38, 36)
      ..cubicTo(39, 31, 43, 27, 48, 26)
      ..lineTo(46, 18)
      ..cubicTo(52, 19, 58, 21, 64, 24)
      ..close();
    canvas.drawPath(head, body);
    canvas.drawPath(head, edge);
    // The eye and the mane hint.
    final dark = Paint()..color = style.edgeFor(piece.color);
    canvas.drawCircle(const Offset(56, 38), 2.6, dark);
    final mane = Path()
      ..moveTo(48, 26)
      ..cubicTo(52, 34, 52, 42, 48, 50);
    canvas.drawPath(
      mane,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round
        ..color = style.edgeFor(piece.color).withValues(alpha: 0.55),
    );
  }

  void _bishop(Canvas canvas, Paint body, Paint edge) {
    _base(canvas, body, edge);
    // The collar.
    final collar = RRect.fromRectAndRadius(
      const Rect.fromLTWH(30, 64, 40, 10),
      const Radius.circular(5),
    );
    canvas.drawRRect(collar, body);
    canvas.drawRRect(collar, edge);
    // The mitre.
    final mitre = Path()
      ..moveTo(50, 16)
      ..cubicTo(64, 28, 70, 44, 66, 62)
      ..lineTo(34, 62)
      ..cubicTo(30, 44, 36, 28, 50, 16)
      ..close();
    canvas.drawPath(mitre, body);
    canvas.drawPath(mitre, edge);
    // The slit.
    canvas.drawLine(const Offset(50, 30), const Offset(50, 48), edge);
    canvas.drawLine(const Offset(43, 40), const Offset(57, 40), edge);
    // The little ball on top.
    canvas.drawCircle(const Offset(50, 13), 6, body);
    canvas.drawCircle(const Offset(50, 13), 6, edge);
  }

  void _queen(Canvas canvas, Paint body, Paint edge) {
    _base(canvas, body, edge);
    // The flared skirt with a waist.
    final skirt = Path()
      ..moveTo(36, 44)
      ..cubicTo(30, 56, 26, 68, 26, 78)
      ..lineTo(74, 78)
      ..cubicTo(74, 68, 70, 56, 64, 44)
      ..close();
    canvas.drawPath(skirt, body);
    canvas.drawPath(skirt, edge);
    // The crown: five points with balls.
    final crown = Path()
      ..moveTo(30, 46)
      ..lineTo(24, 24)
      ..lineTo(38, 34)
      ..lineTo(50, 20)
      ..lineTo(62, 34)
      ..lineTo(76, 24)
      ..lineTo(70, 46)
      ..close();
    canvas.drawPath(crown, body);
    canvas.drawPath(crown, edge);
    for (final point in const [Offset(24, 22), Offset(38, 31), Offset(50, 17), Offset(62, 31), Offset(76, 22)]) {
      canvas.drawCircle(point, 4.4, body);
      canvas.drawCircle(point, 4.4, edge);
    }
    canvas.drawLine(const Offset(30, 48), const Offset(70, 48), edge);
  }

  void _king(Canvas canvas, Paint body, Paint edge) {
    _base(canvas, body, edge);
    final skirt = Path()
      ..moveTo(36, 48)
      ..cubicTo(30, 58, 27, 69, 27, 78)
      ..lineTo(73, 78)
      ..cubicTo(73, 69, 70, 58, 64, 48)
      ..close();
    canvas.drawPath(skirt, body);
    canvas.drawPath(skirt, edge);
    // The crown band.
    final band = Path()
      ..moveTo(29, 48)
      ..lineTo(31, 34)
      ..lineTo(69, 34)
      ..lineTo(71, 48)
      ..close();
    canvas.drawPath(band, body);
    canvas.drawPath(band, edge);
    // The cross.
    final cross = Path()
      ..moveTo(50, 6)
      ..lineTo(50, 30)
      ..moveTo(40, 16)
      ..lineTo(60, 16);
    canvas.drawPath(
      cross,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 7
        ..strokeCap = StrokeCap.round
        ..color = style.bodyFor(piece.color),
    );
    canvas.drawPath(
      cross,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round
        ..color = style.edgeFor(piece.color),
    );
    canvas.drawLine(const Offset(29, 40), const Offset(71, 40), edge);
  }

  @override
  bool shouldRepaint(ChessPiecePainter oldDelegate) =>
      oldDelegate.piece != piece ||
      oldDelegate.highlight != highlight ||
      oldDelegate.style != style;
}

/// A small widget version, for the captured-pieces strips and the move list.
class ChessPieceIcon extends StatelessWidget {
  const ChessPieceIcon({
    super.key,
    required this.piece,
    this.size = 22,
    this.style = ChessPieceStyle.classic,
  });

  final ChessPiece piece;
  final double size;
  final ChessPieceStyle style;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: ChessPiecePainter(piece: piece, style: style)),
    );
  }
}
