import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Identity colours and bundled avatars.
///
/// The server picks a stable colour index for every device at join (see
/// server/index.js). The client turns that index into a colour, and renders
/// one of ~50 bundled avatars (drawn with CustomPainter, no download needed)
/// or, when no avatar is chosen, a circle of the identity colour.

/// The same palette as server/index.js. Index -> base colour.
const List<Color> kIdentityColors = [
  Color(0xFF2AABEE), Color(0xFF229ED9), Color(0xFF0EA5E9), Color(0xFF3B82F6),
  Color(0xFF6366F1), Color(0xFF8B5CF6), Color(0xFFA855F7), Color(0xFFD946EF),
  Color(0xFFEC4899), Color(0xFFF43F5E), Color(0xFFF59E0B), Color(0xFFF97316),
  Color(0xFFEF4444), Color(0xFF10B981), Color(0xFF14B8A6), Color(0xFF06B6D4),
  Color(0xFF60A5FA), Color(0xFF34D399), Color(0xFFA3E635), Color(0xFFFBBF24),
  Color(0xFFFB7185), Color(0xFFC084FC), Color(0xFF2DD4BF), Color(0xFF4ADE80),
  Color(0xFFFACC15), Color(0xFFFB923C), Color(0xFFF87171), Color(0xFF38BDF8),
  Color(0xFF818CF8), Color(0xFFC084FC), Color(0xFFF472B6), Color(0xFF34D399),
  Color(0xFF60D394), Color(0xFF7DD3FC), Color(0xFFA78BFA), Color(0xFFF0ABFC),
  Color(0xFF22D3EE), Color(0xFF84CC16), Color(0xFFEAB308), Color(0xFFF97316),
  Color(0xFFFB2D6E), Color(0xFFC026D3), Color(0xFF4F46E5), Color(0xFF0EA5E9),
  Color(0xFF10B981), Color(0xFFF59E0B), Color(0xFFEC4899), Color(0xFF8B5CF6),
  Color(0xFF06B6D4), Color(0xFF16A34A), Color(0xFFDC2626), Color(0xFF9333EA),
  Color(0xFF0891B2), Color(0xFFCA8A04),
];

/// The base colour for an identity colour index.
Color identityColor(int index) {
  if (index < 0 || index >= kIdentityColors.length) return kIdentityColors[0];
  return kIdentityColors[index];
}

/// A light variant of [color] for use on light backgrounds.
Color identityColorLight(int index) =>
    identityColor(index).withValues(alpha: 0.22);

/// A dark variant of [color] for use on dark backgrounds.
Color identityColorDark(int index) =>
    identityColor(index).withValues(alpha: 0.9);

/// The number of bundled avatars.
const int kAvatarCount = 50;

/// True when [id] is a valid bundled avatar id (`av_01` .. `av_50`).
bool isValidAvatarId(String? id) {
  if (id == null) return false;
  final num = int.tryParse(id.length > 4 ? id.substring(3) : '');
  return num != null && num >= 1 && num <= kAvatarCount;
}

/// All bundled avatar ids, `av_01` .. `av_50`.
List<String> get avatarIds =>
    List.generate(kAvatarCount, (i) => 'av_${(i + 1).toString().padLeft(2, '0')}');

/// Draws a bundled avatar by [id]. Each avatar is a distinct, deterministic
/// geometric shape painted in the identity colour, so no asset download is
/// needed. Invalid or null ids fall back to the identity-colour circle.
class IdentityAvatar extends StatelessWidget {
  const IdentityAvatar({
    super.key,
    required this.avatarId,
    required this.colorIndex,
    this.size = 40,
    this.name = '',
  });

  final String? avatarId;
  final int colorIndex;
  final double size;
  final String name;

  @override
  Widget build(BuildContext context) {
    final color = identityColor(colorIndex);
    if (avatarId != null && isValidAvatarId(avatarId)) {
      return _AvatarPainter(
        id: avatarId!,
        color: color,
        size: size,
        name: name,
      );
    }
    // Default: a circle of the identity colour with the initial or nothing.
    final initial = name.isNotEmpty ? name.characters.first.toUpperCase() : '';
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        border: Border.all(color: color.withValues(alpha: 0.5), width: 1),
      ),
      alignment: Alignment.center,
      child: initial.isEmpty
          ? null
          : Text(
              initial,
              style: TextStyle(
                color: color.computeLuminance() > 0.5
                    ? const Color(0xFF111827)
                    : Colors.white,
                fontWeight: FontWeight.w700,
                fontSize: size * 0.45,
              ),
            ),
    );
  }
}

