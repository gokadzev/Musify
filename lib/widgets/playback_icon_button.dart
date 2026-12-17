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

import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';

class PlaybackIconButton extends StatelessWidget {
  const PlaybackIconButton({
    super.key,
    required this.iconSize,
    required this.iconColor,
    required this.backgroundColor,
    this.padding,
    this.shape = const CircleBorder(),
  });

  final double iconSize;
  final Color iconColor;
  final Color backgroundColor;
  final EdgeInsets? padding;
  final OutlinedBorder shape;

  @override
  Widget build(BuildContext context) {
    final isMusicUniverse =
        interfaceStyleNotifier.value == InterfaceStyle.musicUniverse;
    final muTokens = isMusicUniverse ? MusicUniverseTokens.of(context) : null;
    final effectiveIconColor = isMusicUniverse ? Colors.white : iconColor;

    return StreamBuilder<PlaybackState>(
      stream: audioHandler.playbackState.distinct((previous, current) {
        // Only rebuild if relevant state changes
        return previous.playing == current.playing &&
            previous.processingState == current.processingState;
      }),
      builder: (context, snapshot) {
        final playbackState = snapshot.data;
        final processingState = playbackState?.processingState;
        final isPlaying = playbackState?.playing ?? false;

        Widget iconWidget;
        VoidCallback? onPressed;
        String? semanticLabel;

        if (processingState == AudioProcessingState.loading ||
            processingState == AudioProcessingState.buffering) {
          iconWidget = SizedBox(
            width: iconSize,
            height: iconSize,
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              valueColor: AlwaysStoppedAnimation<Color>(effectiveIconColor),
            ),
          );
          onPressed = null;
          semanticLabel = context.l10n!.loading;
        } else if (processingState == AudioProcessingState.completed) {
          iconWidget = Icon(
            FluentIcons.arrow_counterclockwise_24_regular,
            color: effectiveIconColor,
            size: iconSize,
          );
          onPressed = () => audioHandler.playAgain();
          semanticLabel = context.l10n!.replay;
        } else {
          iconWidget = Icon(
            isPlaying
                ? FluentIcons.pause_24_regular
                : FluentIcons.play_24_regular,
            color: effectiveIconColor,
            size: iconSize,
          );
          onPressed = isPlaying ? audioHandler.pause : audioHandler.play;
          semanticLabel = isPlaying ? context.l10n!.pause : context.l10n!.play;
        }

        final button = RawMaterialButton(
          elevation: 0,
          onPressed: onPressed,
          fillColor: isMusicUniverse ? Colors.transparent : backgroundColor,
          splashColor: Colors.transparent,
          padding: padding ?? EdgeInsets.all(iconSize * 0.35),
          shape: shape,
          constraints: BoxConstraints.tightFor(
            width: iconSize * 2,
            height: iconSize * 2,
          ),
          materialTapTargetSize: MaterialTapTargetSize.padded,
          child: Semantics(
            label: semanticLabel,
            button: true,
            child: iconWidget,
          ),
        );

        if (!isMusicUniverse) return button;

        return DecoratedBox(
          decoration: ShapeDecoration(
            shape: shape,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                muTokens!.accentGradientStart,
                muTokens.accentGradientEnd,
              ],
            ),
            shadows: [
              BoxShadow(
                color: muTokens.primaryAccent.withValues(alpha: 0.35),
                blurRadius: 16,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: button,
        );
      },
    );
  }
}
