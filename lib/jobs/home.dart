/// The server's working directory (`--home`):
///
/// ```
/// current.json              which catalog is live: {"db": "catalog-2026-11-17.db", …}
/// catalog-<dump date>.db    the live one and the two before it (for rollback)
/// auxiliary.db              cover state, increments, runs (never rebuilt)
/// posters/                  poster files (see posters.dart)
/// bangumi-data.json         last good copy of bangumi-data
/// bangumi-data.refused.json the latest one whose site ids were refused, if any
/// downloads/                the weekly export while it is being fetched
/// jobs.lock                 one job (daily / weekly / covers) at a time
/// ```
///
/// Switching is atomic: the new catalog is complete before `current.json` is replaced by a rename;
/// the server notices the change and reopens.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

final _catalogName = RegExp(r'^catalog-(\d{4}-\d{2}-\d{2})\.db$');

class MoHome {
  MoHome(this.dir);

  final Directory dir;

  String path(String name) => p.join(dir.path, name);
  File get currentFile => File(path('current.json'));
  String get auxiliaryPath => path('auxiliary.db');
  Directory get posters => Directory(path('posters'));
  Directory get downloads => Directory(path('downloads'));
  File get bangumiData => File(path('bangumi-data.json'));

  /// The latest bangumi-data whose site ids were refused, kept for a look and for `sites apply`.
  File get refusedBangumiData => File(path('bangumi-data.refused.json'));

  /// File name of the live catalog, or null before the first switch.
  String? get current {
    final f = currentFile;
    if (!f.existsSync()) return null;
    try {
      final name = (jsonDecode(f.readAsStringSync()) as Map)['db'] as String?;
      return name != null && _catalogName.hasMatch(name) ? name : null;
    } on FormatException {
      return null;
    }
  }

  /// Catalog file names present, oldest first.
  List<String> versions() {
    if (!dir.existsSync()) return const [];
    return [
      for (final f in dir.listSync())
        if (f is File && _catalogName.hasMatch(p.basename(f.path))) p.basename(f.path),
    ]..sort();
  }

  /// Makes [name] the live catalog (write a temp file, then rename over current.json).
  void switchTo(String name, {required DateTime now, String reason = 'weekly'}) {
    if (!_catalogName.hasMatch(name) || !File(path(name)).existsSync()) throw StateError('没有这个库：$name');
    final tmp = File(path('current.json.tmp'));
    tmp.writeAsStringSync(jsonEncode({'db': name, 'switched_at': now.toUtc().toIso8601String(), 'previous': current, 'reason': reason}), flush: true);
    tmp.renameSync(currentFile.path);
  }

  /// The newest catalog older than the live one ([rollback] switches to it), or null.
  String? get rollbackTarget {
    final cur = current;
    final older = [for (final v in versions()) if (cur == null || v.compareTo(cur) < 0) v];
    return older.isEmpty ? null : older.last;
  }

  /// Switches back to [rollbackTarget]; returns its name, or null when there is none.
  String? rollback({required DateTime now}) {
    final to = rollbackTarget;
    if (to != null) switchTo(to, now: now, reason: 'rollback');
    return to;
  }

  /// Deletes catalogs older than the live one beyond the [keep] before it. Returns what was deleted.
  List<String> prune({int keep = 2}) {
    final cur = current;
    if (cur == null) return const [];
    final older = [for (final v in versions()) if (v.compareTo(cur) < 0) v];
    final gone = <String>[];
    for (final v in older.take(older.length > keep ? older.length - keep : 0)) {
      try {
        File(path(v)).deleteSync();
        for (final side in ['-journal', '-wal', '-shm']) {
          final f = File(path('$v$side'));
          if (f.existsSync()) f.deleteSync();
        }
        gone.add(v);
      } on FileSystemException {
        // Still open somewhere (Windows): try again next week.
      }
    }
    return gone;
  }
}

/// An exclusive lock on `jobs.lock` so that two jobs never write the catalog at the same time.
class MoJobLock {
  MoJobLock._(this._file);
  final RandomAccessFile _file;

  /// Null when another job holds the lock.
  static MoJobLock? tryAcquire(MoHome home) {
    home.dir.createSync(recursive: true);
    final f = File(home.path('jobs.lock')).openSync(mode: FileMode.append);
    try {
      f.lockSync(FileLock.exclusive);
      return MoJobLock._(f);
    } on FileSystemException {
      f.closeSync();
      return null;
    }
  }

  void release() {
    try {
      _file.unlockSync();
    } finally {
      _file.closeSync();
    }
  }
}
