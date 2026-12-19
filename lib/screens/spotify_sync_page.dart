/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/library_sync/library_sync_service.dart';
import 'package:musify/services/library_sync/spotify/spotify_auth.dart';
import 'package:musify/services/library_sync/spotify/spotify_export.dart';
import 'package:musify/services/library_sync/sync_engine.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/url_launcher.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/section_header.dart';

final _dashboardUrl = Uri.parse('https://developer.spotify.com/dashboard');

String _frequencyLabel(AppLocalizations l10n, SyncFrequency frequency) =>
    switch (frequency) {
      SyncFrequency.manual => l10n.spotifySyncManual,
      SyncFrequency.realtime => l10n.spotifySyncRealtime,
      SyncFrequency.daily => l10n.spotifySyncDaily,
      SyncFrequency.weekly => l10n.spotifySyncWeekly,
    };

String _frequencyDescription(AppLocalizations l10n, SyncFrequency f) =>
    switch (f) {
      SyncFrequency.manual => l10n.spotifySyncManualDescription,
      SyncFrequency.realtime => l10n.spotifySyncRealtimeDescription,
      SyncFrequency.daily => l10n.spotifySyncDailyDescription,
      SyncFrequency.weekly => l10n.spotifySyncWeeklyDescription,
    };

String _formatTime(BuildContext context, DateTime time) {
  final local = time.toLocal();
  final material = MaterialLocalizations.of(context);
  return '${material.formatShortDate(local)} '
      '${material.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
}

/// Settings entry, shown in the Tools section next to the CSV import.
class SpotifySyncSettingsBar extends StatelessWidget {
  const SpotifySyncSettingsBar({super.key});

  @override
  Widget build(BuildContext context) {
    final service = LibrarySyncService.instance;
    if (!service.isSupportedPlatform) return const SizedBox.shrink();
    final l10n = context.l10n!;
    return ValueListenableBuilder<bool>(
      valueListenable: service.isConnected,
      builder: (context, connected, _) => ValueListenableBuilder<DateTime?>(
        valueListenable: service.lastSyncAt,
        builder: (context, lastSync, _) => CustomBar(
          l10n.spotifySyncTitle,
          FluentIcons.arrow_sync_circle_24_regular,
          description: !connected
              ? l10n.spotifySyncTileDescription
              : lastSync == null
              ? l10n.spotifySyncNever
              : l10n.syncLastSynced(_formatTime(context, lastSync)),
          onTap: () => context.push('/settings/spotify-sync'),
        ),
      ),
    );
  }
}

class SpotifySyncPage extends StatelessWidget {
  const SpotifySyncPage({super.key});

  @override
  Widget build(BuildContext context) {
    final service = LibrarySyncService.instance;
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n!.spotifySyncTitle)),
      body: SingleChildScrollView(
        padding: commonSingleChildScrollViewPadding,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: ValueListenableBuilder<bool>(
              valueListenable: service.isConnected,
              builder: (context, connected, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (connected)
                    const _ConnectedView()
                  else
                    const _OnboardingView(),
                  const SizedBox(height: 20),
                  const MiniPlayerBottomSpace(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint(this.text, {this.icon});

  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 18, color: colorScheme.primary),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

/// Spotify Premium is required to create the developer app, so it is said
/// before any step.
class _PremiumNotice extends StatelessWidget {
  const _PremiumNotice();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Card(
      elevation: 0,
      color: colorScheme.tertiaryContainer,
      margin: const EdgeInsets.symmetric(vertical: 8),
      shape: const RoundedRectangleBorder(borderRadius: commonCustomBarRadius),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              FluentIcons.premium_24_regular,
              color: colorScheme.onTertiaryContainer,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.spotifySyncPremiumTitle,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: colorScheme.onTertiaryContainer,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.spotifySyncPremiumNote,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onTertiaryContainer,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _OnboardingStep extends StatelessWidget {
  const _OnboardingStep({required this.title, required this.body, this.child});

  final String title;
  final String body;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      elevation: 0,
      color: theme.colorScheme.surfaceContainerHigh,
      margin: const EdgeInsets.symmetric(vertical: 4),
      shape: const RoundedRectangleBorder(borderRadius: commonCustomBarRadius),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(body, style: theme.textTheme.bodyMedium),
            if (child != null) ...[const SizedBox(height: 12), child!],
          ],
        ),
      ),
    );
  }
}

