import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/palette.dart';

/// Background ids per theme. Labels are in i18n as `bg_<id>`.
const List<String> kHackerBackgrounds = ['matrix', 'scanline', 'circuit', 'particles', 'plain'];
const List<String> kCleanBackgrounds = ['dots', 'grid', 'gradient', 'shapes', 'paper', 'plain'];
/// Blue & pink uses the soft styles, with a gradient by default.
const List<String> kBluePinkBackgrounds = ['gradient', 'shapes', 'dots', 'grid', 'paper', 'plain'];
/// Black and white: only line and dot patterns, no colour.
const List<String> kMonoBackgrounds = ['grid', 'dots', 'plain'];
/// Normal dark: calm patterns in the slate and sky-blue palette.
const List<String> kNormalDarkBackgrounds = ['dots', 'grid', 'gradient', 'shapes', 'plain'];
/// Glass: the aurora gradient with drifting light orbs is the signature look
/// (there has to be something behind a panel for the blur to show), with a few
/// quieter options.
const List<String> kGlassBackgrounds = ['aurora', 'plain', 'dots', 'shapes'];

/// Light neon: thin cyan and violet line patterns on cream.
const List<String> kNeonLightBackgrounds = ['circuit', 'grid', 'dots', 'plain'];

/// Telegram: the classic soft gradient wallpapers plus faded geometry and a
/// plain colour. All presets are static (no animation) and draw with the
/// palette colours, so they stay in harmony with the active theme.
const List<String> kTelegramBackgrounds = ['tg_blue', 'tg_green', 'tg_violet', 'tg_pink', 'tg_shapes', 'tg_plain'];

/// Background choices for a theme.
List<String> backgroundsFor(String theme) {
  switch (theme) {
    case 'hacker':
      return kHackerBackgrounds;
    case 'bluepink':
      return kBluePinkBackgrounds;
    case 'mono':
      return kMonoBackgrounds;
    case 'normaldark':
      return kNormalDarkBackgrounds;
    case 'neonlight':
      return kNeonLightBackgrounds;
    case 'glass':
      return kGlassBackgrounds;
    case 'telegram':
      return kTelegramBackgrounds;
    default:
      return kCleanBackgrounds;
  }
}

/// Chat background. Animated styles (matrix, scan band, particles) run one
/// shared ticker; static styles never repaint. All drawing is in a
/// CustomPainter behind a RepaintBoundary, so it does not touch the messages.
class ChatBackground extends StatefulWidget {
  const ChatBackground({super.key, required this.id, required this.palette, required this.child});

  final String id;
  final Palette palette;
  final Widget child;

  static bool isAnimated(String id) =>
      id == 'matrix' || id == 'scanline' || id == 'particles' || id == 'circuit' || id == 'aurora';

  @override
  State<ChatBackground> createState() => _ChatBackgroundState();
}

class _ChatBackgroundState extends State<ChatBackground> with SingleTickerProviderStateMixin {
  late final AnimationController _clock = AnimationController(vsync: this, duration: const Duration(seconds: 30));

  @override
  void initState() {
    super.initState();
    _syncClock();
  }

  @override
  void didUpdateWidget(covariant ChatBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncClock();
  }

  void _syncClock() {
    if (ChatBackground.isAnimated(widget.id)) {
      if (!_clock.isAnimating) _clock.repeat();
    } else {
      _clock.stop();
    }
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    return Stack(
      children: [
        Positioned.fill(
          child: p.backgroundGradient == null
              ? ColoredBox(color: p.bg)
              : DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: p.backgroundGradient!,
                    ),
                  ),
                ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _ChatBackgroundPainter(widget.id, p, _clock),
                isComplex: ChatBackground.isAnimated(widget.id),
              ),
            ),
          ),
        ),
        Positioned.fill(child: widget.child),
      ],
    );
  }
}

class _ChatBackgroundPainter extends CustomPainter {
  _ChatBackgroundPainter(this.id, this.palette, Animation<double> clock)
      : _clock = clock,
        super(repaint: ChatBackground.isAnimated(id) ? clock : null);

  final String id;
  final Palette palette;
  final Animation<double> _clock;

