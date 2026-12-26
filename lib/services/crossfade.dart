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

import 'dart:math' as math;

/// Plain helpers for music blending (crossfade). No Flutter, no plugins: the
/// unit tests in `test/crossfade_test.dart` exercise them directly.

/// Shortest blend the user can pick, in seconds.
const int crossfadeMinSeconds = 1;

/// Longest blend the user can pick, in seconds.
const int crossfadeMaxSeconds = 12;

/// Default blend length, in seconds.
const int crossfadeDefaultSeconds = 6;

/// Blend is on by default.
const bool crossfadeEnabledDefault = true;

/// Blending on a skip is off by default, so a skip stays instant.
const bool crossfadeOnSkipDefault = false;

/// Keeps a blend length inside [crossfadeMinSeconds]..[crossfadeMaxSeconds].
int clampCrossfadeSeconds(int seconds) {
  if (seconds < crossfadeMinSeconds) return crossfadeMinSeconds;
  if (seconds > crossfadeMaxSeconds) return crossfadeMaxSeconds;
  return seconds;
}

/// Reads a saved blend length. Wrong types and broken values fall back to
/// [fallback], then the result is clamped to the allowed range.
int parseCrossfadeSeconds(
  Object? raw, {
  int fallback = crossfadeDefaultSeconds,
}) {
  if (raw is int) return clampCrossfadeSeconds(raw);
  if (raw is num) return clampCrossfadeSeconds(raw.round());
  if (raw is String) {
    final parsed = int.tryParse(raw.trim());
    if (parsed != null) return clampCrossfadeSeconds(parsed);
  }
  return clampCrossfadeSeconds(fallback);
}

/// Reads a saved on/off switch. Only a real bool is accepted.
bool parseCrossfadeSwitch(Object? raw, {required bool fallback}) =>
    raw is bool ? raw : fallback;

/// Blend length as a [Duration], clamped to the allowed range.
Duration crossfadeDurationFor(int seconds) =>
    Duration(seconds: clampCrossfadeSeconds(seconds));

String? _normalisedTag(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim().toLowerCase();
  return text.isEmpty ? null : text;
}

/// Key added to queued songs that come from an album page.
///
/// YouTube and YouTube Music song maps have no album field, so queue entries
/// remember the album they were started from instead.
const String gaplessGroupKey = 'gaplessGroup';

/// Album identity for songs queued from [playlist], or null for anything that
/// is not an album (playlists, artists, search results).
String? albumGaplessGroup(Map? playlist) {
  if (playlist == null) return null;
  if (playlist['isAlbum'] != true &&
      playlist['source']?.toString() != 'youtube-album') {
    return null;
  }
  final id = _normalisedTag(playlist['ytid']);
  if (id != null) return 'album:$id';
  final title = _normalisedTag(playlist['title']);
  if (title == null) return null;
  final artist = _normalisedTag(playlist['artist']) ?? '';
  return 'album:$artist:$title';
}

/// True when both songs are consecutive tracks of one album, so the album
/// should stay gapless: no fade, the player hands over without a gap.
///
/// Songs queued from an album page carry [gaplessGroupKey]. Songs from other
/// sources still match on the same album and artist when both are present.
bool isGaplessPair({required Map? fromSong, required Map? toSong}) {
  if (fromSong == null || toSong == null) return false;
  final fromGroup = _normalisedTag(fromSong[gaplessGroupKey]);
  final toGroup = _normalisedTag(toSong[gaplessGroupKey]);
  if (fromGroup != null || toGroup != null) {
    return fromGroup != null && toGroup != null && fromGroup == toGroup;
  }
  final fromAlbum = _normalisedTag(fromSong['album']);
  final toAlbum = _normalisedTag(toSong['album']);
  final fromArtist = _normalisedTag(fromSong['artist']);
  final toArtist = _normalisedTag(toSong['artist']);
  if (fromAlbum == null || toAlbum == null) return false;
  if (fromArtist == null || toArtist == null) return false;
  return fromAlbum == toAlbum && fromArtist == toArtist;
}

