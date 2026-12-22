/// Jobs: upstream rules, covers and posters, daily increment, weekly rebuild / switch / rollback,
/// scheduling — all against the local fake upstream, with a fake clock.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:image/image.dart' as img;
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/api/server.dart';
import 'package:moduo_server/api/source.dart';
import 'package:moduo_server/catalog/aliases.dart';
import 'package:moduo_server/catalog/check.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/jobs/cli.dart';
import 'package:moduo_server/jobs/home.dart';
import 'package:moduo_server/jobs/runner.dart';
import 'package:moduo_server/jobs/scheduler.dart';
import 'package:moduo_server/jobs/weekly.dart';
import 'package:moduo_server/posters/posters.dart';
import 'package:moduo_server/state/auxiliary.dart';
import 'package:moduo_server/state/changes.dart';
import 'package:moduo_server/state/site_ledger.dart';
import 'package:moduo_server/upstream/bangumi_api.dart';
import 'package:moduo_server/upstream/upstream.dart';
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/fake_upstream.dart';

late MoNormalizer normalizer;
late FakeUpstream fake;
late Directory tmp;
final miniIds = <int>{};

MoUpstreamConfig upstreamConfig({int maxAttempts = 5}) => MoUpstreamConfig(
      developer: 'tester',
      homepage: 'https://example.com/moduo-server',
      overrides: fake.overrides,
      maxAttempts: maxAttempts,
    );

/// A server home with its own fake clock, upstream client and auxiliary.db.
class Rig {
  Rig(String name, {DateTime? start, int maxAttempts = 5})
      : clock = FakeClock(start ?? DateTime.utc(2026, 11, 18, 4)),
        home = MoHome(Directory('${tmp.path}/$name')..createSync(recursive: true)) {
    up = MoUpstream(upstreamConfig(maxAttempts: maxAttempts), clock: clock.call, sleep: clock.sleep);
    aux = MoAuxiliary.open(home.auxiliaryPath);
    ctx = MoJobContext(
        home: home, normalizer: normalizer, upstream: up, aux: aux, clock: clock.call, siteLimits: const MoSiteLimits(minItems: 10));
  }
  final FakeClock clock;
  final MoHome home;
  late final MoUpstream up;
  late final MoAuxiliary aux;
  late final MoJobContext ctx;

  MoWeeklyOptions weeklyOptions({int minSubjects = 10, Map<String, Object?>? golden}) => MoWeeklyOptions(
        home: home,
        normalizer: normalizer,
        manualAliases: File('data/aliases-manual.tsv'),
        golden: golden ?? {'items': [{'q': '葬送的芙莉莲', 'id': 400602, 'category': 'x'}]},
        check: MoCheckOptions(minSubjects: minSubjects),
        siteLimits: const MoSiteLimits(minItems: 10),
      );

  Future<MoWeeklyResult> weekly({int minSubjects = 10}) => moRunWeekly(ctx, weeklyOptions(minSubjects: minSubjects));

  Database live() => sqlite3.open(home.path(home.current!), mode: OpenMode.readOnly);

  void dispose() {
    up.close();
    aux.dispose();
  }
}