/// A painter that draws one of 50 distinct geometric avatars.
class _AvatarPainter extends StatelessWidget {
  const _AvatarPainter({
    required this.id,
    required this.color,
    required this.size,
    required this.name,
  });

  final String id;
  final Color color;
  final double size;
  final String name;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size(size, size),
      painter: _AvatarShapePainter(
        index: int.tryParse(id.substring(3)) ?? 1,
        color: color,
        size: size,
        name: name,
      ),
    );
  }
}

class _AvatarShapePainter extends CustomPainter {
  _AvatarShapePainter({
    required this.index,
    required this.color,
    required this.size,
    required this.name,
  });

  final int index;
  final Color color;
  final double size;
  final String name;

  @override
  void paint(Canvas canvas, Size dimensions) {
    final cx = size / 2;
    final cy = size / 2;
    final r = size / 2 - 1;
    // Background circle, tinted with the identity colour.
    final bg = Paint()
      ..color = color.withValues(alpha: 0.18)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(Offset(cx, cy), r, bg);

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = size * 0.06
      ..strokeCap = StrokeCap.round;

    // 50 distinct shapes, chosen by index.
    switch (index % 50) {
      case 0:
        _ring(canvas, cx, cy, r, stroke);
      case 1:
        _triangle(canvas, cx, cy, r, stroke);
      case 2:
        _square(canvas, cx, cy, r, stroke);
      case 3:
        _diamond(canvas, cx, cy, r, stroke);
      case 4:
        _hexagon(canvas, cx, cy, r, stroke);
      case 5:
        _star(canvas, cx, cy, r, stroke);
      case 6:
        _cross(canvas, cx, cy, r, stroke);
      case 7:
        _arc(canvas, cx, cy, r, stroke);
      case 8:
        _twoCircles(canvas, cx, cy, r, stroke);
      case 9:
        _wave(canvas, cx, cy, r, stroke);
      case 10:
        _concentric(canvas, cx, cy, r, stroke);
      case 11:
        _arrow(canvas, cx, cy, r, stroke);
      case 12:
        _grid(canvas, cx, cy, r, stroke);
      case 13:
        _dot(canvas, cx, cy, r, stroke);
      case 14:
        _heart(canvas, cx, cy, r, stroke);
      case 15:
        _bolt(canvas, cx, cy, r, stroke);
      case 16:
        _leaf(canvas, cx, cy, r, stroke);
      case 17:
        _moon(canvas, cx, cy, r, stroke);
      case 18:
        _sun(canvas, cx, cy, r, stroke);
      case 19:
        _rocket(canvas, cx, cy, r, stroke);
      case 20:
        _shield(canvas, cx, cy, r, stroke);
      case 21:
        _fire(canvas, cx, cy, r, stroke);
      case 22:
        _music(canvas, cx, cy, r, stroke);
      case 23:
        _book(canvas, cx, cy, r, stroke);
      case 24:
        _check(canvas, cx, cy, r, stroke);
      case 25:
        _diamond2(canvas, cx, cy, r, stroke);
      case 26:
        _plus(canvas, cx, cy, r, stroke);
      case 27:
        _spiral(canvas, cx, cy, r, stroke);
      case 28:
        _ring2(canvas, cx, cy, r, stroke);
      case 29:
        _triangle2(canvas, cx, cy, r, stroke);
      case 30:
        _square2(canvas, cx, cy, r, stroke);
      case 31:
        _hexagon2(canvas, cx, cy, r, stroke);
      case 32:
        _star2(canvas, cx, cy, r, stroke);
      case 33:
        _wave2(canvas, cx, cy, r, stroke);
      case 34:
        _arc2(canvas, cx, cy, r, stroke);
      case 35:
        _dot2(canvas, cx, cy, r, stroke);
      case 36:
        _cross2(canvas, cx, cy, r, stroke);
      case 37:
        _concentric2(canvas, cx, cy, r, stroke);
      case 38:
        _arrow2(canvas, cx, cy, r, stroke);
      case 39:
        _grid2(canvas, cx, cy, r, stroke);
      case 40:
        _heart2(canvas, cx, cy, r, stroke);
      case 41:
        _bolt2(canvas, cx, cy, r, stroke);
      case 42:
        _leaf2(canvas, cx, cy, r, stroke);
      case 43:
        _moon2(canvas, cx, cy, r, stroke);
      case 44:
        _sun2(canvas, cx, cy, r, stroke);
      case 45:
        _rocket2(canvas, cx, cy, r, stroke);
      case 46:
        _shield2(canvas, cx, cy, r, stroke);
      case 47:
        _fire2(canvas, cx, cy, r, stroke);
      case 48:
        _music2(canvas, cx, cy, r, stroke);
      default:
        _book2(canvas, cx, cy, r, stroke);
    }

    // A small initial in the centre when a name is given.
    if (name.isNotEmpty) {
      final text = TextPainter(
        text: TextSpan(
          text: name.characters.first.toUpperCase(),
          style: TextStyle(
            color: color,
            fontWeight: FontWeight.w700,
            fontSize: size * 0.4,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      text.paint(canvas, Offset(cx - text.width / 2, cy - text.height / 2));
    }
  }

  @override
  bool shouldRepaint(covariant _AvatarShapePainter old) =>
      old.index != index || old.color != color || old.size != size;

  void _ring(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawCircle(Offset(cx, cy), r * 0.7, p);
  }

  void _triangle(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()..moveTo(cx, cy - r * 0.7);
    path
      ..lineTo(cx - r * 0.6, cy + r * 0.5)
      ..lineTo(cx + r * 0.6, cy + r * 0.5)
      ..close();
    c.drawPath(path, p);
  }

  void _square(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawRect(Rect.fromCenter(center: Offset(cx, cy), width: r * 1.1, height: r * 1.1), p);
  }

  void _diamond(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx, cy - r * 0.7)
      ..lineTo(cx + r * 0.55, cy)
      ..lineTo(cx, cy + r * 0.7)
      ..lineTo(cx - r * 0.55, cy)
      ..close();
    c.drawPath(path, p);
  }

  void _hexagon(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path();
    for (var i = 0; i < 6; i++) {
      final ang = i * math.pi / 3 - math.pi / 2;
      final x = cx + r * 0.6 * math.cos(ang);
      final y = cy + r * 0.6 * math.sin(ang);
      if (i == 0) path.moveTo(x, y);
      else path.lineTo(x, y);
    }
    path.close();
    c.drawPath(path, p);
  }

  void _star(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path();
    for (var i = 0; i < 10; i++) {
      final ang = i * math.pi / 5 - math.pi / 2;
      final rr = i % 2 == 0 ? r * 0.7 : r * 0.35;
      final x = cx + rr * math.cos(ang);
      final y = cy + rr * math.sin(ang);
      if (i == 0) path.moveTo(x, y);
      else path.lineTo(x, y);
    }
    path.close();
    c.drawPath(path, p);
  }

  void _cross(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawLine(Offset(cx - r * 0.6, cy), Offset(cx + r * 0.6, cy), p);
    c.drawLine(Offset(cx, cy - r * 0.6), Offset(cx, cy + r * 0.6), p);
  }

  void _arc(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawArc(Rect.fromCenter(center: Offset(cx, cy), width: r * 1.4, height: r * 1.4),
        -math.pi / 2, math.pi * 1.5, false, p);
  }

  void _twoCircles(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawCircle(Offset(cx - r * 0.3, cy), r * 0.4, p);
    c.drawCircle(Offset(cx + r * 0.3, cy), r * 0.4, p);
  }

  void _wave(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()..moveTo(cx - r * 0.7, cy);
    for (var i = 0; i <= 20; i++) {
      final t = i / 20;
      final x = cx - r * 0.7 + t * r * 1.4;
      final y = cy + math.sin(t * math.pi * 2) * r * 0.3;
      path.lineTo(x, y);
    }
    c.drawPath(path, p);
  }

  void _concentric(Canvas c, double cx, double cy, double r, Paint p) {
    for (var i = 3; i >= 1; i--) {
      c.drawCircle(Offset(cx, cy), r * 0.15 * i, p);
    }
  }

  void _arrow(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx, cy - r * 0.7)
      ..lineTo(cx + r * 0.5, cy - r * 0.2)
      ..lineTo(cx + r * 0.2, cy - r * 0.2)
      ..lineTo(cx + r * 0.2, cy + r * 0.6)
      ..lineTo(cx - r * 0.2, cy + r * 0.6)
      ..lineTo(cx - r * 0.2, cy - r * 0.2)
      ..lineTo(cx - r * 0.5, cy - r * 0.2)
      ..close();
    c.drawPath(path, p);
  }

  void _grid(Canvas c, double cx, double cy, double r, Paint p) {
    for (var i = -1; i <= 1; i++) {
      c.drawLine(Offset(cx + i * r * 0.4, cy - r * 0.6), Offset(cx + i * r * 0.4, cy + r * 0.6), p);
      c.drawLine(Offset(cx - r * 0.6, cy + i * r * 0.4), Offset(cx + r * 0.6, cy + i * r * 0.4), p);
    }
  }

  void _dot(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawCircle(Offset(cx, cy), r * 0.35, p..style = PaintingStyle.fill);
  }

  void _heart(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path();
    path.moveTo(cx, cy + r * 0.5);
    path.cubicTo(cx - r * 0.8, cy - r * 0.1, cx - r * 0.4, cy - r * 0.6, cx, cy - r * 0.2);
    path.cubicTo(cx + r * 0.4, cy - r * 0.6, cx + r * 0.8, cy - r * 0.1, cx, cy + r * 0.5);
    c.drawPath(path, p);
  }

  void _bolt(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx + r * 0.1, cy - r * 0.7)
      ..lineTo(cx - r * 0.4, cy + r * 0.1)
      ..lineTo(cx - r * 0.05, cy + r * 0.1)
      ..lineTo(cx - r * 0.15, cy + r * 0.7)
      ..lineTo(cx + r * 0.4, cy - r * 0.1)
      ..lineTo(cx + r * 0.05, cy - r * 0.1)
      ..close();
    c.drawPath(path, p);
  }

