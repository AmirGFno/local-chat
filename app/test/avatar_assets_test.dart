// The bundled avatar pack: every id has a real PNG asset on disk, an id that
// does not exist falls back to the identity circle, and no picture is loaded
// from the network.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/theme/identity.dart';

void main() {
  test('50 bundled avatar assets exist as PNGs', () {
    expect(avatarIds, hasLength(kAvatarCount));
    for (final id in avatarIds) {
      final file = File('assets/avatars/$id.png');
      expect(file.existsSync(), isTrue, reason: 'missing asset for $id');
      // A real PNG starts with the 8-byte signature.
      final raf = file.openSync();
      final head = raf.readSync(8).toList();
      raf.closeSync();
      expect(head, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], reason: id);
      // Small enough to keep the app bundle light.
      expect(file.lengthSync(), lessThan(60 * 1024), reason: id);
    }
  });

  test('valid ids map to their asset path', () {
    expect(IdentityAvatar.assetFor('av_01'), 'assets/avatars/av_01.png');
    expect(IdentityAvatar.assetFor('av_50'), 'assets/avatars/av_50.png');
  });

  test('null, empty and unknown ids fall back to the identity circle', () {
    for (final bad in [null, '', 'av_00', 'av_51', 'av_1', 'not-an-avatar', 'av_01.png']) {
      expect(IdentityAvatar.assetFor(bad), isNull, reason: '$bad');
      expect(isValidAvatarId(bad), isFalse, reason: '$bad');
    }
  });

  test('the licence note ships with the pack', () {
    final licence = File('assets/avatars/LICENSE.md');
    expect(licence.existsSync(), isTrue);
    final text = licence.readAsStringSync();
    // Attribution for the CC BY styles must travel with the pictures.
    expect(text, contains('DiceBear'));
    expect(text, contains('CC BY 4.0'));
  });
}
