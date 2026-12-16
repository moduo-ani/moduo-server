/// Search quality on the full catalog: runs `test/fixtures/golden.json` and checks the
/// acceptance line. Skipped when no full catalog is built (`build/catalog-*.db`, not in git).
library;

import 'dart:convert';
import 'dart:io';

import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/search/golden.dart';
import 'package:moduo_server/search/search.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';


/// Proposed acceptance line (the lead decides): first hit ≥ 90%, top three ≥ 92%.
const _minTop1 = 0.90;
const _minTop3 = 0.92;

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
  test('金标：第一条命中和前三条命中不低于验收线', () {
    moLoadSqlite();
    final db = sqlite3.open(catalog!.path, mode: OpenMode.readOnly);
    addTearDown(db.dispose);
    final n = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    final golden = jsonDecode(File('test/fixtures/golden.json').readAsStringSync()) as Map<String, Object?>;
    final r = moRunGolden(db, n, golden);
    expect(r.total, greaterThanOrEqualTo(100));
    expect(r.top1 / r.total, greaterThanOrEqualTo(_minTop1), reason: r.misses.join('\n'));
    expect(r.top3 / r.total, greaterThanOrEqualTo(_minTop3), reason: r.misses.join('\n'));
  }, skip: catalog == null ? '没有完整资料库（build/catalog-*.db），跳过' : false, timeout: const Timeout(Duration(minutes: 3)));

  test('带不带 NSFW，其余条目的先后一样（金标的词，加上用 NSFW 条目名字开头搜的词）', () {
    moLoadSqlite();
    final db = sqlite3.open(catalog!.path, mode: OpenMode.readOnly);
    addTearDown(db.dispose);
    final search = MoCatalogSearch(db, normalizer: MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt'))));
    final golden = jsonDecode(File('test/fixtures/golden.json').readAsStringSync()) as Map<String, Object?>;
    final queries = [
      for (final it in golden['items'] as List) (it as Map)['q'] as String,
      for (final r in db.select("SELECT name_cn, name FROM subjects WHERE nsfw = 1 ORDER BY collects DESC, id LIMIT 30"))
        ((r['name_cn'] as String).isNotEmpty ? r['name_cn'] as String : r['name'] as String).runes.take(4).map(String.fromCharCode).join(),
    ];
    var withNsfw = 0;
    for (final q in queries) {
      final all = search.query(q, limit: 1 << 20, includeNsfw: true).hits;
      final plain = search.query(q, limit: 1 << 20, includeNsfw: false).hits;
      if (all.any((h) => h.nsfw)) withNsfw++;
      expect([for (final h in plain) h.id], [for (final h in all) if (!h.nsfw) h.id], reason: q);
    }
    expect(withNsfw, greaterThan(10), reason: '要有足够多的词真的搜到 NSFW 条目，测试才有意义');
  }, skip: catalog == null ? '没有完整资料库（build/catalog-*.db），跳过' : false, timeout: const Timeout(Duration(minutes: 3)));
}