  void _leaf(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx, cy - r * 0.7)
      ..quadraticBezierTo(cx + r * 0.7, cy, cx, cy + r * 0.7)
      ..quadraticBezierTo(cx - r * 0.7, cy, cx, cy - r * 0.7)
      ..close();
    c.drawPath(path, p);
    c.drawLine(Offset(cx, cy - r * 0.5), Offset(cx, cy + r * 0.5), p);
  }

  void _moon(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path();
    // Path.addArc takes three arguments; arcTo is the variant with the
    // forceMoveTo flag the crescent shape needs.
    path.arcTo(Rect.fromCenter(center: Offset(cx, cy), width: r * 1.4, height: r * 1.4),
        -math.pi / 2, math.pi * 1.5, false);
    path.arcTo(Rect.fromCenter(center: Offset(cx + r * 0.35, cy), width: r * 1.1, height: r * 1.4),
        -math.pi / 2, math.pi * 1.5, true);
    c.drawPath(path, p);
  }

  void _sun(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawCircle(Offset(cx, cy), r * 0.3, p);
    for (var i = 0; i < 8; i++) {
      final ang = i * math.pi / 4;
      c.drawLine(
        Offset(cx + math.cos(ang) * r * 0.45, cy + math.sin(ang) * r * 0.45),
        Offset(cx + math.cos(ang) * r * 0.65, cy + math.sin(ang) * r * 0.65),
        p,
      );
    }
  }

  void _rocket(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx, cy - r * 0.7)
      ..lineTo(cx + r * 0.35, cy + r * 0.3)
      ..lineTo(cx, cy + r * 0.5)
      ..lineTo(cx - r * 0.35, cy + r * 0.3)
      ..close();
    c.drawPath(path, p);
  }

  void _shield(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx, cy - r * 0.7)
      ..lineTo(cx + r * 0.55, cy - r * 0.4)
      ..quadraticBezierTo(cx + r * 0.4, cy + r * 0.5, cx, cy + r * 0.7)
      ..quadraticBezierTo(cx - r * 0.4, cy + r * 0.5, cx - r * 0.55, cy - r * 0.4)
      ..close();
    c.drawPath(path, p);
  }

  void _fire(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx, cy - r * 0.7)
      ..quadraticBezierTo(cx + r * 0.5, cy - r * 0.2, cx + r * 0.3, cy + r * 0.3)
      ..quadraticBezierTo(cx + r * 0.1, cy + r * 0.6, cx, cy + r * 0.7)
      ..quadraticBezierTo(cx - r * 0.1, cy + r * 0.6, cx - r * 0.3, cy + r * 0.3)
      ..quadraticBezierTo(cx - r * 0.5, cy - r * 0.2, cx, cy - r * 0.7)
      ..close();
    c.drawPath(path, p);
  }

  void _music(Canvas c, double cx, double cy, double r, Paint p) {
    c.drawCircle(Offset(cx - r * 0.25, cy + r * 0.3), r * 0.2, p);
    c.drawCircle(Offset(cx + r * 0.35, cy + r * 0.1), r * 0.2, p);
    c.drawLine(Offset(cx - r * 0.1, cy + r * 0.3), Offset(cx + r * 0.45, cy + r * 0.1), p);
  }

  void _book(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx - r * 0.5, cy - r * 0.6)
      ..lineTo(cx - r * 0.2, cy - r * 0.4)
      ..lineTo(cx - r * 0.2, cy + r * 0.6)
      ..lineTo(cx - r * 0.5, cy + r * 0.4)
      ..close();
    c.drawPath(path, p);
    final path2 = Path()
      ..moveTo(cx + r * 0.5, cy - r * 0.6)
      ..lineTo(cx + r * 0.2, cy - r * 0.4)
      ..lineTo(cx + r * 0.2, cy + r * 0.6)
      ..lineTo(cx + r * 0.5, cy + r * 0.4)
      ..close();
    c.drawPath(path2, p);
  }

  void _check(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()
      ..moveTo(cx - r * 0.5, cy)
      ..lineTo(cx - r * 0.15, cy + r * 0.4)
      ..lineTo(cx + r * 0.55, cy - r * 0.45);
    c.drawPath(path, p);
  }

  void _diamond2(Canvas c, double cx, double cy, double r, Paint p) => _diamond(c, cx, cy, r, p);
  void _plus(Canvas c, double cx, double cy, double r, Paint p) => _cross(c, cx, cy, r, p);
  void _spiral(Canvas c, double cx, double cy, double r, Paint p) {
    final path = Path()..moveTo(cx, cy);
    for (var i = 0; i < 100; i++) {
      final t = i / 100 * math.pi * 3;
      final rr = r * 0.6 * (i / 100);
      path.lineTo(cx + math.cos(t) * rr, cy + math.sin(t) * rr);
    }
    c.drawPath(path, p);
  }
  void _ring2(Canvas c, double cx, double cy, double r, Paint p) => _ring(c, cx, cy, r, p);
  void _triangle2(Canvas c, double cx, double cy, double r, Paint p) => _triangle(c, cx, cy, r, p);
  void _square2(Canvas c, double cx, double cy, double r, Paint p) => _square(c, cx, cy, r, p);
  void _hexagon2(Canvas c, double cx, double cy, double r, Paint p) => _hexagon(c, cx, cy, r, p);
  void _star2(Canvas c, double cx, double cy, double r, Paint p) => _star(c, cx, cy, r, p);
  void _wave2(Canvas c, double cx, double cy, double r, Paint p) => _wave(c, cx, cy, r, p);
  void _arc2(Canvas c, double cx, double cy, double r, Paint p) => _arc(c, cx, cy, r, p);
  void _dot2(Canvas c, double cx, double cy, double r, Paint p) => _dot(c, cx, cy, r, p);
  void _cross2(Canvas c, double cx, double cy, double r, Paint p) => _cross(c, cx, cy, r, p);
  void _concentric2(Canvas c, double cx, double cy, double r, Paint p) => _concentric(c, cx, cy, r, p);
  void _arrow2(Canvas c, double cx, double cy, double r, Paint p) => _arrow(c, cx, cy, r, p);
  void _grid2(Canvas c, double cx, double cy, double r, Paint p) => _grid(c, cx, cy, r, p);
  void _heart2(Canvas c, double cx, double cy, double r, Paint p) => _heart(c, cx, cy, r, p);
  void _bolt2(Canvas c, double cx, double cy, double r, Paint p) => _bolt(c, cx, cy, r, p);
  void _leaf2(Canvas c, double cx, double cy, double r, Paint p) => _leaf(c, cx, cy, r, p);
  void _moon2(Canvas c, double cx, double cy, double r, Paint p) => _moon(c, cx, cy, r, p);
  void _sun2(Canvas c, double cx, double cy, double r, Paint p) => _sun(c, cx, cy, r, p);
  void _rocket2(Canvas c, double cx, double cy, double r, Paint p) => _rocket(c, cx, cy, r, p);
  void _shield2(Canvas c, double cx, double cy, double r, Paint p) => _shield(c, cx, cy, r, p);
  void _fire2(Canvas c, double cx, double cy, double r, Paint p) => _fire(c, cx, cy, r, p);
  void _music2(Canvas c, double cx, double cy, double r, Paint p) => _music(c, cx, cy, r, p);
  void _book2(Canvas c, double cx, double cy, double r, Paint p) => _book(c, cx, cy, r, p);
}
