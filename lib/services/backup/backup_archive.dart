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

import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cryptography/cryptography.dart';
// Hive exposes no public frame codec; the same reader already validates the
// manual .hive backups in data_manager.dart.
// ignore: implementation_imports
import 'package:hive_ce/src/binary/binary_reader_impl.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/binary/binary_writer_impl.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/binary/frame.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';

/// One file per backup: a zip holding `manifest.json` and one `.hive` file per
/// box, the same bytes the manual backup writes, so an unencrypted backup can
/// still be unzipped and restored by hand. When encrypted, the boxes are
/// zipped again into `payload.bin`, sealed with AES-256-GCM under a key
/// derived from the password with Argon2id; the manifest stays readable.
const backupFileExtension = 'musifybackup';
const backupFormat = 'musify-backup';
const backupSchemaVersion = 1;
const _manifestName = 'manifest.json';
const _payloadName = 'payload.bin';

class BackupException implements Exception {
  const BackupException(this.reason);
  final BackupFailure reason;
  @override
  String toString() => 'BackupException($reason)';
}

enum BackupFailure { notABackup, newerVersion, needsPassword, wrongPassword }

/// A password-derived key. Only the salt and the key are kept on the device,
/// never the password itself.
class BackupKey {
  const BackupKey(this.salt, this.key);

  factory BackupKey.fromJson(Map json) => BackupKey(
    base64Decode(json['salt'] as String),
    base64Decode(json['key'] as String),
  );

  final List<int> salt;
  final List<int> key;

  Map<String, String> toJson() => {
    'salt': base64Encode(salt),
    'key': base64Encode(key),
  };

  static Future<BackupKey> derive(String password, [List<int>? salt]) {
    final random = Random.secure();
    final useSalt = salt ?? List.generate(16, (_) => random.nextInt(256));
    // Argon2 in pure Dart takes a moment: keep it off the UI isolate.
    return Isolate.run(() async {
      final key = await _kdf.deriveKeyFromPassword(
        password: password,
        nonce: useSalt,
      );
      return BackupKey(useSalt, await key.extractBytes());
    });
  }
}

final _kdf = Argon2id(
  memory: 19 * 1024,
  iterations: 2,
  parallelism: 1,
  hashLength: 32,
);
final _cipher = AesGcm.with256bits();

/// Builds a backup file from in-memory box contents.
Future<Uint8List> encodeBackup(
  Map<String, Map<dynamic, dynamic>> boxes, {
  required String appVersion,
  BackupKey? key,
  DateTime? createdAt,
}) async {
  final manifest = <String, dynamic>{
    'format': backupFormat,
    'schemaVersion': backupSchemaVersion,
    'appVersion': appVersion,
    'createdAt': (createdAt ?? DateTime.now()).toUtc().toIso8601String(),
    'boxes': boxes.keys.toList(),
  };
  final files = await Isolate.run(
    () => {
      for (final MapEntry(:key, :value) in boxes.entries)
        '$key.hive': encodeHiveBox(value),
    },
  );
  Archive zip(Map<String, List<int>> files) {
    final archive = Archive();
    files.forEach(
      (name, bytes) => archive.addFile(ArchiveFile.bytes(name, bytes)),
    );
    return archive;
  }

  final Map<String, List<int>> contents;
  if (key == null) {
    contents = files;
  } else {
    manifest['encryption'] = {
      'cipher': 'aes-256-gcm',
      'kdf': 'argon2id',
      'memory': _kdf.memory,
      'iterations': _kdf.iterations,
      'parallelism': _kdf.parallelism,
      'salt': base64Encode(key.salt),
    };
    final sealed = await _cipher.encrypt(
      ZipEncoder().encodeBytes(zip(files)),
      secretKey: SecretKey(key.key),
      aad: utf8.encode(backupFormat),
    );
    contents = {_payloadName: sealed.concatenation()};
  }
  return ZipEncoder().encodeBytes(
    zip({...contents, _manifestName: utf8.encode(jsonEncode(manifest))}),
  );
}

/// The manifest, readable without the password.
Map<String, dynamic> readBackupManifest(Uint8List bytes) {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    throw const BackupException(BackupFailure.notABackup);
  }
  final file = archive.findFile(_manifestName);
  if (file == null) throw const BackupException(BackupFailure.notABackup);
  final manifest = jsonDecode(utf8.decode(file.content));
  if (manifest is! Map<String, dynamic> || manifest['format'] != backupFormat) {
    throw const BackupException(BackupFailure.notABackup);
  }
  final version = manifest['schemaVersion'];
  if (version is! int || version > backupSchemaVersion) {
    throw const BackupException(BackupFailure.newerVersion);
  }
  return manifest;
}

bool isEncryptedBackup(Map<String, dynamic> manifest) =>
    manifest['encryption'] is Map;

/// Reads the boxes of a backup. Encrypted backups need [password].
Future<Map<String, Map<dynamic, dynamic>>> decodeBackup(
  Uint8List bytes, {
  String? password,
}) async {
  final manifest = readBackupManifest(bytes);
  var archive = ZipDecoder().decodeBytes(bytes);
  final encryption = manifest['encryption'];
  if (encryption is Map) {
    if (password == null) {
      throw const BackupException(BackupFailure.needsPassword);
    }
    final key = await BackupKey.derive(
      password,
      base64Decode(encryption['salt'] as String),
    );
    final payload = archive.findFile(_payloadName);
    if (payload == null) throw const BackupException(BackupFailure.notABackup);
    final List<int> clear;
    try {
      clear = await _cipher.decrypt(
        SecretBox.fromConcatenation(
          payload.content,
          nonceLength: _cipher.nonceLength,
          macLength: _cipher.macAlgorithm.macLength,
        ),
        secretKey: SecretKey(key.key),
        aad: utf8.encode(backupFormat),
      );
    } on SecretBoxAuthenticationError {
      throw const BackupException(BackupFailure.wrongPassword);
    }
    archive = ZipDecoder().decodeBytes(clear);
  }

  final boxes = <String, Map<dynamic, dynamic>>{};
  for (final name in (manifest['boxes'] as List).cast<String>()) {
    final file = archive.findFile('$name.hive');
    if (file == null) throw const BackupException(BackupFailure.notABackup);
    boxes[name] = await decodeHiveBox(file.content);
  }
  return boxes;
}

/// Box contents as a compacted Hive file.
Uint8List encodeHiveBox(Map<dynamic, dynamic> entries) {
  final writer = BinaryWriterImpl(HiveImpl());
  entries.forEach((key, value) => writer.writeFrame(Frame(key, value)));
  return writer.toBytes();
}

/// Reads a Hive file strictly: any damaged frame fails the whole file instead
/// of being dropped the way opening a box would.
Future<Map<dynamic, dynamic>> decodeHiveBox(Uint8List bytes) => Isolate.run(() {
  final reader = BinaryReaderImpl(bytes, HiveImpl());
  final entries = <dynamic, dynamic>{};
  while (reader.availableBytes > 0) {
    final frame = reader.readFrame();
    if (frame == null) {
      throw const BackupException(BackupFailure.notABackup);
    }
    frame.deleted
        ? entries.remove(frame.key)
        : entries[frame.key] = frame.value;
  }
  return entries;
});
