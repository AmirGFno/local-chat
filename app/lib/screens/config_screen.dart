import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_controller.dart';
import '../i18n/strings.dart';
import '../models/chat_item.dart';
import '../services/backup_service.dart';
import '../services/host_address.dart';
import '../services/local_host.dart';
import '../services/settings_store.dart';
import '../theme/identity.dart';
import '../theme/palette.dart';
import '../widgets/app_background.dart';
import '../widgets/chat_backgrounds.dart';
import '../widgets/glass.dart';
import '../widgets/local_address_card.dart';
import '../widgets/window_controls.dart';

/// Server address, name, theme and language.
///
/// [isSetup] is true on first run (shown by the root gate). Saving connects
/// and stores the values on success. Otherwise it is pushed from the rooms or
/// connecting screen.
class ConfigScreen extends StatefulWidget {
  const ConfigScreen({super.key, required this.isSetup});

  final bool isSetup;

  @override
  State<ConfigScreen> createState() => _ConfigScreenState();
}

class _ConfigScreenState extends State<ConfigScreen> {
  final TextEditingController _host = TextEditingController();
  final TextEditingController _name = TextEditingController();
  bool _initialised = false;
  String? _message;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialised) return;
    _initialised = true;
    final app = AppScope.of(context);
    _host.text = app.host ?? SettingsStore.defaultHost();
    _name.text = app.name ?? '';
    _host.addListener(_onHostEdited);
    // The saved address may point at an old IP, and on first run the field
    // should start with this device's real address: read it now.
    unawaited(app.refreshLanIp());
    if (app.host == null) unawaited(_fillCurrentAddress(app));
  }

  /// True while [value] is written into the field by the app itself, so the
  /// "user typed something" check below is not confused by it.
  bool _settingText = false;

  /// First run only: put this device's current address in the empty field
  /// (never overwriting what the user has typed in the meantime).
  Future<void> _fillCurrentAddress(AppController app) async {
    await app.refreshLanIp();
    if (!mounted || _settingText) return;
    if (_host.text.trim().isNotEmpty && _host.text != SettingsStore.defaultHost()) return;
    _settingText = true;
    setState(() => _host.text = app.suggestedHost);
    _settingText = false;
  }

  /// Rebuilds so the hint under the field follows what is typed.
  void _onHostEdited() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _host.removeListener(_onHostEdited);
    _host.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final app = AppScope.of(context);
    // Out-of-range port or an unreadable host: no point in dialling it.
    final check = _checkHost(app);
    if (check.isBlocking) {
      setState(() {
        _message = '${_problemText(check)}\n'
            '${S.t('hostHintWithSuggestion', {'suggest': check.suggestion ?? app.suggestedHost})}';
      });
      return;
    }
    final error = await app.submitConfig(
      host: _host.text,
      name: _name.text,
      theme: app.theme,
      language: app.language,
    );
    if (!mounted) return;
    if (error == null && !widget.isSetup) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _message = error);
  }

  HostCheck _checkHost(AppController app) =>
      HostAddress.check(_host.text, lanIp: app.lanIp);

  /// Short description of a blocking problem with the typed address.
  String _problemText(HostCheck check) {
    switch (check.issue) {
      case HostIssue.empty:
        return S.t('hostRequired');
      case HostIssue.badPort:
        return S.t('hostBadPort');
      case HostIssue.badFormat:
      case HostIssue.missingScheme:
      case HostIssue.notDefaultPort:
      case HostIssue.staleIp:
        return S.t('hostInvalid');
    }
  }

  /// Puts [value] in the address field (the buttons under the hints use it).
  void _adopt(String value) {
    setState(() {
      _settingText = true;
      _host.text = value;
      _message = null;
      _settingText = false;
    });
  }

  /// What to show under the address field for the current [check], or null.
  ({String text, String? action, String? target, bool warn})? _notice(
    HostCheck check,
    AppController app,
  ) {
    final suggestion = check.suggestion ?? app.suggestedHost;
    switch (check.issue) {
      case HostIssue.empty:
        // Nothing typed yet: the hint would only be noise.
        return null;
      case HostIssue.badPort:
        return (
          text: '${S.t('hostBadPort')}\n${S.t('hostHintWithSuggestion', {'suggest': suggestion})}',
          action: S.t('useSuggestedPort'),
          target: suggestion,
          warn: true,
        );
      case HostIssue.badFormat:
        return (
          text: '${S.t('hostInvalid')}\n${S.t('hostHintWithSuggestion', {'suggest': suggestion})}',
          action: S.t('useSuggestedAddress'),
          target: suggestion,
          warn: true,
        );
      case HostIssue.staleIp:
        return (
          text: S.t('hostStaleIpHint', {'ip': check.currentIp ?? ''}),
          action: S.t('useCurrentIp'),
          target: suggestion,
          warn: true,
        );
      case HostIssue.notDefaultPort:
        return (
          text: S.t('hostPortHint', {'port': '${check.url?.port ?? ''}'}),
          action: S.t('useSuggestedPort'),
          target: suggestion,
          warn: true,
        );
      case HostIssue.missingScheme:
        return (
          text: S.t('hostSchemeHint'),
          action: null,
          target: null,
          warn: false,
        );
    }
  }

  /// The address field and, right under it, what needs attention.
  List<Widget> _hostField(AppController app, Palette p, bool busy) {
    final check = _checkHost(app);
    final notice = _notice(check, app);
    return [
      TextField(
        controller: _host,
        enabled: !busy,
        keyboardType: TextInputType.url,
        textDirection: TextDirection.ltr,
        decoration: InputDecoration(
          labelText: S.t('hostLabel'),
          hintText: 'ws://192.168.1.50:8080',
          suffixIcon: IconButton(
            tooltip: S.t('resetAddress'),
            icon: const Icon(Icons.refresh_rounded),
            onPressed: busy ? null : _resetHost,
          ),
        ),
      ),
      if (notice != null) ...[
        const SizedBox(height: 8),
        _AddressNotice(
          text: notice.text,
          actionLabel: notice.action,
          palette: p,
          warn: notice.warn,
          onAction: busy || notice.target == null ? null : () => _adopt(notice.target!),
        ),
      ],
    ];
  }

  /// Resets the address field to this platform's default (loopback on
  /// Windows, the current LAN address elsewhere) and saves it right away.
  Future<void> _resetHost() async {
    final app = AppScope.of(context);
    final target = await app.resetHostAddress();
    if (!mounted) return;
    setState(() => _host.text = target);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(S.t('resetAddressDone'))));
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = app.palette;
    final busy = app.phase == Phase.connecting;
    final shownError = _message ?? (app.phase == Phase.failed ? app.error : null);

    return Scaffold(
      appBar: AppBar(
        flexibleSpace: GlassBar(palette: AppScope.of(context).palette),
        title: Text(S.t(widget.isSetup ? 'setupTitle' : 'settingsTitle')),
        actions: [WindowControls(palette: p)],
      ),
      body: AppBackground(
        child: SafeArea(
          // A scrolling list of separate cards: every section keeps its own
          // space, so nothing can overlap the next label or a menu.
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
            children: [
              ContentColumn(
                maxWidth: 560,
                padding: EdgeInsets.zero,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.isSetup) ...[
                      Text(S.t('setupIntro'), style: TextStyle(color: p.textMuted, height: 1.6)),
                      const SizedBox(height: 16),
                    ],
                    _SettingsCard(
                      title: S.t('connectionSection'),
                      icon: Icons.link_rounded,
                      palette: p,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ..._hostField(app, p, busy),
                          const SizedBox(height: 14),
                          TextField(
                            controller: _name,
                            enabled: !busy,
                            decoration: InputDecoration(labelText: S.t('nameLabel')),
                          ),
                          if (app.advancedMode) _UserCodeSection(app: app),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    _SettingsCard(
                      title: S.t('yourAvatar'),
                      icon: Icons.face_rounded,
                      palette: p,
                      child: _AvatarSection(app: app),
                    ),
                    if (LocalHost.supported) ...[
                      const SizedBox(height: 16),
                      _SettingsCard(
                        title: S.t('hostSection'),
                        icon: Icons.dns_outlined,
                        palette: p,
                        child: _HostSection(app: app),
                      ),
                    ],
                    if (!widget.isSetup) ...[
                      const SizedBox(height: 16),
                      _SettingsCard(
                        title: S.t('deviceSection'),
                        icon: Icons.devices_other_rounded,
                        palette: p,
                        child: _DeviceSection(app: app),
                      ),
                      const SizedBox(height: 16),
                      _SettingsCard(
                        title: S.t('backupSection'),
                        icon: Icons.save_alt_rounded,
                        palette: p,
                        child: _BackupSection(app: app),
                      ),
                    ],
                    const SizedBox(height: 16),
                    _SettingsCard(
                      title: S.t('appearance'),
                      icon: Icons.palette_outlined,
                      palette: p,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _FieldLabel(S.t('themeLabel'), palette: p),
                          const SizedBox(height: 8),
                          _ThemePicker(app: app),
                          const SizedBox(height: 18),
                          _FieldLabel(S.t('languageLabel'), palette: p),
                          const SizedBox(height: 8),
                          SegmentedButton<String>(
                            segments: [
                              ButtonSegment(value: 'fa', label: Text(S.t('langFa'))),
                              ButtonSegment(value: 'en', label: Text(S.t('langEn'))),
                            ],
                            selected: {app.language},
                            onSelectionChanged: (selection) {
                              app.setLanguage(selection.first);
                            },
                          ),
                          const SizedBox(height: 18),
                          _FieldLabel(S.t('chatBackgroundLabel'), palette: p),
                          const SizedBox(height: 8),
                          _PickerRow(
                            label: S.t('chatBackgroundLabel'),
                            showLabel: false,
                            value: app.chatBackground,
                            options: {
                              for (final id in backgroundsFor(app.theme)) id: backgroundLabel(id),
                            },
                            palette: p,
                            onChanged: app.setChatBackground,
                          ),
                          const SizedBox(height: 14),
                          _FieldLabel(S.t('fontLabel'), palette: p),
                          const SizedBox(height: 8),
                          _PickerRow(
                            label: S.t('fontLabel'),
                            showLabel: false,
                            value: app.font,
                            options: {
                              'auto': S.t('fontAuto'),
                              'Vazirmatn': S.t('fontVazirmatn'),
                              'Inter': S.t('fontInter'),
                              'JetBrainsMono': S.t('fontJetBrains'),
                            },
                            palette: p,
                            onChanged: app.setFont,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    _SettingsCard(
                      title: S.t('chatSettings'),
                      icon: Icons.chat_bubble_outline_rounded,
                      palette: p,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            activeThumbColor: p.accent,
                            title: Text(S.t('saveFilesLocally'), style: TextStyle(color: p.text)),
                            value: app.saveFilesLocally,
                            onChanged: (v) => app.setSaveFilesLocally(v),
                          ),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            activeThumbColor: p.accent,
                            title: Text(S.t('deliveryTicks'), style: TextStyle(color: p.text)),
                            subtitle: Text(
                              S.t('deliveryTicksHint'),
                              style: TextStyle(color: p.textMuted, fontSize: 12),
                            ),
                            value: app.deliveryTicks,
                            onChanged: (v) => app.setDeliveryTicks(v),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    _SettingsCard(
                      title: S.t('notificationsTitle'),
                      icon: Icons.notifications_none_rounded,
                      palette: p,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            activeThumbColor: p.accent,
                            title: Text(S.t('notificationsEnable'), style: TextStyle(color: p.text)),
                            subtitle: Text(
                              S.t('notificationsHint'),
                              style: TextStyle(color: p.textMuted, fontSize: 12),
                            ),
                            value: app.notificationsEnabled,
                            onChanged: (v) => app.setNotificationsEnabled(v),
                          ),
                          if (app.notificationsEnabled)
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              activeThumbColor: p.accent,
                              title: Text(S.t('notificationsShowText'), style: TextStyle(color: p.text)),
                              value: app.notificationsShowText,
                              onChanged: (v) => app.setNotificationsShowText(v),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    _SettingsCard(
                      title: S.t('advancedMode'),
                      icon: Icons.tune_rounded,
                      palette: p,
                      child: SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        activeThumbColor: p.accent,
                        title: Text(S.t('advancedModeHint'), style: TextStyle(color: p.text, fontSize: 13)),
                        value: app.advancedMode,
                        onChanged: (v) => app.setAdvancedMode(v),
                      ),
                    ),
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed: busy ? null : _submit,
                      child: busy
                          ? Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                ),
                                const SizedBox(width: 10),
                                Flexible(child: Text(app.progress ?? S.t('connecting'))),
                              ],
                            )
                          : Text(S.t(widget.isSetup ? 'connectAndSave' : 'saveAndReconnect')),
                    ),
                    if (shownError != null && !busy) ...[
                      const SizedBox(height: 14),
                      Text(shownError, textAlign: TextAlign.center, style: TextStyle(color: p.danger, height: 1.6)),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A settings section: a frosted card with a title, an icon and its controls.
///
/// Every section is its own card with its own padding, so the controls of one
/// section can never touch the label of the next one.
class _SettingsCard extends StatelessWidget {
  const _SettingsCard({
    required this.title,
    required this.icon,
    required this.palette,
    required this.child,
  });

  final String title;
  final IconData icon;
  final Palette palette;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return GlassFill(
      palette: palette,
      color: palette.surface,
      borderRadius: BorderRadius.circular(22),
      border: Border.all(
        color: palette.blur > 0 ? Colors.white.withValues(alpha: 0.55) : palette.border,
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: palette.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: palette.text,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

/// Small label above a control.
class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text, {required this.palette});

  final String text;
  final Palette palette;

  @override
  Widget build(BuildContext context) => Text(
        text,
        style: TextStyle(color: palette.textMuted, fontSize: 12, fontWeight: FontWeight.w600),
      );
}

/// A hint under the address field: what is wrong and the one-tap fix.
class _AddressNotice extends StatelessWidget {
  const _AddressNotice({
    required this.text,
    required this.actionLabel,
    required this.palette,
    required this.warn,
    this.onAction,
  });

  final String text;
  final String? actionLabel;
  final Palette palette;
  final bool warn;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final color = warn ? palette.danger : palette.textMuted;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                warn ? Icons.info_outline_rounded : Icons.lightbulb_outline_rounded,
                size: 16,
                color: color,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(text, style: TextStyle(color: color, fontSize: 12, height: 1.5)),
              ),
            ],
          ),
          if (actionLabel != null && onAction != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: onAction,
                icon: const Icon(Icons.auto_fix_high_rounded, size: 16),
                label: Text(actionLabel!),
                style: TextButton.styleFrom(
                  foregroundColor: palette.accent,
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// This device's permanent user code: it identifies your messages after a restart.
class _UserCodeSection extends StatelessWidget {
  const _UserCodeSection({required this.app});

  final AppController app;

  @override
  Widget build(BuildContext context) {
    final p = app.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(S.t('yourUserCode'), style: TextStyle(color: p.textMuted)),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: SelectableText(
                app.userCode.isEmpty ? '—' : app.userCode,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 16),
              ),
            ),
            IconButton(
              tooltip: S.t('copy'),
              icon: const Icon(Icons.copy_rounded),
              onPressed: app.userCode.isEmpty
                  ? null
                  : () async {
                      await Clipboard.setData(ClipboardData(text: app.userCode));
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(SnackBar(content: Text(S.t('userCodeCopied'))));
                    },
            ),
          ],
        ),
        Text(S.t('userCodeHint'), style: TextStyle(color: p.textMuted, fontSize: 12)),
      ],
    );
  }
}

