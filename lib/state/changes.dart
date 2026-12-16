/// Which subjects changed since a version: lets clients that keep subject data locally re-check
/// only what changed (`POST /v1/changes`).
///
/// - `change_version` is an integer that only grows. Every time a job finishes (weekly switch,
///   daily increments, cover backfill) [MoChangeLog.record] hashes what `/v1/subjects/{id}` and
///   `/v1/subjects/{id}/episodes?type=all` would return for every subject; a subject whose hash
///   differs from the stored one (or that is new, or that is gone) gets the next version.
/// - It lives in `auxiliary.db`, so it survives the weekly rebuild: a rebuild that changes nothing
///   for a subject does not mark it changed.
/// - `change_floor` is the version of the first record. A client asking with `since` below it (it
///   never had a version from this server) or above the current version (the server was reset)
///   gets "all".
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../catalog/catalog.dart';

const _schema = [
  'CREATE TABLE IF NOT EXISTS subject_versions(subject_id INTEGER PRIMARY KEY, hash TEXT NOT NULL, version INTEGER NOT NULL)',
  'CREATE INDEX IF NOT EXISTS subject_versions_version ON subject_versions(version)',
];

/// The answer to one `changes` query.
class MoChanges {
  const MoChanges(this.version, this.changed);

  /// The current change version.
  final int version;

  /// Subjects (out of the ones asked about) changed after `since`; null means "treat all as
  /// changed" (`since` is older than this server's records, or newer than its current version).
  final List<int>? changed;
}

/// What one [MoChangeLog.record] did.
class MoChangeRecord {
  const MoChangeRecord({required this.version, required this.changed, required this.scanned, required this.elapsed});
  final int version;
  final int changed;
  final int scanned;
  final Duration elapsed;

  @override
  String toString() => '变更版本 $version，扫了 $scanned 个条目，$changed 个有变化，用了 ${elapsed.inMilliseconds} 毫秒';
}

class MoChangeLog {
  MoChangeLog(this.db) {
    for (final s in _schema) {
      db.execute(s);
    }
  }

  /// The `auxiliary.db` connection (shared with [MoAuxiliary]).
  final Database db;

  int _state(String key) {
    final r = db.select('SELECT value FROM state WHERE key = ?', [key]);
    return r.isEmpty ? 0 : int.tryParse(r.first['value'] as String) ?? 0;
  }

  void _set(String key, int value) => db.execute('INSERT OR REPLACE INTO state(key, value) VALUES(?, ?)', [key, '$value']);

  /// The current change version; 0 before the first [record].
  int get version => _state('change_version');

  /// The version of the first [record]; 0 before it.
  int get floor => _state('change_floor');

  /// Of [ids], the ones changed after [since].
  MoChanges changes(int since, List<int> ids) {
    final v = version;
    if (v == 0 || since < floor || since > v) return MoChanges(v, null);
    if (ids.isEmpty) return MoChanges(v, const []);
    final changed = <int>[];
    // Unknown ids (never recorded) count as changed: the client should fetch and get its 404.
    final known = <int, int>{};
    for (var i = 0; i < ids.length; i += 500) {
      final chunk = ids.sublist(i, i + 500 > ids.length ? ids.length : i + 500);
      final marks = List.filled(chunk.length, '?').join(',');
      for (final r in db.select('SELECT subject_id, version FROM subject_versions WHERE subject_id IN ($marks)', chunk)) {
        known[r['subject_id'] as int] = r['version'] as int;
      }
    }
    for (final id in ids) {
      final at = known[id];
      if (at == null || at > since) changed.add(id);
    }
    return MoChanges(v, changed);
  }

  /// Hashes every subject of [catalog] and bumps the version of the ones that changed. Returns
  /// what it did. [catalog] must allow NSFW subjects (they are in the database either way).
  MoChangeRecord record(MoCatalog catalog, {DateTime Function()? clock}) {
    final sw = Stopwatch()..start();
    final stored = {for (final r in db.select('SELECT subject_id, hash FROM subject_versions')) r['subject_id'] as int: r['hash'] as String};
    final ids = [for (final r in catalog.db.select('SELECT id FROM subjects ORDER BY id')) r['id'] as int];
    final next = version + 1;
    final updates = <(int, String)>[];
    final live = <int>{};
    for (final id in ids) {
      live.add(id);
      final h = hashOf(catalog, id);
      if (h == null) continue;
      if (stored[id] != h) updates.add((id, h));
    }
    final gone = [for (final id in stored.keys) if (!live.contains(id) && stored[id] != '') id];
    if (updates.isEmpty && gone.isEmpty && version != 0) {
      sw.stop();
      return MoChangeRecord(version: version, changed: 0, scanned: ids.length, elapsed: sw.elapsed);
    }
    db.execute('BEGIN');
    try {
      final put = db.prepare('INSERT OR REPLACE INTO subject_versions(subject_id, hash, version) VALUES(?, ?, ?)');
      for (final (id, h) in updates) {
        put.execute([id, h, next]);
      }
      // A subject that left the catalog: changed, with an empty hash (a later return counts again).
      for (final id in gone) {
        put.execute([id, '', next]);
      }
      put.dispose();
      if (floor == 0) _set('change_floor', next);
      _set('change_version', next);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    sw.stop();
    return MoChangeRecord(version: next, changed: updates.length + gone.length, scanned: ids.length, elapsed: sw.elapsed);
  }

  /// What a client would see for [id]: the subject and all its episodes. Null when the catalog
  /// does not return it.
  static String? hashOf(MoCatalog catalog, int id) {
    final s = catalog.subject(id);
    if (s == null) return null;
    final e = catalog.episodes(id, type: null);
    return sha1.convert(utf8.encode(jsonEncode([s.body, e?.items ?? const []]))).toString();
  }
}
