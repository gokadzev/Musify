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
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/screens/settings_page.dart';
import 'package:musify/services/backup/auto_backup_service.dart';
import 'package:musify/services/backup/backup_archive.dart';
import 'package:musify/services/local_sync_service.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/section_header.dart';

AutoBackupService get _service => AutoBackupService.instance;

String _formatTime(BuildContext context, DateTime time) {
  final local = time.toLocal();
  final material = MaterialLocalizations.of(context);
  return '${material.formatShortDate(local)} '
      '${material.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
}

String _status(BuildContext context, AutoBackupState state) {
  final l10n = context.l10n!;
  if (state.lastError != null) return l10n.autoBackupFailed(state.lastError!);
  final last = state.lastSuccess;
  return last == null
      ? l10n.autoBackupNever
      : l10n.autoBackupLast(_formatTime(context, last));
}

/// The Settings entry, opening [AutoBackupPage].
class AutoBackupSettingsBar extends StatelessWidget {
  const AutoBackupSettingsBar({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AutoBackupState>(
      valueListenable: _service.state,
      builder: (context, state, _) => CustomBar(
        context.l10n!.autoBackup,
        FluentIcons.cloud_archive_24_regular,
        description: state.enabled ? _status(context, state) : null,
        iconColor: state.enabled && state.lastError != null
            ? Theme.of(context).colorScheme.error
            : null,
        onTap: () => context.push('/settings/backup'),
      ),
    );
  }
}

class AutoBackupPage extends StatefulWidget {
  const AutoBackupPage({super.key});