/// Picks this device's bundled avatar: a grid of the ~50 shapes drawn by the
/// client. The id is stored on this device and sent on join; the server keeps
/// it for the identity (member list, message bubbles). Null keeps the
/// identity-colour circle.
class _AvatarSection extends StatefulWidget {
  const _AvatarSection({required this.app});

  final AppController app;

  @override
  State<_AvatarSection> createState() => _AvatarSectionState();
}

/// The device's avatar: a preview, and a picker dialog with all 50 bundled
/// avatars in a scrollable, responsive grid (plus "no avatar").
class _AvatarSectionState extends State<_AvatarSection> {
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.app,
      builder: (context, _) {
        final app = widget.app;
        final p = app.palette;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(S.t('yourAvatar'), style: TextStyle(color: p.textMuted)),
            const SizedBox(height: 8),
            Row(
              children: [
                _AvatarPreview(app: app, palette: p),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _openPicker(app),
                    icon: const Icon(Icons.grid_view_rounded, size: 18),
                    label: Text(S.t('chooseAvatar')),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(S.t('avatarHint'), style: TextStyle(color: p.textMuted, fontSize: 12)),
          ],
        );
      },
    );
  }

  Future<void> _openPicker(AppController app) async {
    final picked = await showDialog<String?>(
      context: context,
      builder: (_) => _AvatarPickerDialog(app: app),
    );
    if (!mounted) return;
    if (picked == null) return; // cancelled
    await app.setAvatar(picked.isEmpty ? null : picked);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(S.t('avatarSaved'))));
  }
}

