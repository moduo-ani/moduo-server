/// Where every site id (mikan, …) came from: the ledger behind the catalog's `sites` table.
///
/// - It lives in `auxiliary.db`, so the weekly rebuild does not touch it. `site_links` holds what is
///   in force now; the live catalog's `sites` table is brought in line with it by
///   [moProjectSites], which only writes the rows that differ.
/// - A new version of bangumi-data that changes anything becomes one batch (`site_batches`), and
///   every row it added or removed is kept in `site_changes` (removed rows with their whole
///   history), so the latest batch can be taken back row for row ([MoSiteLedger.rollback]).
/// - The first batch is the baseline: what was there when the ledger started. Nothing older is
///   known, so it cannot be rolled back.
/// - After a rollback automatic updates are on hold until [MoSiteLedger.resume]; otherwise the next
///   run would bring the same rows straight back.
/// - A version that removes too much ([MoSiteLimits]) is refused and recorded; the old rows stay.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../catalog/bangumi_data.dart';
import 'auxiliary.dart';

const _schema = [
  // status：baseline（起点）/ applied（已用）/ refused（没收）/ rolled_back（已退回）
  '''
CREATE TABLE IF NOT EXISTS site_batches(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  source TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  fetched_at TEXT NOT NULL,
  items INTEGER NOT NULL,
  links INTEGER NOT NULL,
  added INTEGER NOT NULL,
  removed INTEGER NOT NULL,
  status TEXT NOT NULL,
  note TEXT,
  rolled_back_at TEXT
)''',
  // check_state 先全是 unchecked；对过以后记 ok / mismatch / exception，连同时间和说明。
  '''
CREATE TABLE IF NOT EXISTS site_links(
  subject_id INTEGER NOT NULL,
  site TEXT NOT NULL,
  site_id TEXT NOT NULL,
  source TEXT NOT NULL,
  batch INTEGER NOT NULL,
  added_at TEXT NOT NULL,
  check_state TEXT NOT NULL DEFAULT 'unchecked',
  checked_at TEXT,
  check_note TEXT,
  PRIMARY KEY(site, site_id, subject_id)
) WITHOUT ROWID''',
  'CREATE INDEX IF NOT EXISTS site_links_subject ON site_links(subject_id)',
  // op：add / remove；remove 的行带着删掉之前的来历（source、link_batch、added_at、check_*）。
  '''
CREATE TABLE IF NOT EXISTS site_changes(
  batch INTEGER NOT NULL,
  op TEXT NOT NULL,
  subject_id INTEGER NOT NULL,
  site TEXT NOT NULL,
  site_id TEXT NOT NULL,
  source TEXT NOT NULL,
  link_batch INTEGER NOT NULL,
  added_at TEXT NOT NULL,
  check_state TEXT NOT NULL,
  checked_at TEXT,
  check_note TEXT
)''',
  'CREATE INDEX IF NOT EXISTS site_changes_batch ON site_changes(batch)',
  'CREATE INDEX IF NOT EXISTS site_changes_subject ON site_changes(subject_id)',
];

/// One site id of one subject.
typedef MoSiteLink = ({int subjectId, String site, String siteId});

/// When a new version is refused: the last good one stays in force.
class MoSiteLimits {
  const MoSiteLimits({this.minItems = 1000, this.maxRemoved = 0.03, this.maxMikanRemoved = 0.01, this.alwaysAllowed = 10});

  /// Fewer shows than this: not a usable file.
  final int minItems;

  /// Largest share of all ids / of the mikan ids one version may remove (a changed id counts).
  /// The 13 versions of 2026-09-23…12-12 removed at most 0.9 % of all ids and one mikan id.
  final double maxRemoved;
  final double maxMikanRemoved;

  /// Removing up to this many is never refused.
  final int alwaysAllowed;
}

enum MoSiteOutcome { baseline, unchanged, applied, refused, held }

class MoSiteUpdate {
  const MoSiteUpdate(this.outcome, this.note, {this.added = const [], this.removed = const [], this.batch});
  final MoSiteOutcome outcome;
  final String note;
  final List<MoSiteLink> added;
  final List<MoSiteLink> removed;
  final int? batch;
  @override
  String toString() => note;
}

/// Every site id in a bangumi-data file, with the number of shows. Throws [FormatException] when the
/// file is not usable.
({int items, Set<MoSiteLink> links}) moReadSiteLinks(List<int> bytes, {int minItems = 1000}) {
  final root = jsonDecode(utf8.decode(bytes));
  final items = root is Map ? root['items'] : null;
  if (items is! List) throw const FormatException('没有 items');
  if (items.length < minItems) throw FormatException('只有 ${items.length} 部');
  final links = <MoSiteLink>{};
  for (final raw in items) {
    final s = moSiteIdsOf(raw);
    if (s == null) continue;
    for (final (site, id) in s.links) {
      links.add((subjectId: s.subjectId, site: site, siteId: id));
    }
  }
  return (items: items.length, links: links);
}

class MoSiteLedger {
  MoSiteLedger(this.aux) {
    for (final s in _schema) {
      aux.db.execute(s);
    }
  }

