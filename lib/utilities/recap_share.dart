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

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// Shares the widget under [key] (a [RepaintBoundary]) as a PNG image.
Future<void> shareRecapImage(
  BuildContext context, {
  required GlobalKey key,
  required String fileName,
}) async {
  if (isDesktopPlatform) return;

  try {
    final boundary =
        key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;

    await WidgetsBinding.instance.endOfFrame;
    final image = await boundary.toImage(pixelRatio: 3);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final bytes = byteData?.buffer.asUint8List();
    if (bytes == null) return;

    final directory = await getTemporaryDirectory();
    final file = File('${directory.path}/$fileName');
    await file.writeAsBytes(bytes);

    final result = await SharePlus.instance.share(
      ShareParams(
        title: context.l10n!.shareTimeMachineText,
        subject: context.l10n!.shareTimeMachineText,
        text: context.l10n!.shareTimeMachineText,
        files: [XFile(file.path, mimeType: 'image/png')],
        fileNameOverrides: [fileName],
      ),
    );

    if (result.status == ShareResultStatus.unavailable && context.mounted) {
      showToast(context, context.l10n!.error);
    }
  } catch (e, stackTrace) {
    logger.log('Error sharing recap image', error: e, stackTrace: stackTrace);
    if (context.mounted) showToast(context, context.l10n!.error);
  }
}
