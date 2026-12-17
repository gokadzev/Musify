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
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/models/position_data.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/lyrics/lyrics_models.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';
import 'package:musify/utilities/async_loader.dart';
import 'package:musify/widgets/flip_card.dart';
import 'package:musify/widgets/now_playing/synced_lyrics_view.dart';
import 'package:musify/widgets/song_artwork.dart';

class NowPlayingArtwork extends StatelessWidget {
  const NowPlayingArtwork({
    super.key,
    required this.size,
    required this.metadata,
    required this.lyricsController,
  });
  final Size size;
  final MediaItem metadata;
  final FlipCardController lyricsController;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final screenWidth = size.width;
    final screenHeight = size.height;
    final isLandscape = screenWidth > screenHeight;
    final isDesktop = screenWidth > 800;
    final imageSize = isDesktop
        ? screenHeight * 0.38
        : isLandscape
        ? screenHeight * 0.45
        : screenWidth < 360
        ? screenWidth * 0.75
        : screenWidth < 600
        ? screenWidth * 0.80
        : screenWidth * 0.65;

    const borderRadius = 24.0;
    final isMusicUniverse = interfaceStyleNotifier.value.isThemed;
    final isGoldenHour =
        interfaceStyleNotifier.value == InterfaceStyle.goldenHour;
    final muTokens = isMusicUniverse ? MusicUniverseTokens.of(context) : null;

    return FlipCard(
      rotateSide: RotateSide.right,
      onTapFlipping:
          !offlineMode.value &&
          !(metadata.extras?['isLive'] ?? false) &&
          !isLocalSongId(metadata.extras?['ytid']),
      controller: lyricsController,
      frontWidget: isGoldenHour
          ? _GoldenHourVinylDisc(
              size: imageSize,
              metadata: metadata,
              tokens: muTokens!,
              fallbackIconSize: size.width / 8,
            )
          : (isMusicUniverse
                ? _RadialAudioArtwork(
                    size: imageSize,
                    metadata: metadata,
                    tokens: muTokens!,
                    fallbackIconSize: size.width / 8,
                  )
                : DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(borderRadius),
                boxShadow: [
                  BoxShadow(
                    color: colorScheme.shadow.withValues(alpha: 0.15),
                    blurRadius: 24,
                    offset: const Offset(0, 8),
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: Stack(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(borderRadius),
                    child: SongArtworkWidget(
                      metadata: metadata,
                      size: imageSize,
                      errorWidgetIconSize: size.width / 8,
                      borderRadius: borderRadius,
                    ),
                  ),
                  Positioned(
                    right: 10,
                    bottom: 10,
                    child: _AudioQualityBadge(metadata: metadata),
                  ),
                ],
              ),
            )),
      backWidget: Container(
        width: imageSize,
        height: imageSize,
        decoration: BoxDecoration(
          color: colorScheme.secondaryContainer,
          borderRadius: BorderRadius.circular(borderRadius),
          boxShadow: [
            BoxShadow(
              color: colorScheme.shadow.withValues(alpha: 0.15),
              blurRadius: 24,
              offset: const Offset(0, 8),
              spreadRadius: 2,
            ),
          ],
        ),
        child: _LyricsView(metadata: metadata),
      ),
    );
  }
}

/// Fetches and caches lyrics lazily per song.
class _LyricsView extends StatefulWidget {
  const _LyricsView({required this.metadata});
  final MediaItem metadata;

