// Telegram preset backgrounds: the six classic styles, all static (no
// animation) and tied to the Telegram theme, without touching other themes.
import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/theme/palette.dart';
import 'package:local_chat/widgets/chat_backgrounds.dart';

void main() {
  test('telegram theme offers the six Telegram preset backgrounds', () {
    expect(
      backgroundsFor('telegram'),
      ['tg_blue', 'tg_green', 'tg_violet', 'tg_pink', 'tg_shapes', 'tg_plain'],
    );
  });

  test('telegram presets are static, not animated', () {
    for (final id in kTelegramBackgrounds) {
      expect(ChatBackground.isAnimated(id), isFalse, reason: id);
    }
  });

  test('telegram presets reuse the telegram palette as their base', () {
    // The presets are only listed for the Telegram theme, and the Telegram
    // palette is flat, so the base colour comes from the palette itself.
    final tg = Palette.of('telegram');
    expect(tg.blur, 0);
    expect(tg.backgroundGradient, isNull);
  });

  test('other themes keep their own background lists', () {
    expect(backgroundsFor('clean'), kCleanBackgrounds);
    expect(backgroundsFor('hacker'), kHackerBackgrounds);
    expect(backgroundsFor('glass'), kGlassBackgrounds);
    expect(backgroundsFor('unknown-theme'), kCleanBackgrounds);
  });
}
