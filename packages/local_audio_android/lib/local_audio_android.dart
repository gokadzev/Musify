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

import 'package:flutter/services.dart';

class PickedAndroidAudio {
  const PickedAndroidAudio({
    required this.uri,
    required this.name,
    this.mimeType,
    this.persisted = true,
  });

  final String uri;
  final String name;
  final String? mimeType;
  final bool persisted;
}

class AndroidAudioMetadata {
  const AndroidAudioMetadata({
    this.title,
    this.artist,
    this.hasArtwork = false,
  });

  final String? title;
  final String? artist;
  final bool hasArtwork;
}

/// Android SAF and MediaMetadataRetriever bridge for in-place local audio.
class LocalAudioAndroid {
  static const MethodChannel channel = MethodChannel('musify/local_audio');

  static Future<List<PickedAndroidAudio>> pickAudioFiles() async {
    final result = await channel.invokeListMethod<Object?>('pickAudioFiles');
    if (result == null) return const [];
    final picked = <PickedAndroidAudio>[];
    for (final entry in result) {
      if (entry is! Map) continue;
      final uri = entry['uri']?.toString() ?? '';
      final name = entry['name']?.toString() ?? '';
      if (uri.isEmpty) continue;
      picked.add(
        PickedAndroidAudio(
          uri: uri,
          name: name,
          mimeType: entry['mimeType']?.toString(),
          persisted: entry['persisted'] == true,
        ),
      );
    }
    return picked;
  }

  /// Reads embedded tags and cover art from [uri], or null if unreadable.
  static Future<AndroidAudioMetadata?> readMetadata(
    String uri, {
    String? coverPath,
  }) async {
    final result = await channel.invokeMapMethod<Object?, Object?>(
      'readMetadata',
      {'uri': uri, 'coverPath': coverPath},
    );
    if (result == null) return null;
    final title = result['title']?.toString().trim();
    final artist = result['artist']?.toString().trim();
    return AndroidAudioMetadata(
      title: title == null || title.isEmpty ? null : title,
      artist: artist == null || artist.isEmpty ? null : artist,
      hasArtwork: result['hasArtwork'] == true,
    );
  }

  static Future<bool> canReadUri(String uri) async {
    final result = await channel.invokeMethod<bool>('canReadUri', {'uri': uri});
    return result ?? false;
  }

  static Future<void> releaseUriPermission(String uri) async {
    await channel.invokeMethod<void>('releaseUriPermission', {'uri': uri});
  }

  /// Returns current persisted SAF grant count and the OS limit (128 or 512).
  static Future<({int used, int limit})?> getPersistedGrantQuota() async {
    final result = await channel.invokeMapMethod<Object?, Object?>(
      'getPersistedGrantQuota',
    );
    if (result == null) return null;
    final used = result['used'];
    final limit = result['limit'];
    if (used is! int || limit is! int || limit <= 0) return null;
    return (used: used, limit: limit);
  }
}
