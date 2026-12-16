/// 条目接口的「关联」字段（番剧页-关联方案 R1）：关系项的作品类型、日期、集数、海报，和整条线 `series`。
/// 用一个造出来的小库：前传 → 本作 → 续集 → 剧场版 → 第三季，加一个环、一个成人向条目、一部番外篇。
library;

import 'package:moduo_match/moduo_match.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/schema.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/match/match_catalog.dart';
import 'package:moduo_server/search/search.dart';
import 'package:moduo_server/state/changes.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Database _db() {
  final db = sqlite3.openInMemory();
  for (final s in moCatalogSchema) {
    db.execute(s);
  }
  db.execute("INSERT INTO meta(key, value) VALUES('schema_version', '$moCatalogSchemaVersion')");
  void subject(int id, String name, String platform, String? date, int eps, {bool nsfw = false}) => db.execute(
      'INSERT INTO subjects(id, name, name_cn, platform_name, date, eps, nsfw) VALUES(?, ?, ?, ?, ?, ?, ?)',
      [id, name, '$name（中）', platform, date, eps, nsfw ? 1 : 0]);
  void rel(int a, int b, int type) => db.execute('INSERT INTO relations(subject_id, related_id, relation_type, ord) VALUES(?, ?, ?, 0)', [a, b, type]);
  subject(1, 'S1', 'TV', '2015-04-01', 12);
  subject(2, 'S2', 'TV', '2017-04-01', 12);
  subject(3, 'Movie', '剧场版', '2018-08-01', 1);
  subject(4, 'S3', 'TV', '2020-10-01', 13);
  subject(5, 'OVA', 'OVA', '2016-01-01', 2);
  subject(6, 'Adult', 'OVA', '2019-01-01', 1, nsfw: true);
  subject(7, 'NoDate', 'TV', null, 0);
  // 线：1 ⇄ 2 ⇄ 3 ⇄ 4；4 的续集又指回 1（环）。番外篇和成人向挂在 2 上。7 是 4 的续集，没有日期。
  rel(1, 2, 3);
  rel(2, 1, 2);
  rel(2, 3, 3);
  rel(3, 2, 2);
  rel(3, 4, 3);
  rel(4, 3, 2);
  rel(4, 1, 3);
  rel(4, 7, 3);
  rel(7, 4, 2);
  rel(2, 5, 6);
  rel(5, 2, 12);
  rel(2, 6, 3);
  rel(6, 2, 2);
  for (final i in moCatalogIndexes) {
    db.execute(i);
  }
  return db;
}

List<Object?> _ids(Object? list) => [for (final i in list as List) (i as Map)['id']];

