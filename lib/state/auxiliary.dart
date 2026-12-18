/// The persistent side database (`auxiliary.db`, not "aux.db": `AUX` is a reserved
/// device name on Windows, so the file is called auxiliary.db). Unlike the catalog it is never
/// rebuilt: it keeps cover state, the subjects added between two exports, the last calendar, job
/// runs, small key/value state (last imported export, …), the change versions (`changes.dart`) and
/// the site id ledger (`site_ledger.dart`).
library;

import 'package:sqlite3/sqlite3.dart';

const _schema = [
  'CREATE TABLE IF NOT EXISTS state(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
  // state: ok（有海报）/ none（上游没有封面，或匿名看不到）/ error（取图或解码失败，过一阵重试）
  '''
CREATE TABLE IF NOT EXISTS covers(
  subject_id INTEGER PRIMARY KEY,
  cover_key TEXT NOT NULL DEFAULT '',
  hash TEXT NOT NULL DEFAULT '',
  state TEXT NOT NULL,
  checked_at TEXT NOT NULL,
  fetched_at TEXT,
  attempts INTEGER NOT NULL DEFAULT 0,
  error TEXT
)''',
  // 两次导出之间补进来的条目：原样存上游的返回，重建后新导出里还没有的再补一次。
  '''
CREATE TABLE IF NOT EXISTS increments(
  subject_id INTEGER PRIMARY KEY,
  subject TEXT NOT NULL,
  episodes TEXT NOT NULL,
  added_at TEXT NOT NULL,
  dump_date TEXT NOT NULL
)''',
  'CREATE TABLE IF NOT EXISTS calendar(subject_id INTEGER PRIMARY KEY, weekday INTEGER NOT NULL, seen_at TEXT NOT NULL)',
  '''
CREATE TABLE IF NOT EXISTS runs(
  id INTEGER PRIMARY KEY,
  job TEXT NOT NULL,
  started_at TEXT NOT NULL,
  finished_at TEXT,
  status TEXT,
  note TEXT
)''',
];

class MoCover {
  const MoCover({required this.subjectId, required this.coverKey, required this.hash, required this.state, required this.checkedAt, this.attempts = 0});
  final int subjectId;
  final String coverKey;
  final String hash;
  final String state;
  final DateTime checkedAt;
  final int attempts;
}

class MoAuxiliary {
  MoAuxiliary._(this.db);

  final Database db;

  static MoAuxiliary open(String path) {
    final db = sqlite3.open(path);
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA busy_timeout = 5000');
    for (final s in _schema) {
      db.execute(s);
    }
    return MoAuxiliary._(db);
  }

  void dispose() => db.dispose();

  String? get(String key) {
    final r = db.select('SELECT value FROM state WHERE key = ?', [key]);
    return r.isEmpty ? null : r.first['value'] as String;
  }

  void set(String key, String value) => db.execute('INSERT OR REPLACE INTO state(key, value) VALUES(?, ?)', [key, value]);

  // ---------------------------------------------------------------- covers

  MoCover? cover(int id) {
    final r = db.select('SELECT * FROM covers WHERE subject_id = ?', [id]);
    return r.isEmpty ? null : _cover(r.first);
  }

  Map<int, MoCover> allCovers() => {for (final r in db.select('SELECT * FROM covers')) r['subject_id'] as int: _cover(r)};

  static MoCover _cover(Row r) => MoCover(
        subjectId: r['subject_id'] as int,
        coverKey: r['cover_key'] as String,
        hash: r['hash'] as String,
        state: r['state'] as String,
        checkedAt: DateTime.parse(r['checked_at'] as String),
        attempts: r['attempts'] as int,
      );

  /// The poster path (`p/{id}/{hash}`) of a subject, or null.
  String? posterOf(int id) {
    final r = db.select("SELECT hash FROM covers WHERE subject_id = ? AND state = 'ok'", [id]);
    return r.isEmpty ? null : 'p/$id/${r.first['hash']}';
  }

  void coverOk(int id, String key, String hash, DateTime now) => db.execute(
      "INSERT OR REPLACE INTO covers(subject_id, cover_key, hash, state, checked_at, fetched_at, attempts, error) VALUES(?,?,?,'ok',?,?,0,NULL)",
      [id, key, hash, now.toUtc().toIso8601String(), now.toUtc().toIso8601String()]);

  void coverChecked(int id, DateTime now) =>
      db.execute('UPDATE covers SET checked_at = ? WHERE subject_id = ?', [now.toUtc().toIso8601String(), id]);

  void coverNone(int id, DateTime now, String why) => db.execute(
      "INSERT OR REPLACE INTO covers(subject_id, cover_key, hash, state, checked_at, attempts, error) VALUES(?,'','','none',?,0,?)",
      [id, now.toUtc().toIso8601String(), why]);

  /// A failed attempt; an existing poster is kept (state stays ok) so a bad day upstream does not
  /// take posters away.
  void coverError(int id, DateTime now, String why) {
    final old = cover(id);
    if (old != null && old.state == 'ok') {
      db.execute('UPDATE covers SET checked_at = ?, attempts = attempts + 1, error = ? WHERE subject_id = ?', [now.toUtc().toIso8601String(), why, id]);
    } else {
      db.execute(
          "INSERT OR REPLACE INTO covers(subject_id, cover_key, hash, state, checked_at, attempts, error) VALUES(?,'','','error',?,?,?)",
          [id, now.toUtc().toIso8601String(), (old?.attempts ?? 0) + 1, why]);
    }
  }

  // ---------------------------------------------------------------- runs

  int runStarted(String job, DateTime now) {
    db.execute('INSERT INTO runs(job, started_at) VALUES(?, ?)', [job, now.toUtc().toIso8601String()]);
    return db.lastInsertRowId;
  }

  void runFinished(int id, DateTime now, String status, String note) =>
      db.execute('UPDATE runs SET finished_at = ?, status = ?, note = ? WHERE id = ?', [now.toUtc().toIso8601String(), status, note, id]);

  /// Status of the latest finished run of [job] (`ok`, `failed`, `held`), or null.
  String? lastStatus(String job) {
    final r = db.select('SELECT status FROM runs WHERE job = ? AND finished_at IS NOT NULL ORDER BY id DESC LIMIT 1', [job]);
    return r.isEmpty ? null : r.first['status'] as String?;
  }

  /// When [job] last finished with status ok, or null.
  DateTime? lastOk(String job) {
    final r = db.select("SELECT MAX(finished_at) AS t FROM runs WHERE job = ? AND status = 'ok'", [job]);
    final t = r.first['t'] as String?;
    return t == null ? null : DateTime.parse(t);
  }
}
