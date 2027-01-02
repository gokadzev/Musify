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

import 'package:app_links/app_links.dart';
import 'package:audio_service/audio_service.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/local_sync_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/desktop_media_artwork.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/linux_media_controls.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/local_sync/restore_guard.dart';
import 'package:musify/services/local_sync_service.dart';
import 'package:musify/services/logger_service.dart';
import 'package:musify/services/playlist_sharing.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/storage_migration_service.dart';
import 'package:musify/services/update_manager.dart';
import 'package:musify/services/windows_media_controls.dart';
import 'package:musify/theme/app_themes.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/language_utils.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/playlist_utils.dart';
import 'package:musify/utilities/sharing_intent.dart';
import 'package:musify/widgets/desktop_shortcuts.dart';
import 'package:path_provider/path_provider.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

late MusifyAudioHandler audioHandler;
LinuxMediaControls? linuxMediaControls;
WindowsMediaControls? windowsMediaControls;
StreamSubscription<String?>? sharingIntentSubscription;
StreamSubscription<Uri?>? appLinksSubscription;

final logger = Logger();
final appLinks = AppLinks();

bool isFdroidBuild = false;
bool isUpdateChecked = false;

class Musify extends StatefulWidget {
  const Musify({super.key});

  static Future<void> updateAppState(
    BuildContext context, {
    ThemeMode? newThemeMode,
    Locale? newLocale,
    Color? newAccentColor,
    bool? useSystemColor,
  }) async {
    context.findAncestorStateOfType<_MusifyState>()!.changeSettings(
      newThemeMode: newThemeMode,
      newLocale: newLocale,
      newAccentColor: newAccentColor,
      systemColorStatus: useSystemColor,
    );
  }

  @override
  _MusifyState createState() => _MusifyState();
}

class _MusifyState extends State<Musify> with WidgetsBindingObserver {
  void changeSettings({
    ThemeMode? newThemeMode,
    Locale? newLocale,
    Color? newAccentColor,
    bool? systemColorStatus,
  }) {
    setState(() {
      if (newThemeMode != null) {
        themeMode = newThemeMode;
        brightness = getBrightnessFromThemeMode(newThemeMode);
      }
      if (newLocale != null) {
        languageSetting = newLocale;
      }
      if (newAccentColor != null) {
        if (systemColorStatus != null &&
            useSystemColor.value != systemColorStatus) {
          useSystemColor.value = systemColorStatus;
          addOrUpdateData<bool>(
            'settings',
            'useSystemColor',
            systemColorStatus,
          );
        }
        primaryColorSetting = newAccentColor;
      }
    });
  }

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addObserver(this);

