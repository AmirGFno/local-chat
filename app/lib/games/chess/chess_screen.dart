// The chess screen. Everything a game needs lives inside it: the board, the
// clocks, the move list, the menu, the table list of the room, the seats, the
// watchers and the rematch — no other screen is opened while playing.
//
// Two builds ship from this one controller, each tuned for its platform:
//  * the Android build (`_androidLayout`): the board fills the width, a seat
//    strip sits above and below it, the menus open as sheets from the bottom
//    edge, and every move answers with a short haptic tap (a firmer one for a
//    capture or a check) — no keyboard, no pointer, thumb-sized targets.
//  * the Windows build (`_windowsLayout`): the board on the left and a side
//    panel with the clocks, the moves, the actions and the tables that stays
//    visible, can be dragged wider or narrower, and is driven by the mouse and
//    the keyboard (F flip, M moves, H hint, N new game, R resign, U take back,
//    C copy, Esc leave); right-click on the board opens the menu.

import 'dart:io' show Platform;
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_controller.dart';
import '../../i18n/strings.dart';
import '../../models/game_lobby.dart';
import '../../services/game_lobby_controller.dart';
import '../../theme/palette.dart';
import '../../widgets/app_background.dart';
import 'chess_ai.dart';
import 'chess_board.dart';
import 'chess_engine.dart';
import 'chess_game.dart';
import 'chess_pieces.dart';

/// Opens the chess screen.
///
/// [roomId] is the room the player is in (needed for online tables), and
/// [lobbyId] is a table to open straight away (from the chat's game sheet).
Future<void> showChessScreen(
  BuildContext context, {
  required AppController app,
  String? roomId,
  String? lobbyId,
  bool spectate = false,
}) {
  return Navigator.of(context).push(MaterialPageRoute<void>(
    fullscreenDialog: false,
    builder: (ctx) => ChessScreen(
      app: app,
      roomId: roomId,
      lobbyId: lobbyId,
      spectate: spectate,
    ),
  ));
}

class ChessScreen extends StatefulWidget {
  const ChessScreen({
    super.key,
    required this.app,
    this.roomId,
    this.lobbyId,
    this.spectate = false,
  });

  final AppController app;
  final String? roomId;
  final String? lobbyId;
  final bool spectate;

  @override
  State<ChessScreen> createState() => _ChessScreenState();
}

class _ChessScreenState extends State<ChessScreen> {
  late final ChessGameController _game;
  GameLobbyController? _tables;
  ChessMove? _hint;
  bool _showMoves = false;

  /// The build this screen is running in: the thumb-driven Android one, or the
  /// pointer-and-keyboard Windows one.
  late final bool _android = Platform.isAndroid || Platform.isIOS;
  bool get _windows => !_android;

  /// How wide the side panel of the Windows build is, draggable by its edge.
  double _panelWidth = 360;

  /// Which of the two panels the Windows side bar shows: the moves, or the
  /// tables of the room.
  bool _panelTables = false;

  late final FocusNode _keys = FocusNode(debugLabel: 'chess-keys');

  @override
  void initState() {
    super.initState();
    _game = ChessGameController(ws: widget.app.ws, roomId: widget.roomId);
    if (widget.roomId != null) {
      _tables = GameLobbyController(ws: widget.app.ws, roomId: widget.roomId!)
        ..app = widget.app;
    }
    if (widget.lobbyId != null) {
      _game.enterTable(widget.lobbyId!, spectate: widget.spectate);
    }
  }

  @override
  void dispose() {
    _keys.dispose();
    _game.dispose();
    _tables?.dispose();
    super.dispose();
  }

  /// Whether the Windows build shows its side bar. The Android build never
  /// does: it is the thumb layout on every phone and tablet.
  bool get _wide {
    if (_android) return false;
    return MediaQuery.sizeOf(context).width >= 780;
  }

  // ------------------------------------------------------------- actions

  Future<void> _createTable() async {
    final tables = _tables;
    if (tables == null) {
      _snack(S.t('chessOnlineNeedsRoom'));
      return;
    }
    final control = await _pickTimeControl();
    if (control == null) return;
    _game.setTimeControl(control);
    tables.create('chess', minPlayers: 2, maxPlayers: 2, options: chessLobbyOptions(control));
    _snack(S.t('chessWaitingStart'));
  }

