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

import 'package:material_ui/material_ui.dart';
import 'package:musify/main.dart';
import 'package:musify/models/position_data.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';
import 'package:musify/utilities/formatter.dart';

PositionData _positionData = PositionData(
  Duration.zero,
  Duration.zero,
  Duration.zero,
);

class PositionSlider extends StatefulWidget {
  const PositionSlider({super.key});

  @override
  State<PositionSlider> createState() => _PositionSliderState();
}

class _PositionSliderState extends State<PositionSlider> {
  bool _isDragging = false;
  double _dragValue = 0;
  Object? _currentMediaId;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<PositionData>(
      stream: audioHandler.positionDataStream,
      initialData: audioHandler.currentPositionData,
      builder: (context, snapshot) {
        final mediaId = audioHandler.mediaItem.valueOrNull?.id;
        if (mediaId != _currentMediaId) {
          _currentMediaId = mediaId;
          _positionData = PositionData(
            Duration.zero,
            Duration.zero,
            Duration.zero,
          );
        }

        if (snapshot.data != null) {
          _positionData = snapshot.data!;
        }

        final maxDuration = _positionData.duration.inSeconds > 0
            ? _positionData.duration.inSeconds.toDouble()
            : 1.0;

        final currentValue = _isDragging
            ? _dragValue
            : _positionData.position.inSeconds.toDouble();
        final isThemed = interfaceStyleNotifier.value.isThemed;
        final tokens = isThemed ? MusicUniverseTokens.of(context) : null;
        final progress = maxDuration > 0
            ? (currentValue / maxDuration).clamp(0.0, 1.0)
            : 0.0;

        return Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (isThemed)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 22),
                child: SizedBox(
                  height: 30,
                  width: double.infinity,
                  child: CustomPaint(
                    painter: _WaveformProgressPainter(
                      progress: progress,
                      activeColor: tokens!.primaryAccent,
                      inactiveColor: tokens.divider,
                    ),
                  ),
                ),
              ),
            Slider(
              value: currentValue.clamp(0.0, maxDuration),
              onChanged: (value) {
                setState(() {
                  _isDragging = true;
                  _dragValue = value;
                });
              },
              onChangeEnd: (value) {
                audioHandler.seek(Duration(seconds: value.toInt()));
                setState(() {
                  _isDragging = false;
                });
              },
              max: maxDuration,
              semanticFormatterCallback: (value) =>
                  formatDuration(value.toInt()),
            ),
            _buildPositionRow(context, _positionData),
          ],
        );
      },
    );
  }

  static const _textStyle = TextStyle(fontSize: 15);

  Widget _buildPositionRow(BuildContext context, PositionData positionData) {
    final positionText = formatDuration(
      _isDragging ? _dragValue.toInt() : positionData.position.inSeconds,
    );
    final durationText = formatDuration(positionData.duration.inSeconds);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 22),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(positionText, style: _textStyle),
          Text(durationText, style: _textStyle),
        ],
      ),
    );
  }
}

class _WaveformProgressPainter extends CustomPainter {
  const _WaveformProgressPainter({
    required this.progress,
    required this.activeColor,
    required this.inactiveColor,
  });

  final double progress;
  final Color activeColor;
  final Color inactiveColor;

  @override
  void paint(Canvas canvas, Size size) {
    const barCount = 44;
    final step = size.width / barCount;
    final barWidth = (step * 0.52).clamp(2.0, 4.0);
    final midY = size.height / 2;

    final paint = Paint()
      ..strokeWidth = barWidth
      ..strokeCap = StrokeCap.round;

    for (var i = 0; i < barCount; i++) {
      final t = i / (barCount - 1);
      final envelope = math.sin(t * math.pi);
      final harmonic = (0.45 + 0.55 * math.sin(i * 1.15).abs());
      final halfHeight = (3.0 + envelope * harmonic * (size.height * 0.42))
          .clamp(2.5, size.height * 0.48);

      final isPlayed = t <= progress;
      paint.color = isPlayed
          ? activeColor
          : inactiveColor.withValues(alpha: 0.55);

      final x = i * step + step / 2;
      canvas.drawLine(
        Offset(x, midY - halfHeight),
        Offset(x, midY + halfHeight),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_WaveformProgressPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.activeColor != activeColor ||
      oldDelegate.inactiveColor != inactiveColor;
}
