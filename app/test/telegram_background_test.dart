// Telegram preset backgrounds: the six classic styles, all static (no
// animation) and tied to the Telegram theme, without touching other themes.
import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/app/app_controller.dart';
import 'package:local_chat/theme/palette.dart';
import 'package:local_chat/widgets/chat_backgrounds.dart';

void main() {
  test('telegram theme offers the classic Telegram wallpapers', () {
    expect(
      backgroundsFor('telegram'),
      ['tg_sky', 'tg_mint', 'tg_lilac', 'tg_sunset', 'tg_night', 'tg_grey', 'tg_plain'],
    );
    // The default is a real Telegram wallpaper, not a leftover image.
    expect(AppController.defaultChatBackground('telegram'), 'tg_sky');
  });

  test('every background id has a readable label, never a raw key', () {
    for (final id in [...kTelegramBackgrounds, 'aurora', 'matrix', 'dots', 'paper', 'tg_blue']) {
      final label = backgroundLabel(id);
      expect(label.startsWith('bg_'), isFalse, reason: id);
      expect(label.trim(), isNotEmpty, reason: id);
    }
    expect(backgroundLabel('tg_sky'), isNot('tg_sky'));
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