    if (isMobilePlatform) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }

    final platformDispatcher = PlatformDispatcher.instance;

    // This callback is called every time the brightness changes.
    platformDispatcher.onPlatformBrightnessChanged = () {
      if (themeMode == ThemeMode.system) {
        setState(() {
          brightness = platformDispatcher.platformBrightness;
        });
      }
    };

    offlineMode.addListener(_onOfflineModeChanged);
    LocalSyncService.instance.incomingPairingRequest.addListener(
      showIncomingPairingDialog,
    );

    if (isMobilePlatform) {
      sharingIntentSubscription = ReceiveSharingIntent.getTextStream().listen(
        (String? value) async {
          await consumeYoutubeSharedTextIntent(
            value,
            audioHandler: audioHandler,
            onError: (error, stackTrace) {
              logger.log(
                'Error while playing shared song:',
                error: error,
                stackTrace: stackTrace,
              );
            },
          );
        },
        onError: (err) {
          logger.log('getTextStream error:', error: err);
        },
      );
    }

    try {
      LicenseRegistry.addLicense(() async* {
        final license = await rootBundle.loadString(
          'assets/licenses/paytone.txt',
        );
        yield LicenseEntryWithLineBreaks(['paytoneOne'], license);
      });
    } catch (e, stackTrace) {
      logger.log(
        'License Registration Error',
        error: e,
        stackTrace: stackTrace,
      );
    }

    if (!isFdroidBuild) {
      if (shouldWeCheckUpdates.value == true) {
        if (!isUpdateChecked && kReleaseMode) {
          SchedulerBinding.instance.addPostFrameCallback((_) {
            if (!offlineMode.value) {
              checkAppUpdates();
            }
            isUpdateChecked = true;
          });
        }
      } else {
        if (shouldWeCheckUpdates.value == null) {
          // show dialog that asks user if they want to enable update checks
          SchedulerBinding.instance.addPostFrameCallback((_) {
            showUpdateCheckDialog(NavigationManager().context);
          });
        } else {
          SchedulerBinding.instance.addPostFrameCallback((_) async {
            if (!offlineMode.value) {
              await fetchAnnouncementOnly();
            }
          });
        }
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(LocalSyncService.instance.syncOnResume());
    }
    super.didChangeAppLifecycleState(state);
    // Persist listening stats when the app leaves the foreground. This is the
    // reliable moment to snapshot and flush: unlike widget dispose, these
    // callbacks are delivered before the OS suspends or terminates the process.
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: audioHandler.audioPlayer.playing,
      );
      unawaited(listeningStatsService.flush());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    offlineMode.removeListener(_onOfflineModeChanged);
    PlatformDispatcher.instance.onPlatformBrightnessChanged = null;

    LocalSyncService.instance.incomingPairingRequest.removeListener(
      showIncomingPairingDialog,
    );
    unawaited(LocalSyncService.instance.dispose());
    unawaited(linuxMediaControls?.dispose());
    unawaited(windowsMediaControls?.dispose());
    Hive.close();
    unawaited(sharingIntentSubscription?.cancel());
    unawaited(appLinksSubscription?.cancel());
    super.dispose();
  }

  void _onOfflineModeChanged() {
    // Force rebuild when offline mode changes
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final isDark = brightness == Brightness.dark;
    final iconBrightness = isDark ? Brightness.light : Brightness.dark;

    return DynamicColorBuilder(
      builder: (lightColorScheme, darkColorScheme) {
        final selectedScheme = isDark ? darkColorScheme : lightColorScheme;

        final colorScheme = ColorScheme.fromSeed(
          seedColor: useSystemColor.value && selectedScheme != null
              ? selectedScheme.primary
              : primaryColorSetting,
          brightness: brightness,
        );

        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarContrastEnforced: true,
            statusBarBrightness: iconBrightness,
            statusBarIconBrightness: iconBrightness,
            systemNavigationBarIconBrightness: iconBrightness,
          ),
          child: MaterialApp.router(
            // Keyboard shortcuts are desktop-only; phones skip the key handler.
            builder: supportsDesktopShortcuts
                ? (context, child) => DesktopShortcuts(child: child!)
                : null,
            themeMode: themeMode,
            darkTheme: getAppTheme(colorScheme),
            theme: getAppTheme(colorScheme),
            localizationsDelegates: [
              AppLocalizations.delegate,
              ...GlobalMaterialLocalizations.delegates,
            ],
            supportedLocales: appSupportedLocales,
            locale: languageSetting,
            routerConfig: NavigationManager.router,
          ),
        );
      },
    );
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final startupError = await initialisation();
  if (startupError != null) {
    runApp(_StartupErrorApp(message: startupError));
    return;
  }

  runApp(const Musify());
}

/// Shown instead of the app when startup cannot safely open the library,
/// so nothing writes to a fresh empty box beside the copies recovery
/// still needs.
class _StartupErrorApp extends StatelessWidget {
  const _StartupErrorApp({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: SelectableText(message, textAlign: TextAlign.center),
            ),
          ),
        ),
      ),
    );
  }
}

