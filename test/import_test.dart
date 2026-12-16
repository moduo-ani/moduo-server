import 'dart:convert';
import 'dart:io';

import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/check.dart';
import 'package:moduo_server/catalog/importer.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/studios.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/catalog/zip_lines.dart';
import 'package:moduo_server/search/search.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// 用小样本（真实导出里摘的 50 部动画，见 test/fixtures/README.md）测导入、自检和搜索。
void main() {
  late Directory out;
  late MoImportResult result;
  late Database db;

  setUpAll(() async {
    moLoadSqlite();
    expect(moSqliteCapabilities().trigram, isTrue, reason: '需要支持 FTS5 trigram 的 SQLite');
    out = await Directory.systemTemp.createTemp('moduo_catalog');
    result = await moImportCatalog(MoImportOptions(
      archive: File('test/fixtures/mini-dump.zip'),
      bangumiData: File('test/fixtures/bangumi-data-mini.json'),
      outDir: out,
      dumpDate: '2026-11-10',
      check: const MoCheckOptions(minSubjects: 10),
    ));
    db = sqlite3.open(result.dbFile.path, mode: OpenMode.readOnly);
  });

  tearDownAll(() async {
    db.dispose();
    await out.delete(recursive: true);
  });

  int count(String sql, [List<Object?> args = const []]) => db.select(sql, args).first.columnAt(0) as int;

  test('zip 里的成员按行流式读出', () async {
    final zip = await MoZipReader.open(File('test/fixtures/mini-dump.zip'));
    expect(zip.entries.keys, containsAll(moRequiredMembers));
    // 50 部动画，加上其中几部改编自的轻小说（判断轻小说改用）。
    expect(await (await zip.lines('subject.jsonlines')).length, 56);
    expect(() => MoZipReader.open(File('test/fixtures/bangumi-data-mini.json')), throwsA(isA<MoZipFormatException>()));
  });

  test('导入：条目、章节、关系、别名、站点 id 的数量，库名带导出日期，自检通过', () {
    expect(result.ok, isTrue, reason: result.problems.join('；'));
    expect(result.dbFile.path, endsWith('catalog-2026-11-10.db'));
    expect(result.subjects, 50);
    expect(count('SELECT COUNT(*) FROM subjects'), 50);
    expect(count('SELECT COUNT(*) FROM episodes'), result.episodes);
    expect(result.episodes, greaterThan(100));
    expect(count('SELECT COUNT(*) FROM relations'), result.relations);
    expect(result.aliases, greaterThan(result.subjects));
    expect(result.bangumiDataMatched, greaterThan(20));
    expect(db.select("SELECT value FROM meta WHERE key = 'dump_date'").first['value'], '2026-11-10');
    expect(db.select("SELECT value FROM meta WHERE key = 'attribution'").first['value'], contains('CC BY-SA 3.0'));
  });

  test('样本条目 400602：名字、话数、放送日期和星期、平台；本篇的 ep 从 1 起；蜜柑 id', () {
    final s = db.select('SELECT * FROM subjects WHERE id = 400602').first;
    expect(s['name_cn'], '葬送的芙莉莲');
    expect(s['name'], '葬送のフリーレン');
    expect(s['platform_name'], 'TV');
    expect(s['eps'], 28);
    expect(s['date'], '2023-09-29');
    expect(s['air_weekday'], 5);
    expect(s['collects'] as int, greaterThan(1000));
    final eps = db.select('SELECT sort, ep FROM episodes WHERE subject_id = 400602 AND type = 0 ORDER BY sort');
    expect(eps.first['ep'], 1.0);
    expect(eps.length, 28);
    expect(db.select("SELECT site_id FROM sites WHERE subject_id = 400602 AND site = 'mikan'").first['site_id'], '3141');
    expect(count('SELECT COUNT(*) FROM subjects WHERE id = 537738'), 1);
  });

  test('关系只留两头都是动画的；别名表里有中文名、原名和 infobox 的别名', () {
    expect(count('SELECT COUNT(*) FROM relations r LEFT JOIN subjects s ON s.id = r.related_id WHERE s.id IS NULL'), 0);
    final kinds = {for (final r in db.select('SELECT DISTINCT kind FROM aliases WHERE subject_id = 400602')) r['kind']};
    expect(kinds, containsAll(['name_cn', 'name', 'alias']));
  });

  test('搜索验收：「芙莉莲」第一条是 400602；原名、罗马字、季数写法、短词、错一个字', () {
    final s = MoCatalogSearch(db);
    expect(s.search('芙莉莲').first.id, 400602);
    expect(s.search('葬送のフリーレン').first.id, 400602);
    expect(s.search('Sousou no Frieren').first.id, 400602);
    expect(s.search('薬屋のひとりごと 第2期').first.id, 486347);
    expect(s.search('药屋少女的呢喃 Season 2').first.id, 486347);
    expect(s.search('某暗部').first.id, 537738);
    expect(s.search('葬送的芙丽莲').first.id, 400602, reason: '错一个字靠三元组');
    expect(s.search('芙莉').map((h) => h.id), contains(400602), reason: '两个字靠扫别名表');
    expect(s.search('！？'), isEmpty);
    expect(s.search('完全不存在的名字XYZ'), isEmpty);
  });

  test('自检没通过（条目太少）：报出原因，新库不换上', () async {
    final o2 = await Directory.systemTemp.createTemp('moduo_catalog_bad');
    addTearDown(() => o2.delete(recursive: true));
    final r = await moImportCatalog(MoImportOptions(
      archive: File('test/fixtures/mini-dump.zip'),
      outDir: o2,
      dumpDate: '2026-11-10',
      check: const MoCheckOptions(minSubjects: 10000, samples: [400602, 1]),
    ));
    expect(r.ok, isFalse);
    expect(r.problems.join(), contains('少于 10000'));
    expect(r.problems.join(), contains('样本条目 1 不在库里'));
    expect(File('${o2.path}/catalog-2026-11-10.db').existsSync(), isFalse);
  });

  test('带上随仓库的繁简表：繁体名查得到简体条目', () async {
    final t2s = moLoadT2s(File('data/TSCharacters.txt'));
    expect(t2s.length, greaterThan(3000));
    final n = MoNormalizer(t2s: t2s);
    final o2 = await Directory.systemTemp.createTemp('moduo_catalog_t2s');
    addTearDown(() => o2.delete(recursive: true));
    final r = await moImportCatalog(MoImportOptions(
      archive: File('test/fixtures/mini-dump.zip'),
      outDir: o2,
      dumpDate: '2026-11-10',
      normalizer: n,
      check: const MoCheckOptions(minSubjects: 10),
    ));
    final db2 = sqlite3.open(r.dbFile.path, mode: OpenMode.readOnly);
    addTearDown(db2.dispose);
    final s = MoCatalogSearch(db2, normalizer: n);
    expect(s.search('葬送的芙莉蓮').first.id, 400602);
    expect(s.search('藥屋少女的呢喃').first.id, 420628);
  });

  test('人物、角色和它们的关系：只留和这些动画有关的；数量写进 meta', () {
    expect(result.persons, greaterThan(1000));
    expect(result.characters, greaterThan(500));
    expect(count('SELECT COUNT(*) FROM persons'), result.persons);
    expect(count('SELECT COUNT(*) FROM characters'), result.characters);
    expect(count('SELECT COUNT(*) FROM subject_persons'), result.subjectPersons);
    expect(count('SELECT COUNT(*) FROM subject_characters'), result.subjectCharacters);
    expect(count('SELECT COUNT(*) FROM character_casts'), result.casts);
    expect(count('SELECT COUNT(*) FROM subject_persons x LEFT JOIN subjects s ON s.id = x.subject_id WHERE s.id IS NULL'), 0);
    expect(count('SELECT COUNT(*) FROM subject_persons x LEFT JOIN persons p ON p.id = x.person_id WHERE p.id IS NULL'), 0);
    expect(count('SELECT COUNT(*) FROM character_casts k LEFT JOIN characters c ON c.id = k.character_id WHERE c.id IS NULL'), 0);
    expect(db.select("SELECT value FROM meta WHERE key = 'persons'").first['value'], '${result.persons}');
    expect(db.select("SELECT value FROM meta WHERE key = 'attribution'").first['value'], contains('人物和角色'));
    expect(db.select("SELECT value FROM meta WHERE key = 'schema_version'").first['value'], '5');
  });

  test('样本条目 400602：导演、制作公司、原作类型、季度、评分分布、各状态收藏人数', () {
    final s = db.select('SELECT * FROM subjects WHERE id = 400602').first;
    expect(s['season'], '2023-10', reason: '2023-09-29 开播，算 10 月番');
    expect(s['source_type'], 'manga');
    expect(s['source_basis'], 'meta_tags');
    final rating = (jsonDecode(s['rating_count'] as String) as List).cast<int>();
    expect(rating, hasLength(10));
    expect(rating.fold<int>(0, (a, v) => a + v), s['rating_total']);
    expect([s['wish'], s['collect'], s['doing'], s['on_hold'], s['dropped']], [7209, 55818, 11935, 2087, 779]);
    expect((s['wish'] as int) + (s['collect'] as int) + (s['doing'] as int) + (s['on_hold'] as int) + (s['dropped'] as int), s['collects']);
    final credits = db.select('SELECT kind, person_id, name FROM subject_credits WHERE subject_id = 400602 ORDER BY kind, ord');
    expect([for (final r in credits) '${r['kind']}:${r['name']}'], ['director:斎藤圭一郎', 'studio:MADHOUSE']);
    expect(credits.every((r) => r['person_id'] != null), isTrue);
  });

  test('角色和声优：芙莉莲是主角，原版是种崎敦美；人物资料表的字段', () {
    final c = db.select("SELECT c.*, sc.type FROM subject_characters sc JOIN characters c ON c.id = sc.character_id WHERE sc.subject_id = 400602 AND c.name_cn = '芙莉莲'").first;
    expect(c['type'], 1);
    expect(c['role'], 1);
    expect(jsonDecode(c['aliases'] as String), contains('Frieren'));
    final cast = db.select('SELECT p.* FROM character_casts k JOIN persons p ON p.id = k.person_id WHERE k.subject_id = 400602 AND k.character_id = ? AND k.type = 0', [c['id']]).first;
    expect(cast['name_cn'], '种崎敦美');
    expect(cast['gender'], '女');
    expect([cast['birth_year'], cast['birth_month'], cast['birth_day']], [1990, 9, 27]);
    expect(cast['blood_type'], 'A');
    expect(jsonDecode(cast['career'] as String), contains('seiyu'));
    final studio = db.select('SELECT * FROM persons WHERE id = 603').first;
    expect(studio['type'], 2);
  });

  test('原作类型：药屋少女是轻小说改；没有官方标签的用用户标签；推不出的是空', () {
    for (final id in [420628, 486347, 568244]) {
      expect(db.select('SELECT source_type FROM subjects WHERE id = ?', [id]).first['source_type'], 'light_novel', reason: '$id');
    }
    expect(db.select('SELECT source_type, source_basis FROM subjects WHERE id = 158003').first.values, ['manga', 'tags']);
    expect(db.select('SELECT source_type, source_basis FROM subjects WHERE id = 495007').first.values, [null, null]);
    expect(count("SELECT COUNT(*) FROM subjects WHERE source_type IS NOT NULL AND source_type NOT IN ('original', 'manga', 'novel', 'light_novel', 'game', 'other')"), 0);
  });

  test('常见制作公司：导出前五年里当动画制作最多的公司，存进 meta；成人向不算；从五年前的同一天算起', () {
    final stored = jsonDecode(db.select("SELECT value FROM meta WHERE key = 'top_studios'").first['value'] as String) as List;
    expect(stored, isNotEmpty);
    expect(stored.length, lessThanOrEqualTo(moTopStudiosLimit));
    final works = [for (final s in stored) (s as Map)['works'] as int];
    expect(works, [...works]..sort((a, b) => b.compareTo(a)), reason: '作品多的在前');
    expect(stored.cast<Map>().map((s) => s['id']), contains(603), reason: 'MADHOUSE（芙莉莲 2023 年）');
    expect(moTopStudios(db, '2026-11-10'), stored, reason: '存的和现算的一样');
    expect(moTopStudiosSince('2026-12-08'), '2021-12-08');
    expect(moTopStudiosSince('2026'), isNull);
    expect(moTopStudios(db, '2023-01-01').cast<Map>().map((s) => s['id']), isNot(contains(603)), reason: '芙莉莲 2023-09 开播，在这个日子之后');
    expect(moStoredTopStudios(db), stored);
  });

  test('导出日期从文件名里取', () {
    expect(moDumpDateOf('dump-2026-11-10.210405Z.zip'), '2026-11-10');
    expect(moDumpDateOf('whatever.zip'), isNull);
  });
}
