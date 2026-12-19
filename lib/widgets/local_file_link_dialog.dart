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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/song_artwork.dart';

/// Lets the user pick a local file to play in place of the online [song].
Future<void> showLocalFileLinkDialog(BuildContext context, Map song) async {
  final localId = await showDialog<String>(
    context: context,
    builder: (_) => _LocalFileLinkDialog(song: song),
  );
  if (localId == null) return;
  await setLinkedLocalFile(song['ytid'].toString(), localId);
  if (context.mounted) showToast(context, context.l10n!.localFileLinked);
}

class _LocalFileLinkDialog extends StatelessWidget {
  const _LocalFileLinkDialog({required this.song});

  final Map song;

  /// Files whose title matches the song come first.
  List<Map> _sorted(List<Map> files) {
    String clean(Object? value) => value?.toString().trim().toLowerCase() ?? '';
    final title = clean(song['title']);
    bool matches(Map file) {
      final fileTitle = clean(file['title']);
      return title.isNotEmpty &&
          fileTitle.isNotEmpty &&
          (fileTitle.contains(title) || title.contains(fileTitle));
    }

    return [...files.where(matches), ...files.where((f) => !matches(f))];
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final files = _sorted(localFiles.value);
    return AlertDialog(
      title: Text(l10n.chooseLocalFile),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: files.length,
          itemBuilder: (context, i) {
            final file = files[i];
            final artist = file['artist']?.toString().trim() ?? '';
            return CustomBar(
              file['title']?.toString() ?? '',
              FluentIcons.music_note_2_24_regular,
              description: artist.isEmpty ? null : artist,
              leading: localFileArtworkPath(file) == null
                  ? null
                  : SongArtworkWidget(size: 52, metadata: mapToMediaItem(file)),
              borderRadius: getItemBorderRadius(i, files.length),
              onTap: () => Navigator.pop(context, file['ytid'].toString()),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
      ],
    );
  }
}