/// The current avatar, at a readable size.
class _AvatarPreview extends StatelessWidget {
  const _AvatarPreview({required this.app, required this.palette});

  final AppController app;
  final Palette palette;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 56,
      height: 56,
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.accent, width: 2),
      ),
      padding: const EdgeInsets.all(4),
      child: IdentityAvatar(
        avatarId: app.avatarId,
        colorIndex: app.ws.colorIndex,
        size: 46,
        name: app.name ?? '',
      ),
    );
  }
}

/// All bundled avatars as a grid: it scrolls, its cells keep their square
/// shape at any width, and it follows the text direction (RTL and LTR).
class _AvatarPickerDialog extends StatelessWidget {
  const _AvatarPickerDialog({required this.app});

  final AppController app;

  /// Returned for the "no avatar" cell; an empty string means "none".
  static const String _none = '';

  @override
  Widget build(BuildContext context) {
    final p = app.palette;
    final current = isValidAvatarId(app.avatarId) ? app.avatarId! : _none;
    // The dialog must fit a phone and a desktop window: the grid takes the
    // space it is given, so a cell is never cut off or squeezed.
    final media = MediaQuery.sizeOf(context);
    final width = media.width < 520 ? media.width - 56 : 480.0;
    final height = media.height < 620 ? media.height - 220 : 420.0;
    final columns = width < 260 ? 3 : (width < 380 ? 5 : (width < 460 ? 7 : 8));
    return AlertDialog(
      backgroundColor: p.solidCard,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      title: Text(S.t('avatarPickerTitle'), style: TextStyle(color: p.text)),
      contentPadding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      content: SizedBox(
        width: width,
        height: height,
        child: GridView.builder(
          padding: EdgeInsets.zero,
          // Responsive columns on both axes: every cell keeps its square shape
          // (childAspectRatio 1) and the grid scrolls.
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
            childAspectRatio: 1,
          ),
          itemCount: avatarIds.length + 1,
          itemBuilder: (context, index) {
            final id = index == 0 ? _none : avatarIds[index - 1];
            final selected = id == current;
            return Semantics(
              label: id == _none ? S.t('avatarNone') : id,
              selected: selected,
              button: true,
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => Navigator.of(context).pop(id),
                child: Container(
                  decoration: BoxDecoration(
                    color: selected ? p.accent.withValues(alpha: 0.16) : p.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: selected ? p.accent : p.border,
                      width: selected ? 2 : 1,
                    ),
                  ),
                  padding: const EdgeInsets.all(3),
                  child: id == _none
                      ? Icon(Icons.block_rounded, color: p.textMuted, size: 22)
                      : ClipOval(
                          child: Image.asset(
                            'assets/avatars/$id.png',
                            fit: BoxFit.cover,
                            // A broken asset falls back to the identity circle
                            // instead of an error box.
                            errorBuilder: (_, __, ___) => IdentityAvatar(
                              avatarId: null,
                              colorIndex: app.ws.colorIndex,
                              size: 40,
                              name: app.name ?? '',
                            ),
                          ),
                        ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(S.t('close'), style: TextStyle(color: p.textMuted)),
        ),
      ],
    );
  }
}

/// The chat host on this device: status, start and stop, and the address
/// other devices use. Windows and Android share this section.
class _HostSection extends StatelessWidget {
  const _HostSection({required this.app});

  final AppController app;

  @override
  Widget build(BuildContext context) {
    // Rebuilds on every host change, so the status and buttons stay live.
    return ListenableBuilder(listenable: app, builder: (context, _) => _content(context));
  }

  Widget _content(BuildContext context) {
    final p = app.palette;
    final running = app.hostRunning;
    final String status;
    if (app.hostError != null) {
      status = app.hostError!;
    } else if (app.hostBusy) {
      status = S.t('hostWorking');
    } else if (running) {
      status = S.t('hostRunning', {'port': '${app.hostPort}'});
    } else {
      status = S.t('hostStopped');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(S.t('hostOnPhone'), style: TextStyle(color: p.textMuted)),
        const SizedBox(height: 8),
        Row(
          children: [
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: running ? p.accent : p.textMuted,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                status,
                style: TextStyle(color: app.hostError != null ? p.danger : p.text),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(S.t('hostOnPhoneHint'), style: TextStyle(color: p.textMuted, fontSize: 12)),
        const SizedBox(height: 12),
        if (!running)
          FilledButton.icon(
            onPressed: app.hostBusy ? null : () => app.startHost(),
            icon: const Icon(Icons.play_arrow_rounded),
            label: Text(S.t('hostStartBtn')),
          )
        else
          OutlinedButton.icon(
            onPressed: app.hostBusy ? null : () => app.stopHost(),
            icon: const Icon(Icons.stop_rounded),
            label: Text(S.t('hostStopBtn')),
          ),
        if (running && app.localAddress != null) ...[
          const SizedBox(height: 10),
          LocalAddressCard(address: app.localAddress!, webAddress: app.localWebAddress),
        ],
        // The real reason a start failed (missing node.exe, missing web page,
        // a busy port) is in the server log: offer it instead of a bare message.
        if (app.hostError != null && Platform.isWindows) ...[
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: () => _showServerLog(context, app),
              icon: const Icon(Icons.description_outlined, size: 16),
              label: Text(S.t('viewLog')),
            ),
          ),
        ],
      ],
    );
  }

  /// Shows the tail of the server log (with its path) so the user can see why
  /// start hosting failed.
  static Future<void> _showServerLog(BuildContext context, AppController app) async {
    final path = await app.localHost.serverLogPath();
    final text = await app.localHost.readServerLog();
    if (!context.mounted) return;
    final palette = app.palette;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: palette.solidCard,
        title: Text(S.t('serverLogTitle'), style: TextStyle(color: palette.text)),
        content: SizedBox(
          width: 520,
          height: 320,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (path != null)
                SelectableText(
                  S.t('logPath', {'path': path}),
                  textDirection: TextDirection.ltr,
                  style: TextStyle(color: palette.textMuted, fontSize: 11),
                ),
              const SizedBox(height: 8),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: palette.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: palette.border),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      text.isEmpty ? S.t('logEmpty') : text,
                      textDirection: TextDirection.ltr,
                      style: TextStyle(
                        color: text.isEmpty ? palette.textMuted : palette.text,
                        fontFamily: 'monospace',
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          if (text.isNotEmpty)
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: text));
                if (!dialogContext.mounted) return;
                ScaffoldMessenger.of(dialogContext)
                  ..hideCurrentSnackBar()
                  ..showSnackBar(SnackBar(content: Text(S.t('copied'))));
              },
              child: Text(S.t('copy')),
            ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(S.t('close')),
          ),
        ],
      ),
    );
  }
}

