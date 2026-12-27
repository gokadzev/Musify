import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/widgets/playlist_page/add_to_playlist_button.dart';
import 'package:musify/widgets/playlist_page/download_button.dart';

void main() {
  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('musify_partial_playlist');
    Hive.init(directory.path);
    for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
      await Hive.openBox(name);
    }
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  final partial = {
    'ytid': 'playlist',
    'playlistSongsIncomplete': true,
    'list': [
      {'ytid': 'song'},
    ],
  };

  Widget app(Widget child) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: Center(child: child)),
  );

  testWidgets('copying a partial playlist asks before opening the picker', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(PlaylistAddToPlaylistButton(resolvePlaylist: () async => partial)),
    );
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('cancelling the partial download does not start it', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(
        PlaylistDownloadButton(
          playlistId: 'playlist',
          resolvePlaylist: () async => partial,
        ),
      ),
    );
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(offlinePlaylistService.isPlaylistDownloading('playlist'), isFalse);
    expect(offlinePlaylistService.isPlaylistDownloaded('playlist'), isFalse);
  });

  testWidgets('a complete playlist opens the picker without a warning', (
    tester,
  ) async {
    final complete = Map<String, dynamic>.from(partial)
      ..remove('playlistSongsIncomplete');
    await tester.pumpWidget(
      app(PlaylistAddToPlaylistButton(resolvePlaylist: () async => complete)),
    );
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  test('a partial list is not automatically marked fully offline', () {
    userOfflineSongs.value = [
      {'ytid': 'song'},
    ];
    offlinePlaylistService.checkAndAutoMarkOffline(partial);
    expect(offlinePlaylistService.isPlaylistDownloaded('playlist'), isFalse);
    userOfflineSongs.value = [];
  });
}