/// Whether two songs may overlap in a fade. Live streams never fade, the same
/// song never fades into itself, and a same-album, same-artist pair stays
/// gapless.
bool canBlendPair({required Map? fromSong, required Map? toSong}) {
  if (fromSong == null || toSong == null) return false;
  if (fromSong['isLive'] == true || toSong['isLive'] == true) return false;
  if (isGaplessPair(fromSong: fromSong, toSong: toSong)) return false;
  final fromId = (fromSong['ytid'] ?? fromSong['id'])?.toString();
  final toId = (toSong['ytid'] ?? toSong['id'])?.toString();
  if (fromId != null &&
      fromId.isNotEmpty &&
      toId != null &&
      toId.isNotEmpty &&
      fromId == toId) {
    return false;
  }
  return true;
}

/// Longest fade allowed for a track: at most half the track, so a very short
/// track still gets a fade that leaves its first half untouched.
Duration effectiveFadeLength(Duration? trackDuration, Duration requested) {
  if (requested <= Duration.zero) return Duration.zero;
  if (trackDuration == null || trackDuration <= Duration.zero) return requested;
  final half = trackDuration ~/ 2;
  return requested < half ? requested : half;
}

/// Where an automatic end-of-track fade must start, or null when the track
/// length is not known yet.
Duration? fadeStartPosition(Duration? trackDuration, Duration requested) {
  if (trackDuration == null || trackDuration <= Duration.zero) return null;
  final length = effectiveFadeLength(trackDuration, requested);
  final start = trackDuration - length;
  return start < Duration.zero ? Duration.zero : start;
}

/// How long the fade really lasts from [position]: never longer than the
/// requested length, the rest of the current track, or half of it.
Duration crossfadeLengthForPosition({
  required Duration? position,
  required Duration? trackDuration,
  required Duration requested,
}) {
  if (requested <= Duration.zero) return Duration.zero;
  final allowed = effectiveFadeLength(trackDuration, requested);
  if (position == null ||
      trackDuration == null ||
      trackDuration <= Duration.zero) {
    return allowed;
  }
  final remaining = trackDuration - position;
  if (remaining <= Duration.zero) return Duration.zero;
  return remaining < allowed ? remaining : allowed;
}

/// True when the end of the current song is inside the fade window.
bool shouldStartEndFade({
  required bool blendingEnabled,
  required Map? currentSong,
  required Map? nextSong,
  required Duration? trackDuration,
  required Duration? position,
  required int fadeSeconds,
}) {
  if (!blendingEnabled) return false;
  if (!canBlendPair(fromSong: currentSong, toSong: nextSong)) return false;
  if (trackDuration == null || trackDuration <= Duration.zero) return false;
  if (position == null) return false;
  final start = fadeStartPosition(
    trackDuration,
    crossfadeDurationFor(fadeSeconds),
  );
  if (start == null) return false;
  return position >= start;
}

/// True when a manual skip (next, previous, or a tap on a queue item) should
/// blend instead of cutting.
bool shouldSkipWithFade({
  required bool blendingEnabled,
  required bool skipBlendingEnabled,
  required Map? currentSong,
  required Map? nextSong,
}) =>
    blendingEnabled &&
    skipBlendingEnabled &&
    canBlendPair(fromSong: currentSong, toSong: nextSong);

/// Progress of the fade from 0 (start) to 1 (end).
double fadeProgress(Duration elapsed, Duration length) {
  if (length <= Duration.zero) return 1;
  final value = elapsed.inMicroseconds / length.inMicroseconds;
  if (value <= 0) return 0;
  if (value >= 1) return 1;
  return value;
}

/// Volume of the song that is leaving: 1 down to 0.
double fadeOutVolume(double progress) {
  final p = progress.clamp(0.0, 1.0);
  if (p <= 0) return 1;
  if (p >= 1) return 0;
  return math.cos(p * math.pi / 2);
}

/// Volume of the song that is starting: 0 up to 1. Equal power with
/// [fadeOutVolume], so the total loudness stays steady through the fade.
double fadeInVolume(double progress) {
  final p = progress.clamp(0.0, 1.0);
  if (p <= 0) return 0;
  if (p >= 1) return 1;
  return math.sin(p * math.pi / 2);
}
