import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// A list of records persisted as JSON to one file in the app's documents
/// directory, written so that history can never be silently lost:
///
/// * **Atomic saves.** The new contents go to `<name>.tmp` and are then renamed
///   over the real file. A rename is atomic, so a crash or a killed app leaves
///   either the old file or the new one — never a half-written mix.
/// * **Unreadable files are kept.** If the file can't be parsed (or any record
///   in it can't be decoded) it is renamed to `<name>.corrupt-<timestamp>`
///   before anything new is written, instead of reading as empty and being
///   overwritten by the next save.
class JsonListFile<T> {
  const JsonListFile(
    this.fileName, {
    required this.fromJson,
    required this.toJson,
  });

  final String fileName;
  final T Function(Map<String, dynamic> json) fromJson;
  final Map<String, dynamic> Function(T item) toJson;

  Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/$fileName');
  }

  /// The stored records, or empty if there are none (or the file was
  /// unreadable and has been moved aside).
  Future<List<T>> read() async {
    final file = await _file();
    if (!file.existsSync()) return [];
    try {
      final decoded = jsonDecode(await file.readAsString()) as List<dynamic>;
      return [for (final e in decoded) fromJson(e as Map<String, dynamic>)];
    } catch (_) {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      await file.rename('${file.path}.corrupt-$stamp');
      return [];
    }
  }

  Future<void> write(List<T> items) async {
    final file = await _file();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      jsonEncode([for (final item in items) toJson(item)]),
      flush: true,
    );
    await tmp.rename(file.path);
  }
}
