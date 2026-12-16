/// Finds and loads the SQLite library. On Windows the `sqlite3` package expects `sqlite3.dll`
/// next to the program; for development we also look in a few places so that `dart run` and
/// `dart test` work without copying binaries into the repository.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

/// Where the library was loaded from (for the import report), or null when the default was used.
String? moSqlitePath;

/// [explicit] wins; then the `SQLITE3_LIB` environment variable; then `sqlite3.dll` next to the
/// executable; then (development only) the copy that ships with the `sqflite_common_ffi` package in
/// the local pub cache. Other platforms use the system library.
void moLoadSqlite({String? explicit}) {
  if (!Platform.isWindows) return;
  final candidates = <String>[
    if (explicit != null) explicit,
    if (Platform.environment['SQLITE3_LIB'] case final env? when env.isNotEmpty) env,
    p.join(p.dirname(Platform.resolvedExecutable), 'sqlite3.dll'),
    ..._pubCacheCopies(),
  ];
  for (final c in candidates) {
    if (File(c).existsSync()) {
      moSqlitePath = c;
      open.overrideFor(OperatingSystem.windows, () => DynamicLibrary.open(c));
      return;
    }
  }
}

Iterable<String> _pubCacheCopies() sync* {
  final local = Platform.environment['LOCALAPPDATA'];
  if (local == null) return;
  final hosted = Directory(p.join(local, 'Pub', 'Cache', 'hosted', 'pub.dev'));
  if (!hosted.existsSync()) return;
  final dirs = hosted.listSync().whereType<Directory>().where((d) => p.basename(d.path).startsWith('sqflite_common_ffi-')).toList()
    ..sort((a, b) => b.path.compareTo(a.path));
  for (final d in dirs) {
    yield p.join(d.path, 'lib', 'src', 'windows', 'sqlite3.dll');
  }
}

/// SQLite version, and whether FTS5 with the trigram tokenizer works (needs 3.34+).
({String version, bool trigram}) moSqliteCapabilities() {
  final db = sqlite3.openInMemory();
  try {
    final version = db.select('SELECT sqlite_version() AS v').first['v'] as String;
    var trigram = true;
    try {
      db.execute("CREATE VIRTUAL TABLE t USING fts5(x, tokenize='trigram')");
    } on SqliteException {
      trigram = false;
    }
    return (version: version, trigram: trigram);
  } finally {
    db.dispose();
  }
}