  @override
  State<_LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<_LyricsView> {
  String? _resolvedKey;
  late Future<Lyrics?> _lyricsFuture;

  @override
  void initState() {
    super.initState();
    _resolveIfNeeded();
  }

  @override
  void didUpdateWidget(_LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _resolveIfNeeded();
  }

  void _resolveIfNeeded() {
    if (isLocalSongId(widget.metadata.extras?['ytid'])) {
      _resolvedKey = null;
      _lyricsFuture = Future.value();
      return;
    }
    final key = '${widget.metadata.artist} - ${widget.metadata.title}';
    if (key == _resolvedKey) return;
    _resolvedKey = key;
    _lyricsFuture = getSongLyricsResult(
      widget.metadata.artist,
      widget.metadata.title,
      duration: widget.metadata.duration,
      album: widget.metadata.album,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    Widget unavailable() => Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            FluentIcons.text_quote_24_regular,
            size: 48,
            color: colorScheme.onSecondaryContainer.withValues(alpha: 0.5),
          ),
          const SizedBox(height: 16),
          Text(
            context.l10n!.lyricsNotAvailable,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w500,
              color: colorScheme.onSecondaryContainer,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );

    return AsyncLoader<Lyrics?>(
      future: _lyricsFuture,
      emptyWidget: unavailable(),
      errorBuilder: (ctx, error, stack) => unavailable(),
      builder: (context, lyrics) {
        if (lyrics == null || lyrics.isEmpty) return unavailable();

        // Re-evaluated when the setting changes, so toggling it takes effect
        // without reloading the lyrics.
        return ValueListenableBuilder<bool>(
          valueListenable: syncedLyricsEnabled,
          builder: (context, syncedEnabled, _) {
            if (lyrics.isSynced && syncedEnabled) {
              return SyncedLyricsView(lyrics: lyrics);
            }

            return SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              physics: const BouncingScrollPhysics(),
              child: Text(
                formatPlainLyrics(lyrics),
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w500,
                  color: colorScheme.onSecondaryContainer,
                  height: 1.6,
                ),
                textAlign: TextAlign.center,
              ),
            );
          },
        );
      },
    );
  }
}

typedef _AudioQualityInfo = ({int bitrateKbps, String codec});

String _normalizeCodec(String codec) => switch (codec) {
  final c when c.startsWith('opus') => 'Opus',
  final c when c.startsWith('mp4a') => 'AAC',
  final c => c,
};

/// Resolves a song's stored or playback audio quality, or null if unavailable.
Future<_AudioQualityInfo?> _resolveAudioQuality(String ytid) async {
  if (isLocalSongId(ytid)) return null;
  final offlineSong = getOfflineSongByYtid(ytid);
  final offlineBitrate = offlineSong['audioBitrateKbps'] as int?;
  final offlineCodec = offlineSong['audioCodec'] as String?;
  if (offlineBitrate != null && offlineCodec != null) {
    return (bitrateKbps: offlineBitrate, codec: _normalizeCodec(offlineCodec));
  }
  if (offlineSong.isNotEmpty || offlineMode.value) return null;

  // Free for a song that is playing: the stream it picked is already resolved
  // and cached, so this reads it back instead of asking YouTube again.
  final stream = await fetchBestAudioStream(ytid);
  if (stream == null) return null;

  return (
    bitrateKbps: stream.bitrate.kiloBitsPerSecond.round(),
    codec: _normalizeCodec(stream.audioCodec),
  );
}

/// Shows the current song's resolved audio bitrate and codec.
class _AudioQualityBadge extends StatefulWidget {
  const _AudioQualityBadge({required this.metadata});
  final MediaItem metadata;

  @override
  State<_AudioQualityBadge> createState() => _AudioQualityBadgeState();
}

class _AudioQualityBadgeState extends State<_AudioQualityBadge> {
  String? _resolvedYtid;
  Future<_AudioQualityInfo?>? _infoFuture;

  @override
  void initState() {
    super.initState();
    _resolveIfNeeded();
  }

  @override
  void didUpdateWidget(_AudioQualityBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    _resolveIfNeeded();
  }

  void _resolveIfNeeded() {
    final ytid = widget.metadata.extras?['ytid']?.toString();
    if (ytid == _resolvedYtid) return;
    _resolvedYtid = ytid;

    final shouldResolve =
        showAudioQualityBadge.value && ytid != null && ytid.isNotEmpty;
    _infoFuture = shouldResolve ? _resolveAudioQuality(ytid) : null;
  }

