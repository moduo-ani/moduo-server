import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:moduo_match/moduo_match.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/api/endpoints.dart';
import 'package:moduo_server/api/health.dart';
import 'package:moduo_server/api/rate_limit.dart';
import 'package:moduo_server/api/server.dart';
import 'package:moduo_server/api/updates.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/check.dart';
import 'package:moduo_server/catalog/importer.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/match/match_catalog.dart';
import 'package:moduo_server/match/match_service.dart';
import 'package:moduo_server/match/overrides.dart';
import 'package:moduo_server/posters/posters.dart';
import 'package:moduo_server/search/search.dart';
import 'package:moduo_server/state/auxiliary.dart';
import 'package:moduo_server/state/changes.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// 接口测试：进程内起服务，临时库用小样本建；返回对照 api/openapi.yaml 校验。
void main() {
  late Directory out;
  late String dbPath;
  late Database db;
  late MoNormalizer normalizer;
  late Map<String, Object?> spec;
  var now = DateTime.utc(2026, 11, 14, 3);
  final logs = <String>[];

  setUpAll(() async {
    moLoadSqlite();
    normalizer = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    out = await Directory.systemTemp.createTemp('moduo_api');
    final r = await moImportCatalog(MoImportOptions(
      archive: File('test/fixtures/mini-dump.zip'),
      bangumiData: File('test/fixtures/bangumi-data-mini.json'),
      outDir: out,
      dumpDate: '2026-11-10',
      normalizer: normalizer,
      check: const MoCheckOptions(minSubjects: 10),
    ));
    dbPath = r.dbFile.path;
    // 把一部标成 NSFW，测过滤。
    final w = sqlite3.open(dbPath);
    w.execute('UPDATE subjects SET nsfw = 1 WHERE id = 8');
    w.dispose();
    db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    spec = _plain(loadYaml(File('api/openapi.yaml').readAsStringSync())) as Map<String, Object?>;
  });

  tearDownAll(() async {
    db.dispose();
    await out.delete(recursive: true);
  });

  setUp(() {
    now = DateTime.utc(2026, 11, 14, 3);
    logs.clear();
  });

  MoApiServer server({MoApiConfig config = const MoApiConfig()}) => MoApiServer(
        catalog: MoCatalog(db, allowNsfw: config.allowNsfw, clock: () => now),
        search: MoCatalogSearch(db, normalizer: normalizer),
        config: config,
        log: (r) => logs.add(r.toString()),
        ipOf: (r) => r.headers['x-test-ip'] ?? '198.51.100.1',
        clock: () => now,
      );

  Future<({int status, Map<String, String> headers, Object? body})> call(MoApiServer s, String method, String path,
      {Object? json, String? raw, String ua = 'Moduo/0.4.0', String ip = '198.51.100.1'}) async {
    final res = await s.handler(Request(method, Uri.parse('http://localhost$path'),
        body: raw ?? (json == null ? null : jsonEncode(json)), headers: {'user-agent': ua, 'x-test-ip': ip}));
    final text = await res.readAsString();
    return (status: res.statusCode, headers: res.headers, body: text.isEmpty ? null : jsonDecode(text));
  }

  /// 对照 openapi.yaml 里这个路径、方法、状态码的返回结构。
  void conforms(String template, String method, int status, Object? body) {
    final op = ((spec['paths'] as Map)[template] as Map)[method.toLowerCase()] as Map;
    var resp = (op['responses'] as Map)['$status'] as Map;
    if (resp[r'$ref'] != null) resp = _ref(spec, resp[r'$ref'] as String) as Map;
    final schema = ((resp['content'] as Map)['application/json'] as Map)['schema'] as Map;
    final problems = <String>[];
    _check(spec, schema, body, r'$', problems);
    expect(problems, isEmpty, reason: '$method $template $status');
  }

  test('搜索：繁体、原名都能搜到，返回带 aliases 和 match；不缓存', () async {
    final s = server();
    final r = await call(s, 'POST', '/v1/search', json: {'q': '葬送的芙莉蓮', 'limit': 5});
    expect(r.status, 200);
    conforms('/v1/search', 'POST', 200, r.body);
    final items = (r.body as Map)['items'] as List;
    expect((items.first as Map)['id'], 400602);
    expect(((items.first as Map)['match'] as Map)['tier'], 'exact');
    expect(r.headers['cache-control'], 'no-store');
    final jp = await call(s, 'POST', '/v1/search', json: {'q': '葬送のフリーレン'});
    expect((((jp.body as Map)['items'] as List).first as Map)['id'], 400602);
    final tv = await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲', 'platform': 'WEB'});
    expect(((tv.body as Map)['items'] as List).every((i) => (i as Map)['platform'] == 'WEB'), isTrue);
  });

  test('条目：字段齐全、关系、站点 id、来源地址；没在播的缓存 1 天，在播的 1 小时', () async {
    final s = server();
    final r = await call(s, 'GET', '/v1/subjects/400602');
    expect(r.status, 200);
    conforms('/v1/subjects/{id}', 'GET', 200, r.body);
    final b = r.body as Map;
    expect((b['name_cn'], b['eps'], b['air_weekday'], b['source_url']), ('葬送的芙莉莲', 28, 5, 'https://bgm.tv/subject/400602'));
    expect((b['sites'] as Map)['mikan'], '3141');
    expect(b['poster'], isNull);
    // 导演、制作公司、原作类型、季度、评分分布、各状态收藏人数
    expect(b['directors'], [
      {'id': 31113, 'name': '斎藤圭一郎', 'name_cn': '斋藤圭一郎'},
    ]);
    expect((b['studios'] as List).map((c) => (c as Map)['name']), ['MADHOUSE']);
    expect((b['source_type'], b['source_type_name'], b['season']), ('manga', '漫画改', '2023-10'));
    expect((b['rating_count'] as Map).values.fold<int>(0, (a, v) => a + (v as int)), b['rating_total']);
    expect(b['collection'], {'wish': 7209, 'collect': 55818, 'doing': 11935, 'on_hold': 2087, 'dropped': 779});
    expect(r.headers['cache-control'], 'public, max-age=86400');
    final airing = await call(s, 'GET', '/v1/subjects/537738');
    expect(airing.headers['cache-control'], 'public, max-age=3600');
    expect((await call(s, 'GET', '/v1/subjects/999999999')).status, 404);
    expect((await call(s, 'GET', '/v1/subjects/abc')).status, 400);
    conforms('/v1/subjects/{id}', 'GET', 404, (await call(s, 'GET', '/v1/subjects/999999999')).body);
  });

  test('批量：按请求的顺序，没收录的不出现；超过 50 个、不是正整数都是 400', () async {
    final s = server();
    final r = await call(s, 'POST', '/v1/subjects/batch', json: {'ids': [537738, 999999999, 400602]});
    conforms('/v1/subjects/batch', 'POST', 200, r.body);
    expect([for (final i in (r.body as Map)['items'] as List) (i as Map)['id']], [537738, 400602]);
    expect((await call(s, 'POST', '/v1/subjects/batch', json: {'ids': List.generate(51, (i) => i + 1)})).status, 400);
    expect((await call(s, 'POST', '/v1/subjects/batch', json: {'ids': ['1']})).status, 400);
  });

  test('章节：本篇按 sort 排，ep 从 1 起；type 参数；没收录的 404', () async {
    final s = server();
    final r = await call(s, 'GET', '/v1/subjects/400602/episodes');
    conforms('/v1/subjects/{id}/episodes', 'GET', 200, r.body);
    final items = (r.body as Map)['items'] as List;
    expect(items, hasLength(28));
    expect(((items.first as Map)['ep'], (items.first as Map)['type']), (1, 0));
    expect((await call(s, 'GET', '/v1/subjects/400602/episodes?type=9')).status, 400);
    expect((await call(s, 'GET', '/v1/subjects/999999999/episodes')).status, 404);
  });

  test('每日放送：7 天，在播的番按星期分好；季度新番：按收藏或日期排', () async {
    final s = server();
    final r = await call(s, 'GET', '/v1/calendar');
    conforms('/v1/calendar', 'GET', 200, r.body);
    final days = (r.body as Map)['items'] as List;
    expect(days, hasLength(7));
    final all = [for (final d in days) for (final i in (d as Map)['items'] as List) (i as Map)['id']];
    expect(all, contains(537738), reason: '2026 年 10 月开播、11 月在播');
    expect(all, isNot(contains(400602)), reason: '2023 年的番不在播');
    for (final d in days) {
      for (final i in ((d as Map)['items'] as List).cast<Map>()) {
        expect(i['collects'], isA<int>());
        expect(i.containsKey('air_time'), isTrue);
      }
    }
    expect(r.headers['cache-control'], 'public, max-age=3600');
    final season = await call(s, 'GET', '/v1/seasons/2026-10');
    conforms('/v1/seasons/{season}', 'GET', 200, season.body);
    final ids = [for (final i in (season.body as Map)['items'] as List) (i as Map)['id']];
    expect(ids, containsAll([537738, 568244]));
    final byDate = await call(s, 'GET', '/v1/seasons/2026-10?sort=date');
    final dates = [for (final i in (byDate.body as Map)['items'] as List) (i as Map)['date'] as String];
    expect(dates, orderedEquals([...dates]..sort()));
    expect((await call(s, 'GET', '/v1/seasons/2026-11')).status, 400);
    // 季度和 Subject.season 一样分：9 月 29 日开播的芙莉莲在 10 月那一季，不在 7 月。
    List<Object?> seasonIds(Object? body) => [for (final i in (body as Map)['items'] as List) (i as Map)['id']];
    expect(seasonIds((await call(s, 'GET', '/v1/seasons/2023-10')).body), contains(400602));
    expect(seasonIds((await call(s, 'GET', '/v1/seasons/2023-07')).body), isNot(contains(400602)));
    for (final id in seasonIds((await call(s, 'GET', '/v1/seasons/2026-10')).body)) {
      expect(db.select('SELECT season FROM subjects WHERE id = ?', [id]).first['season'], '2026-10');
    }
  });

  test('角色和声优：主角在前，每个角色带这部番里的声优，原版在前；没收录的 404', () async {
    final s = server();
    final r = await call(s, 'GET', '/v1/subjects/400602/characters');
    expect(r.status, 200);
    conforms('/v1/subjects/{id}/characters', 'GET', 200, r.body);
    expect(r.headers['cache-control'], 'public, max-age=86400');
    final items = ((r.body as Map)['items'] as List).cast<Map>();
    expect(items.first['name_cn'], '芙莉莲');
    expect((items.first['relation_type'], items.first['relation'], items.first['role_name']), (1, '主角', '角色'));
    final actors = (items.first['actors'] as List).cast<Map>();
    expect((actors.first['name_cn'], actors.first['type']), ('种崎敦美', 0));
    expect(actors.map((a) => a['type']).toList(), [...actors.map((a) => a['type'] as int)]..sort());
    final types = [for (final i in items) i['relation_type'] as int];
    expect(types, [...types]..sort());
    expect((await call(s, 'GET', '/v1/subjects/999999999/characters')).status, 404);
    expect((await call(s, 'GET', '/v1/subjects/abc/characters')).status, 400);
  });

  test('人物：资料、参与的动画（带职位）和配音的角色；公司也是人物；没收录 404、id 不对 400', () async {
    final s = server();
    final seiyu = await call(s, 'GET', '/v1/persons/7575');
    expect(seiyu.status, 200);
    conforms('/v1/persons/{id}', 'GET', 200, seiyu.body);
    final p = seiyu.body as Map;
    expect((p['name_cn'], p['type'], p['type_name'], p['gender'], p['blood_type']), ('种崎敦美', 1, '个人', '女', 'A'));
    expect(p['career_names'], contains('声优'));
    expect((p['roles'] as List).any((r) => (r as Map)['subject']['id'] == 400602 && r['character']['name_cn'] == '芙莉莲' && r['relation'] == '主角'), isTrue);
    expect(p['roles_total'], greaterThanOrEqualTo((p['roles'] as List).length));
    expect(p['source_url'], 'https://bgm.tv/person/7575');
    final studio = (await call(s, 'GET', '/v1/persons/603')).body as Map;
    expect(studio['type_name'], '公司');
    final work = (studio['works'] as List).cast<Map>().firstWhere((w) => w['id'] == 400602);
    expect(work['positions'], contains(equals({'position': 67, 'name': '动画制作'})));
    expect((await call(s, 'GET', '/v1/persons/999999999')).status, 404);
    expect((await call(s, 'GET', '/v1/persons/abc')).status, 400);
    expect((await call(s, 'GET', '/v1/persons/7575?nsfw=2')).status, 400);
    conforms('/v1/persons/{id}', 'GET', 404, (await call(s, 'GET', '/v1/persons/999999999')).body);
  });

  test('常见制作公司：id、名字、近五年作品数，带统计的起止日子', () async {
    final s = server();
    final r = await call(s, 'GET', '/v1/studios');
    expect(r.status, 200);
    conforms('/v1/studios', 'GET', 200, r.body);
    final b = r.body as Map;
    expect((b['since'], b['until']), ('2021-11-10', '2026-11-10'));
    final madhouse = (b['items'] as List).cast<Map>().firstWhere((i) => i['id'] == 603);
    expect((madhouse['name'], madhouse['works'] as int > 0), ('MADHOUSE', true));
    expect(r.headers['cache-control'], 'public, max-age=86400');
  });

  test('角色：资料和出场的动画（带身份和声优）；没收录 404', () async {
    final s = server();
    final r = await call(s, 'GET', '/v1/characters/86246');
    expect(r.status, 200);
    conforms('/v1/characters/{id}', 'GET', 200, r.body);
    final c = r.body as Map;
    expect((c['name'], c['name_cn'], c['role_name']), ('フリーレン', '芙莉莲', '角色'));
    final sub = (c['subjects'] as List).cast<Map>().firstWhere((x) => x['id'] == 400602);
    expect(sub['relation'], '主角');
    expect(((sub['actors'] as List).first as Map)['name_cn'], '种崎敦美');
    expect(c['source_url'], 'https://bgm.tv/character/86246');
    expect((await call(s, 'GET', '/v1/characters/999999999')).status, 404);
    expect((await call(s, 'GET', '/v1/characters/0')).status, 400);
  });

  test('人物、角色里的动画按列表的规矩处理 NSFW；服务端整体关掉时只和 NSFW 条目有关的回 404', () async {
    // 只参与过 8 号（测试里标成了 NSFW）的人物和只在 8 号里出场的角色。
    final onlyPerson = db.select('SELECT person_id FROM subject_persons GROUP BY person_id HAVING MIN(subject_id) = 8 AND MAX(subject_id) = 8 LIMIT 1');
    final anyPerson = db.select('SELECT person_id FROM subject_persons WHERE subject_id = 8 LIMIT 1').first['person_id'] as int;
    final s = server();
    List<Object?> works(Object? body) => [for (final w in (body as Map)['works'] as List) (w as Map)['id']];
    expect(works((await call(s, 'GET', '/v1/persons/$anyPerson')).body), isNot(contains(8)));
    expect(works((await call(s, 'GET', '/v1/persons/$anyPerson?nsfw=1')).body), contains(8));
    final off = server(config: const MoApiConfig(allowNsfw: false));
    if (onlyPerson.isNotEmpty) {
      expect((await call(off, 'GET', '/v1/persons/${onlyPerson.first['person_id']}')).status, 404);
      expect((await call(s, 'GET', '/v1/persons/${onlyPerson.first['person_id']}')).status, 200);
    }
    final onlyChar = db.select('SELECT character_id FROM subject_characters GROUP BY character_id HAVING MIN(subject_id) = 8 AND MAX(subject_id) = 8 LIMIT 1');
    if (onlyChar.isNotEmpty) {
      expect((await call(off, 'GET', '/v1/characters/${onlyChar.first['character_id']}')).status, 404);
      expect((await call(s, 'GET', '/v1/characters/${onlyChar.first['character_id']}')).status, 200);
    }
    expect(onlyPerson.isNotEmpty || onlyChar.isNotEmpty, isTrue, reason: '样本里要有只和 8 号有关的人物或角色');
  });

  test('分类浏览：按制作公司（id 或名字）、原作类型（小说改含轻小说改）、季度筛；参数不对 400', () async {
    final s = server();
    List<Object?> ids(Object? body) => [for (final i in (body as Map)['items'] as List) (i as Map)['id']];
    for (final q in ['studio=603', 'studio=MADHOUSE', 'studio=madhouse']) {
      final r = await call(s, 'GET', '/v1/browse?$q');
      expect(r.status, 200, reason: q);
      conforms('/v1/browse', 'GET', 200, r.body);
      expect(ids(r.body), contains(400602), reason: q);
      for (final id in ids(r.body)) {
        expect(db.select("SELECT 1 FROM subject_credits WHERE subject_id = ? AND kind = 'studio' AND (person_id = 603 OR name = 'MADHOUSE')", [id]), isNotEmpty);
      }
    }
    expect(ids((await call(s, 'GET', '/v1/browse?source_type=manga&season=2023-10')).body), contains(400602));
    expect(ids((await call(s, 'GET', '/v1/browse?season=2023-07')).body), isNot(contains(400602)));
    final novel = ids((await call(s, 'GET', '/v1/browse?source_type=novel')).body);
    final light = ids((await call(s, 'GET', '/v1/browse?source_type=light_novel')).body);
    expect(light, contains(420628));
    expect(novel, containsAll(light));
    expect(light, isNot(contains(400602)));
    for (final bad in ['/v1/browse?source_type=x', '/v1/browse?season=2023-08', '/v1/browse?season=2023', '/v1/browse?studio=', '/v1/browse?studio=${'a' * 65}']) {
      expect((await call(s, 'GET', bad)).status, 400, reason: bad);
    }
  });

  test('分类浏览：日期范围、类型、标签（都要有）、三种排序、翻页；参数不对 400', () async {
    final s = server();
    List<Object?> ids(Object? body) => [for (final i in (body as Map)['items'] as List) (i as Map)['id']];
    final all = await call(s, 'GET', '/v1/browse?from=2023-01-01&before=2024-01-01&limit=50');
    expect(all.status, 200);
    conforms('/v1/browse', 'GET', 200, all.body);
    expect(ids(all.body), containsAll([400602, 415779, 420628]));
    expect(((all.body as Map)['total'] as int), ids(all.body).length);
    for (final i in (all.body as Map)['items'] as List) {
      final d = (i as Map)['date'] as String;
      expect(d.compareTo('2023-01-01') >= 0 && d.compareTo('2024-01-01') < 0, isTrue, reason: d);
    }
    final tag = ((jsonDecode(db.select('SELECT tags FROM subjects WHERE id = 400602').first['tags'] as String) as List).first as Map)['name'] as String;
    final tagged = await call(s, 'GET', '/v1/browse?tag=${Uri.encodeQueryComponent(tag)}&platform=TV');
    expect(ids(tagged.body), contains(400602));
    final both = await call(s, 'GET', '/v1/browse?tag=${Uri.encodeQueryComponent(tag)}&tag=${Uri.encodeQueryComponent('不存在的标签')}');
    expect(ids(both.body), isEmpty);
    final byDate = ids((await call(s, 'GET', '/v1/browse?sort=date&from=2000-01-01')).body);
    final dates = [for (final id in byDate) db.select('SELECT date FROM subjects WHERE id = ?', [id]).first['date'] as String];
    expect(dates, [...dates]..sort());
    final page2 = await call(s, 'GET', '/v1/browse?limit=5&offset=5');
    expect(ids(page2.body), hasLength(5));
    expect(ids((await call(s, 'GET', '/v1/browse?limit=10')).body).sublist(5), ids(page2.body));
    for (final bad in ['/v1/browse?sort=x', '/v1/browse?from=2023', '/v1/browse?limit=51', '/v1/browse?tag=a&tag=b&tag=c&tag=d', '/v1/browse?nsfw=2']) {
      expect((await call(s, 'GET', bad)).status, 400, reason: bad);
    }
    expect(ids((await call(s, 'GET', '/v1/browse?limit=50&offset=0')).body), isNot(contains(8)), reason: 'NSFW 默认不含');
    expect(ids((await call(s, 'GET', '/v1/browse?limit=50&nsfw=1')).body), contains(8));
  });

  test('识别用的：搜索带年份范围（排好以后筛）、全部类型的章节、关联带中文写法、条目带排名和评分人数', () async {
    final s = server();
    List<Object?> ids(Object? body) => [for (final i in (body as Map)['items'] as List) (i as Map)['id']];
    final plain = ids((await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲'})).body);
    final y2026 = await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲', 'year_from': 2026});
    expect(y2026.status, 200);
    final kept = ids(y2026.body);
    expect(kept, contains(515759));
    expect(kept, isNot(contains(400602)));
    expect([for (final id in plain) if (kept.contains(id)) id], kept, reason: '先后不变');
    expect((await call(s, 'POST', '/v1/search', json: {'q': 'x', 'year_to': '2020'})).status, 400);

    final all = await call(s, 'GET', '/v1/subjects/400602/episodes?type=all');
    expect(all.status, 200);
    conforms('/v1/subjects/{id}/episodes', 'GET', 200, all.body);
    final types = {for (final e in (all.body as Map)['items'] as List) (e as Map)['type']};
    expect(types.length, greaterThan(1));
    expect((await call(s, 'GET', '/v1/subjects/400602/episodes?type=7')).status, 400);

    final subject = (await call(s, 'GET', '/v1/subjects/400602')).body as Map;
    final rel = ((subject['relations'] as List).cast<Map>()).firstWhere((r) => r['id'] == 515759);
    expect((rel['relation_type'], rel['relation']), (3, '续集'));
    // 番剧页「关联」新加的字段；旧客户端认的那几个照旧都在、类型不变。
    for (final r in (subject['relations'] as List).cast<Map>()) {
      expect(r.keys, containsAll(['id', 'relation_type', 'relation', 'name', 'name_cn', 'nsfw', 'platform', 'date', 'eps', 'poster']));
      for (final (k, t) in [('id', isA<int>()), ('relation_type', isA<int>()), ('relation', isA<String>()), ('name', isA<String>()), ('name_cn', isA<String>()), ('nsfw', isA<bool>())]) {
        expect(r[k], t, reason: k);
      }
    }
    expect(rel['platform'], isA<String>());
    expect(rel['date'], isA<String>());
    final line = [for (final i in subject['series'] as List) (i as Map)['id']];
    expect(line, containsAll([400602, 515759]));
    expect(line.indexOf(400602), lessThan(line.indexOf(515759)));
    expect(subject['rating_total'], greaterThan(1000));
    expect(subject['rank'], isA<int>());
  });

  test('元信息里的地址表：没配时是 null；配了原样给出，客户端用公钥验得过，改一个字就验不过', () async {
    final none = await call(server(), 'GET', '/v1/meta');
    expect((none.body as Map)['endpoints'], isNull);
    conforms('/v1/meta', 'GET', 200, none.body);
    final seed = base64.decode(File('test/fixtures/keys/test-only-ed25519.seed').readAsStringSync().trim());
    final pub = File('test/fixtures/keys/test-only-ed25519.pub').readAsStringSync().trim();
    final payload = jsonDecode(File('test/fixtures/keys/payload-example.json').readAsStringSync()) as Map<String, Object?>;
    final signed = await moSignEndpoints(payload, seed, 'test-only');
    final r = await call(server(config: MoApiConfig(endpoints: moReadSignedEndpoints(jsonEncode(signed)))), 'GET', '/v1/meta');
    conforms('/v1/meta', 'GET', 200, r.body);
    final got = (r.body as Map)['endpoints'];
    expect(got, signed);
    expect(await moVerifyEndpoints(got, {'test-only': pub}), payload);
    expect(await moVerifyEndpoints(got, {'other': pub}), isNull, reason: '不认识的 key id');
    final tampered = {...signed, 'payload': base64.encode(utf8.encode(jsonEncode({...payload, 'api': ['https://evil.example']})))};
    expect(await moVerifyEndpoints(tampered, {'test-only': pub}), isNull);
    await expectLater(moSignEndpoints({...payload, 'api': ['http://plain.example']}, seed, 'x'), throwsFormatException);
  });

  test('站点 id 反查、元信息（带署名）', () async {
    final s = server();
    final r = await call(s, 'GET', '/v1/sites/mikan/3141');
    conforms('/v1/sites/{site}/{site_id}', 'GET', 200, r.body);
    expect((r.body as Map)['bgm_id'], 400602);
    expect((await call(s, 'GET', '/v1/sites/mikan/0')).status, 404);
    final m = await call(s, 'GET', '/v1/meta');
    conforms('/v1/meta', 'GET', 200, m.body);
    expect((m.body as Map)['data_version'], '2026-11-10');
    expect((m.body as Map)['attribution'], contains('CC BY-SA 3.0'));
  });

  test('NSFW：列表默认不含、带 nsfw=1 才含，其余条目先后不变；按 id 取直接返回；每条带 nsfw；服务端可以整体关掉', () async {
    List<Object?> ids(Object? body) => [for (final i in (body as Map)['items'] as List) (i as Map)['id']];
    final s = server();

    final one = await call(s, 'GET', '/v1/subjects/8');
    expect(one.status, 200);
    conforms('/v1/subjects/{id}', 'GET', 200, one.body);
    expect((one.body as Map)['nsfw'], isTrue);
    expect((await call(s, 'GET', '/v1/subjects/8/episodes')).status, 200);

    final plain = await call(s, 'POST', '/v1/search', json: {'q': 'Code Geass'});
    final withNsfw = await call(s, 'POST', '/v1/search', json: {'q': 'Code Geass', 'nsfw': 1});
    conforms('/v1/search', 'POST', 200, withNsfw.body);
    expect(ids(plain.body), isNot(contains(8)));
    expect(ids(withNsfw.body), contains(8));
    expect([for (final id in ids(withNsfw.body)) if (id != 8) id], ids(plain.body), reason: '其余条目的先后一样');
    expect((withNsfw.body as Map)['total'], ((plain.body as Map)['total'] as int) + 1);
    for (final i in (withNsfw.body as Map)['items'] as List) {
      expect((i as Map)['nsfw'], i['id'] == 8);
    }

    expect(ids((await call(s, 'POST', '/v1/subjects/batch', json: {'ids': [8]})).body), isEmpty);
    final batch = await call(s, 'POST', '/v1/subjects/batch', json: {'ids': [8], 'nsfw': 1});
    conforms('/v1/subjects/batch', 'POST', 200, batch.body);
    expect(ids(batch.body), [8]);

    final date = db.select('SELECT date FROM subjects WHERE id = 8').first['date'] as String;
    final month = (int.parse(date.substring(5, 7)) - 1) ~/ 3 * 3 + 1;
    final season = '/v1/seasons/${date.substring(0, 4)}-${month.toString().padLeft(2, '0')}?limit=200';
    expect(ids((await call(s, 'GET', season)).body), isNot(contains(8)));
    expect(ids((await call(s, 'GET', '$season&nsfw=1')).body), contains(8));
    final cal = await call(s, 'GET', '/v1/calendar?nsfw=1');
    expect(cal.status, 200);
    conforms('/v1/calendar', 'GET', 200, cal.body);

    for (final bad in [
      call(s, 'POST', '/v1/search', json: {'q': 'Code Geass', 'nsfw': 2}),
      call(s, 'POST', '/v1/search', json: {'q': 'Code Geass', 'nsfw': true}),
      call(s, 'POST', '/v1/subjects/batch', json: {'ids': [8], 'nsfw': 'yes'}),
      call(s, 'GET', '/v1/calendar?nsfw=true'),
      call(s, 'GET', '$season&nsfw=2'),
    ]) {
      final r = await bad;
      expect(r.status, 400);
      expect(((r.body as Map)['error'] as Map)['message'], contains('nsfw'));
    }

    final off = server(config: const MoApiConfig(allowNsfw: false));
    expect((await call(off, 'GET', '/v1/subjects/8')).status, 404);
    expect((await call(off, 'GET', '/v1/subjects/8/episodes')).status, 404);
    expect(ids((await call(off, 'POST', '/v1/search', json: {'q': 'Code Geass', 'nsfw': 1})).body), isNot(contains(8)));
    expect(ids((await call(off, 'POST', '/v1/subjects/batch', json: {'ids': [8], 'nsfw': 1})).body), isEmpty);
    expect(ids((await call(off, 'GET', '$season&nsfw=1')).body), isNot(contains(8)));
  });

  test('输入上限和错误格式：q 超过 100 字、limit 超过 20、不是 JSON、请求体超过 4 KB、没有的接口', () async {
    final s = server();
    final long = await call(s, 'POST', '/v1/search', json: {'q': '字' * 101});
    expect(long.status, 400);
    conforms('/v1/search', 'POST', 400, long.body);
    expect((await call(s, 'POST', '/v1/search', json: {'q': 'a', 'limit': 21})).status, 400);
    expect((await call(s, 'POST', '/v1/search', raw: 'not json')).status, 400);
    final big = await call(s, 'POST', '/v1/search', raw: jsonEncode({'q': 'a', 'pad': 'x' * 5000}));
    expect(big.status, 413);
    conforms('/v1/search', 'POST', 413, big.body);
    final none = await call(s, 'GET', '/v0/search/subjects');
    expect(none.status, 404);
    expect(((none.body as Map)['error'] as Map)['code'], 'not_found');
  });

  test('限流：搜索每分钟 60 次，第 61 次 429 带 Retry-After；不是摩多的客户端只有四分之一；IP 之间互不影响；过一会儿恢复', () async {
    final s = server();
    for (var i = 0; i < 60; i++) {
      expect((await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲'})).status, 200, reason: '第 ${i + 1} 次');
    }
    final over = await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲'});
    expect(over.status, 429);
    conforms('/v1/search', 'POST', 429, over.body);
    expect(int.parse(over.headers['retry-after']!), greaterThan(0));
    expect((await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲'}, ip: '198.51.100.2')).status, 200);
    expect((await call(s, 'GET', '/v1/meta')).status, 200, reason: '别的接口另算');
    for (var i = 0; i < 15; i++) {
      await call(s, 'POST', '/v1/search', json: {'q': 'x'}, ua: 'curl/8.0', ip: '198.51.100.3');
    }
    expect((await call(s, 'POST', '/v1/search', json: {'q': 'x'}, ua: 'curl/8.0', ip: '198.51.100.3')).status, 429);
    now = now.add(const Duration(seconds: 2));
    expect((await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲'})).status, 200, reason: '每秒补一个');
  });

  test('反向代理后面：取 X-Forwarded-For 最后一项，客户端伪造前面的项绕不过限流', () async {
    final s = MoApiServer(
      catalog: MoCatalog(db, clock: () => now),
      search: MoCatalogSearch(db, normalizer: normalizer),
      config: const MoApiConfig(trustProxy: true),
      log: (r) => logs.add(r.toString()),
      clock: () => now,
    );
    Future<int> search(String xff) async => (await s.handler(Request('POST', Uri.parse('http://localhost/v1/search'),
            body: jsonEncode({'q': '芙莉莲'}), headers: {'user-agent': 'Moduo/0.4.0', 'x-forwarded-for': xff})))
        .statusCode;
    for (var i = 0; i < 60; i++) {
      expect(await search('203.0.113.$i, 198.51.100.7'), 200, reason: '第 ${i + 1} 次');
    }
    expect(await search('203.0.113.200, 198.51.100.7'), 429);
    expect(await search('198.51.100.8'), 200);
  });

  group('只发了一半的请求', () {
    const head = 'Host: x\r\nUser-Agent: Moduo/0.1.0\r\nContent-Type: application/json\r\n';
    Future<(HttpServer, int)> listen(MoApiConfig config) async {
      final s = await io.serve(MoApiServer(catalog: MoCatalog(db), search: MoCatalogSearch(db, normalizer: normalizer), config: config, log: (_) {}).handler,
          InternetAddress.loopbackIPv4, 0);
      addTearDown(() => s.close(force: true));
      return (s, s.port);
    }

    /// 发一段就停在那里；读到什么、什么时候断开。
    Future<({Socket socket, StringBuffer got, Future<void> closed})> half(int port, String ip) async {
      final s = await Socket.connect(InternetAddress.loopbackIPv4, port);
      s.done.ignore();
      final got = StringBuffer(), closed = Completer<void>();
      s
        ..listen((b) => got.write(utf8.decode(b, allowMalformed: true)), onDone: closed.complete, onError: (_) => closed.isCompleted ? null : closed.complete())
        ..write('POST /v1/subjects/batch HTTP/1.1\r\n${head}X-Forwarded-For: $ip\r\nContent-Length: 50\r\n\r\n{');
      await s.flush();
      addTearDown(s.destroy);
      return (socket: s, got: got, closed: closed.future);
    }

    Future<int> meta(int port, String ip) async {
      final c = HttpClient();
      try {
        final q = await c.getUrl(Uri.parse('http://127.0.0.1:$port/v1/meta'));
        q.headers.set('x-forwarded-for', ip);
        final r = await q.close();
        await r.drain<void>();
        return r.statusCode;
      } finally {
        c.close(force: true);
      }
    }

    test('开着几百个，一个名额也不占：别人照样能用；到时间就断开，断开以后自己也能用', () async {
      final (_, port) = await listen(const MoApiConfig(trustProxy: true, bodyTimeout: Duration(milliseconds: 1500)));
      final stuck = [for (var i = 0; i < 200; i++) await half(port, '198.51.100.${i ~/ 8}')];
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await meta(port, '203.0.113.9'), 200);
      // 第 9 个起，同一个 IP 的不收，别的 IP 不受影响。
      expect(await meta(port, '198.51.100.3'), 429);
      await Future.wait([for (final s in stuck) s.closed]).timeout(const Duration(seconds: 10));
      expect(stuck.every((s) => s.got.toString().startsWith('HTTP/1.1 408')), isTrue);
      expect(await meta(port, '198.51.100.3'), 200);
    });

    test('不读请求体就能答的（限次、开太多、没有的接口、带请求体的 GET）：只发一半也马上答完断开，不占着连接', () async {
      final (_, port) = await listen(const MoApiConfig(trustProxy: true, limits: MoRateLimits(searchPerMinute: 1)));
      Future<void> refused(String first, String status, String ip, {int length = 50}) async {
        final s = await Socket.connect(InternetAddress.loopbackIPv4, port);
        addTearDown(s.destroy);
        s.done.ignore();
        final got = StringBuffer(), closed = Completer<void>();
        s
          ..listen((b) => got.write(utf8.decode(b, allowMalformed: true)), onDone: closed.complete, onError: (_) => closed.isCompleted ? null : closed.complete())
          ..write('$first HTTP/1.1\r\n${head}X-Forwarded-For: $ip\r\nContent-Length: $length\r\n\r\n{');
        await closed.future.timeout(const Duration(seconds: 5), onTimeout: () => fail('$first：没有断开，收到 $got'));
        expect(got.toString(), startsWith('HTTP/1.1 $status'), reason: first);
      }

      await refused('POST /v1/nope', '404', '198.51.100.1');
      await refused('GET /v1/meta', '200', '198.51.100.1');
      await refused('POST /v1/search', '413', '198.51.100.1', length: 100000);
      await refused('POST /v1/search', '429', '198.51.100.1');
      for (var i = 0; i < 8; i++) {
        await half(port, '198.51.100.2');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await refused('POST /v1/subjects/batch', '429', '198.51.100.2');
    });

    test('发完整的：答 404 以后，同一个连接接着用', () async {
      final (_, port) = await listen(const MoApiConfig(trustProxy: true));
      final s = await Socket.connect(InternetAddress.loopbackIPv4, port);
      addTearDown(s.destroy);
      final got = StringBuffer();
      s.listen((b) => got.write(utf8.decode(b, allowMalformed: true)));
      for (var i = 1; i <= 3; i++) {
        s.write('POST /v1/nope HTTP/1.1\r\n${head}Content-Length: 2\r\n\r\n{}');
        for (var n = 0; n < 100 && 'HTTP/1.1 404'.allMatches(got.toString()).length < i; n++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect('HTTP/1.1 404'.allMatches(got.toString()).length, i);
      }
    });

    test('一个字节一个字节地发，也从头算时间', () async {
      final (_, port) = await listen(const MoApiConfig(trustProxy: true, bodyTimeout: Duration(milliseconds: 800)));
      final s = await half(port, '198.51.100.1');
      final drip = Timer.periodic(const Duration(milliseconds: 100), (_) => s.socket.write(' '));
      addTearDown(drip.cancel);
      final sw = Stopwatch()..start();
      while (s.got.isEmpty && sw.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(s.got.toString(), startsWith('HTTP/1.1 408'));
      expect(sw.elapsedMilliseconds, inInclusiveRange(600, 2500));
      drip.cancel();
      await s.closed.timeout(const Duration(seconds: 5));
    });

    test('分几段到的、没说多长的，收齐了照常答；超过上限的照样 413', () async {
      final s = server();
      Future<int> send(String path, List<String> parts) async => (await s.handler(Request('POST', Uri.parse('http://localhost$path'),
              body: Stream.fromIterable([for (final p in parts) utf8.encode(p)]), headers: {'user-agent': 'Moduo/0.4.0', 'x-test-ip': '198.51.100.1'})))
          .statusCode;
      expect(await send('/v1/subjects/batch', ['{"id', 's":[1', ',2]}']), 200);
      expect(await send('/v1/search', ['{"q":"', 'x' * 3000, 'x' * 3000, '"}']), 413);
      expect(await send('/v1/changes', ['{"since":0,"subjects":[', '1,' * 9000, '1]}']), 413);
    });

    test('海报一次要几十张：不算进同时开着的', () async {
      final dir = await Directory.systemTemp.createTemp('moduo_posters_open');
      addTearDown(() => dir.delete(recursive: true));
      final s = MoApiServer(
          catalog: MoCatalog(db),
          search: MoCatalogSearch(db, normalizer: normalizer),
          config: MoApiConfig(posters: MoPosterStore(dir)..ensurePlaceholder(), maxPerIp: 1),
          log: (_) {});
      final got = await Future.wait([for (var i = 0; i < 60; i++) Future.value(s.handler(Request('GET', Uri.parse('http://localhost/p/placeholder/m.jpg'), headers: {'user-agent': 'Moduo/0.4.0'})))]);
      expect({for (final r in got) r.statusCode}, {200});
    });
  });

  test('IP 只在内存里，10 分钟没动静就丢掉', () {
    var t = DateTime.utc(2026, 11, 14);
    final l = MoRateLimiter(const MoRateLimits(), clock: () => t);
    l.take('198.51.100.9', MoLimitClass.other, moduoClient: true);
    expect(l.trackedKeys, 1);
    t = t.add(const Duration(minutes: 11));
    l.take('198.51.100.10', MoLimitClass.other, moduoClient: true);
    expect(l.trackedKeys, 1);
  });

  test('维护中、太忙：503 带 Retry-After', () async {
    final m = await call(server(config: const MoApiConfig(maintenance: true)), 'GET', '/v1/meta');
    expect((m.status, m.headers['retry-after']), (503, '300'));
    final busy = await call(server(config: const MoApiConfig(maxConcurrent: 0)), 'GET', '/v1/meta');
    expect(busy.status, 503);
  });

  test('访问日志：有时间、方法、路径模板、状态码、耗时、字节数、客户端版本；没有 IP、搜索词、请求体、具体 id', () async {
    final s = server();
    await call(s, 'POST', '/v1/search', json: {'q': '葬送的芙莉莲', 'limit': 3}, ip: '203.0.113.77');
    await call(s, 'GET', '/v1/subjects/400602', ip: '203.0.113.77');
    await call(s, 'GET', '/v1/subjects/400602/episodes?type=0', ip: '203.0.113.77');
    await call(s, 'GET', '/v1/sites/mikan/3141', ip: '203.0.113.77', ua: 'Mozilla/5.0');
    await call(s, 'POST', '/v1/subjects/batch', json: {'ids': [537738]}, ip: '203.0.113.77');
    await call(s, 'GET', '/v1/subjects/400602/characters', ip: '203.0.113.77');
    await call(s, 'GET', '/v1/persons/7575', ip: '203.0.113.77');
    await call(s, 'GET', '/v1/characters/86246', ip: '203.0.113.77');
    expect(logs, hasLength(8));
    expect(logs[5], contains('GET /v1/subjects/:id/characters 200'));
    expect(logs[6], contains('GET /v1/persons/:id 200'));
    expect(logs[7], contains('GET /v1/characters/:id 200'));
    expect(logs[0], matches(RegExp(r'^2026-11-14T03:00:00\.000Z POST /v1/search 200 \d+ms \d+B Moduo/0\.4\.0$')));
    expect(logs[1], contains('GET /v1/subjects/:id 200'));
    expect(logs[2], contains('GET /v1/subjects/:id/episodes 200'));
    expect(logs[3], endsWith(' other'));
    expect(logs[3], contains('/v1/sites/:site/:site_id'));
    final all = logs.join('\n');
    for (final secret in ['203.0.113', '芙莉莲', '葬送', '400602', '537738', '3141', 'mikan', 'type=0', 'limit', 'Mozilla', '7575', '86246']) {
      expect(all, isNot(contains(secret)), reason: '日志里不该有 $secret');
    }
  });

  test('健康检查：--db 服务 404 unsupported；返回和接口约定一致', () async {
    final r = await call(server(), 'GET', '/v1/health');
    expect((r.status, ((r.body as Map)['error'] as Map)['code']), (404, 'unsupported'));
    conforms('/v1/health', 'GET', 404, r.body);
    final aux = MoAuxiliary.open('${out.path}/health.db');
    for (final job in ['daily', 'sites']) {
      aux.runFinished(aux.runStarted(job, now), now, 'ok', '');
    }
    final fresh = moHealth(aux, dumpDate: '2026-11-10', now: now);
    expect(fresh.ok, isTrue);
    conforms('/v1/health', 'GET', 200, fresh.body);
    final stale = moHealth(aux, dumpDate: null, now: now);
    expect(stale.ok, isFalse);
    conforms('/v1/health', 'GET', 503, stale.body);
    aux.dispose();
    expect(MoApiServer.templateOf('/v1/health'), '/v1/health');
  });

  group('变更（/v1/changes）', () {
    late Directory tmp;
    late String copyPath;
    late Database live;
    late MoAuxiliary aux;
    late MoChangeLog changes;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('moduo_changes');
      copyPath = '${tmp.path}/catalog.db';
      File(dbPath).copySync(copyPath);
      live = sqlite3.open(copyPath);
      aux = MoAuxiliary.open('${tmp.path}/auxiliary.db');
      changes = MoChangeLog(aux.db);
    });

    tearDown(() async {
      live.dispose();
      aux.dispose();
      await tmp.delete(recursive: true);
    });

    MoApiServer withChanges() => MoApiServer(
          catalog: MoCatalog(live, clock: () => now),
          search: MoCatalogSearch(live, normalizer: normalizer),
          changes: changes,
          log: (r) => logs.add(r.toString()),
          ipOf: (r) => '198.51.100.1',
          clock: () => now,
        );

    MoChangeRecord record() => changes.record(MoCatalog(live, allowNsfw: true, clock: () => now));

    test('不记变更的服务：404 unsupported，meta 里 change_version 是 null', () async {
      final s = server();
      final r = await call(s, 'POST', '/v1/changes', json: {'since': 0, 'subjects': [400602]});
      expect(r.status, 404);
      expect(((r.body as Map)['error'] as Map)['code'], 'unsupported');
      conforms('/v1/changes', 'POST', 404, r.body);
      final m = await call(s, 'GET', '/v1/meta');
      expect((m.body as Map).containsKey('change_version'), isTrue);
      expect((m.body as Map)['change_version'], isNull);
      conforms('/v1/meta', 'GET', 200, m.body);
    });

    test('第一次记录：全部算版本 1；since 0 是 all，since 1 什么都没变，没收录的 id 算变了', () async {
      final first = record();
      expect(first.version, 1);
      expect(first.changed, first.scanned);
      final s = withChanges();
      final all = await call(s, 'POST', '/v1/changes', json: {'since': 0, 'subjects': [400602, 8]});
      expect(all.status, 200);
      conforms('/v1/changes', 'POST', 200, all.body);
      expect(all.body, {'version': 1, 'changed': 'all'});
      final none = await call(s, 'POST', '/v1/changes', json: {'since': 1, 'subjects': [400602, 8, 999999999]});
      conforms('/v1/changes', 'POST', 200, none.body);
      expect(none.body, {'version': 1, 'changed': [999999999]});
      expect(none.headers['cache-control'], 'no-store');
      // 比现在的版本还新：服务端重置过，全部按变了。
      expect((await call(s, 'POST', '/v1/changes', json: {'since': 7, 'subjects': [8]})).body, {'version': 1, 'changed': 'all'});
      final m = await call(s, 'GET', '/v1/meta');
      expect((m.body as Map)['change_version'], 1);
      conforms('/v1/meta', 'GET', 200, m.body);
      expect(logs.where((l) => l.contains('POST /v1/changes 200')), hasLength(3));
      expect(logs.join('\n'), isNot(contains('400602')));
    });

    test('改了一部、下架一部：只有这两部是新版本；什么都没变时版本不动', () async {
      record();
      live.execute("UPDATE subjects SET name_cn = name_cn || '（改）' WHERE id = 400602");
      live.execute('UPDATE episodes SET name = name WHERE 0');
      // 下架一部没有关联的（有关联的话，关联它的条目的 relations 也会变）。
      final gone = live.select('SELECT id FROM subjects s WHERE id NOT IN (400602, 8) '
          'AND NOT EXISTS (SELECT 1 FROM relations r WHERE r.subject_id = s.id OR r.related_id = s.id) ORDER BY id LIMIT 1').first['id'] as int;
      live.execute('DELETE FROM subjects WHERE id = ?', [gone]);
      // 改名也会改到关联它的条目（它们的 relations 里带着这个名字），和 series、related 里带着它的条目（同一条正篇线、
      // 所属正篇是这条线的番外）。
      final cat = MoCatalog(live);
      bool mentions(Object? list) => (list as List? ?? const []).any((i) => (i as Map)['id'] == 400602);
      final related = {
        for (final r in live.select('SELECT id FROM subjects'))
          if (cat.subject(r['id'] as int)?.body case final b?)
            if (mentions(b['relations']) || mentions(b['series']) || mentions(b['related'])) r['id'] as int,
      }..remove(400602);
      final quiet = live.select('SELECT id FROM subjects s WHERE id NOT IN (400602, ?) '
          'AND NOT EXISTS (SELECT 1 FROM relations r WHERE r.subject_id = s.id OR r.related_id = s.id) ORDER BY id LIMIT 1', [gone]).first['id'] as int;
      final second = record();
      expect((second.version, second.changed), (2, 2 + related.length));
      final s = withChanges();
      final r = await call(s, 'POST', '/v1/changes', json: {'since': 1, 'subjects': [400602, quiet, gone]});
      expect(r.body, {'version': 2, 'changed': [400602, gone]});
      expect((await call(s, 'POST', '/v1/changes', json: {'since': 2, 'subjects': [400602, quiet]})).body, {'version': 2, 'changed': <int>[]});
      final third = record();
      expect((third.version, third.changed), (2, 0));
    });

    test('章节变了也算变了', () async {
      record();
      final ep = live.select('SELECT id FROM episodes WHERE subject_id = 400602 LIMIT 1').first['id'] as int;
      live.execute("UPDATE episodes SET name_cn = '新名字' WHERE id = ?", [ep]);
      expect(record().changed, 1);
      expect(changes.changes(1, [400602, 8]).changed, [400602]);
    });

    test('参数不对是 400，超过 500 个是 400，请求体太大是 413', () async {
      record();
      final s = withChanges();
      for (final bad in [
        {'subjects': [1]},
        {'since': -1, 'subjects': [1]},
        {'since': '1', 'subjects': [1]},
        {'since': 1},
        {'since': 1, 'subjects': [0]},
        {'since': 1, 'subjects': ['1']},
        {'since': 1, 'subjects': List.generate(501, (i) => i + 1)},
      ]) {
        final r = await call(s, 'POST', '/v1/changes', json: bad);
        expect(r.status, 400, reason: '$bad');
        conforms('/v1/changes', 'POST', 400, r.body);
      }
      expect((await call(s, 'POST', '/v1/changes', json: {'since': 1, 'subjects': List.generate(500, (i) => 1000000 + i)})).status, 200);
      final big = await call(s, 'POST', '/v1/changes', raw: '{"since":1,"subjects":[${List.filled(4000, '1234567').join(',')}]}');
      expect(big.status, 413);
    });
  });

  group('认番（/v1/match）', () {
    late Directory tmp;
    late File table;
    var clock = DateTime.utc(2026, 11, 18);

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('moduo_match');
      table = File('${tmp.path}/match-overrides.tsv');
      clock = DateTime.utc(2026, 11, 18);
    });
    tearDown(() async => tmp.delete(recursive: true));

    MoApiServer withMatch({MoApiConfig config = const MoApiConfig()}) => MoApiServer(
          catalog: MoCatalog(db, allowNsfw: config.allowNsfw, clock: () => now),
          search: MoCatalogSearch(db, normalizer: normalizer),
          match: MoMatchService(
              normalizer: normalizer,
              overrides: MoMatchOverridesFile(table, normalizer, check: Duration.zero, clock: () => clock, exists: (id) => id != 424242)),
          config: config,
          log: (r) => logs.add(r.toString()),
          ipOf: (r) => r.headers['x-test-ip'] ?? '198.51.100.1',
          clock: () => now,
        );

    Map<String, Object?> frieren() => {
          'titles': ['葬送的芙莉莲'],
          'year': 2023,
          'kind': 'tv',
          'episodes': [for (var i = 1; i <= 28; i++) i],
        };

    test('认出来：auto、条目 id、候选带分项、链里有它和全部章节；对照 openapi；不缓存', () async {
      final s = withMatch();
      final r = await call(s, 'POST', '/v1/match', json: frieren());
      expect(r.status, 200);
      conforms('/v1/match', 'POST', 200, r.body);
      final b = r.body as Map;
      expect([b['state'], b['subject_id'], b['reason']], ['auto', 400602, null]);
      expect(b['matcher_version'], startsWith('$moMatchVersion+o.'));
      final top = (b['candidates'] as List).first as Map;
      expect(((top['subject'] as Map)['id'], (top['parts'] as Map)['name']), (400602, 1.0));
      final chain = MoMatchChain.fromJson(b['chain'] as Map);
      expect(chain.subjects.keys, contains(400602));
      expect(chain.episodes[400602]!.where((e) => e.isMain), hasLength(28));
      expect(r.headers['cache-control'], 'no-store');
    });

    test('认不出：unmatched、原因、没有链', () async {
      final r = await call(withMatch(), 'POST', '/v1/match', json: {'titles': ['完全没有这部番'], 'episodes': [1, 2]});
      conforms('/v1/match', 'POST', 200, r.body);
      final b = r.body as Map;
      expect([b['state'], b['reason'], b['chain'], b['subject_id']], ['unmatched', 'no_candidate', null, null]);
    });

    test('服务端认的和客户端拿通用接口认的一样（同一份规则、同样的数据）', () async {
      final s = withMatch();
      final served = (await call(s, 'POST', '/v1/match', json: frieren())).body as Map;
      // 客户端的做法：/v1/search 的条目换成 /v0 的样子再打分。
      final search = (await call(s, 'POST', '/v1/search', json: {'q': '葬送的芙莉莲', 'limit': 10})).body as Map;
      final viaApi = [for (final i in search['items'] as List) MoBgmSubject.fromJson(moModuoSubject(i as Map, null))];
      final inProc = await MoServerMatchCatalog(MoCatalog(db), MoCatalogSearch(db, normalizer: normalizer), nsfw: false).search('葬送的芙莉莲');
      expect([for (final x in inProc) (x.id, x.aliases.join('|'), x.eps)], [for (final x in viaApi) (x.id, x.aliases.join('|'), x.eps)]);
      expect(served['subject_id'], viaApi.first.id);
    });

    test('批量：顺序对应；认番单独一档，按组数扣；超过 20 组、某一组不对都是 400', () async {
      final s = withMatch(config: const MoApiConfig(limits: MoRateLimits(matchPerMinute: 3, searchPerMinute: 1)));
      // 搜索的额度用完了也不影响认番。
      await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲'});
      expect((await call(s, 'POST', '/v1/search', json: {'q': '芙莉莲'})).status, 429);
      final r = await call(s, 'POST', '/v1/match/batch', json: {
        'groups': [frieren(), {'titles': ['完全没有这部番']}],
      });
      expect(r.status, 200);
      conforms('/v1/match/batch', 'POST', 200, r.body);
      final results = (r.body as Map)['results'] as List;
      expect([for (final x in results) (x as Map)['state']], ['auto', 'unmatched']);
      // 已经用了 2 个额度，还剩 1 个：再来两组就 429。
      final again = await call(s, 'POST', '/v1/match/batch', json: {'groups': [frieren(), frieren()]});
      expect(again.status, 429);
      expect(again.headers['retry-after'], isNotNull);
      final s2 = withMatch();
      expect((await call(s2, 'POST', '/v1/match/batch', json: {'groups': List.filled(21, frieren())})).status, 400);
      final bad = await call(s2, 'POST', '/v1/match/batch', json: {'groups': [frieren(), {'titles': []}]});
      expect([bad.status, ((bad.body as Map)['error'] as Map)['message']], [400, startsWith('第 2 组')]);
    });

    test('输入不对是 400；没有认番时 404；meta 里带版本', () async {
      final s = withMatch();
      for (final body in [
        {'titles': []},
        {'titles': ['a'], 'season': 0},
        {'titles': ['a'], 'kind': 'ova'},
        {'titles': ['a'], 'nsfw': 2},
      ]) {
        expect((await call(s, 'POST', '/v1/match', json: body)).status, 400, reason: '$body');
      }
      expect((await call(server(), 'POST', '/v1/match', json: frieren())).status, 404);
      final meta = await call(s, 'GET', '/v1/meta');
      conforms('/v1/meta', 'GET', 200, meta.body);
      expect((meta.body as Map)['matcher_version'], startsWith(moMatchVersion));
      expect(((await call(server(), 'GET', '/v1/meta')).body as Map)['matcher_version'], isNull);
    });

    test('改正表：钉到条目、不是番剧、要人确认；查错的行不用；文件变了自动重读，版本跟着变', () async {
      final s = withMatch();
      final before = ((await call(s, 'POST', '/v1/match', json: frieren())).body as Map)['matcher_version'];
      expect(before, '$moMatchVersion+o.none');
      table.writeAsStringSync([
        '# 说明',
        '完全没有这部番\t\t\t\t400602\t测试：钉到芙莉莲',
        '葬送的芙莉莲\t\t2023\ttv\tnot_anime\t测试',
        '另一部\t2\t\t\tpending\t测试',
        '坏的一行\tx\t\t\t1\t',
        '不在库里\t\t\t\t424242\t',
        '缺列',
      ].join('\n'));
      clock = clock.add(const Duration(seconds: 1));
      final pinned = (await call(s, 'POST', '/v1/match', json: {'titles': ['完全没有这部番'], 'episodes': [1]})).body as Map;
      expect([pinned['state'], pinned['subject_id']], ['auto', 400602]);
      expect(pinned['matcher_version'], isNot(before));
      final na = (await call(s, 'POST', '/v1/match', json: frieren())).body as Map;
      expect([na['state'], na['reason'], na['chain']], ['pending', 'not_anime', null]);
      // 候选照常给（对话框里用）。
      expect(((na['candidates'] as List).first as Map)['subject'], containsPair('id', 400602));
      final p = (await call(s, 'POST', '/v1/match', json: {'titles': ['另一部'], 'season': 2})).body as Map;
      expect([p['state'], p['reason']], ['pending', 'override_pending']);
      // 季不对的不算。
      expect(((await call(s, 'POST', '/v1/match', json: {'titles': ['另一部'], 'season': 3})).body as Map)['reason'], isNot('override_pending'));
      final t = MoMatchOverrides.parse(table.readAsStringSync(), normalizer, exists: (id) => id != 424242);
      expect(t.rows, hasLength(3));
      expect(t.problems, hasLength(3));
    });

    test('访问日志：认番只记路径模板，不记作品名和集号', () async {
      final s = withMatch();
      await call(s, 'POST', '/v1/match', json: frieren());
      await call(s, 'POST', '/v1/match/batch', json: {'groups': [frieren()]});
      expect(logs.any((l) => l.contains(' /v1/match ')), isTrue);
      expect(logs.any((l) => l.contains(' /v1/match/batch ')), isTrue);
      expect(logs.any((l) => l.contains('芙莉莲') || l.contains('400602')), isFalse);
    });
  });

  group('新集清单', () {
    late Directory dir;
    late MoApiServer s;
    int at(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
    Map<String, Object?> row({int m = 4088, int g = 370, int n = 7, Object? e = 11, Map<String, Object?> more = const {}}) =>
        {'m': m, 'g': g, 'n': n, 'e': e, 't': at(now), 'p': at(now) - 600, ...more};
    Map<String, Object?> feed(List<Object?> items, {String epoch = 'a1', Map<String, Object?> more = const {}}) =>
        {'epoch': epoch, 'latest': 9, 'since': 2, 'spread': 10, 'items': items, ...more};
    void put(String name, Object body) => File('${dir.path}/$name').writeAsStringSync(jsonEncode(body));
    void status([Map<String, Object?> more = const {}]) =>
        put(MoUpdates.statusFile, {'checked': at(now), 'last_release': at(now), 'seen': 30, 'unmatched': 1, 'stopped': null, ...more});
    void tick([Duration d = const Duration(seconds: 6)]) => now = now.add(d);

    setUp(() {
      dir = Directory.systemTemp.createTempSync('moduo_updates');
      put(MoUpdates.recentFile, feed([row()]));
      put(MoUpdates.allFile, feed([row(), row(m: 5, e: null, more: {'maybe': true})], more: {'since': 0}));
      status();
      s = server(config: MoApiConfig(updates: MoUpdates(dir, clock: () => now, log: logs.add)));
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<Response> get(String path, [Map<String, String> headers = const {}]) async =>
        s.handler(Request('GET', Uri.parse('http://localhost$path'), headers: {'user-agent': 'Moduo/0.4.0', 'x-test-ip': '198.51.100.1', ...headers}));

    test('两份清单照 openapi 的样子给，带检查时间；没开的服务回 404', () async {
      for (final (path, n) in [('/v1/updates/mikan', 1), ('/v1/updates/mikan/all', 2)]) {
        final r = await call(s, 'GET', path);
        expect(r.status, 200);
        conforms(path, 'GET', 200, r.body);
        expect(((r.body as Map)['items'] as List).length, n);
        expect(r.headers['x-moduo-checked'], '${at(now)}');
        expect(r.headers['cache-control'], 'no-cache');
        final off = await call(server(), 'GET', path);
        expect((off.status, MoApiServer.templateOf(path)), (404, path));
      }
      expect((await call(server(), 'GET', '/v1/health/updates')).status, 404);
    });

    test('没变回 304，也带检查时间；代理改过的 ETag 也认；变了就给新的', () async {
      final tag = (await get('/v1/updates/mikan')).headers['etag']!;
      tick();
      status();
      for (final t in [tag, 'W/$tag', '"x", ${tag.substring(0, tag.length - 1)}-gzip"']) {
        final r = await get('/v1/updates/mikan', {'if-none-match': t});
        expect((r.statusCode, await r.readAsString(), r.headers['x-moduo-checked'], r.headers['etag']), (304, '', '${at(now)}', tag));
      }
      put(MoUpdates.recentFile, feed([row(n: 8)]));
      tick();
      final r = await get('/v1/updates/mikan', {'if-none-match': tag});
      expect(r.statusCode, 200);
      expect(r.headers['etag'], isNot(tag));
    });

    test('40 分钟没成功回 503，正文和响应头都有检查时间；恢复了照常给', () async {
      final checked = at(now);
      tick(const Duration(minutes: 40));
      expect((await get('/v1/updates/mikan')).statusCode, 200);
      tick();
      for (final path in ['/v1/updates/mikan', '/v1/updates/mikan/all']) {
        final r = await call(s, 'GET', path);
        expect(r.status, 503);
        conforms(path, 'GET', 503, r.body);
        expect(((r.body as Map)['checked_at'], r.headers['x-moduo-checked'], r.headers['retry-after']), (checked, '$checked', '600'));
      }
      status();
      tick();
      expect((await get('/v1/updates/mikan')).statusCode, 200);
    });

    test('清单删掉就撤下，几秒内生效；从没成功过时没有检查时间', () async {
      expect((await get('/v1/updates/mikan')).statusCode, 200);
      File('${dir.path}/${MoUpdates.recentFile}').deleteSync();
      tick();
      final r = await call(s, 'GET', '/v1/updates/mikan');
      expect((r.status, (r.body as Map).containsKey('checked_at')), (503, true));
      final empty = server(config: MoApiConfig(updates: MoUpdates(Directory('${dir.path}/none'), clock: () => now)));
      final e = await call(empty, 'GET', '/v1/updates/mikan');
      expect((e.status, (e.body as Map).containsKey('checked_at'), e.headers.containsKey('x-moduo-checked')), (503, false, false));
      expect((await call(empty, 'GET', '/v1/health/updates')).status, 503);
    });

    test('文件里混进标题、链接、哈希：整份不用，继续给上一份，日志里也没有', () async {
      final before = await (await get('/v1/updates/mikan')).readAsString();
      const hash = '0123456789abcdef0123456789abcdef01234567';
      for (final bad in [
        feed([row(more: {'title': '[组] 标题 - 11'})]),
        feed([row(e: 'magnet:?xt=urn:btih:$hash')]),
        feed([row(more: {'p': 'https://example.com/x.torrent'})]),
        feed([row(more: {'maybe': '标题'})]),
        feed([row()], epoch: hash),
        feed([row()], more: {'link': 'https://example.com'}),
        feed([row()], more: {'spread': '标题'}),
        feed([row(n: 10)]),
      ]) {
        logs.clear();
        put(MoUpdates.recentFile, bad);
        tick();
        final text = await (await get('/v1/updates/mikan')).readAsString();
        expect(text, before);
        expect(logs.join(), contains('updates: refused mikan.json'));
        expect(logs.join(), isNot(matches(RegExp('标题|magnet|example|$hash|link'))));
      }
      expect(before, isNot(matches(RegExp(r'[^\x00-\x7f]|http|[0-9a-f]{32}'))));
    });

    test('健康检查：太久没成功、太久没新发布、认不出的太多、自己停了，各回 503', () async {
      Future<({int status, List<Object?> problems})> health() async {
        tick();
        final r = await call(s, 'GET', '/v1/health/updates');
        conforms('/v1/health/updates', 'GET', r.status, r.body);
        return (status: r.status, problems: (r.body as Map)['problems'] as List);
      }

      expect((await health()).status, 200);
      for (final (more, why) in [
        ({'checked': at(now) - 2401}, 'stale'),
        ({'checked': null}, 'stale'),
        ({'last_release': at(now) - 86401}, 'quiet'),
        ({'seen': 10, 'unmatched': 4}, 'unmatched'),
        ({'stopped': 'blocked'}, 'blocked'),
        ({'stopped': 'challenge'}, 'challenge'),
        ({'stopped': 'robots'}, 'robots'),
      ]) {
        status(more);
        final h = await health();
        expect(h.status, 503, reason: why);
        expect(h.problems, [why]);
      }
      status({'seen': 9, 'unmatched': 9});
      expect((await health()).status, 200);
      status({'seen': 10, 'unmatched': 3});
      expect((await health()).status, 200);
    });
  });
}

// ---------------------------------------------------------------- a tiny OpenAPI schema checker

Object? _plain(Object? v) => v is YamlMap
    ? {for (final e in v.entries) '${e.key}': _plain(e.value)}
    : v is YamlList
        ? [for (final x in v) _plain(x)]
        : v;

Object? _ref(Map<String, Object?> spec, String ref) {
  Object? node = spec;
  for (final part in ref.substring(2).split('/')) {
    node = (node as Map)[part];
  }
  return node;
}

void _check(Map<String, Object?> spec, Map schema, Object? v, String at, List<String> problems) {
  if (schema[r'$ref'] != null) return _check(spec, _ref(spec, schema[r'$ref'] as String) as Map, v, at, problems);
  if (schema['oneOf'] != null) {
    final branches = schema['oneOf'] as List;
    final ok = branches.any((b) {
      final p = <String>[];
      _check(spec, b as Map, v, at, p);
      return p.isEmpty;
    });
    if (!ok) problems.add('$at 不符合 oneOf 里的任何一种');
    return;
  }
  if (schema['allOf'] != null) {
    for (final s in schema['allOf'] as List) {
      _check(spec, s as Map, v, at, problems);
    }
    return;
  }
  if (v == null) {
    if (schema['nullable'] != true && schema['type'] != null) problems.add('$at 是 null');
    return;
  }
  switch (schema['type']) {
    case 'object':
      if (v is! Map) return problems.add('$at 不是对象');
      for (final k in (schema['required'] as List? ?? const [])) {
        if (!v.containsKey(k)) problems.add('$at 缺 $k');
      }
      final props = (schema['properties'] as Map?) ?? const {};
      for (final e in v.entries) {
        final p = props[e.key];
        if (p is Map) {
          _check(spec, p, e.value, '$at.${e.key}', problems);
        } else if (schema['additionalProperties'] is Map) {
          _check(spec, schema['additionalProperties'] as Map, e.value, '$at.${e.key}', problems);
        }
      }
    case 'array':
      if (v is! List) return problems.add('$at 不是数组');
      for (var i = 0; i < v.length; i++) {
        _check(spec, schema['items'] as Map, v[i], '$at[$i]', problems);
      }
    case 'string':
      if (v is! String) return problems.add('$at 不是字符串');
      final en = schema['enum'] as List?;
      if (en != null && !en.contains(v)) problems.add('$at 不在 $en 里');
      final pattern = schema['pattern'] as String?;
      if (pattern != null && !RegExp(pattern).hasMatch(v)) problems.add('$at 不符合 $pattern');
    case 'integer':
      if (v is! int) problems.add('$at 不是整数');
    case 'number':
      if (v is! num) problems.add('$at 不是数字');
    case 'boolean':
      if (v is! bool) problems.add('$at 不是布尔值');
  }
}
