import 'package:flutter/material.dart';

/// Identity colours and bundled avatars.
///
/// The server picks a stable colour index for every device at join (see
/// server/index.js). The client turns that index into a colour, and shows one
/// of 50 bundled avatar pictures (`assets/avatars/av_01.png` .. `av_50.png`,
/// rendered from DiceBear styles by scripts/avatars/generate-avatars.js and
/// committed, so no download or CDN is involved) or, when no avatar is chosen,
/// a circle of the identity colour.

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

/// Draws a bundled avatar by [id].
///
/// The pictures are DiceBear renders committed under `assets/avatars/`
/// (`av_01.png` .. `av_50.png`), so nothing is downloaded at runtime and no
/// CDN is needed. An unknown, missing or blank id falls back to a circle of the
/// identity colour with the first letter of the name, so bad data from another
/// device can never break the UI.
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

  /// Asset path of a bundled avatar, or null when the id is not valid.
  static String? assetFor(String? id) =>
      isValidAvatarId(id) ? 'assets/avatars/$id.png' : null;

  @override
  Widget build(BuildContext context) {
    final color = identityColor(colorIndex);
    final asset = assetFor(avatarId);
    if (asset == null) return _IdentityCircle(color: color, size: size, name: name);
    return ClipOval(
      child: Image.asset(
        asset,
        width: size,
        height: size,
        fit: BoxFit.cover,
        // A missing or broken file must not draw an error box: the identity
        // circle is shown instead.
        errorBuilder: (_, __, ___) => _IdentityCircle(color: color, size: size, name: name),
      ),
    );
  }
}

/// The fallback: a circle of the identity colour with the first letter.
class _IdentityCircle extends StatelessWidget {
  const _IdentityCircle({required this.color, required this.size, required this.name});

  final Color color;
  final double size;
  final String name;

  @override
  Widget build(BuildContext context) {
    final initial = name.isNotEmpty ? name.characters.first.toUpperCase() : '';
    // Dark or light letter, whichever reads better on the identity colour.
    final letter = color.computeLuminance() > 0.5 ? const Color(0xFF111827) : Colors.white;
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
                color: letter,
                fontWeight: FontWeight.w700,
                fontSize: size * 0.45,
              ),
            ),
    );
  }
}