// Onboarding: create a developer app, register the redirect URI, paste the
// client ID, sign in.

class _OnboardingView extends StatefulWidget {
  const _OnboardingView();

  @override
  State<_OnboardingView> createState() => _OnboardingViewState();
}

class _OnboardingViewState extends State<_OnboardingView> {
  final _service = LibrarySyncService.instance;
  late final _clientIdController = TextEditingController(
    text: _service.spotifyAuth.clientId ?? '',
  );
  bool _connecting = false;

  @override
  void dispose() {
    _clientIdController.dispose();
    super.dispose();
  }

  bool get _clientIdValid =>
      SpotifyAuth.isValidClientId(_clientIdController.text);

  Future<void> _connect() async {
    final l10n = context.l10n!;
    setState(() => _connecting = true);
    try {
      await _service.setClientId(_clientIdController.text);
      await _service.connect();
    } catch (e) {
      if (mounted) {
        showToast(
          context,
          l10n.spotifySyncConnectFailed(
            e is SyncAuthException ? e.message : e.toString(),
          ),
          icon: FluentIcons.error_circle_24_regular,
        );
      }
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  Widget _redirectRow(String label, String uri, IconData icon) {
    final l10n = context.l10n!;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: Theme.of(context).textTheme.labelSmall),
                SelectableText(
                  uri,
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: l10n.copy,
            icon: const Icon(FluentIcons.copy_24_regular),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: uri));
              if (mounted) showToast(context, l10n.spotifySyncCopied);
            },
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 8),
        _Hint(l10n.spotifySyncIntro),
        const _PremiumNotice(),
        const SizedBox(height: 8),
        _OnboardingStep(
          title: l10n.spotifySyncStep1Title,
          body: l10n.spotifySyncStep1,
          child: OutlinedButton.icon(
            onPressed: () => launchURL(_dashboardUrl),
            icon: const Icon(FluentIcons.open_24_regular),
            label: Text(l10n.spotifySyncOpenDashboard),
          ),
        ),
        _OnboardingStep(
          title: l10n.spotifySyncStep2Title,
          body: l10n.spotifySyncStep2,
          child: Column(
            children: [
              _redirectRow(
                l10n.spotifySyncPhone,
                spotifyMobileRedirectUri,
                FluentIcons.phone_24_regular,
              ),
              _redirectRow(
                l10n.spotifySyncComputer,
                spotifyDesktopRedirectUri,
                FluentIcons.desktop_24_regular,
              ),
            ],
          ),
        ),
        _OnboardingStep(
          title: l10n.spotifySyncStep3Title,
          body: l10n.spotifySyncStep3,
          child: TextField(
            controller: _clientIdController,
            onChanged: (_) => setState(() {}),
            autocorrect: false,
            decoration: InputDecoration(
              labelText: l10n.spotifySyncClientId,
              border: const OutlineInputBorder(),
              errorText: _clientIdController.text.isEmpty || _clientIdValid
                  ? null
                  : l10n.spotifySyncInvalidClientId,
            ),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _clientIdValid && !_connecting ? _connect : null,
          icon: _connecting
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(FluentIcons.plug_connected_24_regular),
          label: Text(
            _connecting
                ? l10n.spotifySyncWaitingBrowser
                : l10n.spotifySyncConnect,
          ),
        ),
        const SizedBox(height: 8),
        _Hint(l10n.spotifySyncOtherUsers, icon: FluentIcons.people_24_regular),
        const _ExportImportSection(),
      ],
    );
  }
}

final _privacyUrl = Uri.parse('https://www.spotify.com/account/privacy/');

/// For accounts without Premium: a one-way import of the data export.
class _ExportImportSection extends StatefulWidget {
  const _ExportImportSection();

  @override
  State<_ExportImportSection> createState() => _ExportImportSectionState();
}

