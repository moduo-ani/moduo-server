/// Extra aliases beyond the Bangumi export: the hand-kept table in the repository
/// (`data/aliases-manual.tsv`). bangumi-data titles are merged in `bangumi_data.dart`.
///
/// Every alias row records where it came from (`aliases.source`: bangumi / bangumi-data / manual).
/// A spelling the subject already has is not added twice; earlier sources win.
library;

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

class MoManualAlias {
  const MoManualAlias(this.subjectId, this.alias, this.note);
  final int subjectId;
  final String alias;
  final String note;
}

/// `id<TAB>alias<TAB>note` per line; `#` starts a comment line; blank lines are skipped.
/// Malformed lines throw, so a typo in the table fails the import instead of being ignored.
List<MoManualAlias> moReadManualAliases(String text) {
  final out = <MoManualAlias>[];
  var n = 0;
  for (final raw in text.split('\n')) {
    n++;
    final line = raw.replaceAll('\r', '');
    if (line.trim().isEmpty || line.trimLeft().startsWith('#')) continue;
    final parts = line.split('\t');
    final id = int.tryParse(parts[0].trim());
    if (parts.length < 2 || id == null || id <= 0 || parts[1].trim().isEmpty) {
      throw FormatException('手工别名表第 $n 行格式不对（要 id<TAB>别名<TAB>说明）', line);
    }
    out.add(MoManualAlias(id, parts[1].trim(), parts.length > 2 ? parts.sublist(2).join('\t').trim() : ''));
  }
  return out;
}

/// Inserts one alias (no-op when the subject already has this normalized spelling). Returns
/// whether a row was added. Keeps `alias_fts` in step when [fts] is true (only after the FTS
/// table exists, i.e. for changes to a finished catalog).
bool moInsertAlias(Database db, MoNormalizer normalizer, int subjectId, String text,
    {required String kind, required String source, bool fts = false}) {
  final t = text.trim();
  if (t.isEmpty) return false;
  final n = normalizer.normalize(t);
  if (n.text.isEmpty) return false;
  db.execute('INSERT OR IGNORE INTO aliases(subject_id, alias, norm, kind, season, source) VALUES(?,?,?,?,?,?)',
      [subjectId, t, n.text, kind, n.season, source]);
  if (db.updatedRows == 0) return false;
  if (fts) db.execute('INSERT INTO alias_fts(rowid, norm) VALUES(?, ?)', [db.lastInsertRowId, n.text]);
  return true;
}

/// Adds the manual aliases of subjects in [anime]; ids not in the catalog are reported.
({int added, List<int> unknown}) moAddManualAliases(Database db, List<MoManualAlias> rows, Set<int> anime, MoNormalizer normalizer,
    {bool fts = false}) {
  var added = 0;
  final unknown = <int>[];
  for (final r in rows) {
    if (!anime.contains(r.subjectId)) {
      unknown.add(r.subjectId);
      continue;
    }
    if (moInsertAlias(db, normalizer, r.subjectId, r.alias, kind: 'manual', source: 'manual', fts: fts)) added++;
  }
  return (added: added, unknown: unknown);
}
