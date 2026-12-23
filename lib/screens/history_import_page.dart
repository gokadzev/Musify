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

import 'package:file_picker/file_picker.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/utilities/data_export_archive.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/listening_history_import.dart';
import 'package:musify/utilities/url_launcher.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/section_title.dart';

ListeningHistoryImport _readExport(List<String> paths) {
  final export = DataExportArchive.open(paths);
  try {
    return readListeningHistory(export);
  } finally {
    export.close();
  }
}

/// Imports the listening history of other services from their personal data
/// export, for the Wrapped. Files are read on the device only.
class HistoryImportPage extends StatefulWidget {
  const HistoryImportPage({super.key});

  @override
  State<HistoryImportPage> createState() => _HistoryImportPageState();
}

class _HistoryImportPageState extends State<HistoryImportPage> {
  bool _busy = false;

  Future<void> _import() async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip', 'json', 'html', 'xlsx', 'csv'],
    );
    final paths = picked.map((file) => file.path).nonNulls.toList();
    if (paths.isEmpty || !mounted) return;

    setState(() => _busy = true);
    try {
      // Exports can hold years of plays: read them off the UI thread.
      final found = await compute<List<String>, ListeningHistoryImport>(
        _readExport,
        paths,
      );
      final year = listeningStatsService.year;
      final counts = <String, int>{};
      for (final MapEntry(key: source, value: plays)
          in found.playsBySource.entries) {
        final yearPlays = plays.where((p) => p.playedAt.year == year).toList();
        if (yearPlays.isEmpty) continue;
        counts[source] = yearPlays.length;
        await listeningStatsService.saveImportedMonths(
          source,
          importedListeningMonths(yearPlays, year),
        );
      }
      if (!mounted) return;
      await _showResult(found, counts, year);
    } catch (e, stackTrace) {
      logger.log(
        'Error importing listening history',
        error: e,
        stackTrace: stackTrace,
      );
      if (mounted) showToast(context, context.l10n!.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showResult(
    ListeningHistoryImport found,
    Map<String, int> counts,
    int year,
  ) {
    final l10n = context.l10n!;
    final imported = counts.values.fold(0, (sum, count) => sum + count);
    final lines = [
      if (found.isEmpty) l10n.historyImportNothingFound,
      for (final MapEntry(key: source, value: count) in counts.entries)
        '${ListeningHistorySource.names[source]}: ${l10n.wrappedPlays(count)}',
      if (found.plays.length > imported)
        l10n.historyImportOtherYears(found.plays.length - imported, year),
      if (found.tooShort > 0)
        l10n.historyImportTooShort(found.tooShort, importedPlayMinSeconds),
      if (found.skipped > 0) l10n.historyImportSkipped(found.skipped),
    ];

    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          imported == 0
              ? l10n.importListeningHistory
              : l10n.historyImportDone(imported),
        ),
        content: Text(lines.join('\n')),
        actions: [
          if (imported > 0)
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                context.push(NavigationManager.wrappedPath);
              },
              child: Text(l10n.historyImportOpenWrapped),
            ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      ),
    );
  }

  Future<void> _delete(String source) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => ConfirmationDialog(
        confirmationMessage: context.l10n!.historyImportDeleteConfirm(
          ListeningHistorySource.names[source] ?? source,
        ),
        submitMessage: context.l10n!.remove,
        isDangerous: true,
        onCancel: () => Navigator.of(dialogContext).pop(false),
        onSubmit: () => Navigator.of(dialogContext).pop(true),
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    try {
      await listeningStatsService.removeImportedSource(source);
    } catch (e, stackTrace) {
      logger.log(
        'Error deleting imported history',
        error: e,
        stackTrace: stackTrace,
      );
      if (mounted) showToast(context, context.l10n!.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.importListeningHistory)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          Text(l10n.historyImportDescription),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _busy ? null : _import,
            icon: _busy
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(FluentIcons.arrow_import_24_regular),
            label: Text(
              _busy ? l10n.historyImportReading : l10n.historyImportChooseFiles,
            ),
          ),
          if (listeningStatsService.importedSources case final sources
              when sources.isNotEmpty) ...[
            SectionTitle(l10n.historyImported, colorScheme.primary),
            for (final MapEntry(key: source, value: importedAt)
                in sources.entries)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(ListeningHistorySource.names[source] ?? source),
                subtitle: Text(
                  l10n.historyImportedOn(
                    DateFormat.yMMMd(Localizations.localeOf(context).toString())
                        .format(importedAt),
                  ),
                ),
                trailing: IconButton(
                  tooltip: l10n.remove,
                  icon: const Icon(FluentIcons.delete_24_regular),
                  onPressed: _busy ? null : () => _delete(source),
                ),
              ),
          ],
          SectionTitle(l10n.historyImportHowTo, colorScheme.primary),
          _GuideTile(
            title: 'Spotify',
            steps: l10n.historyImportSpotifySteps,
            url: 'https://www.spotify.com/account/privacy/',
          ),
          _GuideTile(
            title: 'YouTube Music',
            steps: l10n.historyImportYoutubeMusicSteps,
            url: 'https://takeout.google.com/',
          ),
          _GuideTile(
            title: 'Deezer',
            steps: l10n.historyImportDeezerSteps,
            url: 'https://support.deezer.com/hc/en-gb/articles/17652312506653',
          ),
        ],
      ),
    );
  }
}

class _GuideTile extends StatelessWidget {
  const _GuideTile({
    required this.title,
    required this.steps,
    required this.url,
  });

  final String title;
  final String steps;
  final String url;

  @override
  Widget build(BuildContext context) {
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 12),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Text(title),
      children: [
        Text(steps),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => launchURL(Uri.parse(url)),
          icon: const Icon(FluentIcons.open_24_regular),
          label: Text(Uri.parse(url).host),
        ),
      ],
    );
  }
}
