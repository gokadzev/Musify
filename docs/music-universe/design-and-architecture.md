# Music Universe — Design & Architecture Proposal

## 1. Separation of Concerns

- **`ThemeMode`** (System / Light / Dark) and **`InterfaceStyle`** (`original` / `musicUniverse`) are independent settings.
- `InterfaceStyle` is persisted in the existing `Hive.box('settings')` under key `'interfaceStyle'` as a stable string (`'original'` or `'musicUniverse'`).
- Missing, `null`, or unrecognized values safely parse to `InterfaceStyle.original`.
- Existing installations automatically remain on `InterfaceStyle.original` with zero migration prompts.

## 2. Compatibility with Existing Colour Preferences

- **Original:** Unchanged. `useSystemColor`, `primaryColorSetting`, `themeMode`, and `usePureBlackColor` behave identically to upstream `master`.
- **Music Universe:**
  - Respects `ThemeMode` (System / Light / Dark).
  - Respects `usePureBlackColor` in Dark mode: scaffold and elevated surfaces fall back to pure-black (`#000000` / `#0A0A0A` / `#121212`) while retaining Music Universe typography, radii, and accent tokens.
  - Uses curated `MusicUniverseTokens` (`ThemeExtension`) for light (warm ivory/blush/lavender, deep plum-ink text, violet/magenta accent) and dark (midnight indigo/plum, high-contrast lavender-white text, luminous violet/pink accent).

## 3. Presentation Switching Architecture

- `GoRouter`, `StatefulShellRoute.indexedStack`, branch navigator keys, deep links, offline redirects, and `MusifyAudioHandler` remain single, shared instances.
- Presentation switches via `interfaceStyleNotifier` (`ValueNotifier<InterfaceStyle>`) + `ThemeExtension<MusicUniverseTokens>` in `getAppTheme(...)` and targeted presentation builders inside existing screens/widgets.