  @override
  State<AutoBackupPage> createState() => _AutoBackupPageState();
}

class _AutoBackupPageState extends State<AutoBackupPage> {
  List<StoredBackup> _backups = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_loadBackups());
  }

  Future<void> _loadBackups() async {
    try {
      final backups = await _service.listBackups();
      if (mounted) setState(() => _backups = backups);
    } catch (e, stackTrace) {
      logger.log('Could not list backups', error: e, stackTrace: stackTrace);
      if (mounted) setState(() => _backups = const []);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.autoBackup)),
      body: SingleChildScrollView(
        padding: commonSingleChildScrollViewPadding,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: ValueListenableBuilder<AutoBackupState>(
              valueListenable: _service.state,
              builder: (context, state, _) => Column(
                children: [
                  ..._buildSchedule(context, state),
                  ..._buildRestore(context),
                  const SizedBox(height: 20),
                  const MiniPlayerBottomSpace(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildSchedule(BuildContext context, AutoBackupState state) {
    final l10n = context.l10n!;
    final hasFolder = state.folder != null;
    return [
      SectionHeader(
        title: l10n.autoBackup,
        icon: FluentIcons.cloud_archive_24_filled,
      ),
      CustomBar(
        l10n.autoBackupEnable,
        FluentIcons.arrow_sync_24_regular,
        description: state.enabled
            ? _status(context, state)
            : l10n.autoBackupOffDescription,
        borderRadius: commonCustomBarRadiusFirst,
        onTap: () => _setEnabled(!state.enabled),
        trailing: Switch(value: state.enabled, onChanged: _setEnabled),
      ),
      CustomBar(
        l10n.autoBackupFolder,
        FluentIcons.folder_24_regular,
        description: state.folderName ?? l10n.autoBackupChooseFolder,
        onTap: _pickFolder,
      ),
      CustomBar(
        l10n.autoBackupFrequency,
        FluentIcons.calendar_24_regular,
        description: state.frequency == BackupFrequency.daily
            ? l10n.autoBackupDaily
            : l10n.autoBackupWeekly,
        onTap: () => _choose<BackupFrequency>(
          l10n.autoBackupFrequency,
          {
            BackupFrequency.daily: l10n.autoBackupDaily,
            BackupFrequency.weekly: l10n.autoBackupWeekly,
          },
          state.frequency,
          _service.setFrequency,
        ),
      ),
      CustomBar(
        l10n.autoBackupKeep,
        FluentIcons.history_24_regular,
        description: l10n.autoBackupKeepCount(state.keep),
        onTap: () => _choose<int>(
          l10n.autoBackupKeep,
          {
            for (final count in backupKeepChoices)
              count: l10n.autoBackupKeepCount(count),
          },
          state.keep,
          _service.setKeep,
        ),
      ),
      CustomBar(
        l10n.autoBackupEncrypt,
        FluentIcons.lock_closed_24_regular,
        description: l10n.autoBackupEncryptDescription,
        onTap: () => _setEncrypted(!state.encrypted),
        trailing: Switch(value: state.encrypted, onChanged: _setEncrypted),
      ),
      CustomBar(
        l10n.autoBackupNow,
        FluentIcons.cloud_arrow_up_24_regular,
        borderRadius: commonCustomBarRadiusLast,
        onTap: !hasFolder || state.running ? null : _backUpNow,
        trailing: state.running
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
      ),
    ];
  }

  List<Widget> _buildRestore(BuildContext context) {
    final l10n = context.l10n!;
    return [
      SectionHeader(
        title: l10n.autoBackupRestoreTitle,
        icon: FluentIcons.cloud_arrow_down_24_filled,
      ),
      for (final (index, backup) in _backups.take(10).indexed)
        CustomBar(
          _formatTime(context, backup.modified),
          FluentIcons.document_24_regular,
          description: backup.name,
          borderRadius: index == 0
              ? commonCustomBarRadiusFirst
              : BorderRadius.zero,
          onTap: () => _restore(() => _service.readBackup(backup)),
        ),
      CustomBar(
        l10n.autoBackupRestoreFromFile,
        FluentIcons.folder_open_24_regular,
        borderRadius: _backups.isEmpty
            ? commonCustomBarRadius
            : commonCustomBarRadiusLast,
        onTap: () => _restore(() async {
          final picked = await FilePicker.pickFiles();
          return picked.isEmpty ? null : picked.first.readAsBytes();
        }),
      ),
    ];
  }

  Future<void> _setEnabled(bool enabled) async {
    if (enabled && _service.state.value.folder == null) {
      if (!await _service.pickFolder()) return;
    }
    await _service.setEnabled(enabled);
    unawaited(_loadBackups());
  }

  Future<void> _pickFolder() async {
    if (await _service.pickFolder()) unawaited(_loadBackups());
  }

  Future<void> _backUpNow() async {
    final error = await _service.backUpNow();
    if (!mounted) return;
    showToast(
      context,
      error == null
          ? '${context.l10n!.backedupSuccess}!'
          : context.l10n!.autoBackupFailed(error),
      icon: error == null ? null : FluentIcons.error_circle_24_regular,
    );
    unawaited(_loadBackups());
  }

  Future<void> _setEncrypted(bool encrypted) async {
    if (!encrypted) return _service.setPassword(null);
    final password = await _askPassword(repeat: true);
    if (password != null) await _service.setPassword(password);
  }

  Future<void> _choose<T>(
    String title,
    Map<T, String> options,
    T current,
    Future<void> Function(T) onChosen,
  ) async {
    final chosen = await showDialog<T>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(title),
        children: [
          RadioGroup<T>(
            groupValue: current,
            onChanged: (value) => Navigator.pop(context, value),
            child: Column(
              children: [
                for (final MapEntry(:key, :value) in options.entries)
                  RadioListTile<T>(value: key, title: Text(value)),
              ],
            ),
          ),
        ],
      ),
    );
    if (chosen != null) await onChosen(chosen);
  }

  Future<String?> _askPassword({bool repeat = false, String? error}) {
    return showDialog<String>(
      context: context,
      builder: (context) => _PasswordDialog(repeat: repeat, error: error),
    );
  }

  Future<Set<BackupCategory>?> _askCategories() {
    final l10n = context.l10n!;
    final labels = {
      BackupCategory.library: l10n.autoBackupLibrary,
      BackupCategory.history: l10n.autoBackupHistory,
      BackupCategory.settings: l10n.autoBackupSettings,
    };
    final chosen = BackupCategory.values.toSet();
    return showDialog<Set<BackupCategory>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(l10n.autoBackupRestoreWhat),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final MapEntry(:key, :value) in labels.entries)
                CheckboxListTile(
                  value: chosen.contains(key),
                  title: Text(value),
                  onChanged: (checked) => setDialogState(
                    () => checked! ? chosen.add(key) : chosen.remove(key),
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: chosen.isEmpty
                  ? null
                  : () => Navigator.pop(context, chosen),
              child: Text(l10n.autoBackupRestore),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _restore(Future<Uint8List?> Function() read) async {
    final l10n = context.l10n!;
    var storageChanged = false;
    try {
      final bytes = await read();
      if (bytes == null || !mounted) return;
      final manifest = readBackupManifest(bytes);
      Map<String, Map<dynamic, dynamic>>? boxes;
      String? error;
      while (boxes == null) {
        String? password;
        if (isEncryptedBackup(manifest)) {
          password = await _askPassword(error: error);
          if (password == null) return;
        }
        try {
          boxes = await decodeBackup(bytes, password: password);
        } on BackupException catch (e) {
          if (e.reason != BackupFailure.wrongPassword || !mounted) rethrow;
          error = l10n.autoBackupWrongPassword;
        }
      }
      if (!mounted) return;
      final categories = await _askCategories();
      if (categories == null || !mounted) return;

      await LocalSyncService.instance.pauseForStorageRestore();
      storageChanged = true;
      await _service.restore(boxes, categories);
      if (mounted) await reloadRestoredStorage(context);
      if (mounted) showToast(context, '${l10n.restoredSuccess}!');
    } on BackupException catch (e) {
      if (!mounted) return;
      showToast(context, switch (e.reason) {
        BackupFailure.newerVersion => l10n.autoBackupNewerVersion,
        BackupFailure.wrongPassword => l10n.autoBackupWrongPassword,
        _ => l10n.autoBackupNotABackup,
      }, icon: FluentIcons.error_circle_24_regular);
    } catch (e, stackTrace) {
      logger.log('Restore failed', error: e, stackTrace: stackTrace);
      if (mounted) {
        showToast(
          context,
          '${l10n.restoreError}: $e',
          icon: FluentIcons.error_circle_24_regular,
        );
      }
    } finally {
      if (storageChanged) {
        await LocalSyncService.instance.resumeAfterStorageRestore();
      }
    }
  }
}

/// Asks for the backup password. The text fields' controllers belong to this
/// widget so they are released only once the dialog has finished closing.
class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.repeat, this.error});

  final bool repeat;
  final String? error;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _first = TextEditingController();
  final _second = TextEditingController();
  var _mismatch = false;

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  void _confirm() {
    if (_first.text.isEmpty) return;
    if (widget.repeat && _first.text != _second.text) {
      setState(() => _mismatch = true);
      return;
    }
    Navigator.pop(context, _first.text);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return AlertDialog(
      title: Text(l10n.autoBackupPassword),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _first,
            obscureText: true,
            autofocus: true,
            decoration: InputDecoration(
              labelText: l10n.autoBackupPassword,
              errorText: widget.error,
            ),
          ),
          if (widget.repeat)
            TextField(
              controller: _second,
              obscureText: true,
              decoration: InputDecoration(
                labelText: l10n.autoBackupPasswordRepeat,
                errorText: _mismatch ? l10n.autoBackupPasswordMismatch : null,
              ),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton(onPressed: _confirm, child: Text(l10n.confirm)),
      ],
    );
  }
}
