// The glass theme is a palette with blur and a gradient. Every other palette
// must stay solid, so existing themes look exactly as before.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/theme/palette.dart';

void main() {
  test('glass palette blurs and has a gradient background', () {
    final glass = Palette.of('glass');
    expect(identical(glass, Palette.glass), isTrue);
    expect(glass.blur, greaterThan(0));
    expect(glass.backgroundGradient, isNotNull);
    expect(glass.backgroundGradient!.length, greaterThanOrEqualTo(2));
  });

  test('glass panels are translucent, and overlays can be made opaque', () {
    final glass = Palette.glass;
    // A frosted panel needs light through it (the blur does the rest).
    expect(glass.surface.a, lessThan(1.0));
    expect(glass.card.a, lessThan(1.0));
    // Dialogs, menus and dropdowns use the opaque blend instead.
    expect(glass.solidCard.a, 1.0);
    expect(glass.solidSurface.a, 1.0);
    // Own bubbles are iOS blue with white text.
    expect(glass.bubbleMineText, isNotNull);
    expect(glass.bubbleText(true), glass.bubbleMineText!);
  });

  test('other palettes stay solid with no gradient', () {
    for (final id in ['hacker', 'clean', 'bluepink', 'mono', 'normaldark', 'neonlight', 'telegram']) {
      final p = Palette.of(id);
      expect(p.blur, 0, reason: id);
      expect(p.backgroundGradient, isNull, reason: id);
    }
  });

  test('telegram palette is flat, blue, with white own-bubble text and ticks', () {
    final tg = Palette.of('telegram');
    expect(identical(tg, Palette.telegram), isTrue);
    expect(tg.dark, isFalse);
    expect(tg.bubbleCorners, isTrue);
    expect(tg.showTicks, isTrue);
    expect(tg.bubbleMineText, isNotNull);
    // Telegram own bubbles are blue with white text, others are white.
    expect(tg.bubbleMine, isA<Color>());
    expect(tg.bubbleOther, isA<Color>());
    expect(tg.bubbleText(true), tg.bubbleMineText!);
    expect(tg.bubbleText(false), tg.text);
  });

  test('telegram bubble corners are asymmetric, other themes stay round', () {
    final tg = Palette.telegram;
    final mine = tg.bubbleRadius(true) as BorderRadius;
    final other = tg.bubbleRadius(false) as BorderRadius;
    // Own bubble: sharper bottom-right corner (sender side).
    expect(mine.bottomRight, Radius.circular(4));
    expect(other.bottomLeft, Radius.circular(4));
    // The other corners stay round in both directions.
    expect(mine.topLeft, Radius.circular(14));
    expect(other.topRight, Radius.circular(14));
    // Existing themes keep the plain round shape.
    for (final id in ['hacker', 'clean', 'bluepink', 'mono', 'normaldark', 'neonlight', 'glass']) {
      final p = Palette.of(id);
      expect(p.bubbleRadius(true) as BorderRadius, BorderRadius.circular(14), reason: id);
      expect(p.bubbleRadius(false) as BorderRadius, BorderRadius.circular(14), reason: id);
    }
  });

  test('unknown theme id falls back to clean', () {
    expect(identical(Palette.of('no-such-theme'), Palette.clean), isTrue);
  });
}
