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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/youtube_music_login_page.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/youtube_music/play_threshold_tracker.dart';
import 'package:musify/services/youtube_music/ytm_account_service.dart';
import 'package:musify/services/youtube_music/ytm_history_service.dart';
import 'package:musify/services/youtube_music/ytm_session.dart';
import 'package:musify/utilities/flutter_bottom_sheet.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/bottom_sheet_bar.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/section_header.dart';

/// The "Accounts" block of the settings page. Each connected service gets a
/// row here, opening its own page.
class AccountsSettingsSection extends StatelessWidget {
  const AccountsSettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    if (!YtmAccountService.isSupportedPlatform) {
      return const SizedBox.shrink();
    }
    final l10n = context.l10n!;
    final account = YtmAccountService.instance;

    return Column(
      children: [
        SectionHeader(
          title: l10n.accounts,
          icon: FluentIcons.person_circle_24_filled,
        ),
        ValueListenableBuilder<YtmAccountStatus>(
          valueListenable: account.status,
          builder: (context, status, _) => CustomBar(
            l10n.youtubeMusic,
            FluentIcons.music_note_2_24_regular,
            description: ytmStatusText(l10n, status, account.session.value),
            borderRadius: commonCustomBarRadius,
            onTap: () => context.push('/settings/youtube-music'),
          ),
        ),
      ],
    );
  }
}

String ytmStatusText(
  AppLocalizations l10n,
  YtmAccountStatus status,
  YtmSession? session,
) {
  switch (status) {
    case YtmAccountStatus.signedOut:
      return l10n.ytmNotSignedIn;
    case YtmAccountStatus.expired:
      return l10n.ytmSessionExpired;
    case YtmAccountStatus.signedIn:
      final name =
          session?.accountName ??
          session?.accountEmail ??
          session?.accountHandle ??
          l10n.youtubeMusic;
      return l10n.ytmSignedInAs(name);
  }
}

String _thresholdLabel(AppLocalizations l10n, PlayThreshold threshold) {
  switch (threshold) {
    case PlayThreshold.start:
      return l10n.ytmThresholdStart;
    case PlayThreshold.thirtySeconds:
      return l10n.ytmThresholdThirtySeconds;
    case PlayThreshold.half:
      return l10n.ytmThresholdHalf;
  }
}

class YoutubeMusicAccountPage extends StatelessWidget {
  const YoutubeMusicAccountPage({super.key});

  YtmAccountService get _account => YtmAccountService.instance;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.youtubeMusic)),
      body: SingleChildScrollView(
        padding: commonSingleChildScrollViewPadding,
        child: ValueListenableBuilder<YtmAccountStatus>(
          valueListenable: _account.status,
          builder: (context, status, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (status == YtmAccountStatus.signedOut)
                ..._buildSignedOut(context)
              else
                ..._buildSignedIn(context, status),
              const MiniPlayerBottomSpace(),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildSignedOut(BuildContext context) {
    final l10n = context.l10n!;
    final textTheme = Theme.of(context).textTheme;
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
        child: Text(l10n.ytmSignInExplanation, style: textTheme.bodyLarge),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 20),
        child: Text(
          l10n.ytmSignInWarning,
          style: textTheme.bodyMedium?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      CustomBar(
        l10n.ytmSignIn,
        FluentIcons.person_arrow_right_24_regular,
        borderRadius: commonCustomBarRadius,
        onTap: () => _signIn(context),
      ),
    ];
  }

  List<Widget> _buildSignedIn(BuildContext context, YtmAccountStatus status) {
    final l10n = context.l10n!;
    final session = _account.session.value;
    final history = YtmHistoryService.instance;
    final expired = status == YtmAccountStatus.expired;

    return [
      CustomBar(
        session?.accountName ?? l10n.youtubeMusic,
        FluentIcons.person_24_regular,
        description: expired
            ? l10n.ytmSessionExpired
            : session?.accountEmail ?? session?.accountHandle,
        borderRadius: commonCustomBarRadiusFirst,
        iconColor: expired ? Theme.of(context).colorScheme.error : null,
      ),
      if (expired)
        CustomBar(
          l10n.ytmSignIn,
          FluentIcons.person_arrow_right_24_regular,
          onTap: () => _signIn(context),
        ),
      CustomBar(
        l10n.ytmSignOut,
        FluentIcons.sign_out_24_regular,
        borderRadius: commonCustomBarRadiusLast,
        onTap: () => _confirmSignOut(context),
      ),
      SectionHeader(
        title: l10n.ytmHistory,
        icon: FluentIcons.history_24_filled,
      ),
      ValueListenableBuilder<bool>(
        valueListenable: ytmHistoryEnabled,
        builder: (context, enabled, _) => CustomBar(
          l10n.ytmSendHistory,
          FluentIcons.arrow_upload_24_regular,
          description: l10n.ytmSendHistoryDescription,
          borderRadius: commonCustomBarRadiusFirst,
          trailing: Switch(
            value: enabled,
            onChanged: (value) {
              addOrUpdateData<bool>('settings', 'ytmHistoryEnabled', value);
              ytmHistoryEnabled.value = value;
              if (value) unawaited(history.flush());
            },
          ),
        ),
      ),
      ValueListenableBuilder<String>(
        valueListenable: ytmHistoryThreshold,
        builder: (context, threshold, _) => CustomBar(
          l10n.ytmHistoryThreshold,
          FluentIcons.timer_24_regular,
          description: _thresholdLabel(l10n, PlayThreshold.fromName(threshold)),
          onTap: () => _showThresholdPicker(context),
        ),
      ),
      ValueListenableBuilder<int>(
        valueListenable: history.pendingCount,
        builder: (context, pending, _) => CustomBar(
          pending == 0 ? l10n.ytmAllPlaysSent : l10n.ytmPendingPlays(pending),
          pending == 0
              ? FluentIcons.checkmark_circle_24_regular
              : FluentIcons.clock_24_regular,
          borderRadius: commonCustomBarRadiusLast,
          onTap: pending == 0 ? null : () => unawaited(history.flush()),
        ),
      ),
    ];
  }

  Future<void> _signIn(BuildContext context) async {
    final l10n = context.l10n!;
    final signedIn = await Navigator.of(context, rootNavigator: true)
        .push<bool>(
          MaterialPageRoute(builder: (_) => const YoutubeMusicLoginPage()),
        );
    if (!context.mounted || signedIn == null) return;
    showToast(context, signedIn ? l10n.ytmSignedIn : l10n.ytmSignInFailed);
  }

  void _confirmSignOut(BuildContext context) {
    final l10n = context.l10n!;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => ConfirmationDialog(
        confirmationMessage: l10n.ytmSignOutConfirm,
        submitMessage: l10n.ytmSignOut,
        isDangerous: true,
        onCancel: () => Navigator.pop(dialogContext),
        onSubmit: () async {
          Navigator.pop(dialogContext);
          await _account.signOut();
        },
      ),
    );
  }

  void _showThresholdPicker(BuildContext context) {
    final l10n = context.l10n!;
    showCustomBottomSheet(
      context,
      ListView(
        shrinkWrap: true,
        physics: const BouncingScrollPhysics(),
        padding: commonListViewBottomPadding,
        children: [
          for (final threshold in PlayThreshold.values)
            BottomSheetBar(_thresholdLabel(l10n, threshold), () {
              addOrUpdateData<String>(
                'settings',
                'ytmHistoryThreshold',
                threshold.name,
              );
              ytmHistoryThreshold.value = threshold.name;
              closeCurrentBottomSheet();
            }, ytmHistoryThreshold.value == threshold.name),
        ],
      ),
    );
  }
}