void main() {
  setUpAll(moLoadSqlite);

  test('关系项多了作品类型、开播日期、集数、海报；原有字段不变', () {
    final db = _db();
    addTearDown(db.dispose);
    final c = MoCatalog(db, posterOf: (id) => id == 3 ? 'p/3/0123456789ab' : null);
    final body = c.subject(2)!.body;
    final rel = (body['relations'] as List).cast<Map>();
    final movie = rel.firstWhere((r) => r['id'] == 3);
    expect(movie, {
      'id': 3,
      'relation_type': 3,
      'relation': '续集',
      'name': 'Movie',
      'name_cn': 'Movie（中）',
      'nsfw': false,
      'platform': '剧场版',
      'date': '2018-08-01',
      'eps': 1,
      'poster': 'p/3/0123456789ab',
    });
    expect(rel.firstWhere((r) => r['id'] == 1)['poster'], isNull);
  });

  test('整条线：两头都走到底，含自己，按开播日期排（没有日期的最后），环只走一次', () {
    final db = _db();
    addTearDown(db.dispose);
    final c = MoCatalog(db);
    // 成人向的 6 是 2 的续集，单个取条目时照常回（带 nsfw），客户端按设置滤。整条线照 Bangumi 的前传续集，剧场版、OVA 也在。
    expect(_ids(c.subject(2)!.body['series']), [1, 2, 3, 6, 4, 7]);
    expect(_ids(c.subject(4)!.body['series']), [1, 2, 3, 6, 4, 7]);
    final s1 = (c.subject(1)!.body['series'] as List).cast<Map>().first;
    expect(s1.keys.toSet(), {'id', 'name', 'name_cn', 'platform', 'date', 'eps', 'poster', 'nsfw'});
    // 没有前传续集的：只有自己。
    expect(_ids(c.subject(5)!.body['series']), [5]);
  });

  test('显示分组：番外（OVA，记了主线故事 2）的页面，正篇整条排最前，不含自己；线上的剧场版、OVA 也给', () {
    final db = _db();
    addTearDown(db.dispose);
    final c = MoCatalog(db);
    expect(c.subject(2)!.body['main_story'], isTrue);
    final ova = c.subject(5)!.body;
    expect(ova['main_story'], isFalse);
    expect([for (final i in ova['related'] as List) ((i as Map)['id'], i['group'], i['relation'])],
        [(1, 'main', null), (2, 'main', '主线故事'), (4, 'main', null), (7, 'main', null), (3, 'movie', null), (6, 'extra', null)]);
    // 剧场版 3：沿它自己记的前传续集找到最近的正篇（2），正篇就是那条线上的。
    final movie = c.subject(3)!.body;
    expect(movie['main_story'], isFalse);
    expect([for (final i in movie['related'] as List) ((i as Map)['id'], i['group'])], [(1, 'main'), (2, 'main'), (4, 'main'), (7, 'main'), (6, 'extra')]);
  });

  test('第二季的页面：前传 → 后续 → 剧场版 → 番外，每项带分组', () {
    final db = _db();
    addTearDown(db.dispose);
    final related = (MoCatalog(db, posterOf: (id) => id == 3 ? 'p/3/0123456789ab' : null).subject(2)!.body['related'] as List).cast<Map>();
    expect([for (final i in related) (i['id'], i['group'])], [(1, 'prequel'), (4, 'sequel'), (7, 'sequel'), (3, 'movie'), (5, 'extra'), (6, 'extra')]);
    expect(related.firstWhere((i) => i['id'] == 3), {
      'id': 3,
      'name': 'Movie',
      'name_cn': 'Movie（中）',
      'platform': '剧场版',
      'date': '2018-08-01',
      'eps': 1,
      'poster': 'p/3/0123456789ab',
      'nsfw': false,
      'relation': '续集',
      'group': 'movie',
    });
    // 线上不是直接关联的没有关系名。
    expect(related.firstWhere((i) => i['id'] == 4)['relation'], isNull);
    expect(related.firstWhere((i) => i['id'] == 6)['nsfw'], isTrue);
  });

  test('成人向开关（部署级）关着时：关系项和整条线里都没有成人向条目', () {
    final db = _db();
    addTearDown(db.dispose);
    final c = MoCatalog(db, allowNsfw: false);
    final body = c.subject(2)!.body;
    expect(_ids(body['series']), [1, 2, 3, 4, 7]);
    expect(_ids(body['relations']), isNot(contains(6)));
    expect(_ids(body['related']), isNot(contains(6)));
  });

  test('整条线最多 30 部（广度优先，近的先收）', () {
    final db = _db();
    addTearDown(db.dispose);
    for (var i = 100; i < 140; i++) {
      db.execute("INSERT INTO subjects(id, name, platform_name, date) VALUES(?, 'x', 'TV', ?)", [i, '2030-01-${(i % 28 + 1).toString().padLeft(2, '0')}']);
      db.execute('INSERT INTO relations(subject_id, related_id, relation_type) VALUES(?, ?, 3)', [i == 100 ? 7 : i - 1, i]);
    }
    final line = _ids(MoCatalog(db).subject(2)!.body['series']);
    expect(line.length, moSeriesMax);
    expect(line, containsAll([1, 2, 3, 4, 6, 7, 100]));
    expect(line, isNot(contains(139)));
  });

  test('客户端换形状以后直接能归类：第二季的页面', () {
    final db = _db();
    addTearDown(db.dispose);
    final v0 = moModuoSubject(MoCatalog(db).subject(2)!.body, Uri.parse('https://img.example'));
    final related = v0['mo_related'] as Map;
    final g = moRelatedGroups(
      subjectId: 2,
      relations: [for (final r in related['relations'] as List) MoRelatedItem.fromJson((r as Map).cast())],
      series: [for (final r in related['series'] as List) MoRelatedItem.fromJson((r as Map).cast())],
      includeNsfw: false,
    );
    expect([for (final i in g.prequels) i.id], [1]);
    expect([for (final i in g.sequels) i.id], [4, 7]);
    expect([for (final i in g.movies) i.id], [3]);
    expect([for (final i in g.others) i.id], [5]);
  });

  test('认番读的条目和关联不带整条线，结果和以前一样', () async {
    final db = _db();
    addTearDown(db.dispose);
    final c = MoCatalog(db);
    expect(c.subject(2, withSeries: false)!.body.containsKey('series'), isFalse);
    final m = MoServerMatchCatalog(c, MoCatalogSearch(db, normalizer: MoNormalizer()), nsfw: true);
    final rel = await m.relations(2);
    expect([for (final r in rel) (r.id, r.relation)], [(1, '前传'), (3, '续集'), (5, '番外篇'), (6, '续集')]);
    for (final r in rel) {
      expect(r.toJson().keys.toSet(), {'id', 'relation', 'type', 'name'});
    }
    expect((await m.subject(2))!.displayName, 'S2（中）');
  });

  test('变更记录：整条线上别的条目改了名，线上每一部都算变了', () {
    final db = _db();
    addTearDown(db.dispose);
    final aux = sqlite3.openInMemory();
    addTearDown(aux.dispose);
    aux.execute('CREATE TABLE state(key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    final log = MoChangeLog(aux);
    final c = MoCatalog(db);
    log.record(c);
    db.execute("UPDATE subjects SET name_cn = '改' WHERE id = 1");
    final r = log.record(c);
    // 1 自己、线上的 2 3 4 6 7（series 里带着名字）；番外 5 的 related 里带着它所属的正篇 1。
    expect(log.changes(1, [1, 2, 3, 4, 5, 6, 7]).changed, [1, 2, 3, 4, 5, 6, 7]);
    expect(r.changed, 7);
  });
}