  Future<ChessTimeControl?> _pickTimeControl() async {
    final p = widget.app.palette;
    return showModalBottomSheet<ChessTimeControl>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        decoration: BoxDecoration(
          color: p.solidCard,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: Border.all(color: p.border),
        ),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(S.t('chessTimeControl'),
                style: TextStyle(color: p.text, fontWeight: FontWeight.w700)),
            const SizedBox(height: 10),
            for (final (key, control) in ChessTimeControl.presets)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  control.isUnlimited ? Icons.all_inclusive : Icons.timer_outlined,
                  color: p.accent,
                  size: 20,
                ),
                title: Text(S.t(key), style: TextStyle(color: p.text, fontSize: 13.5)),
                subtitle: Text(
                  control.isUnlimited
                      ? '∞'
                      : '${control.initialMs ~/ 60000}′ ${control.incrementMs > 0 ? '+ ${control.incrementMs ~/ 1000}″' : ''}',
                  style: TextStyle(color: p.textMuted, fontSize: 11.5),
                ),
                onTap: () => Navigator.of(ctx).pop(control),
              ),
          ],
        ),
      ),
    );
  }

  void _joinTable(GameLobby lobby, {required bool watch}) {
    final tables = _tables;
    if (tables == null) return;
    final me = widget.app.ws.clientId;
    final seat = lobby.seatOf(me);
    if (watch) {
      tables.watch(lobby.lobbyId);
      _game.enterTable(lobby.lobbyId, spectate: true);
      return;
    }
    if (seat == null) {
      if (lobby.players.length >= lobby.maxPlayers) {
        tables.queue(lobby.lobbyId);
      } else {
        tables.join(lobby.lobbyId);
      }
    }
    _game.enterTable(lobby.lobbyId, spectate: seat == 'spectator');
  }

  /// The lobby row of the table this screen is at, once it exists.
  GameLobby? get _currentTable {
    final tables = _tables;
    final id = _game.lobbyId;
    if (tables == null || id == null) return null;
    for (final lobby in tables.lobbies) {
      if (lobby.lobbyId == id) return lobby;
    }
    return null;
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _openMenu() async {
    final p = widget.app.palette;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        decoration: BoxDecoration(
          color: p.solidCard,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: Border.all(color: p.border),
        ),
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Icons.rotate_90_degrees_ccw, color: p.accent),
              title: Text(S.t('chessFlipBoard'), style: TextStyle(color: p.text)),
              onTap: () => Navigator.of(ctx).pop('flip'),
            ),
            ListTile(
              leading: Icon(Icons.grid_on_outlined, color: p.accent),
              title: Text(S.t('chessShowCoordinates'), style: TextStyle(color: p.text)),
              trailing: Switch(
                value: _game.showCoordinates,
                onChanged: (value) {
                  Navigator.of(ctx).pop();
                  _game.setShowCoordinates(value);
                },
              ),
              onTap: () {
                Navigator.of(ctx).pop();
                _game.setShowCoordinates(!_game.showCoordinates);
              },
            ),
            if (_game.mode == ChessMode.local)
              ListTile(
                leading: Icon(Icons.flip_camera_android_outlined, color: p.accent),
                title: Text(S.t('chessAutoFlip'), style: TextStyle(color: p.text)),
                trailing: Switch(
                  value: _game.autoFlip,
                  onChanged: (value) {
                    Navigator.of(ctx).pop();
                    _game.setAutoFlip(value);
                  },
                ),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _game.setAutoFlip(!_game.autoFlip);
                },
              ),
            ListTile(
              leading: Icon(Icons.palette_outlined, color: p.accent),
              title: Text(S.t('chessBoardStyle'), style: TextStyle(color: p.text)),
              subtitle: Text(
                S.t(_game.boardId.labelKey),
                style: TextStyle(color: p.textMuted, fontSize: 11.5),
              ),
              onTap: () => Navigator.of(ctx).pop('board'),
            ),
            if (_game.mode == ChessMode.vsComputer)
              ListTile(
                leading: Icon(Icons.tune, color: p.accent),
                title: Text(S.t('chessDifficulty'), style: TextStyle(color: p.text)),
                subtitle: Text(S.t(_game.difficulty.key),
                    style: TextStyle(color: p.textMuted, fontSize: 11.5)),
                onTap: () => Navigator.of(ctx).pop('difficulty'),
              ),
            ListTile(
              leading: Icon(Icons.list_alt, color: p.accent),
              title: Text(S.t('chessMoveList'), style: TextStyle(color: p.text)),
              onTap: () => Navigator.of(ctx).pop('moves'),
            ),
            ListTile(
              leading: Icon(Icons.copy_all_outlined, color: p.accent),
              title: Text(S.t('chessCopyMoves'), style: TextStyle(color: p.text)),
              onTap: () => Navigator.of(ctx).pop('copy'),
            ),
            ListTile(
              leading: Icon(Icons.grid_view_rounded, color: p.accent),
              title: Text(S.t('chessNewGame'), style: TextStyle(color: p.text)),
              onTap: () => Navigator.of(ctx).pop('new'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case 'flip':
        // In a game against the computer this only turns the board round: the
        // seats stay as they are.
        _flip();
      case 'board':
        await _pickBoard();
      case 'difficulty':
        await _pickDifficulty();
      case 'moves':
        setState(() => _showMoves = true);
      case 'copy':
        await Clipboard.setData(ClipboardData(text: _game.pgn()));
        _snack(S.t('chessMovesCopied'));
      case 'new':
        _leaveToStart();
    }
  }

  Future<void> _pickBoard() async {
    final p = widget.app.palette;
    final picked = await showDialog<ChessBoardThemeId>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.solidCard,
        title: Text(S.t('chessBoardStyle'), style: TextStyle(color: p.text)),
        content: Wrap(
          spacing: 10,
          children: [
            for (final id in ChessBoardThemeId.values)
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.of(ctx).pop(id),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: _game.boardId == id ? p.accent : p.border,
                          width: _game.boardId == id ? 2 : 1,
                        ),
                      ),
                      child: Column(
                        children: [
                          for (var row = 0; row < 4; row++)
                            Expanded(
                              child: Row(
                                children: [
                                  for (var col = 0; col < 4; col++)
                                    Expanded(
                                      child: Container(
                                        color: (row + col).isEven
                                            ? id.theme.lightSquare
                                            : id.theme.darkSquare,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(S.t(id.labelKey),
                        style: TextStyle(color: p.textMuted, fontSize: 10.5)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
    if (picked != null) _game.setBoard(picked);
  }

  Future<void> _pickDifficulty() async {
    final p = widget.app.palette;
    final picked = await showDialog<ChessDifficulty>(
      context: context,
      builder: (ctx) => SimpleDialog(
        backgroundColor: p.solidCard,
        title: Text(S.t('chessDifficulty'), style: TextStyle(color: p.text)),
        children: [
          for (final level in ChessDifficulty.values)
            SimpleDialogOption(
              onPressed: () => Navigator.of(ctx).pop(level),
              child: Row(
                children: [
                  Icon(
                    _game.difficulty == level
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    color: p.accent,
                    size: 18,
                  ),
                  const SizedBox(width: 10),
                  Text(S.t(level.key), style: TextStyle(color: p.text)),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked != null) {
      _game.setDifficulty(picked);
      if (_game.mode == ChessMode.vsComputer) _game.startVsComputer(level: picked);
    }
  }

  void _leaveToStart() {
    setState(() => _hint = null);
    _game.leaveTable();
  }

  /// Turns the board round for the person holding the device.
  void _flip() => setState(() => _game.myColor = _game.myColor.other);

  /// The keyboard of the Windows build. Every shortcut works while the board
  /// has the focus; a sheet or a dialog that takes the focus keeps its keys.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _game.abort();
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyF) {
      _flip();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyM) {
      setState(() {
        if (_tables != null) {
          _panelTables = !_panelTables;
        } else {
          _showMoves = !_showMoves;
        }
      });
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyN) {
      _leaveToStart();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyC) {
      Clipboard.setData(ClipboardData(text: _game.pgn()));
      _snack(S.t('chessMovesCopied'));
      return KeyEventResult.handled;
    }
    if (_game.mode == ChessMode.idle) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.keyH) {
      final move = _game.hint();
      if (move != null) setState(() => _hint = move);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyR &&
        _game.result == null &&
        _game.mode != ChessMode.spectate) {
      _confirmResign();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyU && _game.mode == ChessMode.vsComputer) {
      if (!_game.undo()) _snack(S.t('chessLocalNoUndo'));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // --------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final p = widget.app.palette;
    return ListenableBuilder(
      listenable: Listenable.merge([_game, if (_tables != null) _tables!]),
      builder: (context, _) {
        final content = _wide ? _windowsLayout(p) : _androidLayout(p);
        final body = AppBackground(child: SafeArea(child: content));
        return Scaffold(
          appBar: AppBar(
            flexibleSpace: GlassBar(palette: p),
            leading: IconButton(
              tooltip: S.t('close'),
              icon: const Icon(Icons.close),
              onPressed: () {
                _game.abort();
                Navigator.of(context).maybePop();
              },
            ),
            title: Row(
              children: [
                Icon(Icons.grid_on_rounded, color: p.accent, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    S.t('chessTitle'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: p.text, fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            actions: [
              if (_game.mode == ChessMode.online || _game.mode == ChessMode.spectate)
                IconButton(
                  tooltip: S.t('chessLobbyLeave'),
                  icon: const Icon(Icons.logout),
                  onPressed: _leaveToStart,
                ),
              IconButton(
                tooltip: S.t('chessMenu'),
                icon: const Icon(Icons.more_vert),
                onPressed: _openMenu,
              ),
            ],
          ),
          body: _windows
              ? Focus(autofocus: true, focusNode: _keys, onKeyEvent: _onKey, child: body)
              : body,
        );
      },
    );
  }

  // ------------------------------------------- the Android build (thumbs)

  Widget _androidLayout(Palette p) {
    if (_game.mode == ChessMode.idle) return _startScreen(p, compact: true);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: _PlayerStrip(
            palette: p,
            game: _game,
            color: _game.myColor.other,
            top: true,
            selfId: widget.app.ws.clientId,
            lobby: _currentTable,
          ),
        ),
        Expanded(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: AspectRatio(
                aspectRatio: 1,
                child: _board(_game.boardId.theme),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
          child: _PlayerStrip(
            palette: p,
            game: _game,
            color: _game.myColor,
            top: false,
            selfId: widget.app.ws.clientId,
            lobby: _currentTable,
          ),
        ),
        _statusLine(p),
        _actionBar(p, compact: true),
        if (_showMoves) _movesPanel(p, compact: true),
      ],
    );
  }

  // ------------------------------ the Windows build (mouse and keyboard)

  Widget _windowsLayout(Palette p) {
    if (_game.mode == ChessMode.idle) return _startScreen(p, compact: false);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: 3,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                _PlayerStrip(
                  palette: p,
                  game: _game,
                  color: _game.myColor.other,
                  top: true,
                  selfId: widget.app.ws.clientId,
                  lobby: _currentTable,
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: _board(_game.boardId.theme),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                _PlayerStrip(
                  palette: p,
                  game: _game,
                  color: _game.myColor,
                  top: false,
                  selfId: widget.app.ws.clientId,
                  lobby: _currentTable,
                ),
              ],
            ),
          ),
        ),
        // The edge of the panel: drag it to give the board more room or the
        // move list more, as a desktop window expects.
        MouseRegion(
          cursor: SystemMouseCursors.resizeLeftRight,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: (details) => setState(() {
              _panelWidth = (_panelWidth - details.delta.dx).clamp(300.0, 560.0);
            }),
            child: Container(
              width: 9,
              alignment: Alignment.center,
              child: Container(width: 1, color: p.border),
            ),
          ),
        ),
        SizedBox(
          width: _panelWidth,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _statusLine(p),
                const SizedBox(height: 6),
                _actionBar(p, compact: false),
                const SizedBox(height: 10),
                Expanded(
                  child: _panelTables && _tables != null
                      ? _tablesPanel(p, compact: false)
                      : _movesPanel(p, compact: false, fill: true),
                ),
                if (_tables != null) _panelSwitch(p),
                _shortcutHint(p),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Moves / tables switch of the Windows side bar.
  Widget _panelSwitch(Palette p) {
    Widget tab(String label, bool active, VoidCallback onTap) {
      return Expanded(
        child: TextButton(
          onPressed: onTap,
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 6),
            backgroundColor: active ? p.accent.withValues(alpha: 0.16) : null,
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              color: active ? p.accent : p.textMuted,
              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          tab(S.t('chessMoveList'), !_panelTables, () => setState(() => _panelTables = false)),
          const SizedBox(width: 6),
          tab(S.t('chessTables'), _panelTables, () => setState(() => _panelTables = true)),
        ],
      ),
    );
  }

  /// The row of keys the Windows build answers to.
  Widget _shortcutHint(Palette p) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Text(
        S.t('chessShortcuts'),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: p.textMuted, fontSize: 10.5, height: 1.35),
      ),
    );
  }

  // ------------------------------------------------------------- pieces

  Widget _board(ChessBoardTheme theme) {
    final board = ChessBoardView(
      position: _game.position,
      theme: theme,
      flipped: _game.flipped,
      interactive: _game.canMove,
      showCoordinates: _game.showCoordinates,
      hintMove: _hint,
      onMove: (move) {
        setState(() => _hint = null);
        // Read the target before the move, so a capture is still visible.
        final captured = _game.position.pieceAt(move.to) != null;
        final played = _game.play(move);
        if (_android) {
          // The Android build answers every tap: a light tap for a quiet move,
          // a firmer one for a capture or a check, a short buzz for a move the
          // rules refuse.
          if (!played) {
            HapticFeedback.lightImpact();
          } else if (captured || _game.position.isInCheck()) {
            HapticFeedback.mediumImpact();
          } else {
            HapticFeedback.selectionClick();
          }
        }
        if (!played) {
          _snack(_game.mode == ChessMode.online && _game.position.turn != _game.myColor
              ? S.t('chessNotYourTurn')
              : S.t('chessInvalidMove'));
        }
      },
    );
    if (_android) return board;
    // The Windows build: right-click anywhere on the board opens the menu.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTap: _openMenu,
      child: board,
    );
  }

  Widget _statusLine(Palette p) {
    final game = _game;
    String text;
    Color color = p.textMuted;
    if (game.result != null) {
      text = _resultText(game.result!);
      color = p.accent;
    } else if (game.thinking) {
      text = S.t('chessThinking');
    } else if (game.mode == ChessMode.online || game.mode == ChessMode.spectate) {
      if (game.mode == ChessMode.spectate) {
        text = S.t('chessSpectating');
      } else if (game.wire == null) {
        text = S.t('chessWaitingOpponent');
      } else {
        text = game.position.turn == game.myColor ? S.t('chessYourTurn') : S.t('chessOpponentTurn');
      }
    } else if (game.mode == ChessMode.local) {
      text = game.position.turn == ChessColor.white ? S.t('chessTurnWhite') : S.t('chessTurnBlack');
    } else {
      text = game.position.turn == game.myColor ? S.t('chessYourTurn') : S.t('chessOpponentTurn');
    }
    final inCheck = game.position.isInCheck() && game.result == null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              inCheck ? '$text · ${S.t('chessCheck')}' : text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: inCheck ? p.danger : color,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (game.mode == ChessMode.spectate)
            Text(S.t('chessWatchedGame'),
                style: TextStyle(color: p.textMuted, fontSize: 10.5)),
          if (game.mode == ChessMode.online && game.drawOfferBy != null &&
              game.drawOfferBy != widget.app.ws.clientId)
            TextButton(
              onPressed: () => game.acceptDraw(),
              child: Text(S.t('chessAcceptDraw')),
            ),
        ],
      ),
    );
  }

  String _resultText(ChessResult result) {
    final winner = switch (result.winner) {
      ChessColor.white => S.t('chessWinnerWhite'),
      ChessColor.black => S.t('chessWinnerBlack'),
      null => null,
    };
    final reason = S.t(result.messageKey);
    if (winner == null) return '${S.t('chessDraw')} · $reason';
    return '$winner · $reason';
  }

  Widget _actionBar(Palette p, {required bool compact}) {
    final game = _game;
    final buttons = <Widget>[
      _barButton(p, Icons.flip_camera_android_outlined, S.t('chessFlipBoard'), _flip),
      if (game.mode == ChessMode.vsComputer)
        _barButton(
          p,
          Icons.undo,
          S.t('chessUndo'),
          () {
            if (!game.undo()) _snack(S.t('chessLocalNoUndo'));
          },
          enabled: game.position.playedMoves.isNotEmpty,
        ),
      if (game.mode != ChessMode.spectate)
        _barButton(p, Icons.lightbulb_outline, S.t('chessHint'), () {
          final move = game.hint();
          if (move != null) setState(() => _hint = move);
        }),
      if (game.result == null && game.mode != ChessMode.spectate) ...[
        _barButton(p, Icons.flag_outlined, S.t('chessResign'), () => _confirmResign()),
        _barButton(p, Icons.handshake_outlined, S.t('chessOfferDraw'), () {
          game.offerDraw();
          if (game.mode != ChessMode.online) _snack(S.t('chessDrawOfferLocal'));
        }),
      ],
      if (game.result != null)
        _barButton(p, Icons.replay, S.t('chessRematch'), () {
          if (game.mode == ChessMode.online) {
            game.requestRematch();
            _snack(S.t('chessRematchAsked'));
          } else {
            game.requestRematch();
            _leaveToStartIfIdle();
          }
        }),
      _barButton(p, Icons.grid_view_rounded, S.t('chessNewGame'), _leaveToStart),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 4,
        runSpacing: 4,
        children: buttons,
      ),
    );
  }

  void _leaveToStartIfIdle() {
    setState(() => _hint = null);
  }

  Widget _barButton(Palette p, IconData icon, String label, VoidCallback onTap,
      {bool enabled = true}) {
    return TextButton.icon(
      onPressed: enabled ? onTap : null,
      icon: Icon(icon, size: 17, color: enabled ? p.accent : p.textMuted),
      label: Text(
        label,
        style: TextStyle(color: enabled ? p.text : p.textMuted, fontSize: 11.5),
      ),
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: const Size(0, 34),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  Future<void> _confirmResign() async {
    final p = widget.app.palette;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: p.solidCard,
        title: Text(S.t('chessResign'), style: TextStyle(color: p.text)),
        content: Text(
          S.t('chessResultResign'),
          style: TextStyle(color: p.textMuted, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(S.t('cancel'), style: TextStyle(color: p.textMuted)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: p.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(S.t('chessResign')),
          ),
        ],
      ),
    );
    if (ok == true) _game.resign();
  }

  // ---------------------------------------------------------- the panels

  Widget _movesPanel(Palette p, {required bool compact, bool fill = false}) {
    final moves = _game.moves;
    final rows = <Widget>[];
    for (var i = 0; i < moves.length; i += 2) {
      final number = i ~/ 2 + 1;
      final white = moves[i];
      final black = i + 1 < moves.length ? moves[i + 1] : null;
      rows.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(
              width: 28,
              child: Text('$number.',
                  style: TextStyle(color: p.textMuted, fontSize: 11.5)),
            ),
            Expanded(
              child: Text(
                white.san ?? white.uci,
                style: TextStyle(color: p.text, fontSize: 12.5),
              ),
            ),
            Expanded(
              child: Text(
                black == null ? '' : (black.san ?? black.uci),
                style: TextStyle(color: p.text, fontSize: 12.5),
              ),
            ),
          ],
        ),
      ));
    }
    final list = rows.isEmpty
        ? Text(S.t('chessNoMoves'), style: TextStyle(color: p.textMuted, fontSize: 12))
        : ListView(padding: EdgeInsets.zero, children: rows);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.list_alt, size: 16, color: p.textMuted),
            const SizedBox(width: 6),
            Text(
              S.t('chessMoveList'),
              style: TextStyle(color: p.text, fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            if (compact)
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.keyboard_arrow_down, color: p.textMuted, size: 18),
                onPressed: () => setState(() => _showMoves = false),
              ),
          ],
        ),
        if (fill) Expanded(child: list) else SizedBox(height: 180, child: list),
      ],
    );
    if (!compact) {
      return Panel(padding: const EdgeInsets.fromLTRB(12, 10, 12, 10), radius: 14, child: body);
    }
    return Panel(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      radius: 0,
      child: body,
    );
  }

  // ------------------------------------------------------- start screen

  Widget _startScreen(Palette p, {required bool compact}) {
    final panels = <Widget>[
      Text(
        S.t('chessSubtitle'),
        style: TextStyle(color: p.textMuted, fontSize: 12.5),
      ),
      const SizedBox(height: 12),
      _startCard(
        p,
        icon: Icons.smart_toy_outlined,
        title: S.t('chessPlayComputer'),
        subtitle: '${S.t(_game.difficulty.key)} · ${S.t(_game.boardId.labelKey)} · ${_game.timeControl.label}',
        onTap: _pickComputerGame,
        compact: compact,
      ),
      _startCard(
        p,
        icon: Icons.people_alt_outlined,
        title: S.t('chessPlayLocal'),
        subtitle: S.t('chessLocalNoUndo'),
        onTap: () => _game.startLocal(),
        compact: compact,
      ),
      if (_tables != null) ...[
        const SizedBox(height: 14),
        Row(
          children: [
            Icon(Icons.table_restaurant_outlined, size: 16, color: p.accent),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                S.t('chessPlayOnline'),
                style: TextStyle(color: p.text, fontSize: 13.5, fontWeight: FontWeight.w700),
              ),
            ),
            TextButton.icon(
              onPressed: _createTable,
              icon: const Icon(Icons.add, size: 16),
              label: Text(S.t('chessLobbyCreate'), style: const TextStyle(fontSize: 11.5)),
            ),
          ],
        ),
        const SizedBox(height: 6),
        _tablesPanel(p, compact: compact, fill: false),
      ] else
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(S.t('chessOnlineNeedsRoom'),
              style: TextStyle(color: p.textMuted, fontSize: 11.5)),
        ),
    ];
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: compact ? 520 : 620),
          child: Panel(
            padding: const EdgeInsets.all(16),
            radius: 18,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: panels),
          ),
        ),
      ),
    );
  }

  Future<void> _pickComputerGame() async {
    final p = widget.app.palette;
    var level = _game.difficulty;
    var side = (_game.myColor == ChessColor.black) ? 'black' : 'white';
    var control = _game.timeControl;
    final started = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Container(
          decoration: BoxDecoration(
            color: p.solidCard,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
            border: Border.all(color: p.border),
          ),
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(S.t('chessPlayComputer'),
                  style: TextStyle(color: p.text, fontSize: 15, fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              _chips(
                p,
                S.t('chessDifficulty'),
                [for (final l in ChessDifficulty.values) (l.name, S.t(l.key), level == l)],
                (id) => setSheetState(() => level = ChessDifficulty.fromName(id)),
              ),
              const SizedBox(height: 8),
              _chips(
                p,
                S.t('chessYourSide'),
                [
                  ('white', S.t('chessSideWhite'), side == 'white'),
                  ('black', S.t('chessSideBlack'), side == 'black'),
                ],
                (id) => setSheetState(() => side = id),
              ),
              const SizedBox(height: 8),
              _chips(
                p,
                S.t('chessTimeControl'),
                [
                  for (final (key, value) in ChessTimeControl.presets)
                    (key, S.t(key),
                        control.initialMs == value.initialMs &&
                            control.incrementMs == value.incrementMs),
                ],
                (id) => setSheetState(() => control = ChessTimeControl.fromId(id)),
              ),
              const SizedBox(height: 14),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: p.onAccent,
                  minimumSize: const Size(0, 44),
                ),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(S.t('chessStart')),
              ),
            ],
          ),
        ),
      ),
    );
    if (started != true) return;
    _game.startVsComputer(
      level: level,
      side: side == 'black' ? ChessColor.black : ChessColor.white,
      control: control,
    );
  }

  Widget _chips(
    Palette p,
    String label,
    List<(String, String, bool)> options,
    ValueChanged<String> onPick,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(color: p.textMuted, fontSize: 11.5)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final (id, text, selected) in options)
              ChoiceChip(
                label: Text(text, style: TextStyle(fontSize: 11.5)),
                selected: selected,
                onSelected: (_) => onPick(id),
              ),
          ],
        ),
      ],
    );
  }

  Widget _startCard(Palette p,
      {required IconData icon,
      required String title,
      required String subtitle,
      required VoidCallback onTap,
      required bool compact}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: p.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: p.border),
          ),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: p.accent, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: TextStyle(
                            color: p.text, fontSize: 13.5, fontWeight: FontWeight.w700)),
                    if (subtitle.isNotEmpty)
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: p.textMuted, fontSize: 11),
                      ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: p.textMuted, size: 18),
            ],
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------- tables

  Widget _tablesPanel(Palette p, {required bool compact, bool fill = true}) {
    final tables = _tables;
    if (tables == null) return const SizedBox.shrink();
    final me = widget.app.ws.clientId;
    final list = tables.lobbies.where((lobby) => lobby.gameId == 'chess').toList();
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.table_restaurant_outlined, size: 16, color: p.textMuted),
            const SizedBox(width: 6),
            Text(
              S.t('chessPlayOnline'),
              style: TextStyle(color: p.text, fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            IconButton(
              tooltip: S.t('refresh'),
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.refresh, size: 16, color: p.textMuted),
              onPressed: tables.requestList,
            ),
          ],
        ),
        if (list.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(
              S.t('chessLobbyEmpty'),
              style: TextStyle(color: p.textMuted, fontSize: 11.5),
            ),
          )
        else
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              children: [
                for (final lobby in list)
                  _TableTile(
                    palette: p,
                    lobby: lobby,
                    me: me,
                    onSeat: () => _joinTable(lobby, watch: false),
                    onWatch: () => _joinTable(lobby, watch: true),
                    onLeave: () => tables.leave(lobby.lobbyId),
                    onStart: () => tables.start(lobby.lobbyId),
                    onDelete: () => tables.delete(lobby.lobbyId),
                    onRematch: () => tables.start(lobby.lobbyId),
                  ),
              ],
            ),
          ),
      ],
    );
    if (!fill) return body;
    return Panel(padding: const EdgeInsets.fromLTRB(12, 8, 12, 8), radius: 14, child: body);
  }
}

