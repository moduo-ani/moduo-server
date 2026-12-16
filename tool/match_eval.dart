/// 跑认番金标（`test/fixtures/match_golden.json`）：对完整库逐组认一遍，和期望比。认错的、和期望不同的都列出来。
/// 改正表默认用 `data/match-overrides.tsv`。
///
/// ```
/// dart run tool/match_eval.dart --db build/catalog-2026-11-10.db
/// ```
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/match/match_golden.dart';
import 'package:moduo_server/match/match_service.dart';
import 'package:moduo_server/match/overrides.dart';
import 'package:moduo_server/search/search.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

Future<void> main(List<String> argv) async {
  final a = (ArgParser()
        ..addOption('db', mandatory: true)
        ..addOption('golden', defaultsTo: p.join('test', 'fixtures', 'match_golden.json'))
        ..addOption('overrides', defaultsTo: p.join('data', 'match-overrides.tsv')))
      .parse(argv);
  moLoadSqlite();
  final db = sqlite3.open(a['db'] as String, mode: OpenMode.readOnly);
  final n = MoNormalizer(t2s: moLoadT2s(File(p.join('data', 'TSCharacters.txt'))));
  final catalog = MoCatalog(db);
  final service = MoMatchService(
      normalizer: n, overrides: MoMatchOverridesFile(File(a['overrides'] as String), n, exists: (id) => catalog.subject(id, withSeries: false) != null, log: stdout.writeln));
  final golden = jsonDecode(File(a['golden'] as String).readAsStringSync()) as List;
  final r = await moRunMatchGolden(service, catalog, MoCatalogSearch(db, normalizer: n), golden);
  stdout.writeln('认番 ${service.version}：${r.total} 组，${r.byState}');
  stdout.writeln('  期望自动认出、认对了：${r.autoRight}；期望待确认、也待确认：${r.pendingSame}');
  stdout.writeln('  认错：${r.wrong.length}');
  for (final w in r.wrong) {
    stdout.writeln('    $w');
  }
  stdout.writeln('  和期望不同（不算错）：${r.changed.length}');
  for (final c in r.changed) {
    stdout.writeln('    $c');
  }
  db.dispose();
  if (r.wrong.isNotEmpty) exitCode = 1;
}