  @override
  void paint(Canvas canvas, Size size) {
    switch (id) {
      case 'matrix':
        _matrix(canvas, size);
      case 'scanline':
        _scanline(canvas, size);
      case 'circuit':
        _circuit(canvas, size);
      case 'particles':
        _particles(canvas, size);
      case 'dots':
        _dots(canvas, size);
      case 'grid':
        _grid(canvas, size);
      case 'gradient':
        _gradient(canvas, size);
      case 'shapes':
        _shapes(canvas, size);
      case 'paper':
        _paper(canvas, size);
      case 'tg_blue':
        _tgGradient(canvas, size, 0);
      case 'tg_green':
        _tgGradient(canvas, size, 70);
      case 'tg_violet':
        _tgGradient(canvas, size, 165);
      case 'tg_pink':
        _tgGradient(canvas, size, 330);
      case 'tg_shapes':
        _tgShapes(canvas, size);
      case 'aurora':
        _aurora(canvas, size);
      default:
        break; // plain
    }
  }

  /// Aurora: blue, violet and pink light drifting behind the panels, plus a
  /// faint grain so the blurred surfaces have something to pick up. This is what
  /// makes the glass theme look like glass instead of flat translucency.
  void _aurora(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final t = _clock.value * 2 * math.pi;
    final colors = palette.backgroundGradient ??
        [palette.accent, palette.accentSoft, palette.bg];
    final short = size.shortestSide;

    // Three slow orbits: each orb keeps its own phase and radius.
    final orbs = <({Offset center, double radius, Color color, double alpha})>[
      (
        center: Offset(
          size.width * (0.24 + 0.16 * math.sin(t)),
          size.height * (0.22 + 0.10 * math.cos(t * 0.8)),
        ),
        radius: short * 0.62,
        color: colors[0],
        alpha: 0.55,
      ),
      (
        center: Offset(
          size.width * (0.78 + 0.12 * math.cos(t * 0.7)),
          size.height * (0.34 + 0.12 * math.sin(t * 0.9)),
        ),
        radius: short * 0.55,
        color: colors[(colors.length > 1 ? 1 : 0)],
        alpha: 0.45,
      ),
      (
        center: Offset(
          size.width * (0.5 + 0.22 * math.sin(t * 0.55 + 1.7)),
          size.height * (0.82 + 0.10 * math.cos(t * 0.6)),
        ),
        radius: short * 0.7,
        color: colors[(colors.length > 2 ? 2 : 0)],
        alpha: 0.42,
      ),
      if (colors.length > 3)
        (
          center: Offset(
            size.width * (0.88 + 0.08 * math.sin(t * 0.5 + 0.6)),
            size.height * (0.76 + 0.08 * math.cos(t * 0.65)),
          ),
          radius: short * 0.45,
          color: colors[3],
          alpha: 0.35,
        ),
    ];
    for (final orb in orbs) {
      canvas.drawCircle(
        orb.center,
        orb.radius,
        Paint()
          ..shader = RadialGradient(
            colors: [orb.color.withValues(alpha: orb.alpha), orb.color.withValues(alpha: 0)],
          ).createShader(Rect.fromCircle(center: orb.center, radius: orb.radius)),
      );
    }
    // A light wash from the top keeps white text/panel borders readable.
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.white.withValues(alpha: palette.dark ? 0.04 : 0.22),
            Colors.white.withValues(alpha: 0),
          ],
        ).createShader(rect),
    );
  }

  /// Telegram-style soft gradient: two fading radial washes over the base
  /// background. [hueShiftDeg] rotates the accent hue so each preset has its
  /// own classic colour while keeping the palette's saturation and lightness.
  void _tgGradient(Canvas canvas, Size size, double hueShiftDeg) {
    final rect = Offset.zero & size;
    final a = _shiftHue(palette.accent, hueShiftDeg);
    final b = _shiftHue(palette.accentSoft, hueShiftDeg);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.8, -0.9),
          radius: 1.3,
          colors: [a.withValues(alpha: 0.20), a.withValues(alpha: 0)],
        ).createShader(rect),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.9, 0.9),
          radius: 1.2,
          colors: [b.withValues(alpha: 0.18), b.withValues(alpha: 0)],
        ).createShader(rect),
    );
  }

  /// Faded Telegram geometry: a few soft circles and rounded squares.
  void _tgShapes(Canvas canvas, Size size) {
    final r = math.Random(91);
    final paint = Paint()..color = palette.accent.withValues(alpha: 0.07);
    final paintSoft = Paint()..color = palette.accentSoft.withValues(alpha: 0.10);
    for (var i = 0; i < 7; i++) {
      final center = Offset(r.nextDouble() * size.width, r.nextDouble() * size.height);
      final radius = 50.0 + r.nextDouble() * 130;
      if (i.isEven) {
        canvas.drawCircle(center, radius, paint);
      } else {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: center, width: radius * 1.7, height: radius * 1.2),
            const Radius.circular(28),
          ),
          paintSoft,
        );
      }
    }
  }

  /// Returns [color] with its hue rotated by [deg] degrees (0..360). Saturation
  /// and lightness are kept, so the result still fits the theme.
  static Color _shiftHue(Color color, double deg) {
    if (deg == 0) return color;
    final hsv = HSVColor.fromColor(color);
    final h = (hsv.hue + deg) % 360;
    return hsv.withHue(h).toColor();
  }

  // Matrix rain: each column has a bright head and a short dim tail.
  static const _glyphs = '01ABCDEF#%&*+<>';
  static final Map<int, TextPainter> _glyphCache = {};
  static Color? _cachedFor;

  TextPainter _glyph(int ch, int level) {
    if (_cachedFor != palette.accent) {
      _glyphCache.clear();
      _cachedFor = palette.accent;
    }
    final key = ch * 10 + level;
    return _glyphCache.putIfAbsent(key, () {
      final alpha = level == 0 ? 0.95 : (0.55 - level * 0.07).clamp(0.08, 0.55);
      final painter = TextPainter(
        text: TextSpan(
          text: _glyphs[ch % _glyphs.length],
          style: TextStyle(
            color: (level == 0 ? palette.text : palette.accent).withValues(alpha: alpha),
            fontSize: 14,
            fontFamily: 'JetBrainsMono',
            height: 1,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      return painter;
    });
  }

  void _matrix(Canvas canvas, Size size) {
    const colW = 18.0;
    const tail = 7;
    final t = _clock.value;
    final cols = (size.width / colW).ceil();
    for (var i = 0; i < cols; i++) {
      final r = math.Random(i * 97 + 3);
      final speed = 0.25 + r.nextDouble() * 0.5; // screens per cycle
      final offset = r.nextDouble();
      final period = size.height + 200;
      final head = ((t * speed + offset) * period) % period - 100;
      for (var k = 0; k < tail; k++) {
        final y = head - k * 16;
        if (y < -16 || y > size.height) continue;
        final ch = (i * 7 + k * 3 + (t * 40).floor()) % _glyphs.length;
        _glyph(ch, k).paint(canvas, Offset(i * colW, y));
      }
    }
  }

  void _scanline(Canvas canvas, Size size) {
    const step = 36.0;
    final grid = Paint()
      ..color = palette.accent.withValues(alpha: 0.07)
      ..strokeWidth = 1;
    for (double x = 0; x <= size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    for (double y = 0; y <= size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    final bandTop = size.height * _clock.value - 40;
    final band = Rect.fromLTWH(0, bandTop, size.width, 80);
    canvas.drawRect(
      band,
      Paint()
        ..shader = LinearGradient(colors: [
          palette.accent.withValues(alpha: 0),
          palette.accent.withValues(alpha: 0.16),
          palette.accent.withValues(alpha: 0),
        ]).createShader(band),
    );
    final lines = Paint()..color = palette.border.withValues(alpha: 0.5);
    for (double y = 0; y < size.height; y += 4) {
      canvas.drawRect(Rect.fromLTWH(0, y, size.width, 1), lines);
    }
  }

  /// Circuit: fixed traces with light pulses running along them. The pulses use
  /// whole-number speeds, so the 30 s loop of the clock repeats seamlessly.
  void _circuit(Canvas canvas, Size size) {
    final r = math.Random(11);
    final t = _clock.value;
    final line = Paint()
      ..color = palette.accent.withValues(alpha: 0.18)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;
    final node = Paint()..color = palette.accent.withValues(alpha: 0.35);
    final glow = Paint()..color = palette.accentSoft.withValues(alpha: 0.22);
    final pulse = Paint()..color = palette.accentSoft.withValues(alpha: 0.95);
    final w = size.width.toInt().clamp(1, 100000);
    final h = size.height.toInt().clamp(1, 100000);
    for (var n = 0; n < 40; n++) {
      var x = r.nextInt(w).toDouble();
      var y = r.nextInt(h).toDouble();
      final points = <Offset>[Offset(x, y)];
      for (var seg = 0; seg < 5; seg++) {
        final len = 30.0 + r.nextInt(120);
        if (seg.isEven) {
          x += r.nextBool() ? len : -len;
        } else {
          y += r.nextBool() ? len : -len;
        }
        points.add(Offset(x, y));
      }
      final path = Path()..moveTo(points.first.dx, points.first.dy);
      for (final point in points.skip(1)) {
        path.lineTo(point.dx, point.dy);
      }
      canvas.drawPath(path, line);
      canvas.drawCircle(points.first, 2.5, node);

      final speed = (1 + n % 4).toDouble(); // whole cycles per loop
      final phase = (n * 0.37) % 1.0;
      final at = _pointAlong(points, (t * speed + phase) % 1.0);
      canvas.drawCircle(at, 4.5, glow);
      canvas.drawCircle(at, 1.8, pulse);
    }
  }

  /// The point at fraction [f] (0..1) of the length of a polyline.
  static Offset _pointAlong(List<Offset> pts, double f) {
    var total = 0.0;
    for (var i = 1; i < pts.length; i++) {
      total += (pts[i] - pts[i - 1]).distance;
    }
    var target = f * total;
    for (var i = 1; i < pts.length; i++) {
      final seg = (pts[i] - pts[i - 1]).distance;
      if (target <= seg || i == pts.length - 1) {
        final k = seg == 0 ? 0.0 : (target / seg).clamp(0.0, 1.0);
        return Offset.lerp(pts[i - 1], pts[i], k)!;
      }
      target -= seg;
    }
    return pts.last;
  }

  void _particles(Canvas canvas, Size size) {
    final t = _clock.value;
    final paint = Paint();
    for (var i = 0; i < 70; i++) {
      final r = math.Random(i * 31 + 5);
      final x = r.nextDouble() * size.width;
      final speed = 0.3 + r.nextDouble() * 0.7;
      final phase = r.nextDouble();
      final y = size.height - ((t * speed + phase) % 1.0) * size.height;
      paint.color = palette.accent.withValues(alpha: 0.10 + r.nextDouble() * 0.25);
      canvas.drawCircle(Offset(x, y), 1.2 + r.nextDouble() * 1.8, paint);
    }
  }

  void _dots(Canvas canvas, Size size) {
    final paint = Paint()..color = palette.accent.withValues(alpha: 0.12);
    for (double y = 12; y < size.height; y += 22) {
      for (double x = 12; x < size.width; x += 22) {
        canvas.drawCircle(Offset(x, y), 1.3, paint);
      }
    }
  }

  void _grid(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = palette.accent.withValues(alpha: 0.06)
      ..strokeWidth = 1;
    for (double x = 0; x <= size.width; x += 28) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y <= size.height; y += 28) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  void _gradient(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.7, -0.8),
          radius: 1.2,
          colors: [palette.accent.withValues(alpha: 0.14), palette.accent.withValues(alpha: 0)],
        ).createShader(rect),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.9, 0.9),
          radius: 1.1,
          colors: [palette.accentSoft.withValues(alpha: 0.12), palette.accentSoft.withValues(alpha: 0)],
        ).createShader(rect),
    );
  }

  void _shapes(Canvas canvas, Size size) {
    final r = math.Random(21);
    final paint = Paint()..color = palette.accent.withValues(alpha: 0.06);
    for (var i = 0; i < 9; i++) {
      final center = Offset(r.nextDouble() * size.width, r.nextDouble() * size.height);
      final radius = 40.0 + r.nextDouble() * 110;
      if (i.isEven) {
        canvas.drawCircle(center, radius, paint);
      } else {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: center, width: radius * 1.6, height: radius * 1.1),
            const Radius.circular(24),
          ),
          paint,
        );
      }
    }
  }

  void _paper(Canvas canvas, Size size) {
    final r = math.Random(5);
    final paint = Paint()..color = palette.textMuted.withValues(alpha: 0.05);
    final count = (size.width * size.height / 900).clamp(0, 2500).toInt();
    for (var i = 0; i < count; i++) {
      canvas.drawCircle(Offset(r.nextDouble() * size.width, r.nextDouble() * size.height), 0.8, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _ChatBackgroundPainter oldDelegate) =>
      oldDelegate.id != id || oldDelegate.palette != palette;
}