  final MoAuxiliary aux;
  Database get _db => aux.db;

  static const source = 'bangumi-data';

  /// State keys: the sha256 the ledger is in line with, when the source last changed, the hold.
  static const shaKey = 'sites_sha256';
  static const sourceChangedKey = 'sites_source_changed_at';
  static const holdKey = 'sites_hold';

  bool get isEmpty => _db.select('SELECT 1 FROM site_batches LIMIT 1').isEmpty;
  bool get held => (aux.get(holdKey) ?? '').isNotEmpty;

  Set<MoSiteLink> links() => {for (final r in _db.select('SELECT subject_id, site, site_id FROM site_links')) _link(r)};

  static MoSiteLink _link(Row r) => (subjectId: r['subject_id'] as int, site: r['site'] as String, siteId: r['site_id'] as String);

  /// What bringing the ledger in line with [bytes] would add and remove.
  ({int items, int total, List<MoSiteLink> added, List<MoSiteLink> removed}) diff(List<int> bytes, {int minItems = 1000}) {
    final want = moReadSiteLinks(bytes, minItems: minItems);
    final have = links();
    return (
      items: want.items,
      total: want.links.length,
      added: [for (final l in want.links) if (!have.contains(l)) l],
      removed: [for (final l in have) if (!want.links.contains(l)) l],
    );
  }

  /// Brings the ledger in line with a bangumi-data file. [force] takes a version that [limits] would
  /// refuse. Throws [FormatException] when the file is not usable (nothing is recorded then).
  MoSiteUpdate update(List<int> bytes, {required DateTime now, MoSiteLimits limits = const MoSiteLimits(), bool force = false}) {
    final at = now.toUtc().toIso8601String();
    if (held) return const MoSiteUpdate(MoSiteOutcome.held, '编号退回过，自动更新停着（sites resume 恢复）');
    final sha = sha256.convert(bytes).toString();
    if (!isEmpty && aux.get(shaKey) == sha) return const MoSiteUpdate(MoSiteOutcome.unchanged, '编号没变（还是上次那一版）');

    final d = diff(bytes, minItems: limits.minItems);
    if (isEmpty) {
      final batch = _tx(() {
        final b = _batch(sha, at, d.items, d.total, d.added.length, 0, 'baseline', null);
        _add(b, at, d.added, log: false);
        _inLine(sha, at);
        return b;
      });
      return MoSiteUpdate(MoSiteOutcome.baseline, '编号起点：${d.total} 条', added: d.added, batch: batch);
    }
    if (d.added.isEmpty && d.removed.isEmpty) {
      _tx(() => _inLine(sha, at));
      return const MoSiteUpdate(MoSiteOutcome.unchanged, '上游换了一版，编号没变');
    }
    final problem = force ? null : _tooMuch(d.removed, limits);
    if (problem != null) {
      final last = _db.select('SELECT sha256, status FROM site_batches ORDER BY id DESC LIMIT 1').first;
      // 同一版天天被拒时只记一行。
      if (last['sha256'] != sha || last['status'] != 'refused') {
        _batch(sha, at, d.items, d.total, d.added.length, d.removed.length, 'refused', problem);
      }
      return MoSiteUpdate(MoSiteOutcome.refused, '这一版编号没收：$problem', added: d.added, removed: d.removed);
    }
    final batch = _tx(() {
      final b = _batch(sha, at, d.items, d.total, d.added.length, d.removed.length, 'applied', null);
      for (final l in d.removed) {
        _db.execute(
            'INSERT INTO site_changes SELECT ?, \'remove\', subject_id, site, site_id, source, batch, added_at, check_state, checked_at, check_note '
            'FROM site_links WHERE site = ? AND site_id = ? AND subject_id = ?',
            [b, l.site, l.siteId, l.subjectId]);
        _db.execute('DELETE FROM site_links WHERE site = ? AND site_id = ? AND subject_id = ?', [l.site, l.siteId, l.subjectId]);
      }
      _add(b, at, d.added, log: true);
      _inLine(sha, at);
      return b;
    });
    return MoSiteUpdate(MoSiteOutcome.applied, '编号第 $batch 批：加 ${d.added.length} 条，删 ${d.removed.length} 条',
        added: d.added, removed: d.removed, batch: batch);
  }

  String? _tooMuch(List<MoSiteLink> removed, MoSiteLimits limits) {
    String? check(String what, int gone, int total, double max) =>
        gone > limits.alwaysAllowed && gone > total * max ? '$what要删 $gone / $total 条，超过 ${(max * 100).toStringAsFixed(0)}%' : null;
    int count(String where) => _db.select('SELECT COUNT(*) AS n FROM site_links $where').first['n'] as int;
    return check('编号', removed.length, count(''), limits.maxRemoved) ??
        check('蜜柑编号', removed.where((l) => l.site == 'mikan').length, count("WHERE site = 'mikan'"), limits.maxMikanRemoved);
  }

