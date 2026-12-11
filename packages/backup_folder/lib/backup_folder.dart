import 'package:flutter/services.dart';

/// A file in the backup folder.
class BackupFolderFile {
  const BackupFolderFile(this.id, this.name, this.modified);
  final String id;
  final String name;
  final DateTime modified;
}

/// Android's Storage Access Framework, for a folder picked once. [folder] is
/// the tree URI [pick] returned.
class BackupFolderAndroid {
  static const _channel = MethodChannel('com.gokadzev.musify/backup_folder');

  /// Opens the system folder picker. Null when the user backs out.
  static Future<({String uri, String name})?> pick() async {
    final folder = await _channel.invokeMapMethod<String, dynamic>('pick');
    return folder == null ? null : _folder(folder);
  }

  /// Null when the folder is gone or its permission was revoked.
  static Future<({String uri, String name})?> describe(String folder) async {
    final info = await _channel.invokeMapMethod<String, dynamic>('describe', {
      'folder': folder,
    });
    return info == null ? null : _folder(info);
  }

  static Future<void> write(String folder, String name, Uint8List bytes) =>
      _channel.invokeMethod('write', {
        'folder': folder,
        'name': name,
        'bytes': bytes,
      });

  static Future<List<BackupFolderFile>> list(String folder) async {
    final files =
        await _channel.invokeListMethod<Map>('list', {'folder': folder}) ?? [];
    return [
      for (final file in files)
        BackupFolderFile(
          file['uri'] as String,
          file['name'] as String? ?? '',
          DateTime.fromMillisecondsSinceEpoch(file['modified'] as int? ?? 0),
        ),
    ];
  }

  static Future<Uint8List> read(String file) async =>
      (await _channel.invokeMethod<Uint8List>('read', {'file': file}))!;

  static Future<void> delete(String file) =>
      _channel.invokeMethod('delete', {'file': file});

  static Future<void> release(String folder) =>
      _channel.invokeMethod('release', {'folder': folder});

  static ({String uri, String name}) _folder(Map<String, dynamic> info) =>
      (uri: info['uri'] as String, name: info['name'] as String? ?? '');
}