class _PickerRow extends StatelessWidget {
  const _PickerRow({
    required this.label,
    required this.value,
    required this.options,
    required this.palette,
    required this.onChanged,
    this.showLabel = true,
  });

  final String label;
  final String value;
  final Map<String, String> options;
  final Palette palette;
  final Future<void> Function(String value) onChanged;

  /// The label is drawn above the control by default; a section that already
  /// has its own label passes false so the text is never drawn twice.
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    // Keep the current value selectable even if it is not in the list (for
    // example a background that a newer theme no longer offers).
    final current = options.containsKey(value) ? value : options.keys.first;
    final control = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        // Opaque on purpose: the menu opens above the page, so a translucent
        // fill would let the text behind it show through the items.
        color: palette.solidCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.border),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: current,
          isExpanded: true,
          isDense: true,
          padding: const EdgeInsets.symmetric(vertical: 12),
          borderRadius: BorderRadius.circular(14),
          dropdownColor: palette.solidCard,
          icon: Icon(Icons.expand_more_rounded, color: palette.textMuted),
          style: TextStyle(color: palette.text, fontSize: 14),
          items: [
            for (final entry in options.entries)
              DropdownMenuItem<String>(
                value: entry.key,
                child: Text(
                  entry.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: palette.text, fontSize: 14),
                ),
              ),
          ],
          onChanged: (next) {
            if (next != null) onChanged(next);
          },
        ),
      ),
    );
    if (!showLabel) return control;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          label,
          style: TextStyle(color: palette.textMuted, fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        control,
      ],
    );
  }
}