  @override
  Widget build(BuildContext context) {
    final infoFuture = _infoFuture;
    if (infoFuture == null) return const SizedBox.shrink();

    return FutureBuilder<_AudioQualityInfo?>(
      future: infoFuture,
      builder: (context, snapshot) {
        final info = snapshot.data;
        if (info == null) return const SizedBox.shrink();

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            '${info.bitrateKbps} kbps • ${info.codec}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        );
      },
    );
  }
}

class _RadialAudioArtwork extends StatefulWidget {
  const _RadialAudioArtwork({
    required this.size,
    required this.metadata,
    required this.tokens,
    required this.fallbackIconSize,
  });

  final double size;
  final MediaItem metadata;
  final MusicUniverseTokens tokens;
  final double fallbackIconSize;

  @override
  State<_RadialAudioArtwork> createState() => _RadialAudioArtworkState();
}

class _RadialAudioArtworkState extends State<_RadialAudioArtwork>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2000),
  );

  StreamSubscription<bool>? _playingSub;
  bool _isPlaying = false;

  @override
  void initState() {
    super.initState();
    _isPlaying = audioHandler.playbackState.value.playing;
    _syncAnimation();
    _playingSub = audioHandler.playbackState
        .map((s) => s.playing)
        .distinct()
        .listen((playing) {
          if (!mounted) return;
          _isPlaying = playing;
          _syncAnimation();
        });
  }

  void _syncAnimation() {
    final reduceMotion =
        WidgetsBinding.instance.platformDispatcher.accessibilityFeatures
            .disableAnimations;
    if (_isPlaying && !reduceMotion) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    unawaited(_playingSub?.cancel());
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final innerSize = widget.size - 32;
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              return CustomPaint(
                size: Size.square(widget.size),
                painter: _RadialBarsPainter(
                  phase: _controller.value * math.pi * 2,
                  isPlaying: _isPlaying,
                  startColor: widget.tokens.accentGradientStart,
                  endColor: widget.tokens.accentGradientEnd,
                ),
              );
            },
          ),
          Container(
            width: innerSize,
            height: innerSize,
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  widget.tokens.accentGradientStart,
                  widget.tokens.accentGradientEnd,
                ],
              ),
              boxShadow: [
                BoxShadow(
                  color: widget.tokens.primaryAccent.withValues(alpha: 0.35),
                  blurRadius: 30,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: Color(0xFF141122),
              ),
              child: ClipOval(
                child: SongArtworkWidget(
                  metadata: widget.metadata,
                  size: innerSize - 22,
                  errorWidgetIconSize: widget.fallbackIconSize,
                  borderRadius: innerSize,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RadialBarsPainter extends CustomPainter {
  const _RadialBarsPainter({
    required this.phase,
    required this.isPlaying,
    required this.startColor,
    required this.endColor,
  });

  final double phase;
  final bool isPlaying;
  final Color startColor;
  final Color endColor;

  @override
  void paint(Canvas canvas, Size size) {
    const barCount = 52;
    final center = Offset(size.width / 2, size.height / 2);
    final baseRadius = (size.width - 30) / 2;

    final paint = Paint()
      ..strokeWidth = 2.8
      ..strokeCap = StrokeCap.round;

    for (var i = 0; i < barCount; i++) {
      final t = i / barCount;
      final angle = t * math.pi * 2 - math.pi / 2;

      final wave = isPlaying
          ? (0.45 +
                0.35 * math.sin(phase * 2 + i * 0.45) +
                0.20 * math.cos(phase * 3 - i * 0.7))
          : 0.25;
      final barLen = 4.0 + wave.clamp(0.1, 1.0) * 12.0;

      final colorT = (math.sin(t * math.pi * 2 + phase) + 1) / 2;
      paint.color = Color.lerp(startColor, endColor, colorT)!
          .withValues(alpha: isPlaying ? 0.9 : 0.45);

      final cosA = math.cos(angle);
      final sinA = math.sin(angle);
      final p1 = Offset(
        center.dx + cosA * baseRadius,
        center.dy + sinA * baseRadius,
      );
      final p2 = Offset(
        center.dx + cosA * (baseRadius + barLen),
        center.dy + sinA * (baseRadius + barLen),
      );
      canvas.drawLine(p1, p2, paint);
    }
  }

  @override
  bool shouldRepaint(_RadialBarsPainter oldDelegate) =>
      oldDelegate.phase != phase ||
      oldDelegate.isPlaying != isPlaying ||
      oldDelegate.startColor != startColor ||
      oldDelegate.endColor != endColor;
}

class _GoldenHourVinylDisc extends StatelessWidget {
  const _GoldenHourVinylDisc({
    required this.size,
    required this.metadata,
    required this.tokens,
    required this.fallbackIconSize,
  });

  final double size;
  final MediaItem metadata;
  final MusicUniverseTokens tokens;
  final double fallbackIconSize;

  @override
  Widget build(BuildContext context) {
    final innerSize = size - 24;
    return SizedBox(
      width: size,
      height: size,
      child: StreamBuilder<PositionData>(
        stream: audioHandler.positionDataStream,
        initialData: audioHandler.currentPositionData,
        builder: (context, snapshot) {
          final pos = snapshot.data ?? audioHandler.currentPositionData;
          final totalSec = pos.duration.inMilliseconds;
          final progress = totalSec > 0
              ? (pos.position.inMilliseconds / totalSec).clamp(0.0, 1.0)
              : 0.0;

          return Stack(
            alignment: Alignment.center,
            children: [
              CustomPaint(
                size: Size.square(size),
                painter: _CircularProgressRingPainter(
                  progress: progress,
                  trackColor: tokens.cardBorder,
                  startColor: tokens.accentGradientStart,
                  endColor: tokens.accentGradientEnd,
                  dotColor: tokens.textPrimary,
                ),
              ),
              Container(
                width: innerSize,
                height: innerSize,
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFF102024),
                  boxShadow: [
                    BoxShadow(
                      color: tokens.primaryAccent.withValues(alpha: 0.25),
                      blurRadius: 28,
                      spreadRadius: 1,
                    ),
                  ],
                ),
                child: ClipOval(
                  child: SongArtworkWidget(
                    metadata: metadata,
                    size: innerSize - 12,
                    errorWidgetIconSize: fallbackIconSize,
                    borderRadius: innerSize,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _CircularProgressRingPainter extends CustomPainter {
  const _CircularProgressRingPainter({
    required this.progress,
    required this.trackColor,
    required this.startColor,
    required this.endColor,
    required this.dotColor,
  });

  final double progress;
  final Color trackColor;
  final Color startColor;
  final Color endColor;
  final Color dotColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.width - 10) / 2;
    const startAngle = -math.pi / 2;

    final trackPaint = Paint()
      ..color = trackColor.withValues(alpha: 0.65)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0;
    canvas.drawCircle(center, radius, trackPaint);

    final sweep = (progress.clamp(0.0, 1.0)) * math.pi * 2;
    if (sweep > 0.01) {
      final rect = Rect.fromCircle(center: center, radius: radius);
      final arcPaint = Paint()
        ..shader = SweepGradient(
          startAngle: startAngle,
          endAngle: startAngle + math.pi * 2,
          colors: [startColor, endColor, startColor],
        ).createShader(rect)
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 4.0;
      canvas.drawArc(rect, startAngle, sweep, false, arcPaint);

      final tipAngle = startAngle + sweep;
      final tip = Offset(
        center.dx + math.cos(tipAngle) * radius,
        center.dy + math.sin(tipAngle) * radius,
      );
      canvas.drawCircle(
        tip,
        6.5,
        Paint()..color = startColor.withValues(alpha: 0.45),
      );
      canvas.drawCircle(tip, 4.0, Paint()..color = dotColor);
    }
  }

  @override
  bool shouldRepaint(_CircularProgressRingPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.startColor != startColor ||
      oldDelegate.endColor != endColor;
}