class _ExportImportSectionState extends State<_ExportImportSection> {
  final _service = LibrarySyncService.instance;
  final _progress = ValueNotifier<(int, int)?>(null);

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  Future<void> _chooseExport() async {
    final l10n = context.l10n!;
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip', 'json'],
    );
    final path = files.isEmpty ? null : files.single.path;
    if (path == null || !mounted) return;
    try {
      final export = await Isolate.run(() {
        final bytes = File(path).readAsBytesSync();
        return path.toLowerCase().endsWith('.zip')
            ? SpotifyExport.fromZip(bytes)
            : SpotifyExport.fromFiles({path: bytes});
      });
      if (export.isEmpty) {
        if (mounted) {
          showToast(
            context,
            l10n.spotifyExportEmpty,
            icon: FluentIcons.warning_24_regular,
          );
        }
        return;
      }
      await _service.importSpotifyExport(
        export,
        onProgress: (_, done, total) => _progress.value = (done, total),
      );
    } catch (e) {
      if (mounted) {
        showToast(
          context,
          l10n.spotifyExportEmpty,
          icon: FluentIcons.error_circle_24_regular,
        );
      }
    } finally {
      _progress.value = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          title: l10n.spotifyExportTitle,
          icon: FluentIcons.document_arrow_down_24_filled,
        ),
        _OnboardingStep(
          title: l10n.spotifyExportStep1Title,
          body: l10n.spotifyExportStep1,
          child: OutlinedButton.icon(
            onPressed: () => launchURL(_privacyUrl),
            icon: const Icon(FluentIcons.open_24_regular),
            label: Text(l10n.spotifyExportRequest),
          ),
        ),
        _OnboardingStep(
          title: l10n.spotifyExportStep2Title,
          body: l10n.spotifyExportStep2,
          child: ValueListenableBuilder<bool>(
            valueListenable: _service.isImportingExport,
            builder: (context, importing, _) => ValueListenableBuilder(
              valueListenable: _progress,
              builder: (context, progress, _) => FilledButton.tonalIcon(
                onPressed: importing ? null : _chooseExport,
                icon: importing
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(FluentIcons.folder_zip_24_regular),
                label: Text(
                  importing && progress != null
                      ? l10n.spotifyExportImporting(progress.$1, progress.$2)
                      : l10n.spotifyExportChoose,
                ),
              ),
            ),
          ),
        ),
        ValueListenableBuilder<SyncReport?>(
          valueListenable: _service.lastExportReport,
          builder: (context, report, _) =>
              report == null ? const SizedBox.shrink() : _ReportHints(report),
        ),
      ],
    );
  }
}

// Connected: account, frequency, what to sync, sync now.

class _ConnectedView extends StatefulWidget {
  const _ConnectedView();

  @override
  State<_ConnectedView> createState() => _ConnectedViewState();
}

