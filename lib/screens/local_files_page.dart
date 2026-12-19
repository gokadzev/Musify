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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/song_artwork.dart';

/// Lists and plays device-local audio files without copying them.
class LocalFilesPage extends StatefulWidget {
  const LocalFilesPage({super.key});

  @override
  State<LocalFilesPage> createState() => _LocalFilesPageState();
}

class _LocalFilesPageState extends State<LocalFilesPage> {
  bool _adding = false;

  @override
  void initState() {
    super.initState();
    unawaited(refreshLocalFileArtworks());
  }

  Future<void> _confirmRemove(BuildContext context, Map file) {
    final id = file['ytid'].toString();
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => ConfirmationDialog(
        confirmationMessage: dialogContext.l10n!.removeLocalFileQuestion,
        submitMessage: dialogContext.l10n!.remove,
        isDangerous: true,
        onCancel: () => Navigator.pop(dialogContext),
        onSubmit: () {
          Navigator.pop(dialogContext);
          unawaited(removeLocalFile(id));
        },
      ),
    );
  }

  Future<void> _addFiles(BuildContext context) async {
    if (_adding) return;
    setState(() => _adding = true);
    try {
      final picked = await pickLocalAudioFiles();
      if (picked.selections.isEmpty && picked.unreadableCount == 0) return;
      final result = await addLocalAudioSelections(picked.selections);
      if (!context.mounted) return;
      showToast(
        context,
        context.l10n!.localFilesImportResult(
          result.added,
          result.failed + picked.unreadableCount,
        ),
      );
    } catch (e, stackTrace) {
      logger.log('Error adding local files', error: e, stackTrace: stackTrace);
      if (context.mounted) {
        showToast(context, context.l10n!.error);
      }
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.localFiles),
        actions: [
          IconButton(
            icon: _adding
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(FluentIcons.add_24_regular),
            tooltip: l10n.addLocalFiles,
            onPressed: _adding ? null : () => _addFiles(context),
          ),
        ],
      ),
      body: ValueListenableBuilder<List<Map>>(
        valueListenable: localFiles,
        builder: (context, files, _) {
          if (files.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  l10n.localFilesEmpty,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            );
          }
          return ListView.builder(
            padding: commonSingleChildScrollViewPadding.copyWith(bottom: 96),
            itemCount: files.length,
            itemBuilder: (context, i) {
              final artist = files[i]['artist']?.toString().trim() ?? '';
              return CustomBar(
                key: ValueKey(files[i]['ytid']),
                files[i]['title']?.toString() ?? '',
                FluentIcons.music_note_2_24_regular,
                description: artist.isEmpty ? null : artist,
                leading: localFileArtworkPath(files[i]) == null
                    ? null
                    : SongArtworkWidget(
                        size: 52,
                        metadata: mapToMediaItem(files[i]),
                      ),
                borderRadius: getItemBorderRadius(i, files.length),
                onTap: () => audioHandler.playPlaylistSong(
                  playlist: {'list': List<Map>.of(files)},
                  songIndex: i,
                ),
                trailing: IconButton(
                  icon: const Icon(FluentIcons.delete_24_regular),
                  tooltip: l10n.removeLocalFile,
                  onPressed: () => _confirmRemove(context, files[i]),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
