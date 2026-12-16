/// 番剧页「关联」第二版（显示分组，关系照 Bangumi）在完整库上的真实例子（`test/fixtures/related_golden.json`）：药屋少女的呢喃和猫猫的呢喃、
/// 鬼灭之刃的总集篇、进击的巨人的完结篇、超电磁炮这样的外传系列、各家的剧场版和 OVA、国产网络动画、物语系列。
/// 没有完整库（`build/catalog-*.db`，不进 git）时跳过。
library;

import 'dart:convert';
import 'dart:io';

import 'package:moduo_match/moduo_match.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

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
  final golden = jsonDecode(File('test/fixtures/related_golden.json').readAsStringSync()) as Map<String, Object?>;

  group('真实例子', () {
    late Database db;
    late MoCatalog c;
    setUpAll(() {
      moLoadSqlite();
      db = sqlite3.open(catalog!.path, mode: OpenMode.readOnly);
      c = MoCatalog(db);
    });
    tearDownAll(() => db.dispose());

    for (final e in (golden['cases'] as List).cast<Map<String, Object?>>()) {
      test('${e['name']}（${e['id']}）', () {
        final body = c.subject(e['id'] as int)!.body;
        expect(body['main_story'], e['main_story']);
        final groups = <String, List<int>>{};
        for (final i in (body['related'] as List).cast<Map>()) {
          groups.putIfAbsent(i['group'] as String, () => []).add(i['id'] as int);
        }
        expect(groups, (e['groups'] as Map).map((k, v) => MapEntry(k as String, (v as List).cast<int>())));
        // 组按固定顺序出现。
        final order = [for (final g in groups.keys) moRelatedGroupOrder.indexOf(g)];
        expect(order, orderedEquals([...order]..sort()));
        // 关系照 Bangumi：直接关联的关系名原样带着，不是直接关联的为 null；series 照旧是含它自己的整条前传续集线。
        final bgm = {for (final r in (body['relations'] as List).cast<Map>()) r['id']: r['relation']};
        for (final i in (body['related'] as List).cast<Map>()) {
          expect(i['relation'], bgm[i['id']], reason: '${i['id']}');
        }
        expect([for (final s in body['series'] as List) (s as Map)['id']], contains(e['id']));
      });
    }

    test('药屋少女的呢喃：猫猫的呢喃不进正篇线，放在剧场版后面', () {
      final related = (c.subject(420628)!.body['related'] as List).cast<Map>();
      final groups = [for (final i in related) i['group']];
      expect(related.firstWhere((i) => i['id'] == 461203)['group'], moGroupExtra);
      expect(groups.indexOf(moGroupMovie), lessThan(groups.indexOf(moGroupExtra)));
      expect(related.firstWhere((i) => i['id'] == 461203)['relation'], '衍生', reason: '关系名照 Bangumi');
    });
  }, skip: catalog == null ? '没有完整库（build/catalog-*.db）' : false);
}