void main() {
  setUpAll(() async {
    moLoadSqlite();
    normalizer = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    tmp = await Directory.systemTemp.createTemp('moduo_jobs');
    fake = await FakeUpstream.start();
    fake.loadRecorded();
    fake.dump = File('test/fixtures/mini-dump.zip').readAsBytesSync();
    fake.bangumiData = File('test/fixtures/bangumi-data-mini.json').readAsBytesSync();
    // ids of the small catalog
    final r = Rig('ids');
    expect((await r.weekly()).switchedTo, isNotNull);
    final db = r.live();
    miniIds.addAll([for (final row in db.select('SELECT id FROM subjects')) row['id'] as int]);
    db.dispose();
    r.dispose();
    fake.catalogIds.addAll(miniIds);
  });

  tearDownAll(() async {
    await fake.close();
    await tmp.delete(recursive: true);
  });

  setUp(() {
    fake.paths.clear();
    fake.userAgents.clear();
    fake.faults.clear();
    fake.hidden.clear();
    fake.noCover.clear();
    fake.garbage.clear();
    fake.truncated.clear();
    fake.coverVersion.clear();
    fake.dumpName = 'dump-2026-11-17.210405Z.zip';
    fake.latestShaOverride = null;
    fake.latestSizeOverride = null;
    fake.dump = File('test/fixtures/mini-dump.zip').readAsBytesSync();
  });

  group('上游的规矩', () {
    test('User-Agent 写明开发者、应用名、版本、主页；没设开发者或主页就不启动（命令行退出码 78）', () async {
      expect(const MoUpstreamConfig().problem, contains('开发者'));
      expect(const MoUpstreamConfig(developer: 'x').problem, contains('主页'));
      expect(() => MoUpstream(const MoUpstreamConfig()), throwsA(isA<MoUpstreamError>()));
      final c = upstreamConfig();
      expect(c.userAgent, 'tester/moduo-server/$moServerVersion (https://example.com/moduo-server)');

      final r = Rig('ua');
      await MoBangumiApi(r.up).calendar();
      expect(fake.userAgents.single, c.userAgent);
      r.dispose();

      final parser = ArgParser();
      moAddJobCommands(parser);
      final cmd = parser.parse(['covers', '--home', '${tmp.path}/ua']).command!;
      expect(await moRunJobCommand(cmd, normalizer), MoExit.config);
    });

    test('只连允许的上游，不抓网页；跳转也逐跳检查', () async {
      final r = Rig('hosts');
      await expectLater(r.up.getJson(Uri.parse('https://bgm.tv/subject/400602')), throwsA(isA<MoUpstreamError>()));
      await expectLater(r.up.getJson(Uri.parse('https://example.com/a.json')), throwsA(isA<MoUpstreamError>()));
      await expectLater(r.up.getJson(Uri.parse('http://api.bgm.tv/calendar').replace(host: 'evil.test')), throwsA(isA<MoUpstreamError>()));
      expect(fake.paths, isEmpty, reason: '一个请求都没发出去');
      r.dispose();
    });

    test('每秒不超过 1 次；429 照 Retry-After 等；5xx 指数退避；重试用完报错', () async {
      final r = Rig('pace');
      final api = MoBangumiApi(r.up);
      final t0 = r.clock.now;
      for (var i = 0; i < 5; i++) {
        await api.calendar();
      }
      expect(r.clock.now.difference(t0), greaterThanOrEqualTo(const Duration(seconds: 4)), reason: '5 次请求至少跨 4 秒');

      // 补封面时接口和图床合起来每秒一次：一次接口加一次取图至少隔 1 秒。
      r.up.combined = true;
      var tc = r.clock.now;
      for (var i = 0; i < 3; i++) {
        await api.subject(400602);
        await api.image(Uri.parse(FakeUpstream.imagesOf(400602, 'v1')['medium']!));
      }
      expect(r.clock.now.difference(tc), greaterThanOrEqualTo(const Duration(seconds: 5)), reason: '6 次请求合起来至少跨 5 秒');
      r.up.combined = false;
      tc = r.clock.now;
      await api.subject(400602);
      await api.image(Uri.parse(FakeUpstream.imagesOf(400602, 'v1')['medium']!));
      expect(r.clock.now.difference(tc), lessThan(const Duration(seconds: 2)), reason: '分开算时接口和图床各走各的');

      fake.faults['/calendar'] = [() => retryAfter(7)];
      var t = r.clock.now;
      await api.calendar();
      expect(r.clock.now.difference(t), greaterThanOrEqualTo(const Duration(seconds: 7)));

      fake.faults['/calendar'] = [serverError, serverError, serverError];
      t = r.clock.now;
      await api.calendar();
      expect(r.clock.sleeps.reversed.take(3).toList().reversed, [const Duration(seconds: 2), const Duration(seconds: 4), const Duration(seconds: 8)]);
      expect(r.clock.now.difference(t), greaterThanOrEqualTo(const Duration(seconds: 14)));

      fake.faults['/calendar'] = List.generate(5, (_) => serverError);
      await expectLater(api.calendar(), throwsA(isA<MoUpstreamError>()));
      expect(await api.subject(99999999), isNull, reason: '404 不重试，当作没有');
      r.dispose();
    });
  });

  group('海报', () {
    test('只取 800 宽的一张，本机缩出 400、200；文件名带哈希；坏图（乱码、截断）不收', () {
      final store = MoPosterStore(Directory('${tmp.path}/store'));
      final hash = store.put(400602, FakeUpstream.jpeg('a'));
      expect(hash, matches(RegExp(r'^[0-9a-f]{12}$')));
      for (final e in moPosterSizes.entries) {
        final f = File(store.fileOf(400602, hash, e.key));
        expect(f.path, contains('${Platform.pathSeparator}602${Platform.pathSeparator}400602_${hash}_${e.key}.jpg'));
        expect(img.decodeJpg(f.readAsBytesSync())!.width, e.value);
      }
      expect(File(store.fileOf(400602, hash, 'l')).readAsBytesSync(), FakeUpstream.jpeg('a'), reason: '本来就是 800 宽的 JPEG，原样存，不再压一遍');
      final wide = store.put(1, FakeUpstream.jpeg('b', width: 1200, height: 1700));
      expect(img.decodeJpg(File(store.fileOf(1, wide, 'l')).readAsBytesSync())!.width, 800);
      final full = FakeUpstream.jpeg('c');
      expect(() => store.put(2, full.sublist(0, full.length ~/ 2)), throwsA(isA<MoPosterError>()));
      expect(() => store.put(2, Uint8List.fromList(List.filled(4000, 7))), throwsA(isA<MoPosterError>()));
      store.ensurePlaceholder();
      expect(img.decodeJpg(File(store.placeholderOf('m')).readAsBytesSync())!.width, 400);
    });

    test('几十 KB 却写着几万像素见方的图：不解开，当坏图；动图只取第一帧', () {
      final store = MoPosterStore(Directory('${tmp.path}/posters-big'));
      final flat = img.encodePng(img.Image(width: 7000, height: 7000, numChannels: 1), level: 9);
      expect(flat.length, lessThan(200000));
      expect(() => store.put(1, flat), throwsA(isA<MoPosterError>().having((e) => e.message, 'message', contains('7000×7000'))));
      // 整张画布很小、第一帧自己写着很大的 GIF
      final gif = img.encodeGif(img.Image(width: 64, height: 64)..clear(img.ColorRgb8(200, 10, 10)));
      final at = Iterable<int>.generate(gif.length - 9).firstWhere((i) => gif.sublist(i, i + 9).join(',') == '44,0,0,0,0,64,0,64,0');
      final claims = Uint8List.fromList(gif)..setRange(at + 5, at + 9, [0xFF, 0xFF, 0xFF, 0xFF]);
      expect(() => store.put(2, claims), throwsA(isA<MoPosterError>().having((e) => e.message, 'message', contains('65535×65535'))));
      final moving = img.Image(width: 64, height: 96)..clear(img.ColorRgb8(200, 10, 10));
      moving.addFrame(img.Image(width: 64, height: 96)..clear(img.ColorRgb8(10, 10, 200)));
      final hash = store.put(3, img.encodeGif(moving));
      final still = img.decodeJpg(File(store.fileOf(3, hash, 'l')).readAsBytesSync())!;
      expect((still.width, still.height), (64, 96));
      expect(still.getPixel(30, 40).r, greaterThan(150), reason: '第一帧是红的');
      // 平常大小的照收
      store.put(4, img.encodePng(img.Image(width: 1200, height: 1800)));
    });

    test('补封面：可中断续跑、不重复请求；没封面、匿名看不到、坏图分别记下；隔一阵重查，封面换了才重取，旧文件删掉', () async {
      final r = Rig('covers');
      expect((await r.weekly()).switchedTo, isNotNull);
      fake.paths.clear();
      fake.noCover.add(8);
      fake.hidden.add(12);
      fake.garbage.add('50_v1');
      fake.truncated.add('51_v1');

      final first = await moRunCovers(r.ctx, maxItems: 20);
      expect(first.$1, MoExit.ok);
      expect(first.$2, contains('看了 20 部'));
      final second = await moRunCovers(r.ctx);
      expect(second.$1, MoExit.ok);
      expect(fake.count('/v0/subjects/'), miniIds.length, reason: '续跑接着来，每部只问一次');
      expect(fake.count('/r/800/'), miniIds.length - 2, reason: '没封面和看不到的不取图');

      final covers = r.aux.allCovers();
      expect(covers.length, miniIds.length);
      expect(covers[8]!.state, 'none');
      expect(covers[12]!.state, 'none');
      expect(covers[50]!.state, 'error');
      expect(covers[51]!.state, 'error');
      final ok = covers.values.where((c) => c.state == 'ok').toList();
      expect(ok.length, miniIds.length - 4);
      final store = MoPosterStore(r.home.posters);
      expect(ok.every((c) => store.has(c.subjectId, c.hash)), isTrue);
      expect(File(store.placeholderOf('s')).existsSync(), isTrue);

      // 当天再跑：没有到期的。
      fake.paths.clear();
      await moRunCovers(r.ctx);
      expect(fake.paths, isEmpty);

      // 31 天后：全都到期重查；400602 换了封面，只有它（和上次的坏图）重新取图。
      final before = r.aux.cover(400602)!;
      r.clock.now = r.clock.now.add(const Duration(days: 31));
      fake.coverVersion[400602] = 'v2';
      fake.garbage.clear();
      fake.truncated.clear();
      fake.paths.clear();
      await moRunCovers(r.ctx);
      expect(fake.count('/v0/subjects/'), miniIds.length);
      expect(fake.count('/r/800/'), 3, reason: '400602 换了封面，50 和 51 上次坏了');
      final after = r.aux.cover(400602)!;
      expect(after.hash, isNot(before.hash));
      expect(store.has(400602, after.hash), isTrue);
      expect(store.has(400602, before.hash), isFalse, reason: '旧地址的文件删掉');
      expect(r.aux.cover(50)!.state, 'ok');
      r.dispose();
    });

    test('上游一直 5xx：连续失败 10 次就停（退出码 6），已有的海报不动', () async {
      final r = Rig('down', maxAttempts: 2);
      expect((await r.weekly()).switchedTo, isNotNull);
      await moRunCovers(r.ctx, maxItems: 3);
      final had = r.aux.allCovers().values.where((c) => c.state == 'ok').map((c) => c.subjectId).toSet();
      expect(had, hasLength(3));
      r.clock.now = r.clock.now.add(const Duration(days: 40));
      fake.faults['/v0/subjects/'] = List.generate(100, (_) => serverError);
      final res = await moRunCovers(r.ctx);
      expect(res.$1, MoExit.upstreamDown);
      expect(res.$2, contains('连续失败 10 次'));
      for (final id in had) {
        expect(r.aux.cover(id)!.state, 'ok');
      }
      r.dispose();
    });

    test('接口里的 poster 接上；本机能发海报文件（不可变缓存）和占位图；地址乱写 404', () async {
      final r = Rig('serve');
      expect((await r.weekly()).switchedTo, isNotNull);
      fake.noCover.add(8);
      await moRunCovers(r.ctx);
      final source = MoHomeSource.open(r.home, normalizer, clock: r.clock.call);
      final api = MoApiServer(source: source, config: MoApiConfig(posters: MoPosterStore(r.home.posters)), log: (_) {}, ipOf: (_) => '198.51.100.1');
      Future<Response> get(String path) async => api.handler(Request('GET', Uri.parse('http://localhost$path'), headers: {'user-agent': 'Moduo/0.4.0'}));
      final subject = jsonDecode(await (await get('/v1/subjects/400602')).readAsString()) as Map;
      final poster = subject['poster'] as String;
      expect(poster, matches(RegExp(r'^p/400602/[0-9a-f]{12}$')));
      final batch = await api.handler(Request('POST', Uri.parse('http://localhost/v1/subjects/batch'), body: jsonEncode({'ids': [400602, 8]})));
      final items = (jsonDecode(await batch.readAsString()) as Map)['items'] as List;
      expect([for (final i in items) (i as Map)['poster']], [poster, null], reason: '8 没有封面');
      final meta = jsonDecode(await (await get('/v1/meta')).readAsString()) as Map;
      expect((meta['images'] as Map)['path'], 'p/{id}/{hash}/{size}.jpg');

      final image = await get('/$poster/m.jpg');
      expect(image.statusCode, 200);
      expect(image.headers['cache-control'], 'public, max-age=31536000, immutable');
      expect(img.decodeJpg(Uint8List.fromList(await image.read().expand((c) => c).toList()))!.width, 400);
      expect((await get('/p/placeholder/s.jpg')).statusCode, 200);
      for (final bad in ['/p/400602/zzzzzzzzzzzz/m.jpg', '/p/400602/${poster.split('/').last}/x.jpg', '/p/..%2F..%2Fx/abcdefabcdef/m.jpg', '/p/400602/abcdefabcdef/m.jpg']) {
        expect((await get(bad)).statusCode, 404, reason: bad);
      }
      source.dispose();
      r.dispose();
    });
  });

  group('每日增量', () {
    test('每日放送和当季、下季列表里库里没有的补进当期库（能搜到、有章节、记入 auxiliary.db）；在播的刷新章节；星期以每日放送为准', () async {
      final r = Rig('daily', start: DateTime.utc(2026, 11, 14, 21, 30));
      expect((await r.weekly()).switchedTo, isNotNull);
      final db0 = r.live();
      final eps0 = db0.select('SELECT COUNT(*) AS n FROM episodes WHERE subject_id = 568244 AND type = 0').first['n'] as int;
      db0.dispose();
      fake.paths.clear();

      final (code, note) = await moRunDaily(r.ctx);
      expect(code, MoExit.ok, reason: note);
      expect(note, contains('新补条目 2'));
      expect(fake.count('/v0/subjects/567896'), 0, reason: '月份列表里已经是完整条目，不再单独问');
      expect(fake.count('/v0/subjects/511936'), 1);
      expect(fake.paths.where((p) => p == '/v0/subjects').length, 6, reason: '当季、下季共 6 个月');

      final db = r.live();
      final added = db.select('SELECT id, name_cn, air_weekday FROM subjects WHERE id IN (511936, 567896) ORDER BY id');
      expect([for (final a in added) a['id']], [511936, 567896]);
      expect(db.select('SELECT COUNT(*) AS n FROM episodes WHERE subject_id = 511936').first['n'], greaterThan(0));
      // 新补的条目也有季度、原作类型、评分分布和各状态收藏人数（官方接口的 rating.count、collection）。
      final extra = db.select('SELECT season, source_type, source_basis, rating_count, doing, collect FROM subjects WHERE id = 511936').first;
      expect((extra['season'], extra['source_basis'], extra['doing'], extra['collect']), ('2026-10', 'meta_tags', 2265, 66));
      expect(extra['source_type'], anyOf('novel', 'light_novel'));
      expect(jsonDecode(extra['rating_count'] as String), [2, 1, 6, 10, 47, 152, 166, 31, 4, 6]);
      final eps = db.select('SELECT ep, sort FROM episodes WHERE subject_id = 568244 AND type = 0 ORDER BY sort');
      expect(eps.length, greaterThanOrEqualTo(eps0));
      expect(eps.first['ep'], 1);
      final week = {for (final row in db.select('SELECT id, air_weekday FROM subjects WHERE id IN (511936, 537738, 568244, 567896)')) row['id']: row['air_weekday']};
      expect(week, {511936: 1, 537738: 5, 568244: 5, 567896: 6});
      expect(db.select("SELECT value FROM meta WHERE key = 'increment_at'"), isNotEmpty);
      db.dispose();
      expect([for (final row in r.aux.db.select('SELECT subject_id FROM increments ORDER BY subject_id')) row['subject_id']], [511936, 567896]);
      expect(r.aux.cover(567896)?.state, 'ok', reason: '列表里带了 images，顺手取了海报');

      final source = MoHomeSource.open(r.home, normalizer, clock: r.clock.call);
      expect(source.search.search('黑色五叶草 第二季').first.id, 567896);
      expect(source.catalog.subject(567896)!.body['poster'], startsWith('p/567896/'));
      source.dispose();
      r.dispose();
    });
  });

  group('每周重建', () {
    test('下载核对 sha256 → 导入 → 自检 → 原子切换；导出没变就不重建；保留前两版；增量里新导出已有的清掉、还没有的补回；退回上一版', () async {
      final r = Rig('weekly', start: DateTime.utc(2026, 11, 18, 4));
      final first = await r.weekly();
      expect(first.switchedTo, 'catalog-2026-11-17.db', reason: first.message);
      expect(r.home.current, 'catalog-2026-11-17.db');
      expect(fake.count('/assets/'), 1, reason: '跟着跳转到对象存储下载');
      final source = MoHomeSource.open(r.home, normalizer, clock: r.clock.call);

      final again = await r.weekly();
      expect((again.ok, again.switchedTo), (true, null));
      expect(again.message, contains('导出没变'));

      // 每周切换后记了第一版变更。
      final changes = MoChangeLog(r.aux.db);
      expect(changes.version, 1);
      // 每日补了两部；再放一条新导出已有的（400602）。
      await moRunDaily(r.ctx);
      expect(changes.version, 2, reason: '每日增量之后记一版');
      expect(changes.changes(1, [511936, 567896]).changed, containsAll([511936, 567896]));
      r.aux.db.execute("INSERT INTO increments(subject_id, subject, episodes, added_at, dump_date) VALUES(400602, '{}', '[]', 'x', 'x')");

      for (final (i, date) in ['2026-11-24', '2026-12-01', '2026-12-08'].indexed) {
        fake.dumpName = 'dump-$date.210405Z.zip';
        r.clock.now = r.clock.now.add(const Duration(days: 7));
        final res = await r.weekly();
        expect(res.switchedTo, 'catalog-$date.db', reason: res.message);
        expect(source.refresh(), isTrue, reason: '服务几秒内换上新库，旧库过一会儿关掉');
        if (i == 0) {
          expect([for (final row in r.aux.db.select('SELECT subject_id FROM increments ORDER BY subject_id')) row['subject_id']], [511936, 567896]);
          final db = r.live();
          expect(db.select('SELECT COUNT(*) AS n FROM subjects WHERE id IN (511936, 567896)').first['n'], 2, reason: '新导出里还没有，补回');
          db.dispose();
        }
      }
      expect(r.home.versions(), ['catalog-2026-11-24.db', 'catalog-2026-12-01.db', 'catalog-2026-12-08.db'], reason: '在用的加前两版');
      expect(Directory(r.home.downloads.path).listSync(), isEmpty, reason: '下载的导出用完删掉');

      expect(source.name, 'catalog-2026-12-08.db');
      expect(source.catalog.subject(400602), isNotNull);

      expect(r.home.rollback(now: r.clock.now), 'catalog-2026-12-01.db');
      expect(source.refresh(), isTrue);
      expect(source.name, 'catalog-2026-12-01.db');
      expect(source.catalog.subject(400602), isNotNull);
      source.dispose();
      r.dispose();
    });

    test('失败时旧库继续服务：sha256 不对、大小不对、导出坏了、自检没过（退出码 3 / 4），临时文件清掉', () async {
      final r = Rig('fail');
      expect((await r.weekly()).switchedTo, 'catalog-2026-11-17.db');
      final source = MoHomeSource.open(r.home, normalizer, clock: r.clock.call);
      fake.dumpName = 'dump-2026-11-24.210405Z.zip';

      fake.latestShaOverride = '0' * 64;
      var res = await r.weekly();
      expect(res.exitCode, MoExit.download);
      expect(res.message, contains('sha256 不对'));
      fake.latestShaOverride = null;

      fake.latestSizeOverride = 123;
      res = await r.weekly();
      expect(res.exitCode, MoExit.download);
      expect(res.message, contains('大小不对'));
      fake.latestSizeOverride = null;

      fake.dump = Uint8List.fromList(utf8.encode('not a zip' * 100));
      res = await r.weekly();
      expect(res.exitCode, MoExit.importFailed);
      fake.dump = File('test/fixtures/mini-dump.zip').readAsBytesSync();

      res = await r.weekly(minSubjects: 1000);
      expect(res.exitCode, MoExit.importFailed);
      expect(res.message, contains('自检没通过'));

      fake.faults['/bangumi/Archive/master/aux/latest.json'] = List.generate(5, (_) => serverError);
      res = await r.weekly();
      expect(res.exitCode, MoExit.download);

      expect(r.home.current, 'catalog-2026-11-17.db');
      expect(r.home.versions(), ['catalog-2026-11-17.db']);
      expect(r.home.dir.listSync().map((f) => f.path).where((p) => p.endsWith('.tmp') || p.endsWith('.part')), isEmpty);
      expect(source.refresh(), isFalse);
      expect(source.catalog.subject(400602), isNotNull, reason: '旧库照常回答');
      expect([for (final row in r.aux.db.select("SELECT status FROM runs WHERE job = 'weekly' ORDER BY id")) row['status']],
          ['ok', 'failed', 'failed', 'failed', 'failed', 'failed']);
      source.dispose();
      r.dispose();
    });

    test('本机已有这一期导出：大小和 sha256 对得上就不下载，用完不删；对不上不重建（退出码 3）', () async {
      final r = Rig('local');
      fake.dumpName = 'dump-2026-11-17.210405Z.zip';
      final copy = File('${tmp.path}/local-copy/${fake.dumpName}')
        ..createSync(recursive: true)
        ..writeAsBytesSync(fake.dump!);
      final bad = File('${tmp.path}/local-copy/bad.zip')..writeAsBytesSync([for (final (i, b) in fake.dump!.indexed) i == 100 ? b ^ 1 : b]);
      MoWeeklyOptions withArchive(File f) {
        final o = r.weeklyOptions();
        return MoWeeklyOptions(
            home: o.home,
            normalizer: o.normalizer,
            manualAliases: o.manualAliases,
            golden: o.golden,
            check: o.check,
            siteLimits: o.siteLimits,
            archive: f);
      }

      var res = await moRunWeekly(r.ctx, withArchive(bad));
      expect(res.exitCode, MoExit.download, reason: res.message);
      expect(res.message, contains('本机的导出不能用'));
      expect(r.home.current, isNull);

      fake.paths.clear();
      res = await moRunWeekly(r.ctx, withArchive(copy));
      expect(res.switchedTo, 'catalog-2026-11-17.db', reason: res.message);
      expect(fake.paths.where((p) => p.contains('/releases/download/') || p.startsWith('/assets/')), isEmpty, reason: '没下载');
      expect(fake.paths, contains('/bangumi/Archive/master/aux/latest.json'));
      expect(copy.existsSync(), isTrue, reason: '本机那份留着');
      r.dispose();
    });

    test('同时只跑一个任务（jobs.lock）', () async {
      // Each job is its own process, so the other side of the lock is a child process too:
      // on Linux the lock belongs to the process, and a second try from this one would succeed.
      Future<String> probe(MoHome home) async {
        final r = await Process.run(Platform.resolvedExecutable,
            ['--packages=.dart_tool/package_config.json', 'test/support/lock_probe.dart', home.dir.path]);
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return (r.stdout as String).trim();
      }

      final home = MoHome(Directory('${tmp.path}/lock'));
      final a = MoJobLock.tryAcquire(home);
      expect(a, isNotNull);
      expect(await probe(home), 'busy');
      a!.release();
      expect(await probe(home), 'got');
      MoJobLock.tryAcquire(home)!.release();
    });
  });

  group('定时', () {
    test('每天北京时间 05:30；每周三 12:00', () {
      expect(moNextDaily(DateTime.utc(2026, 11, 14, 21, 0)), DateTime.utc(2026, 11, 14, 21, 30));
      expect(moNextDaily(DateTime.utc(2026, 11, 14, 21, 30)), DateTime.utc(2026, 11, 15, 21, 30));
      expect(moNextWeekly(DateTime.utc(2026, 11, 15)), DateTime.utc(2026, 11, 18, 4));
      expect(moNextWeekly(DateTime.utc(2026, 11, 18, 4)), DateTime.utc(2026, 11, 25, 4));
      expect(moNextWeekly(DateTime.utc(2026, 11, 18, 3, 59)), DateTime.utc(2026, 11, 18, 4));
    });

    test('假时钟跑 8 天：每天一次增量、之后补封面；周三重建后马上补一次增量；重建失败 6 小时后再试；出错不停', () async {
      final clock = FakeClock(DateTime.utc(2026, 11, 14, 0)); // 周六 08:00 北京时间
      final calls = <String>[];
      var weeklyRuns = 0;
      var stopAt = DateTime.utc(2026, 11, 22, 0);
      final d = MoDaemon(
        clock: clock.call,
        sleep: clock.sleep,
        daily: () async {
          calls.add('daily ${clock.now.toIso8601String()}');
          if (clock.now.day == 16) throw StateError('boom');
          return MoJobStatus.ok;
        },
        covers: (budget) async {
          calls.add('covers ${budget.inHours}h');
          clock.now = clock.now.add(const Duration(hours: 2));
          return MoJobStatus.ok;
        },
        weekly: () async {
          calls.add('weekly ${clock.now.toIso8601String()}');
          return ++weeklyRuns == 1 ? MoJobStatus.failed : MoJobStatus.ok;
        },
      );
      await d.run(stop: () => !clock.now.isBefore(stopAt));
      final dailies = calls.where((c) => c.startsWith('daily')).toList();
      final weeklies = calls.where((c) => c.startsWith('weekly')).toList();
      expect(weeklies, ['weekly 2026-11-18T04:00:00.000Z', 'weekly 2026-11-18T10:00:00.000Z']);
      expect(dailies, [
        'daily 2026-11-14T21:30:00.000Z',
        'daily 2026-11-15T21:30:00.000Z',
        'daily 2026-11-16T21:30:00.000Z', // 出错，循环照走
        'daily 2026-11-17T21:30:00.000Z',
        'daily 2026-11-18T10:00:00.000Z', // 重建成功后马上补一次
        'daily 2026-11-18T21:30:00.000Z',
        'daily 2026-11-19T21:30:00.000Z',
        'daily 2026-11-20T21:30:00.000Z',
        'daily 2026-11-21T21:30:00.000Z',
      ]);
      expect(calls.where((c) => c.startsWith('covers')).length, dailies.length);
      expect(calls.where((c) => c.startsWith('covers')).first, 'covers 6h');
      stopAt = clock.now;
    });
  });

  test('别名来源分得清：导出、bangumi-data、手工；手工表格式不对就报错，库里没有的 id 报出来', () async {
    final r = Rig('aliases');
    expect((await r.weekly()).switchedTo, isNotNull);
    final db = r.live();
    final bySource = {for (final row in db.select('SELECT source, COUNT(*) AS n FROM aliases GROUP BY source')) row['source']: row['n']};
    expect(bySource.keys.toSet(), {'bangumi', 'bangumi-data'}, reason: '小样本里没有手工表里的条目');
    expect(db.select("SELECT value FROM meta WHERE key = 'aliases_bangumi-data'").first['value'], '${bySource['bangumi-data']}');
    db.dispose();
    r.dispose();
    expect(moReadManualAliases('# x\n29414\tSakasama no Patema\t说明\n\n').single.alias, 'Sakasama no Patema');
    expect(() => moReadManualAliases('abc\tx'), throwsFormatException);
    expect(() => moReadManualAliases('12'), throwsFormatException);
  });
}