  /// The batch [rollback] would take back, with the rows that would go and come back; null when
  /// there is none after the baseline.
  ({int batch, String fetchedAt, List<MoSiteLink> gone, List<MoSiteLink> back})? rollbackPlan() {
    final r = _db.select("SELECT id, fetched_at FROM site_batches WHERE status = 'applied' ORDER BY id DESC LIMIT 1");
    if (r.isEmpty) return null;
    final id = r.first['id'] as int;
    List<MoSiteLink> rows(String op) =>
        [for (final c in _db.select('SELECT subject_id, site, site_id FROM site_changes WHERE batch = ? AND op = ? ORDER BY rowid', [id, op])) _link(c)];
    return (batch: id, fetchedAt: r.first['fetched_at'] as String, gone: rows('add'), back: rows('remove'));
  }

  /// Takes back the latest applied batch: its additions go, its removals return with their history.
  /// Puts automatic updates on hold. Returns the batch, or null when there is none.
  int? rollback({required DateTime now}) {
    final plan = rollbackPlan();
    if (plan == null) return null;
    _tx(() {
      for (final l in plan.gone) {
        _db.execute('DELETE FROM site_links WHERE site = ? AND site_id = ? AND subject_id = ?', [l.site, l.siteId, l.subjectId]);
      }
      _db.execute(
          'INSERT INTO site_links(subject_id, site, site_id, source, batch, added_at, check_state, checked_at, check_note) '
          "SELECT subject_id, site, site_id, source, link_batch, added_at, check_state, checked_at, check_note FROM site_changes WHERE batch = ? AND op = 'remove'",
          [plan.batch]);
      _db.execute("UPDATE site_batches SET status = 'rolled_back', rolled_back_at = ? WHERE id = ?", [now.toUtc().toIso8601String(), plan.batch]);
      aux
        ..set(shaKey, '') // no longer in line with any file: after resume the next run compares again
        ..set(holdKey, '${plan.batch}');
    });
    return plan.batch;
  }

  /// Lifts the hold; the next run brings the ledger in line with bangumi-data again.
  void resume() => aux.set(holdKey, '');

  // ---------------------------------------------------------------- helpers

  void _inLine(String sha, String at) => aux
    ..set(shaKey, sha)
    ..set(sourceChangedKey, at);

  int _batch(String sha, String at, int items, int total, int added, int removed, String status, String? note) {
    _db.execute('INSERT INTO site_batches(source, sha256, fetched_at, items, links, added, removed, status, note) VALUES(?,?,?,?,?,?,?,?,?)',
        [source, sha, at, items, total, added, removed, status, note]);
    return _db.lastInsertRowId;
  }

  void _add(int batch, String at, List<MoSiteLink> rows, {required bool log}) {
    final ins = _db.prepare('INSERT INTO site_links(subject_id, site, site_id, source, batch, added_at) VALUES(?,?,?,?,?,?)');
    final rec = _db.prepare("INSERT INTO site_changes(batch, op, subject_id, site, site_id, source, link_batch, added_at, check_state) VALUES(?,'add',?,?,?,?,?,?,'unchecked')");
    try {
      for (final l in rows) {
        ins.execute([l.subjectId, l.site, l.siteId, source, batch, at]);
        if (log) rec.execute([batch, l.subjectId, l.site, l.siteId, source, batch, at]);
      }
    } finally {
      ins.dispose();
      rec.dispose();
    }
  }

  T _tx<T>(T Function() body) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final r = body();
      _db.execute('COMMIT');
      return r;
    } on Object {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }
}

/// Brings the `sites` table of [catalog] in line with the ledger, writing only the rows that differ.
/// Ids of subjects the catalog lacks stay in the ledger and arrive with the subject. An empty ledger
/// changes nothing.
({int added, int removed}) moProjectSites(Database catalog, MoSiteLedger ledger) {
  if (ledger.isEmpty) return (added: 0, removed: 0);
  final subjects = {for (final r in catalog.select('SELECT id FROM subjects')) r['id'] as int};
  final want = {for (final l in ledger.links()) if (subjects.contains(l.subjectId)) l};
  final have = {for (final r in catalog.select('SELECT subject_id, site, site_id FROM sites')) MoSiteLedger._link(r)};
  final add = [for (final l in want) if (!have.contains(l)) l];
  final gone = [for (final l in have) if (!want.contains(l)) l];
  if (add.isEmpty && gone.isEmpty) return (added: 0, removed: 0);
  catalog.execute('BEGIN IMMEDIATE');
  try {
    for (final l in gone) {
      catalog.execute('DELETE FROM sites WHERE site = ? AND site_id = ? AND subject_id = ?', [l.site, l.siteId, l.subjectId]);
    }
    for (final l in add) {
      catalog.execute('INSERT INTO sites(subject_id, site, site_id) VALUES(?,?,?)', [l.subjectId, l.site, l.siteId]);
    }
    catalog.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('sites', ?)", ['${want.length}']);
    catalog.execute('COMMIT');
  } on Object {
    catalog.execute('ROLLBACK');
    rethrow;
  }
  return (added: add.length, removed: gone.length);
}
