import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../app/app_controller.dart';
import '../i18n/strings.dart';
import '../theme/palette.dart';

/// Plays one decrypted audio or video file inside the app.
///
/// The bytes are written to the temp cache by the caller and deleted when this
/// screen closes, so a played file never stays on the disk. Only one screen can
/// be open at a time, so only one thing plays.
class MediaPlayerScreen extends StatefulWidget {
  const MediaPlayerScreen({
    super.key,
    required this.path,
    required this.title,
    required this.isVideo,
  });

  /// Temp file of the decrypted bytes.
  final String path;
  final String title;
  final bool isVideo;

  @override
  State<MediaPlayerScreen> createState() => _MediaPlayerScreenState();
}

class _MediaPlayerScreenState extends State<MediaPlayerScreen> {
  late final Player _player;
  VideoController? _video;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playSub;
  StreamSubscription<bool>? _completedSub;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _muted = false;
  bool _fullscreen = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _player = Player();
    if (widget.isVideo) _video = VideoController(_player);
    _posSub = _player.stream.position.listen((value) {
      if (mounted) setState(() => _position = value);
    });
    _durSub = _player.stream.duration.listen((value) {
      if (mounted) setState(() => _duration = value);
    });
    _playSub = _player.stream.playing.listen((value) {
      if (mounted) setState(() => _playing = value);
    });
    _completedSub = _player.stream.completed.listen((done) {
      if (done && mounted) setState(() => _playing = false);
    });
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      await _player.open(Media(Uri.file(widget.path).toString()));
      await _player.play();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _durSub?.cancel();
    _playSub?.cancel();
    _completedSub?.cancel();
    // Stopping frees the file handle, so the temp file can be removed.
    unawaited(_player.dispose());
    unawaited(_deleteTemp());
    if (_fullscreen) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    super.dispose();
  }

  /// The decrypted copy lives in the temp cache only until the screen closes.
  Future<void> _deleteTemp() async {
    try {
      final file = File(widget.path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // A locked file is cleaned up by the system later.
    }
  }

  Future<void> _toggleFullscreen() async {
    final next = !_fullscreen;
    setState(() => _fullscreen = next);
    if (Platform.isAndroid || Platform.isIOS) {
      await SystemChrome.setEnabledSystemUIMode(
        next ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      );
    }
  }

  Future<void> _toggleMute() async {
    final next = !_muted;
    setState(() => _muted = next);
    await _player.setVolume(next ? 0 : 100);
  }

  Future<void> _seek(Duration to) async {
    final max = _duration.inMilliseconds;
    final target = to.inMilliseconds.clamp(0, max == 0 ? 0 : max);
    await _player.seek(Duration(milliseconds: target));
  }

  static String _clock(Duration value) {
    final total = value.inSeconds;
    final minutes = (total ~/ 60).toString().padLeft(2, '0');
    final seconds = (total % 60).toString().padLeft(2, '0');
    if (value.inHours > 0) {
      return '${value.inHours.toString().padLeft(2, '0')}:$minutes:$seconds';
    }
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final p = AppScope.of(context).palette;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: _fullscreen
          ? null
          : AppBar(
              backgroundColor: Colors.black.withValues(alpha: 0.4),
              foregroundColor: p.onScrim,
              title: Text(widget.title, overflow: TextOverflow.ellipsis),
              actions: [
                IconButton(
                  tooltip: S.t('close'),
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              ],
            ),
      body: SafeArea(
        top: _fullscreen,
        bottom: false,
        child: Column(
          children: [
            Expanded(
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (widget.isVideo && _video != null && !_failed)
                    Video(
                      controller: _video!,
                      controls: NoVideoControls,
                      fit: BoxFit.contain,
                      background: Colors.black,
                    )
                  else
                    _AudioPoster(title: widget.title, palette: p, failed: _failed),
                  if (_fullscreen)
                    Positioned(
                      top: 8,
                      right: 8,
                      child: IconButton(
                        tooltip: S.t('close'),
                        icon: const Icon(Icons.close, color: Colors.white),
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    ),
                ],
              ),
            ),
            _controls(p),
          ],
        ),
      ),
    );
  }

  Widget _controls(Palette p) {
    final maxMs = _duration.inMilliseconds.toDouble();
    final position = _position.inMilliseconds
        .clamp(0, maxMs == 0 ? 0 : _position.inMilliseconds)
        .toDouble();
    return Container(
      color: Colors.black.withValues(alpha: 0.55),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Slider(
            value: maxMs == 0 ? 0 : position.clamp(0, maxMs),
            max: maxMs == 0 ? 1 : maxMs,
            onChanged: (value) => _seek(Duration(milliseconds: value.round())),
          ),
          Row(
            children: [
              Text(
                '${_clock(_position)} / ${_clock(_duration)}',
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
              const Spacer(),
              IconButton(
                tooltip: _playing ? S.t('pauseMedia') : S.t('playMedia'),
                iconSize: 34,
                color: Colors.white,
                icon: Icon(_playing ? Icons.pause_circle_filled : Icons.play_circle_fill),
                onPressed: () => _player.playOrPause(),
              ),
              IconButton(
                tooltip: _muted ? S.t('unmuteMedia') : S.t('muteMedia'),
                color: Colors.white,
                icon: Icon(_muted ? Icons.volume_off : Icons.volume_up),
                onPressed: _toggleMute,
              ),
              IconButton(
                tooltip: _fullscreen ? S.t('exitFullscreen') : S.t('fullscreen'),
                color: Colors.white,
                icon: Icon(_fullscreen ? Icons.fullscreen_exit : Icons.fullscreen),
                onPressed: _toggleFullscreen,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// What an audio file shows instead of a video surface.
class _AudioPoster extends StatelessWidget {
  const _AudioPoster({required this.title, required this.palette, required this.failed});

  final String title;
  final Palette palette;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          failed ? Icons.error_outline : Icons.audiotrack,
          size: 64,
          color: failed ? palette.danger : palette.accent,
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Text(
            failed ? S.t('mediaFailed') : title,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
        ),
      ],
    );
  }
}
