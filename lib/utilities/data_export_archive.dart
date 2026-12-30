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
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// The files of a personal data export (Spotify, Google Takeout, Deezer…),
/// read from the ZIP the service sends or from files picked one by one.
///
/// Folder names inside exports change between services, languages and
/// export dates, so files are only found by base name and extension. A ZIP
/// is read from disk entry by entry: only the files that are asked for are
/// decompressed, which matters for Takeout archives of several gigabytes.
class DataExportArchive {
  DataExportArchive._(this._files, [this._streams = const []]);

  /// Opens [paths], expanding the ZIP files among them. Other files are
  /// read on demand.
  factory DataExportArchive.open(Iterable<String> paths) {
    final files = <String, _ExportFile>{};
    final streams = <InputFileStream>[];
    for (final path in paths) {
      if (path.toLowerCase().endsWith('.zip')) {
        final stream = InputFileStream(path);
        streams.add(stream);
        final archive = ZipDecoder().decodeStream(stream);
        for (final entry in archive.files) {
          if (entry.isFile) files[entry.name] = _ZipEntry(entry);
        }
      } else {
        files[path] = _DiskFile(path);
      }
    }
    return DataExportArchive._(files, streams);
  }

  /// Files keyed by their path, already in memory (tests, picked bytes).
  factory DataExportArchive.fromBytes(Map<String, List<int>> files) =>
      DataExportArchive._({
        for (final entry in files.entries) entry.key: _MemoryFile(entry.value),
      });

  final Map<String, _ExportFile> _files;
  final List<InputFileStream> _streams;

  /// Closes the ZIP files opened by [DataExportArchive.open].
  void close() {
    for (final stream in _streams) {
      stream.closeSync();
    }
  }

  static String baseName(String path) =>
      path.split(RegExp(r'[/\\]')).last.toLowerCase();

  /// Paths whose base name ends with one of [extensions] and, when given,
  /// starts with [prefix], ignoring case, in name order.
  List<String> find({String prefix = '', required List<String> extensions}) {
    final lowerPrefix = prefix.toLowerCase();
    return _files.keys.where((path) {
      final name = baseName(path);
      return name.startsWith(lowerPrefix) && extensions.any(name.endsWith);
    }).toList()..sort((a, b) => baseName(a).compareTo(baseName(b)));
  }

  Uint8List? readBytes(String path) => _files[path]?.read();

  /// The text of [path], without the byte order mark some exports start with.
  String? readText(String path) {
    final bytes = readBytes(path);
    if (bytes == null) return null;
    final text = utf8.decode(bytes, allowMalformed: true);
    return text.startsWith('\uFEFF') ? text.substring(1) : text;
  }

  /// The decoded JSON of [path], or `null` when it is not valid JSON.
  Object? readJson(String path) {
    final text = readText(path);
    if (text == null) return null;
    try {
      return jsonDecode(text);
    } on FormatException {
      return null;
    }
  }
}

sealed class _ExportFile {
  Uint8List? read();
}

class _ZipEntry extends _ExportFile {
  _ZipEntry(this.entry);

  final ArchiveFile entry;

  @override
  Uint8List? read() {
    // Frees the decompressed copy kept by the entry once it is written out,
    // so only the file being parsed stays in memory.
    final output = OutputMemoryStream();
    entry.writeContent(output);
    return output.getBytes();
  }
}

class _DiskFile extends _ExportFile {
  _DiskFile(this.path);

  final String path;

  @override
  Uint8List? read() {
    final file = File(path);
    return file.existsSync() ? file.readAsBytesSync() : null;
  }
}

class _MemoryFile extends _ExportFile {
  _MemoryFile(List<int> bytes) : bytes = Uint8List.fromList(bytes);

  final Uint8List bytes;

  @override
  Uint8List? read() => bytes;
}
