/// Runs the search golden set (`test/fixtures/golden.json`) against a full catalog and prints
/// first-hit / top-3 rates per category and every miss.
///
/// ```
/// dart run tool/golden_eval.dart --db build/catalog-2026-11-10.db
/// ```
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/search/golden.dart';
import 'package:sqlite3/sqlite3.dart';

void main(List<String> argv) {
  final a = (ArgParser()
        ..addOption('db', mandatory: true)
        ..addOption('golden', defaultsTo: 'test/fixtures/golden.json'))
      .parse(argv);
  moLoadSqlite();
  final db = sqlite3.open(a['db'] as String, mode: OpenMode.readOnly);
  final n = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
  final r = moRunGolden(db, n, jsonDecode(File(a['golden'] as String).readAsStringSync()) as Map<String, Object?>);
  String pct(int x, int t) => '${(x * 100 / t).toStringAsFixed(1)}%';
  stdout.writeln('共 ${r.total} 条：第一条命中 ${r.top1}（${pct(r.top1, r.total)}），前三条命中 ${r.top3}（${pct(r.top3, r.total)}）');
  for (final e in r.byCategory.entries) {
    stdout.writeln('  ${e.key}：${e.value.$1} 条，第一条 ${e.value.$2}，前三 ${e.value.$3}');
  }
  stdout.writeln('没命中第一条的：');
  for (final m in r.misses) {
    stdout.writeln('  $m');
  }
  stdout.writeln('反例（不是动画）：');
  for (final m in r.negatives) {
    stdout.writeln('  $m');
  }
  db.dispose();
}