class _ConnectedViewState extends State<_ConnectedView> {
  final _service = LibrarySyncService.instance;
  List<RemotePlaylist>? _spotifyPlaylists;
  bool _playlistsFailed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadPlaylists());
  }

  Future<void> _loadPlaylists() async {
    try {
      final playlists = await _service.fetchSpotifyPlaylists();
      if (mounted) setState(() => _spotifyPlaylists = playlists);
    } catch (_) {
      if (mounted) setState(() => _playlistsFailed = true);
    }
  }

  Future<void> _syncNow() async {
    final l10n = context.l10n!;
    try {
      await _service.syncNow();
      // Playlists created on Spotify now show up there.
      unawaited(_loadPlaylists());
    } catch (e) {
      if (mounted) {
        showToast(
          context,
          l10n.spotifySyncConnectFailed(
            e is SyncAuthException ? e.message : e.toString(),
          ),
          icon: FluentIcons.error_circle_24_regular,
        );
      }
    }
  }

  Future<void> _disconnect() async {
    final l10n = context.l10n!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => ConfirmationDialog(
        confirmationMessage: l10n.spotifySyncDisconnectConfirm,
        submitMessage: l10n.spotifySyncDisconnect,
        isDangerous: true,
        onCancel: () => Navigator.pop(context, false),
        onSubmit: () => Navigator.pop(context, true),
      ),
    );
    if (confirmed ?? false) await _service.disconnect();
  }

  Future<void> _chooseFrequency() async {
    final l10n = context.l10n!;
    final selected = await showModalBottomSheet<SyncFrequency>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final f in SyncFrequency.values)
              ListTile(
                title: Text(_frequencyLabel(l10n, f)),
                subtitle: Text(_frequencyDescription(l10n, f)),
                trailing: f == _service.frequency.value
                    ? const Icon(FluentIcons.checkmark_24_regular)
                    : null,
                onTap: () => Navigator.pop(context, f),
              ),
          ],
        ),
      ),
    );
    if (selected != null) await _service.setFrequency(selected);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          title: l10n.spotifySyncAccount,
          icon: FluentIcons.person_24_filled,
        ),
        ValueListenableBuilder<String?>(
          valueListenable: _service.accountName,
          builder: (context, name, _) => CustomBar(
            l10n.spotifySyncConnectedAs(name ?? 'Spotify'),
            FluentIcons.person_24_regular,
            borderRadius: commonCustomBarRadiusFirst,
            trailing: TextButton(
              onPressed: _disconnect,
              child: Text(l10n.spotifySyncDisconnect),
            ),
          ),
        ),
        ValueListenableBuilder<SyncFrequency>(
          valueListenable: _service.frequency,
          builder: (context, frequency, _) => CustomBar(
            l10n.spotifySyncFrequency,
            FluentIcons.timer_24_regular,
            description:
                '${_frequencyLabel(l10n, frequency)} · '
                '${_frequencyDescription(l10n, frequency)}',
            onTap: _chooseFrequency,
          ),
        ),
        _SyncNowBar(onSync: _syncNow),
        const _LastReport(),
        SectionHeader(
          title: l10n.spotifySyncWhat,
          icon: FluentIcons.list_24_filled,
        ),
        _Hint(
          l10n.spotifySyncBothWays,
          icon: FluentIcons.arrow_swap_24_regular,
        ),
        ValueListenableBuilder<bool>(
          valueListenable: _service.syncLikedSongs,
          builder: (context, enabled, _) => CustomBar(
            l10n.likedSongs,
            FluentIcons.heart_24_regular,
            borderRadius: commonCustomBarRadius,
            onTap: () => _service.setSyncLikedSongs(!enabled),
            trailing: Switch(
              value: enabled,
              onChanged: _service.setSyncLikedSongs,
            ),
          ),
        ),
        ValueListenableBuilder<List<SyncCollection>>(
          valueListenable: _service.linkedPlaylists,
          builder: (context, linked, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ..._buildSpotifyPlaylists(context, linked),
              ..._buildMusifyPlaylists(context, linked),
            ],
          ),
        ),
      ],
    );
  }

  List<Widget> _buildSpotifyPlaylists(
    BuildContext context,
    List<SyncCollection> linked,
  ) {
    final l10n = context.l10n!;
    final playlists = _spotifyPlaylists;
    final sorted = [
      ...?playlists?.where((p) => p.isOwnedByUser),
      ...?playlists?.where((p) => !p.isOwnedByUser),
    ];
    return [
      SectionHeader(
        title: l10n.spotifySyncSpotifyPlaylists,
        icon: FluentIcons.music_note_2_24_filled,
      ),
      _Hint(l10n.spotifySyncSpotifyPlaylistsNote),
      if (_playlistsFailed)
        _Hint(
          l10n.spotifySyncLoadPlaylistsFailed,
          icon: FluentIcons.error_circle_24_regular,
        )
      else if (playlists == null)
        const Padding(
          padding: EdgeInsets.all(16),
          child: Center(child: CircularProgressIndicator()),
        )
      else
        for (var i = 0; i < sorted.length; i++)
          _playlistBar(
            context,
            title: sorted[i].name,
            description: sorted[i].isOwnedByUser
                ? (sorted[i].trackCount == null
                      ? null
                      : l10n.spotifySyncSongCount(sorted[i].trackCount!))
                : l10n.spotifySyncNotOwned,
            radius: getItemBorderRadius(i, sorted.length),
            link: linked.where((c) => c.remoteId == sorted[i].id).firstOrNull,
            enabled: sorted[i].isOwnedByUser,
            onLink: () => _service.linkSpotifyPlaylist(sorted[i]),
          ),
    ];
  }

  List<Widget> _buildMusifyPlaylists(
    BuildContext context,
    List<SyncCollection> linked,
  ) {
    final l10n = context.l10n!;
    final spotifyIds = {...?_spotifyPlaylists?.map((p) => p.id)};
    // A playlist that already has its Spotify side listed above is not
    // repeated here.
    final shownAbove = {
      for (final c in linked)
        if (c.remoteId != null && spotifyIds.contains(c.remoteId)) c.localId,
    };
    final playlists = getUserCustomPlaylists()
        .where((p) => !shownAbove.contains(p['ytid']?.toString()))
        .toList();
    if (playlists.isEmpty) return const [];
    return [
      SectionHeader(
        title: l10n.spotifySyncMusifyPlaylists,
        icon: FluentIcons.album_24_filled,
      ),
      _Hint(l10n.spotifySyncMusifyPlaylistsNote),
      for (var i = 0; i < playlists.length; i++)
        _playlistBar(
          context,
          title: playlists[i]['title']?.toString() ?? '',
          description: l10n.spotifySyncSongCount(
            (playlists[i]['list'] as List? ?? const []).length,
          ),
          radius: getItemBorderRadius(i, playlists.length),
          link: linked
              .where((c) => c.localId == playlists[i]['ytid']?.toString())
              .firstOrNull,
          enabled: true,
          onLink: () => _service.linkMusifyPlaylist(
            playlists[i]['ytid'].toString(),
            playlists[i]['title']?.toString() ?? '',
          ),
        ),
    ];
  }

  Widget _playlistBar(
    BuildContext context, {
    required String title,
    required String? description,
    required BorderRadius radius,
    required SyncCollection? link,
    required bool enabled,
    required Future<void> Function() onLink,
  }) {
    void toggle(bool value) =>
        unawaited(value ? onLink() : _service.unlinkPlaylist(link!));
    return CustomBar(
      title,
      FluentIcons.music_note_1_24_regular,
      description: description,
      borderRadius: radius,
      onTap: enabled ? () => toggle(link == null) : null,
      trailing: Checkbox(
        value: link != null,
        onChanged: enabled ? (value) => toggle(value ?? false) : null,
      ),
    );
  }
}

