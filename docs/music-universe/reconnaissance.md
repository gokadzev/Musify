# Music Universe — Phase A Reconnaissance Report

**Date:** 17 December 2026  
**Repository:** `VishalVastava/Musify` (fork of `gokadzev/Musify`)  
**Branch:** `feat/music-universe-interface` (branched from `master` at `b98a9859 Update: v10.8.2`)  
**Upstream:** `https://github.com/gokadzev/Musify.git` (`upstream/master` at `b98a9859`)

---

## 1. Relevant File Paths & Key Classes

- **App Entry & Theme Application:** `lib/main.dart` (`Musify`, `_MusifyState.changeSettings`, `MaterialApp.router`, `DynamicColorBuilder`)
- **Routing:** `lib/services/router_service.dart` (`NavigationManager`, `StatefulShellRoute.indexedStack`, `GoRouter`)
- **Navigation Shell:** `lib/screens/bottom_navigation_page.dart` (`BottomNavigationPage`, `NavigationRail` on `width >= 600`, `NavigationBar` on mobile, `MiniPlayer` overlay)
- **Settings & Persistence:** `lib/services/settings_manager.dart` (Hive `'settings'` box, `ValueNotifier`s for reactive preferences)
- **Theming:** `lib/theme/app_themes.dart` (`getAppTheme(ColorScheme)`, `getThemeMode`, `getBrightnessFromThemeMode`, `_withPureBlackSurfaces`) & `lib/theme/app_colors.dart`
- **Core Screens (`lib/screens/`):**
  - `home_page.dart` (`HomePage`)
  - `search_page.dart` (`SearchPage`)
  - `library_page.dart` (`LibraryPage`)
  - `settings_page.dart` (`SettingsPage`)
  - `playlist_page.dart` (`PlaylistPage`)
  - `artist_page.dart` (`ArtistPage`)
  - `user_songs_page.dart` (`UserSongsPage`)
  - `now_playing_page.dart` (`NowPlayingPage`)
  - `equalizer_page.dart`, `local_files_page.dart`, `local_sync_page.dart`, `radio_stations_page.dart`, `time_machine_page.dart`, `wrapped_page.dart`, `playlist_folder_page.dart`, `import_spotify_playlist_page.dart`, `about_page.dart`
- **Audio & Playback:** `lib/services/audio_service.dart` (`MusifyAudioHandler`), `lib/widgets/mini_player.dart` (`MiniPlayer`), `lib/services/lyrics_manager.dart`

---

## 2. Existing Route & Screen Map

`NavigationManager` uses `StatefulShellRoute.indexedStack` with 4 root branches:
1. **Home** (`homeTabNavigatorKey`) — `HomePage`
2. **Search** (`searchTabNavigatorKey`) — `SearchPage` (or offline redirect to Home)
3. **Library** (`libraryTabNavigatorKey`) — `LibraryPage`
4. **Settings** (`settingsTabNavigatorKey`) — `SettingsPage`

Nested routes (artist, album, playlist, user songs, equalizer, local files, etc.) are pushed within their respective branch navigators.

---

## 3. Appearance & Settings Flow

- Settings are stored in `Hive.box('settings')` and exposed via top-level `ValueNotifier`s (e.g. `useSystemColor`, `usePureBlackColor`, `offlineMode`) or top-level variables (`themeModeSetting`, `primaryColorSetting`).
- `Musify.updateAppState(...)` calls `_MusifyState.changeSettings(...)` to trigger `setState` and rebuild `MaterialApp.router` with `getAppTheme(...)`.
- `DynamicColorBuilder` wraps `MaterialApp.router` in `lib/main.dart`.

---

## 4. Baseline Build & Test Status

- **Flutter / Dart SDK:** `flutter` is not currently in `PATH` in this environment (cannot run `flutter pub get`, `flutter analyze`, `flutter test`, or platform builds until Flutter SDK path is available).
- **Pubspec constraints:** `sdk: '>=3.14.0 <4.0.0'`, `flutter: ^3.50.2`.

---

## 5. Risks & Compatibility Constraints

1. **SDK availability:** Without `flutter` in `PATH`, static analysis, widget tests, and builds cannot be executed locally yet.
2. **Pure Black & Dynamic Color:** `getAppTheme` applies `_withPureBlackSurfaces` when `usePureBlackColor.value` is true in dark mode, and `DynamicColorBuilder` provides system color schemes when `useSystemColor.value` is true. Music Universe must coexist cleanly with these settings.
3. **Responsive Shell:** `BottomNavigationPage` switches between `NavigationBar` and `NavigationRail` at `width >= 600` and hosts `MiniPlayer`.

---

## 6. Proposed Minimal Diff Plan

1. **Phase B/C (Foundation):**
   - Add `InterfaceStyle` enum (`original`, `musicUniverse`) with safe string serialization (`'original'`, `'musicUniverse'`), defaulting to `original`.
   - Add `interfaceStyle` `ValueNotifier<InterfaceStyle>` in `lib/services/settings_manager.dart` backed by `Hive.box('settings')`.
   - Create `lib/theme/music_universe_tokens.dart` (`ThemeExtension` with light/dark palettes).
   - Add Interface Style selector in `lib/screens/settings_page.dart` and hook `getAppTheme` / `Musify.updateAppState`.
   - Add unit/widget tests for default, invalid stored value, persistence, and live switching.
2. **Phase D (Shell & Screens):**
   - Reskin `BottomNavigationPage` shell, `HomePage`, `SearchPage`, `LibraryPage`, `PlaylistPage`, `ArtistPage`, `UserSongsPage`, `MiniPlayer`, `NowPlayingPage`, Queue, Lyrics, and Settings.
3. **Phase E/F (QA & PR):**
   - Verify playback, offline mode, localization, accessibility, and responsive layouts.