/// A side's name, picture and clock, above or below the board.
class _PlayerStrip extends StatelessWidget {
  const _PlayerStrip({
    required this.palette,
    required this.game,
    required this.color,
    required this.top,
    this.selfId,
    this.lobby,
  });

  final Palette palette;
  final ChessGameController game;
  final ChessColor color;
  final bool top;
  final String? selfId;
  final GameLobby? lobby;

  @override
  Widget build(BuildContext context) {
    final wire = game.wire;
    final isWhite = color == ChessColor.white;
    String? name;
    if (wire != null) {
      final id = isWhite ? wire.whiteId : wire.blackId;
      name = _nameOf(id, lobby) ?? '…';
      if (game.mode == ChessMode.online && id == selfId) {
        name = '$name (${S.t('chessLobbyYou')})';
      }
    } else if (game.mode == ChessMode.vsComputer) {
      name = isWhite == (game.myColor == ChessColor.white) ? S.t('you') : S.t('chessPlayComputer');
    } else if (game.mode == ChessMode.local) {
      name = isWhite ? S.t('chessSideWhite') : S.t('chessSideBlack');
    }
    final captured = game.position.capturedPieces();
    final lost = isWhite ? captured.byWhiteLost : captured.byBlackLost;
    final active = game.position.turn == color && game.result == null;
    final clockText = game.hasClock ? formatChessClock(game.remainingMs(color)) : null;
    final low = game.hasClock && game.remainingMs(color) < 20000;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: game.result != null && game.result!.winner == color
            ? palette.accent.withValues(alpha: 0.14)
            : palette.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: active ? palette.accent.withValues(alpha: 0.7) : palette.border,
          width: active ? 1.4 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isWhite ? const Color(0xFFF5F5F0) : const Color(0xFF23232B),
                  border: Border.all(color: palette.border),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  name ?? (isWhite ? S.t('chessSideWhite') : S.t('chessSideBlack')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: palette.text,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (clockText != null)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: active
                        ? (low ? palette.danger : palette.accent)
                        : palette.card,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    clockText,
                    style: TextStyle(
                      color: active ? palette.onAccent : palette.text,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
            ],
          ),
          if (lost.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  for (final piece in lost)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 1),
                      child: ChessPieceIcon(
                        piece: piece,
                        size: 15,
                        style: game.boardId.theme.pieceStyle,
                      ),
                    ),
                  const SizedBox(width: 6),
                  Text(
                    _advantage(game, color),
                    style: TextStyle(color: palette.textMuted, fontSize: 10),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  String _advantage(ChessGameController game, ChessColor color) {
    final balance = game.position.materialBalance();
    final mine = color == ChessColor.white ? balance : -balance;
    if (mine <= 0) return '';
    return '+${(mine / 100).toStringAsFixed(mine % 100 == 0 ? 0 : 1)}';
  }

  String? _nameOf(String id, GameLobby? lobby) {
    if (lobby == null) return null;
    for (final seat in [...lobby.players, ...lobby.spectators, ...lobby.queue]) {
      if (seat.clientId == id) return seat.label;
    }
    return null;
  }

}

/// One table in the room's list, with the actions this member may take.
class _TableTile extends StatelessWidget {
  const _TableTile({
    required this.palette,
    required this.lobby,
    required this.me,
    required this.onSeat,
    required this.onWatch,
    required this.onLeave,
    required this.onStart,
    required this.onDelete,
    required this.onRematch,
  });

