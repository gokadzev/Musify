import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';

Future<bool> confirmPartialPlaylist(BuildContext context, Map playlist) async {
  if (playlist['playlistSongsIncomplete'] != true) return true;

  return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          content: Text(context.l10n!.partialPlaylistWarning),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.l10n!.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.l10n!.confirm),
            ),
          ],
        ),
      ) ??
      false;
}
