/// The common animation studios for the browse page: the companies credited as the animation studio of the most
/// anime in the five years before the export.
library;

import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

/// How many studios the list has, and how many years it looks back.
const moTopStudiosLimit = 10;
const moTopStudiosYears = 5;

/// `[{id, name, name_cn, works}]`, most works first (ties: smaller id first). [dumpDate] is `YYYY-MM-DD`; works are
/// anime first aired from the same day [moTopStudiosYears] years before up to [dumpDate]. Only studios that are
/// persons (with an id) count; NSFW subjects don't.
List<Map<String, Object?>> moTopStudios(Database db, String dumpDate, {int limit = moTopStudiosLimit}) {
  final since = moTopStudiosSince(dumpDate);
  if (since == null) return const [];
  return [
    for (final r in db.select('''
      SELECT c.person_id AS id, p.name AS name, p.name_cn AS name_cn, COUNT(DISTINCT c.subject_id) AS works
      FROM subject_credits c
      JOIN subjects s ON s.id = c.subject_id
      JOIN persons p ON p.id = c.person_id
      WHERE c.kind = 'studio' AND c.person_id IS NOT NULL AND s.nsfw = 0 AND s.date >= ? AND s.date <= ?
      GROUP BY c.person_id
      ORDER BY works DESC, c.person_id
      LIMIT ?''', [since, dumpDate, limit]))
      {'id': r['id'], 'name': r['name'], 'name_cn': r['name_cn'] ?? '', 'works': r['works']},
  ];
}

/// The first day counted: [dumpDate] minus [moTopStudiosYears] years (`2026-12-08` → `2021-12-08`).
String? moTopStudiosSince(String dumpDate) {
  final m = RegExp(r'^(\d{4})(-\d{2}-\d{2})$').firstMatch(dumpDate);
  if (m == null) return null;
  return '${int.parse(m[1]!) - moTopStudiosYears}${m[2]}';
}

/// The stored list (`meta.top_studios`, written at import), or computed now for a catalog built before it was
/// stored.
List<Map<String, Object?>> moStoredTopStudios(Database db) {
  final rows = db.select("SELECT key, value FROM meta WHERE key IN ('top_studios', 'dump_date')");
  final m = {for (final r in rows) r['key'] as String: r['value'] as String};
  final stored = m['top_studios'];
  if (stored != null) {
    try {
      return [for (final i in jsonDecode(stored) as List) (i as Map).cast<String, Object?>()];
    } catch (_) {}
  }
  final date = m['dump_date'];
  return date == null ? const [] : moTopStudios(db, date);
}