Future<String?> initialisation() async {
  String? startupError;
  try {
    final docsDir = (await getApplicationDocumentsDirectory()).path;
    applicationDirPath = '$docsDir/Musify';
    localFilesCacheDirPath = (await getTemporaryDirectory()).path;
    var migrate = await needsStorageMigration(
      oldDir: docsDir,
      newDir: applicationDirPath,
    );

    // Settle a backup restore interrupted before it committed, in both
    // storage locations and before anything moves or opens a box:
    // migration renames and replaces live files, so it must not run
    // while a restore is still pending. If recovery cannot be done
    // safely, stop here: the files stay untouched for the next launch
    // instead of a fresh empty box being opened and written beside the
    // copies.
    final bool markerClearOwed;
    try {
      markerClearOwed = await recoverInterruptedRestoreBeforeMigration(
        oldDir: docsDir,
        newDir: applicationDirPath,
        migrationNeeded: migrate,
      );
    } catch (e, stackTrace) {
      logger.log(
        'Interrupted restore recovery failed',
        error: e,
        stackTrace: stackTrace,
      );
      startupError =
          'Musify could not safely finish an interrupted backup restore, '
          'so it did not open your library. Your files were left '
          'untouched and no data was overwritten; restarting the app may '
          'succeed.\n\n$e';
      return startupError;
    }

    // Recovery may have put a legacy live file back, so ask again.
    migrate = await needsStorageMigration(
      oldDir: docsDir,
      newDir: applicationDirPath,
    );
    if (migrate) {
      await migrateLegacyBoxFiles(oldDir: docsDir, newDir: applicationDirPath);
    }
    await FilePaths.ensureDirectoriesExist();

    Hive.init(applicationDirPath);

    // A rollback before migration deferred clearing its sync marker
    // until the marker's box was in place. When migration moved that
    // box, the marker may not be this restore's to clear, so it stays
    // for a baseline reconciliation instead.
    if (markerClearOwed && !migrate) {
      try {
        await clearStorageRestorePending();
      } catch (e, stackTrace) {
        logger.log(
          'Failed to clear the restore marker after rollback',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }

    await Future.wait([
      Hive.openBox('settings'),
      Hive.openBox('user'),
      Hive.openBox('userNoBackup'),
      Hive.openBox('cache'),
    ]);

    if (migrate) {
      await migrateOfflineSongFiles();
      await markStorageMigrated(applicationDirPath);
    }

    // Nothing else removes cache entries nobody asks for again.
    unawaited(cleanupOldCacheEntries());

    unawaited(() async {
      try {
        await LocalSyncService.instance.initialise();
      } catch (e, stackTrace) {
        logger.log(
          'Local sync could not start',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }());

    if (isMobilePlatform) {
      audioHandler = await AudioService.init(
        builder: MusifyAudioHandler.new,
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'com.gokadzev.musify',
          androidNotificationChannelName: 'Musify',
          androidNotificationIcon: 'drawable/ic_launcher_foreground',
          androidShowNotificationBadge: true,
          androidStopForegroundOnPause: false,
          artDownscaleWidth: 512,
          artDownscaleHeight: 512,
          // Handed to Android Auto on the browsable root. Without the search
          // flag the car never offers a search box, and without the content
          // style keys it falls back to an undifferentiated list of everything.
          androidBrowsableRootExtras: {
            AndroidContentStyle.supportedKey: true,
            AndroidContentStyle.browsableHintKey:
                AndroidContentStyle.gridItemHintValue,
            AndroidContentStyle.playableHintKey:
                AndroidContentStyle.listItemHintValue,
            'android.media.browse.SEARCH_SUPPORTED': true,
          },
        ),
      );
    } else {
      // Use the desktop audio backend without mobile service plugins.
      JustAudioMediaKit.title = 'Musify';
      JustAudioMediaKit.ensureInitialized();
      audioHandler = MusifyAudioHandler();
    }

    audioHandler.onLocalFileUnavailable = () {
      final context = NavigationManager.parentNavigatorKey.currentContext;
      final l10n = context?.l10n;
      if (context == null || l10n == null) return;
      showToast(context, l10n.localFileUnavailable);
    };

    unawaited(initializeWindowsMediaControls());
    unawaited(initializeLinuxMediaControls());

    // Init router
    NavigationManager.instance;

    try {
      // Listen to incoming links while app is running
      appLinksSubscription = appLinks.uriLinkStream.listen(
        handleIncomingLink,
        onError: (err) {
          logger.log('URI link error:', error: err);
        },
      );
    } on PlatformException {
      logger.log('Failed to get initial uri');
    }

    if (isFdroidBuild && !offlineMode.value) {
      unawaited(fetchAnnouncementOnly());
    }
  } catch (e, stackTrace) {
    logger.log('Initialization Error', error: e, stackTrace: stackTrace);
  }
  return startupError;
}

Future<void> initializeWindowsMediaControls() async {
  if (defaultTargetPlatform != TargetPlatform.windows) return;
  final artwork = DesktopMediaArtwork();
  final controls = WindowsMediaControls(
    canGoNext: () => audioHandler.canSkipToNext,
    canGoPrevious: () => audioHandler.hasPrevious,
    navigationChanges: Listenable.merge([
      repeatNotifier,
      playNextSongAutomatically,
      offlineMode,
    ]),
    resolveArtwork: artwork.resolve,
    onError: (error, stackTrace) => logger.log(
      'Windows media controls error',
      error: error,
      stackTrace: stackTrace,
    ),
  );
  try {
    await controls.start(audioHandler);
    windowsMediaControls = controls;
  } catch (error, stackTrace) {
    logger.log(
      'Could not initialize Windows media controls',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

Future<void> initializeLinuxMediaControls() async {
  if (defaultTargetPlatform != TargetPlatform.linux) return;

  final artwork = DesktopMediaArtwork();
  final controls = LinuxMediaControls(
    handler: audioHandler,
    skipToNext: () => audioHandler.skipToNext(
      playWhenReady: audioHandler.shouldContinuePlayback,
    ),
    skipToPrevious: () => audioHandler.skipToPrevious(
      playWhenReady: audioHandler.shouldContinuePlayback,
    ),
    resolveArtwork: artwork.resolve,
    volume: () => audioHandler.volume,
    volumeStream: audioHandler.volumeStream,
    setVolume: audioHandler.setVolume,
    canGoNext: () => audioHandler.canSkipToNext,
    navigationChanges: Listenable.merge([
      repeatNotifier,
      playNextSongAutomatically,
      offlineMode,
    ]),
    canGoPrevious: () => audioHandler.hasPrevious,
    raise: () =>
        const MethodChannel('musify/window').invokeMethod<void>('raise'),
    position: () => audioHandler.currentPositionData.position,
    onError: (error, stackTrace) => logger.log(
      'Linux media controls error',
      error: error,
      stackTrace: stackTrace,
    ),
  );
  try {
    await controls.start();
    linuxMediaControls = controls;
  } catch (error, stackTrace) {
    logger.log(
      'Could not initialize Linux media controls',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

void handleIncomingLink(Uri? uri) async {
  if (uri == null || uri.scheme != 'musify' || uri.host != 'playlist') return;

  if (uri.pathSegments.length < 2 || uri.pathSegments[0] != 'custom') return;

  try {
    final encodedPlaylist = uri.pathSegments[1];
    final playlist = await PlaylistSharingService.decodeAndExpandPlaylist(
      encodedPlaylist,
    );

    if (playlist == null) {
      _showPlaylistError();
      return;
    }

    // Ensure the incoming playlist has a unique id so it can be removed later
    if (playlist['ytid'] == null || playlist['ytid'].toString().isEmpty) {
      playlist['ytid'] = PlaylistUtils.generateCustomPlaylistId();
    }

    // Check for duplicate by title and song ytids
    final incomingYtids = (playlist['list'] as List<dynamic>)
        .map((s) => s['ytid'].toString())
        .toList();

    final isDuplicate = PlaylistUtils.playlistExists(
      playlist,
      incomingYtids,
      userCustomPlaylists.value,
    );

    if (isDuplicate) {
      showToast(
        NavigationManager().context,
        NavigationManager().context.l10n!.playlistAlreadyExists,
      );
    } else {
      userCustomPlaylists.value = [...userCustomPlaylists.value, playlist];
      unawaited(
        addOrUpdateData<List>(
          'user',
          'customPlaylists',
          userCustomPlaylists.value,
        ),
      );
      showToast(
        NavigationManager().context,
        '${NavigationManager().context.l10n!.addedSuccess}!',
      );
    }
  } catch (e) {
    _showPlaylistError();
  }
}

void _showPlaylistError() {
  showToast(
    NavigationManager().context,
    NavigationManager().context.l10n!.failedToLoadPlaylist,
  );
}
