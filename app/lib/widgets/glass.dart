import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../theme/palette.dart';

/// A frosted surface: a real [BackdropFilter] behind a translucent fill, a thin
/// light border, an inner highlight along the top edge and a soft shadow.
///
/// Themes without blur ([Palette.blur] == 0) get a solid card with the same
/// geometry and shadow, so one widget styles every theme.
class GlassFill extends StatelessWidget {
  const GlassFill({
    super.key,
    required this.palette,
    required this.color,
    required this.child,
    this.borderRadius = BorderRadius.zero,
    this.border,
    this.padding,
    this.shadows,
    this.blurScale = 1.0,
    this.highlight = true,
  });

  final Palette palette;
  final Color color;
  final Widget child;
  final BorderRadiusGeometry borderRadius;
  final BoxBorder? border;
  final EdgeInsetsGeometry? padding;

  /// Shadows for solid surfaces. Not used on blurred ones (the clip would cut them).
  final List<BoxShadow>? shadows;

  /// Multiplier on the palette blur: 1 for panels, less for small or nested ones
  /// (nested blurs are expensive and quickly turn into fog).
  final double blurScale;

  /// Draw the light edge gradient that makes a surface read as glass.
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final blurred = palette.blur > 0;
    final radius = borderRadius is BorderRadius ? borderRadius as BorderRadius : BorderRadius.circular(16);
    final shadow = shadows ?? _defaultShadows();

    final surface = DecoratedBox(
      decoration: BoxDecoration(
        color: color,
        borderRadius: radius,
        border: border,
      ),
      child: Stack(
        children: [
          if (highlight)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: radius,
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Colors.white.withValues(alpha: blurred ? 0.32 : 0.14),
                        Colors.white.withValues(alpha: 0),
                        Colors.white.withValues(alpha: blurred ? 0.10 : 0.04),
                      ],
                      stops: const [0, 0.55, 1],
                    ),
                  ),
                ),
              ),
            ),
          Padding(padding: padding ?? EdgeInsets.zero, child: child),
        ],
      ),
    );

    if (!blurred) {
      return Container(
        decoration: BoxDecoration(borderRadius: radius, boxShadow: shadow),
        child: surface,
      );
    }
    final sigma = (palette.blur * blurScale).clamp(2.0, 30.0);
    return Container(
      decoration: BoxDecoration(borderRadius: radius, boxShadow: shadow),
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: surface,
        ),
      ),
    );
  }

  List<BoxShadow> _defaultShadows() {
    if (palette.dark) {
      return [BoxShadow(color: palette.glow.withValues(alpha: 0.35), blurRadius: 24, offset: const Offset(0, 8))];
    }
    return [
      BoxShadow(
        color: palette.glow.withValues(alpha: palette.blur > 0 ? 0.22 : 0.10),
        blurRadius: palette.blur > 0 ? 26 : 14,
        offset: const Offset(0, 10),
      ),
    ];
  }
}

/// A floating glass panel used for cards, sheets and menus.
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.borderRadius,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final BorderRadius? borderRadius;

  @override
  Widget build(BuildContext context) {
    final p = PaletteScope.of(context);
    final radius = borderRadius ?? BorderRadius.circular(20);
    return GlassFill(
      palette: p,
      color: p.card,
      borderRadius: radius,
      border: Border.all(color: p.border),
      padding: padding,
      child: child,
    );
  }
}

/// The frosted header strip used behind app bars.
class GlassAppBarSurface extends StatelessWidget {
  const GlassAppBarSurface({super.key, required this.palette, required this.topRadius});

  final Palette palette;
  final bool topRadius;

  @override
  Widget build(BuildContext context) {
    final radius = topRadius
        ? const BorderRadius.vertical(bottom: Radius.circular(18))
        : BorderRadius.zero;
    return GlassFill(
      palette: palette,
      color: Color.alphaBlend(palette.accent.withValues(alpha: 0.10), palette.surface),
      borderRadius: radius,
      border: Border(bottom: BorderSide(color: palette.border)),
      highlight: true,
      blurScale: 1.1,
      shadows: const [],
      child: const SizedBox.expand(),
    );
  }
}

/// Small helper so a widget can read the palette without the app controller
/// (handy in previews and tests).
class PaletteScope extends InheritedWidget {
  const PaletteScope({super.key, required this.palette, required super.child});

  final Palette palette;

  static Palette of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<PaletteScope>();
    return scope?.palette ?? Palette.clean;
  }

  @override
  bool updateShouldNotify(PaletteScope oldWidget) => oldWidget.palette != palette;
}