  final Palette palette;
  final GameLobby lobby;
  final String? me;
  final VoidCallback onSeat;
  final VoidCallback onWatch;
  final VoidCallback onLeave;
  final VoidCallback onStart;
  final VoidCallback onDelete;
  final VoidCallback onRematch;

  @override
  Widget build(BuildContext context) {
    final seat = lobby.seatOf(me);
    final admin = lobby.isAdmin(me);
    final white = lobby.players.isNotEmpty ? lobby.players[0].label : S.t('chessTableWaitingSeat');
    final black = lobby.players.length > 1 ? lobby.players[1].label : S.t('chessTableWaitingSeat');
    final control = ChessTimeControl.fromJson(lobby.options['timeControl']);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 8, 6),
        decoration: BoxDecoration(
          color: palette.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: palette.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.grid_on_rounded, size: 15, color: palette.accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    S.t(gameLobbyStatusKey(lobby.status)),
                    style: TextStyle(color: palette.text, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ),
                Text(control.label, style: TextStyle(color: palette.textMuted, fontSize: 11)),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              S.t('chessTableSeats', {'white': white, 'black': black}),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: palette.textMuted, fontSize: 11),
            ),
            if (lobby.spectators.isNotEmpty)
              Text(
                S.t('chessTableSpectators', {'n': '${lobby.spectators.length}'}),
                style: TextStyle(color: palette.textMuted, fontSize: 10.5),
              ),
            Wrap(
              spacing: 4,
              alignment: WrapAlignment.end,
              children: [
                if (seat == null)
                  TextButton(
                    onPressed: onSeat,
                    child: Text(
                      lobby.players.length >= lobby.maxPlayers
                          ? S.t('lobbyQueueJoin')
                          : S.t('chessLobbyJoin'),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                if (lobby.players.isNotEmpty)
                  TextButton(
                    onPressed: onWatch,
                    child: Text(S.t('chessLobbyWatch'), style: const TextStyle(fontSize: 11.5)),
                  ),
                if (seat != null && seat != 'player')
                  TextButton(
                    onPressed: onLeave,
                    child: Text(S.t('chessLobbyLeave'), style: const TextStyle(fontSize: 11.5)),
                  ),
                if (admin && lobby.status == GameLobbyStatus.waiting && lobby.players.length >= 2)
                  TextButton(
                    onPressed: onStart,
                    child: Text(S.t('chessLobbyStart'), style: const TextStyle(fontSize: 11.5)),
                  ),
                if (admin && lobby.status == GameLobbyStatus.finished)
                  TextButton(
                    onPressed: onRematch,
                    child: Text(S.t('chessLobbyRematch'), style: const TextStyle(fontSize: 11.5)),
                  ),
                if (admin)
                  TextButton(
                    onPressed: onDelete,
                    child: Text(
                      S.t('chessLobbyDelete'),
                      style: TextStyle(fontSize: 11.5, color: palette.danger),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
