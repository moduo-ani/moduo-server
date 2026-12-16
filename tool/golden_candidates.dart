/// Helps label the search golden set: for each work name, lists the subjects whose normalized
/// name equals it (optionally only those first aired in a given month window), plus the top
/// search results — so the expected id can be picked independently of the ranking.
///
/// ```
/// dart run tool/golden_candidates.dart --db build/catalog-2026-11-10.db names.tsv
/// ```
/// `names.tsv`: one work per line, `name<TAB>yyyy-mm` (the month is optional).
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/search/search.dart';
import 'package:sqlite3/sqlite3.dart';

void main(List<String> argv) {
  final a = (ArgParser()..addOption('db', mandatory: true)).parse(argv);
  moLoadSqlite();
  final db = sqlite3.open(a['db'] as String, mode: OpenMode.readOnly);
  final n = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
  final search = MoCatalogSearch(db, normalizer: n);
  for (final line in File(a.rest.single).readAsLinesSync()) {
    if (line.trim().isEmpty) continue;
    final parts = line.split('\t');
    final name = parts[0].trim();
    final month = parts.length > 1 ? parts[1].trim() : '';
    final norm = n.normalize(name).text;
    final exact = db.select(
        'SELECT DISTINCT s.id, s.name_cn, s.name, s.date, s.platform_name FROM aliases a JOIN subjects s ON s.id = a.subject_id WHERE a.norm = ?',
        [norm]);
    final inWindow = [
      for (final r in exact)
        if (month.isEmpty || _near(r['date'] as String?, month)) r,
    ];
    final top = search.search(name, limit: 3);
    final pick = inWindow.length == 1 ? inWindow.first['id'] : null;
    stdout.writeln([
      name,
      month,
      pick ?? '?',
      'exact=${[for (final r in exact) '${r['id']}:${r['date']}'].join(',')}',
      'top=${[for (final h in top) '${h.id}:${h.nameCn.isEmpty ? h.name : h.nameCn}:${h.date}'].join(' | ')}',
    ].join('\t'));
  }
  db.dispose();
}

/// The air date is within two months of [month] (`yyyy-mm`).
bool _near(String? date, String month) {
  if (date == null || date.length < 7) return false;
  int ym(String s) => int.parse(s.substring(0, 4)) * 12 + int.parse(s.substring(5, 7));
  return (ym(date) - ym(month)).abs() <= 2;
}
