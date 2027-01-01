import 'package:flutter/material.dart';

import '../app/app_controller.dart';
import '../theme/palette.dart';
import 'chat_backgrounds.dart';
import 'glass.dart';

/// Screen background for lists, settings and connecting screens. It uses the
/// same background the user picked for chats (ChatBackground), so every screen
/// matches the theme and the chosen style.
///
/// For the glass theme everything behind the panels is the aurora gradient with
/// its drifting orbs, so the frosted surfaces really have light to blur.
class AppBackground extends StatelessWidget {
  const AppBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final id = app.palette.blur > 0 && app.chatBackground == 'plain' ? 'aurora' : app.chatBackground;
    return ChatBackground(id: id, palette: app.palette, child: child);
  }
}

/// A wide layout helper: cards stay readable on a big Windows window instead of
/// stretching edge to edge, and keep their margins on a phone.
class ContentColumn extends StatelessWidget {
  const ContentColumn({super.key, required this.child, this.maxWidth = 720, this.padding});

  final Widget child;
  final double maxWidth;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: padding ?? const EdgeInsets.symmetric(horizontal: 16),
          child: child,
        ),
      ),
    );
  }
}

/// Rounded panel used for forms and cards.
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
    this.radius = 18,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    return GlassFill(
      palette: p,
      color: p.surface,
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(
        color: p.blur > 0 ? Colors.white.withValues(alpha: 0.55) : p.border,
      ),
      padding: padding,
      child: child,
    );
  }
}

/// The banner that a desktop notification turns into: a small card at the top
/// of the window. It is part of the glass language, not a system dialog.
class NotificationBanner extends StatelessWidget {
  const NotificationBanner({
    super.key,
    required this.title,
    required this.body,
    required this.palette,
    required this.onOpen,
    required this.onDismiss,
  });

  final String title;
  final String body;
  final Palette palette;
  final VoidCallback onOpen;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return GlassFill(
      palette: palette,
      color: Color.alphaBlend(palette.accent.withValues(alpha: 0.10), palette.card),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: palette.accent.withValues(alpha: 0.45)),
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.notifications_active_outlined, color: palette.accent, size: 20),
          const SizedBox(width: 10),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: palette.text, fontWeight: FontWeight.w700),
                ),
                Text(
                  body,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: palette.textMuted, fontSize: 12.5),
                ),
              ],
            ),
          ),
          TextButton(onPressed: onOpen, child: const Text('…')),
          IconButton(
            tooltip: '',
            icon: Icon(Icons.close, size: 18, color: palette.textMuted),
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }
}
