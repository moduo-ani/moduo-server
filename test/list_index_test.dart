import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:moduo_match/moduo_match.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/api/rate_limit.dart';
import 'package:moduo_server/api/server.dart';
import 'package:moduo_server/api/source.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/check.dart';
import 'package:moduo_server/catalog/importer.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/jobs/home.dart';
import 'package:moduo_server/match/match_service.dart';
import 'package:moduo_server/search/search.dart';
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// 分类和每日放送从内存里的几列挑条目：要和直接查库一样。认番一次一组、按用时扣次数。
void main() {
  late Directory out;
  late String path;
  late Database db;
  late MoNormalizer normalizer;

  setUpAll(() async {
    moLoadSqlite();
    normalizer = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    out = await Directory.systemTemp.createTemp('moduo_lists');
    final r = await moImportCatalog(MoImportOptions(
      archive: File('test/fixtures/mini-dump.zip'),
      bangumiData: File('test/fixtures/bangumi-data-mini.json'),
      outDir: out,
      dumpDate: '2026-11-10',
      normalizer: normalizer,
      check: const MoCheckOptions(minSubjects: 10),
    ));
    path = r.dbFile.path;
    sqlite3.open(path)
      ..execute('UPDATE subjects SET nsfw = 1 WHERE id = 8')
      ..execute("UPDATE subjects SET tags = json_insert(tags, '\$[#]', json('{\"name\":\"重复\",\"count\":1}'), '\$[#]', json('{\"name\":\"重复\",\"count\":2}')) WHERE id % 2 = 0")
      ..dispose();
    db = sqlite3.open(path, mode: OpenMode.readOnly);
  });
  tearDownAll(() async {
    db.dispose();
    await out.delete(recursive: true);
  });

  test('分类：随机组合的条件、排序、翻页，都和直接查库一样', () {
    final c = MoCatalog(db), rnd = Random(3);
    List<Object?> all(String sql) => [for (final r in db.select(sql)) r.columnAt(0)];
    final tags = [...all("SELECT DISTINCT json_extract(j.value, '\$.name') FROM subjects s, json_each(s.tags) j"), '没有这个标签', '重复'];
    final studios = [...all("SELECT DISTINCT person_id FROM subject_credits WHERE kind = 'studio' AND person_id IS NOT NULL").map((x) => '$x'), ...all("SELECT DISTINCT name FROM subject_credits WHERE kind = 'studio'"), ...all("SELECT DISTINCT name_cn FROM subject_credits WHERE kind = 'studio' AND name_cn <> ''"), '没有'];
    final platforms = all('SELECT DISTINCT platform_name FROM subjects WHERE platform_name IS NOT NULL'), seasons = all('SELECT DISTINCT season FROM subjects WHERE season IS NOT NULL');
    T? some<T>(List<Object?> l, [int of = 3]) => l.isEmpty || rnd.nextInt(of) != 0 ? null : l[rnd.nextInt(l.length)] as T;
    var hits = 0;
    for (var i = 0; i < 1500; i++) {
      final where = ['1 = 1'], args = <Object?>[];
      void add(String w, List<Object?> a) {
        where.add(w);
        args.addAll(a);
      }

      final nsfw = rnd.nextBool(), y = 1960 + rnd.nextInt(68);
      if (!nsfw) add('s.nsfw = 0', []);
      final asked = [for (var k = rnd.nextInt(4); k > 0; k--) tags[rnd.nextInt(tags.length)] as String];
      for (final t in asked) {
        add("EXISTS (SELECT 1 FROM json_each(s.tags) j WHERE json_extract(j.value, '\$.name') = ?)", [t]);
      }
      var studio = some<String>(studios, 4);
      if (studio != null && rnd.nextBool()) studio = studio.toUpperCase();
      if (studio != null) {
        final id = int.tryParse(studio);
        add("EXISTS (SELECT 1 FROM subject_credits c WHERE c.subject_id = s.id AND c.kind = 'studio' AND ${id != null ? 'c.person_id = ?' : '(c.name = ? COLLATE NOCASE OR c.name_cn = ?)'})", [id ?? studio, if (id == null) studio]);
      }
      final platform = some<String>(platforms), season = some<String>(seasons, 5), source = some<String>(['novel', 'light_novel', 'manga', 'original']);
      if (platform != null) add('s.platform_name = ?', [platform]);
      if (season != null) add('s.season = ?', [season]);
      if (source != null) add(source == 'novel' ? "s.source_type IN ('novel', 'light_novel')" : 's.source_type = ?', [if (source != 'novel') source]);
      final from = rnd.nextInt(3) == 0 ? '$y-01-01' : null, before = rnd.nextInt(3) == 0 ? '${y + 5}-01-01' : null;
      if (from != null) add('s.date >= ?', [from]);
      if (before != null) add('s.date < ?', [before]);
      final sort = ['rank', 'date', 'popular'][rnd.nextInt(3)], limit = 1 + rnd.nextInt(8), offset = rnd.nextInt(3) * rnd.nextInt(6);
      final order = {'date': 's.date IS NULL, s.date ASC, s.collects DESC, s.id', 'popular': 's.collects DESC, s.id', 'rank': 's.rank IS NULL, s.rank ASC, s.collects DESC, s.id'}[sort];
      final want = all0(db, 'SELECT s.id FROM subjects s WHERE ${where.join(' AND ')} ORDER BY $order', args);
      final got = c.browse(from: from, before: before, platform: platform, tags: asked, studio: studio, sourceType: source, season: season, sort: sort, limit: limit, offset: offset, nsfw: nsfw);
      expect([got.total, for (final i in got.items) i['id']], [want.length, ...want.skip(offset).take(limit)], reason: '${where.join(' AND ')} $args $sort $limit $offset');
      hits += want.length;
    }
    expect(hits, greaterThan(500));
  });

  test('每日放送：几个不同的日子，都和直接查库一样', () {
    for (final now in [for (var d = 0; d < 40; d++) DateTime.utc(2023, 9, 1, 3).add(Duration(days: d * 29))]) {
      for (final nsfw in [false, true]) {
        final got = MoCatalog(db, clock: () => now).calendar(nsfw: nsfw);
        String day(int d) => now.add(Duration(days: d)).toIso8601String().substring(0, 10);
        final from = day(-10), to = day(10), iso = now.toIso8601String();
        final want = <int, List<Object?>>{for (var d = 1; d <= 7; d++) d: []};
        for (final s in db.select('''
SELECT s.id, s.air_weekday, (SELECT MAX(e.airdate) FROM episodes e WHERE e.subject_id = s.id AND e.type = 0 AND e.airdate BETWEEN ? AND ?) AS near
FROM subjects s
WHERE ((s.air_begin IS NOT NULL AND s.air_begin <= ? AND (s.air_end IS NULL OR s.air_end >= ?))
   OR EXISTS (SELECT 1 FROM episodes e WHERE e.subject_id = s.id AND e.type = 0 AND e.airdate BETWEEN ? AND ?))${nsfw ? '' : ' AND s.nsfw = 0'}
ORDER BY s.collects DESC, s.id''', [from, to, iso, iso, from, to])) {
          final wd = s['air_weekday'] as int? ?? (s['near'] == null ? null : DateTime.tryParse(s['near'] as String)?.weekday);
          if (wd != null) want[wd]!.add(s['id']);
        }
        expect({for (final d in got) d['weekday']: [for (final i in d['items'] as List) (i as Map)['id']]}, want, reason: iso);
      }
    }
  });

  test('任务改了在用的库：后台重新读，先用旧的答，30 秒里最多一次', () async {
    final copy = File(path).copySync('${out.path}/live.db').path;
    var now = DateTime.utc(2026, 11, 14);
    final r = sqlite3.open(copy, mode: OpenMode.readOnly), w = sqlite3.open(copy);
    addTearDown(r.dispose);
    addTearDown(w.dispose);
    final c = MoCatalog(r, clock: () => now)..warm();
    int tagged() => c.browse(tags: ['新标签']).total;
    expect(tagged(), 0);
    w.execute("UPDATE subjects SET tags = json_insert(tags, '\$[#]', json('{\"name\":\"新标签\"}')) WHERE id = 400602");
    expect(tagged(), 0);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(tagged(), 0, reason: '还没到 30 秒');
    now = now.add(const Duration(seconds: 31));
    expect(tagged(), 0);
    for (var i = 0; i < 100 && tagged() == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(tagged(), 1);
  });

  test('坏了一行标签的库照样换得上、起得来，只有那一部少了标签；读不了的库不换，继续用旧的', () {
    final home = MoHome(Directory('${out.path}/home')..createSync());
    void add(String name, String sql) {
      File(path).copySync(home.path(name));
      final d = sqlite3.open(home.path(name));
      if (sql.isNotEmpty) d.execute(sql);
      d.dispose();
    }

    void use(String name) => home.switchTo(name, now: DateTime.utc(2026, 11, 24));
    add('catalog-2026-11-10.db', '');
    add('catalog-2026-11-17.db', "UPDATE subjects SET tags = '[{\"name\":' WHERE id = 400602");
    add('catalog-2026-11-24.db', 'ALTER TABLE subject_credits RENAME TO gone');
    use('catalog-2026-11-10.db');
    final lines = <String>[];
    var now = DateTime.utc(2026, 11, 24);
    final s = MoHomeSource.open(home, normalizer, clock: () => now, log: lines.add);
    addTearDown(s.dispose);
    final all = s.catalog.browse(limit: 50).total, tag = (jsonDecode(db.select('SELECT tags FROM subjects WHERE id = 400602').first['tags'] as String) as List).first['name'] as String;
    final tagged = s.catalog.browse(tags: [tag]).total;
    use('catalog-2026-11-17.db');
    expect(s.refresh(), isTrue);
    expect((s.name, s.catalog.browse(limit: 50).total, s.catalog.browse(tags: [tag]).total), ('catalog-2026-11-17.db', all, tagged - 1));
    MoHomeSource.open(home, normalizer).dispose();
    use('catalog-2026-11-24.db');
    expect(s.refresh(), isFalse);
    expect(lines.last, startsWith('换库失败，继续用 catalog-2026-11-17.db'));
    // 五分钟里不再试；到时间文件好了就换上。
    final n = lines.length;
    now = now.add(const Duration(minutes: 4));
    expect((s.refresh(), lines.length), (false, n));
    now = now.add(const Duration(minutes: 2));
    expect((s.refresh(), lines.length), (false, n + 1));
    expect((s.name, s.catalog.browse(limit: 50).total), ('catalog-2026-11-17.db', all));
    expect(s.search.search('药屋少女的呢喃'), isNotEmpty);
    // 换成别的库，不用等。
    use('catalog-2026-11-10.db');
    expect(s.refresh(), isTrue);
    sqlite3.open(home.path('catalog-2026-11-24.db'))
      ..execute('ALTER TABLE gone RENAME TO subject_credits')
      ..dispose();
    use('catalog-2026-11-24.db');
    expect((s.refresh(), s.name), (true, 'catalog-2026-11-24.db'));
  });

  group('认番', () {
    Request req(String path, {Object? json, String ip = '198.51.100.1'}) => Request(json == null ? 'GET' : 'POST', Uri.parse('http://localhost$path'),
        body: json == null ? null : jsonEncode(json), headers: {'user-agent': 'Moduo/0.4.0', 'x-test-ip': ip});
    Object groups(int n) => {
          'groups': [
            for (var i = 0; i < n; i++) {'titles': ['名字$i'], 'season': null, 'year': null, 'episodes': [1], 'movie_like': false}
          ]
        };
    MoApiServer server(int ms, {MoRateLimits limits = const MoRateLimits()}) => MoApiServer(
        catalog: MoCatalog(db),
        search: MoCatalogSearch(db, normalizer: normalizer),
        match: _Slow(normalizer, ms),
        config: MoApiConfig(limits: limits),
        ipOf: (r) => r.headers['x-test-ip']!,
        log: (_) {});

    test('一批很慢时，别的请求只等一组，不等一批', () async {
      final s = server(40);
      final batch = Future.value(s.handler(req('/v1/match/batch', json: groups(20))));
      var done = false, worst = 0;
      unawaited(batch.then((_) => done = true));
      await Future<void>.delayed(const Duration(milliseconds: 1));
      var asked = 0;
      while (!done) {
        final sw = Stopwatch()..start();
        await Future<void>.delayed(Duration.zero);
        expect((await s.handler(req('/v1/meta', ip: '203.0.113.${asked++ % 200}'))).statusCode, 200);
        if (sw.elapsedMilliseconds > worst) worst = sw.elapsedMilliseconds;
      }
      expect(asked, greaterThan(10));
      expect(worst, lessThan(400));
      final got = jsonDecode(await (await batch).readAsString()) as Map;
      expect((got['results'] as List).map((r) => (r as Map)['name']), [for (var i = 0; i < 20; i++) '名字$i']);
    });

    test('认得久的多扣次数：以后要等；平常的不多扣；别人不受影响', () async {
      const limits = MoRateLimits(matchPerMinute: 30);
      final slow = server(200, limits: limits), quick = server(0, limits: limits);
      Future<int> one(MoApiServer s, String ip) async => (await s.handler(req('/v1/match', json: (groups(1) as Map)['groups'][0], ip: ip))).statusCode;
      final a = [for (var i = 0; i < 8; i++) await one(slow, '198.51.100.1')];
      expect(a.first, 200);
      expect(a.last, 429);
      expect(await one(slow, '198.51.100.2'), 200);
      expect({for (var i = 0; i < 25; i++) await one(quick, '198.51.100.1')}, {200});
    });

    test('等着认的太多：认番回 503，别的接口照常', () async {
      final s = server(20);
      final all = [for (var i = 0; i < 30; i++) Future.value(s.handler(req('/v1/match/batch', json: groups(5), ip: '198.51.100.${i ~/ 5}')))];
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect((await s.handler(req('/v1/meta', ip: '203.0.113.1'))).statusCode, 200);
      final got = [for (final r in await Future.wait(all)) r.statusCode];
      expect((got.where((x) => x == 200).length, got.where((x) => x == 503).length), (MoApiServer.maxMatching, 30 - MoApiServer.maxMatching));
    });
  });
}

List<Object?> all0(Database db, String sql, List<Object?> args) => [for (final r in db.select(sql, args)) r.columnAt(0)];

/// 占着线程算一会儿的认番。
class _Slow extends MoMatchService {
  _Slow(MoNormalizer n, this.ms) : super(normalizer: n);
  final int ms;
  @override
  Future<Map<String, Object?>> match(MoCatalog catalog, MoCatalogSearch search, MoMatchQuery query,
      {required bool nsfw, Future<void> Function()? pause}) async {
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < ms) {}
    return {'name': query.titles.first};
  }
}
