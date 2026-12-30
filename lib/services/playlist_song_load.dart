void applyPlaylistSongLoad(
  Map playlist, {
  required List songs,
  required bool isPartial,
}) {
  final previous = playlist['list'];
  playlist['list'] =
      isPartial && previous is List && previous.length > songs.length
      ? previous
      : songs;
  if (isPartial) {
    playlist['playlistSongsIncomplete'] = true;
  } else {
    playlist.remove('playlistSongsIncomplete');
  }
}
