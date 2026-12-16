/// 认番金标：真实清单 81 组走 `/v1/match` 的那套逻辑，认错 0、自动认对不少于 75（docs/服务端刮削-摸底与方案.md 第 7 节）。
/// 没有建好的完整库（`build/catalog-*.db`，不进 git）时跳过。用仓库里的改正表。
library;

import 'dart:convert';
import 'dart:io';

import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/match/match_golden.dart';
import 'package:moduo_server/match/match_service.dart';
import 'package:moduo_server/match/overrides.dart';
import 'package:moduo_server/search/search.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// 验收线：认错 0，自动认对不少于 75（搬过来之前客户端的成绩）。
const _minAutoRight = 75;

File? _latestCatalog() {
  final dir = Directory('build');
  if (!dir.existsSync()) return null;
  final dbs = [
    for (final f in dir.listSync())
      if (f is File && RegExp(r'catalog-\d{4}-\d{2}-\d{2}\.db$').hasMatch(f.path)) f,
  ]..sort((a, b) => a.path.compareTo(b.path));
  return dbs.isEmpty ? null : dbs.last;
}

void main() {
  final catalog = _latestCatalog();
  test('认番金标：认错 0，自动认对不少于 75', () async {
    moLoadSqlite();
    final db = sqlite3.open(catalog!.path, mode: OpenMode.readOnly);
    addTearDown(db.dispose);
    final n = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    final c = MoCatalog(db);
    final service = MoMatchService(normalizer: n, overrides: MoMatchOverridesFile(File('data/match-overrides.tsv'), n, exists: (id) => c.subject(id) != null));
    final golden = jsonDecode(File('test/fixtures/match_golden.json').readAsStringSync()) as List;
    final r = await moRunMatchGolden(service, c, MoCatalogSearch(db, normalizer: n), golden);
    expect(r.total, 81);
    expect(r.wrong, isEmpty);
    expect(r.autoRight, greaterThanOrEqualTo(_minAutoRight), reason: r.changed.join('\n'));
  }, skip: catalog == null ? '没有完整资料库（build/catalog-*.db），跳过' : false, timeout: const Timeout(Duration(minutes: 3)));
}