/// Theme choice as cards. Each card shows the theme's own colours and its full
/// name. Cards are at least ~150 px wide, so names wrap between words only and
/// never break inside a word, in narrow windows and on phones.
class _ThemePicker extends StatelessWidget {
  const _ThemePicker({required this.app});

  final AppController app;

  static const _themes = <(String, IconData, String)>[
    ('hacker', Icons.terminal, 'themeHacker'),
    ('clean', Icons.wb_sunny_outlined, 'themeClean'),
    ('bluepink', Icons.favorite_outline, 'themeBluePink'),
    ('mono', Icons.contrast, 'themeMono'),
    ('normaldark', Icons.dark_mode_outlined, 'themeNormalDark'),
    ('neonlight', Icons.light_mode_outlined, 'themeNeonLight'),
    ('glass', Icons.blur_on, 'themeGlass'),
    ('telegram', Icons.chat_bubble_outline, 'themeTelegram'),
  ];

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 8.0;
        final columns = (constraints.maxWidth / 150).floor().clamp(2, 5);
        final cardWidth = (constraints.maxWidth - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final (id, icon, labelKey) in _themes)
              SizedBox(
                width: cardWidth,
                child: _ThemeCard(
                  icon: icon,
                  label: S.t(labelKey),
                  preview: Palette.of(id),
                  current: app.palette,
                  selected: app.theme == id,
                  onTap: () => app.setTheme(id),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ThemeCard extends StatelessWidget {
  const _ThemeCard({
    required this.icon,
    required this.label,
    required this.preview,
    required this.current,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Palette preview;
  final Palette current;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: preview.bg,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: selected ? current.accent : preview.border,
                width: selected ? 2 : 1,
              ),
              boxShadow: selected ? [BoxShadow(color: current.glow, blurRadius: 10)] : null,
            ),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: preview.card, shape: BoxShape.circle),
                  child: Icon(icon, size: 16, color: preview.accent),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 2,
                    softWrap: true,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: preview.text,
                      fontSize: 13,
                      height: 1.25,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
                if (selected) ...[
                  const SizedBox(width: 4),
                  Icon(Icons.check, size: 16, color: preview.accent),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Encrypted backup: export everything this device holds, or restore a file.
///
/// The payload is sealed with a passphrase (PBKDF2 + AES-256-GCM), so the file
/// is safe to keep on a USB stick or in a cloud folder: without the passphrase
/// it reveals nothing, and the messages inside stay encrypted with the room keys.
class _BackupSection extends StatefulWidget {
  const _BackupSection({required this.app});

  final AppController app;

  @override
  State<_BackupSection> createState() => _BackupSectionState();
}

class _BackupSectionState extends State<_BackupSection> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final p = app.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(S.t('backupTitle'), style: TextStyle(color: p.textMuted)),
        const SizedBox(height: 6),
        Text(
          S.t('backupHint'),
          style: TextStyle(color: p.textMuted, fontSize: 12),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _busy ? null : _export,
                icon: const Icon(Icons.lock_outline, size: 18),
                label: Text(S.t('backupExport')),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _busy ? null : _import,
                icon: const Icon(Icons.restore, size: 18),
                label: Text(S.t('backupImport')),
              ),
            ),
          ],
        ),
        if (_busy) ...[
          const SizedBox(height: 8),
          const LinearProgressIndicator(minHeight: 2),
        ],
      ],
    );
  }

  Future<void> _export() async {
    final passphrase = await _askPassphrase(confirm: true);
    if (passphrase == null) return;
    setState(() => _busy = true);
    try {
      final bytes = await BackupService(store: widget.app.store).export(passphrase: passphrase);
      final stamp = DateTime.now();
      final name = 'local-chat-${stamp.year}${stamp.month.toString().padLeft(2, '0')}'
          '${stamp.day.toString().padLeft(2, '0')}.${BackupService.fileExtension}';
      final saved = await FilePicker.platform.saveFile(
        dialogTitle: S.t('backupExport'),
        fileName: name,
        bytes: bytes,
        type: FileType.any,
      );
      if (!mounted) return;
      // On desktop the returned path is where the picker wrote nothing yet, so
      // the file is written here; on Android the bytes were handed over above.
      if (saved != null && saved.isNotEmpty && (saved.startsWith('/') || saved.contains('\\'))) {
        try {
          await _writeTo(saved, bytes);
        } catch (_) {
          // The picker may have created the file itself.
        }
      }
      _snack(S.t(saved == null ? 'backupNotSaved' : 'backupExported'));
    } on BackupError catch (e) {
      _snack(_errorText(e));
    } catch (_) {
      _snack(S.t('backupNotSaved'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final picked = await FilePicker.platform.pickFiles(
      dialogTitle: S.t('backupImport'),
      withData: true,
      type: FileType.any,
    );
    final file = picked?.files.single;
    if (file == null) return;
    final bytes = file.bytes;
    if (bytes == null) {
      _snack(S.t('backupNotSaved'));
      return;
    }
    final passphrase = await _askPassphrase(confirm: false);
    if (passphrase == null) return;
    setState(() => _busy = true);
    try {
      final report = await BackupService(store: widget.app.store)
          .import(passphrase: passphrase, bytes: bytes);
      _snack(S.t('backupImported', {
        'rooms': localDigits('${report.rooms}'),
        'messages': localDigits('${report.messages}'),
      }));
    } on BackupError catch (e) {
      _snack(_errorText(e));
    } catch (_) {
      _snack(S.t('backupNotSaved'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Writes the backup where the desktop save dialog asked for it.
  Future<void> _writeTo(String path, Uint8List bytes) async {
    final file = File(path);
    await file.writeAsBytes(bytes, flush: true);
  }

  String _errorText(BackupError error) => switch (error.code) {
        'weakPassphrase' => S.t('backupWeakPassphrase'),
        'wrongPassphrase' => S.t('backupWrongPassphrase'),
        _ => S.t('backupNotABackup'),
      };

  Future<String?> _askPassphrase({required bool confirm}) {
    final controller = TextEditingController();
    final repeat = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: widget.app.palette.card,
        title: Text(confirm ? S.t('backupExport') : S.t('backupImport')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              S.t(confirm ? 'backupPassphraseNew' : 'backupPassphraseExisting'),
              style: TextStyle(color: widget.app.palette.textMuted, fontSize: 12),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: controller,
              obscureText: true,
              autofocus: true,
              decoration: InputDecoration(labelText: S.t('backupPassphrase')),
            ),
            if (confirm) ...[
              const SizedBox(height: 8),
              TextField(
                controller: repeat,
                obscureText: true,
                decoration: InputDecoration(labelText: S.t('backupPassphraseRepeat')),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.t('close'))),
          FilledButton(
            onPressed: () {
              final value = controller.text;
              if (confirm && value != repeat.text) return;
              Navigator.pop(ctx, value);
            },
            child: Text(S.t('save')),
          ),
        ],
      ),
    );
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }
}

/// This device's data: the identity key behind its messages, the rooms whose
/// keys and history it holds, and the way to drop one copy of them.
///
/// Nothing here is sent anywhere: it is a view of what is stored on the device,
/// so a user can see and remove it.
class _DeviceSection extends StatefulWidget {
  const _DeviceSection({required this.app});

  final AppController app;

  @override
  State<_DeviceSection> createState() => _DeviceSectionState();
}

class _DeviceSectionState extends State<_DeviceSection> {
  bool _loading = true;
  List<({String id, String name, int keys, int messages})> _rooms = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final store = widget.app.store;
    final known = await store.knownRooms().catchError((_) => <String, String>{});
    final rooms = <({String id, String name, int keys, int messages})>[];
    for (final entry in known.entries) {
      final keys = await store.readRoomKeys(entry.key).catchError((_) => <String>[]);
      final records = await store.readRecords(entry.key).catchError((_) => <Map<String, dynamic>>[]);
      rooms.add((id: entry.key, name: entry.value, keys: keys.length, messages: records.length));
    }
    rooms.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (!mounted) return;
    setState(() {
      _rooms = rooms;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final p = app.palette;
    final advanced = app.advancedMode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(S.t('securityStatus'), style: TextStyle(color: p.textMuted)),
        const SizedBox(height: 6),
        Row(
          children: [
            Icon(Icons.verified_user_outlined, size: 16, color: p.accent),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                app.crypto.publicKeyB64.isEmpty ? S.t('securityOff') : S.t('securityOn'),
                style: TextStyle(color: p.text, fontSize: 13),
              ),
            ),
          ],
        ),
        if (advanced) ...[
          const SizedBox(height: 6),
          SelectableText(
            _fingerprint(app.crypto.publicKeyB64),
            style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: p.textMuted),
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: app.crypto.publicKeyB64));
                if (!context.mounted) return;
                ScaffoldMessenger.of(context)
                  ..hideCurrentSnackBar()
                  ..showSnackBar(SnackBar(content: Text(S.t('copy'))));
              },
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: Text(S.t('copyDeviceKey')),
            ),
          ),
        ],
        const SizedBox(height: 10),
        Text(S.t('deviceData'), style: TextStyle(color: p.textMuted)),
        const SizedBox(height: 6),
        if (_loading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 8),
                Text(S.t('loading'), style: TextStyle(color: p.textMuted, fontSize: 12)),
              ],
            ),
          )
        else if (_rooms.isEmpty)
          Text(S.t('noRooms'), style: TextStyle(color: p.textMuted, fontSize: 13))
        else
          for (final room in _rooms)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Icon(Icons.meeting_room_outlined, size: 16, color: p.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      room.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.text, fontSize: 13.5),
                    ),
                  ),
                  Text(
                    advanced
                        ? '${localDigits('${room.messages}')} / ${localDigits('${room.keys}')}'
                        : S.t('messageCount', {'n': localDigits('${room.messages}')}),
                    style: TextStyle(color: p.textMuted, fontSize: 12),
                  ),
                  IconButton(
                    tooltip: S.t('forgetRoomCopy'),
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.delete_outline, size: 18, color: p.textMuted),
                    onPressed: () => _forget(room.id, room.name),
                  ),
                ],
              ),
            ),
        if (advanced && _rooms.isNotEmpty)
          Text(
            S.t('advancedHint'),
            style: TextStyle(color: p.textMuted, fontSize: 11.5),
          ),
      ],
    );
  }

  /// A short, stable fingerprint of this device's identity key (share it to
  /// check that two devices are looking at the same key).
  static String _fingerprint(String publicKeyB64) {
    if (publicKeyB64.isEmpty) return '—';
    // FNV-1a over the key: short, stable and cheap, for comparing by eye.
    var hash = 0xcbf29ce484222325;
    for (final unit in publicKeyB64.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    final hex = hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
    return '${hex.substring(0, 4)} ${hex.substring(4, 8)} ${hex.substring(8, 12)} ${hex.substring(12)}';
  }

  Future<void> _forget(String roomId, String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: widget.app.palette.card,
        title: Text(S.t('forgetRoomCopy')),
        content: Text(S.t('forgetRoomCopyHint', {'name': name})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(S.t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(S.t('delete'))),
        ],
      ),
    );
    if (ok != true) return;
    await widget.app.store.deleteRoom(roomId);
    await widget.app.unread.forget(roomId);
    await _load();
  }
}
