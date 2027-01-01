import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';

import 'app/app_controller.dart';
import 'i18n/strings.dart';
import 'screens/chat_screen.dart';
import 'screens/config_screen.dart';
import 'screens/connecting_screen.dart';
import 'screens/rooms_screen.dart';
import 'services/deep_links.dart';
import 'services/notifications.dart';
import 'theme/palette.dart';
import 'widgets/app_background.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Audio and video play inside the app (media_kit needs this before any player).
  MediaKit.ensureInitialized();
  if (Platform.isWindows) {
    // No Windows title bar: the app header is the title bar (see WindowDragArea).
    await windowManager.ensureInitialized();
    const options = WindowOptions(
      size: Size(1000, 700),
      minimumSize: Size(360, 520),
      center: true,
      title: 'Local chat',
      titleBarStyle: TitleBarStyle.hidden,
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  }
  runApp(const LocalChatApp());
}

class LocalChatApp extends StatefulWidget {
  const LocalChatApp({super.key});

  @override
  State<LocalChatApp> createState() => _LocalChatAppState();
}

class _LocalChatAppState extends State<LocalChatApp> {
  final AppController _controller = AppController();
  final GlobalKey<NavigatorState> _navigator = GlobalKey<NavigatorState>();
  final GlobalKey<_BannerHostState> _banner = GlobalKey<_BannerHostState>();
  final DeepLinkService _links = DeepLinkService();

  @override
  void initState() {
    super.initState();
    // Desktop shows an in-app banner; a tap on an Android notification opens
    // the room it belongs to.
    _controller.bannerSink = (notification) => _banner.currentState?.show(notification);
    NotificationService.tapHandler = _openRoom;
    // A localchat:// room link opens that room (Android; other platforms simply
    // never deliver one).
    _links.init((link) => _openRoom(link.roomId));
    _controller.init();
  }

  /// Opens a room from a notification tap or a room link. The room is opened on
  /// this device's copy: if it is unknown here, the chat screen offers to
  /// restore it from the host.
  void _openRoom(String roomId) {
    final navigator = _navigator.currentState;
    if (navigator == null) return;
    _controller.knownRoomName(roomId).then((name) {
      navigator.push(MaterialPageRoute<void>(
        builder: (_) => ChatScreen(roomId: roomId, roomName: name),
      ));
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: _controller,
      child: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          final c = _controller;
          return MaterialApp(
            title: S.t('appTitle'),
            debugShowCheckedModeBanner: false,
            theme: c.palette.toThemeData(c.resolvedFont),
            navigatorKey: _navigator,
            // Smoothly animate theme switches.
            builder: (context, child) => AnimatedTheme(
              data: Theme.of(context),
              child: _BannerHost(
                key: _banner,
                palette: c.palette,
                onOpen: _openRoom,
                child: child ?? const SizedBox.shrink(),
              ),
            ),
            // The locale also sets text direction: Persian is RTL, English LTR.
            locale: Locale(c.language),
            supportedLocales: const [Locale('fa'), Locale('en')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            home: const RootGate(),
          );
        },
      ),
    );
  }
}

/// Picks the first screen from the connection state:
/// - loading: splash
/// - connected: rooms
/// - never connected (no saved host): first-run setup form
/// - otherwise: connecting / retry screen
class RootGate extends StatelessWidget {
  const RootGate({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    if (app.phase == Phase.loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (app.phase == Phase.connected) {
      return const RoomsScreen();
    }
    if (app.host == null) {
      return const ConfigScreen(isSetup: true);
    }
    return const ConnectingScreen();
  }
}

/// Shows the desktop notification banner over the whole app and hides it again
/// after a few seconds. Android uses its own system notifications instead, so
/// the banner is never shown there (see [NotificationService]).
class _BannerHost extends StatefulWidget {
  const _BannerHost({
    super.key,
    required this.palette,
    required this.onOpen,
    required this.child,
  });

  final Palette palette;
  final void Function(String roomId) onOpen;
  final Widget child;

  @override
  State<_BannerHost> createState() => _BannerHostState();
}

class _BannerHostState extends State<_BannerHost> {
  AppNotification? _current;
  Timer? _hideTimer;

  void show(AppNotification notification) {
    if (!mounted) return;
    _hideTimer?.cancel();
    setState(() => _current = notification);
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _current = null);
    });
  }

  void _dismiss() {
    _hideTimer?.cancel();
    if (mounted) setState(() => _current = null);
  }

  void _open() {
    final current = _current;
    _dismiss();
    final roomId = current?.roomId;
    if (roomId != null && roomId.isNotEmpty) widget.onOpen(roomId);
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final current = _current;
    final p = widget.palette;
    return Stack(
      children: [
        widget.child,
        Positioned(
          top: 14,
          left: 0,
          right: 0,
          child: IgnorePointer(
            ignoring: current == null,
            child: AnimatedSlide(
              offset: current == null ? const Offset(0, -1.4) : Offset.zero,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOut,
              child: AnimatedOpacity(
                opacity: current == null ? 0 : 1,
                duration: const Duration(milliseconds: 180),
                child: current == null
                    ? const SizedBox.shrink()
                    : Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 460),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: NotificationBanner(
                              title: current.title,
                              body: current.body,
                              palette: p,
                              onOpen: _open,
                              onDismiss: _dismiss,
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