class _SyncNowBar extends StatelessWidget {
  const _SyncNowBar({required this.onSync});

  final Future<void> Function() onSync;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final service = LibrarySyncService.instance;
    return ValueListenableBuilder<bool>(
      valueListenable: service.isSyncing,
      builder: (context, syncing, _) => ValueListenableBuilder<DateTime?>(
        valueListenable: service.lastSyncAt,
        builder: (context, lastSync, _) => CustomBar(
          syncing ? l10n.spotifySyncInProgress : l10n.spotifySyncNow,
          FluentIcons.arrow_sync_24_regular,
          description: lastSync == null
              ? l10n.spotifySyncNever
              : l10n.syncLastSynced(_formatTime(context, lastSync)),
          borderRadius: commonCustomBarRadiusLast,
          onTap: syncing ? null : onSync,
          trailing: syncing
              ? const SizedBox.square(
                  dimension: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : null,
        ),
      ),
    );
  }
}

class _LastReport extends StatelessWidget {
  const _LastReport();

  @override
  Widget build(BuildContext context) {
    final service = LibrarySyncService.instance;
    return ValueListenableBuilder<String?>(
      valueListenable: service.authProblem,
      builder: (context, authProblem, _) => ValueListenableBuilder<SyncReport?>(
        valueListenable: service.lastReport,
        builder: (context, report, _) {
          final l10n = context.l10n!;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (authProblem != null)
                _Hint(
                  l10n.spotifySyncReconnect(authProblem),
                  icon: FluentIcons.warning_24_regular,
                ),
              if (report != null) _ReportHints(report),
            ],
          );
        },
      ),
    );
  }
}

/// Totals of one run, with the list of songs that were not found.
class _ReportHints extends StatelessWidget {
  const _ReportHints(this.report);

  final SyncReport report;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Hint(
          l10n.spotifySyncResult(
            report.addedLocal,
            report.addedRemote,
            report.removedLocal + report.removedRemote,
          ),
          icon: FluentIcons.checkmark_circle_24_regular,
        ),
        if (report.rateLimited)
          _Hint(
            l10n.spotifySyncRateLimited,
            icon: FluentIcons.warning_24_regular,
          ),
        if (report.failedCollections.isNotEmpty)
          _Hint(
            l10n.spotifySyncFailedPlaylists(
              report.failedCollections.join(', '),
            ),
            icon: FluentIcons.error_circle_24_regular,
          ),
        if (report.unmatched.isNotEmpty)
          Row(
            children: [
              Expanded(
                child: _Hint(
                  l10n.spotifySyncNotFound(report.unmatched.length),
                  icon: FluentIcons.question_circle_24_regular,
                ),
              ),
              TextButton(
                onPressed: () => _showUnmatched(context, report),
                child: Text(l10n.spotifySyncShowNotFound),
              ),
            ],
          ),
      ],
    );
  }

  void _showUnmatched(BuildContext context, SyncReport report) {
    final l10n = context.l10n!;
    final text = report.unmatched.join('\n');
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.spotifySyncNotFound(report.unmatched.length)),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(child: SelectableText(text)),
        ),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: text)),
            child: Text(l10n.copy),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel),
          ),
        ],
      ),
    );
  }
}
