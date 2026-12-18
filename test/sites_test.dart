/// Site ids: the ledger, the daily step, the weekly rebuild, taking a batch back, and
/// `/v1/health` — all against the local fake upstream, with a fake clock.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/api/health.dart';
import 'package:moduo_server/api/server.dart';
import 'package:moduo_server/api/source.dart';
import 'package:moduo_server/catalog/check.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/jobs/cli.dart';
import 'package:moduo_server/jobs/home.dart';
import 'package:moduo_server/jobs/runner.dart';
import 'package:moduo_server/jobs/sites_cli.dart';
import 'package:moduo_server/jobs/weekly.dart';
import 'package:moduo_server/state/auxiliary.dart';
import 'package:moduo_server/state/changes.dart';
import 'package:moduo_server/state/site_ledger.dart';
import 'package:moduo_server/upstream/upstream.dart';
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/fake_upstream.dart';

late MoNormalizer normalizer;
late FakeUpstream fake;
late Directory tmp;
late String miniJson;

const limits = MoSiteLimits(minItems: 10);
const dataPath = '/bangumi-data/bangumi-data/master/dist/data.json';

/// The small bangumi-data with [edit] applied to its items (by Bangumi id).
Uint8List edited(void Function(Map<int, List<Map<String, Object?>>> sites, List<Object?> items) edit) {
  final root = jsonDecode(miniJson) as Map<String, Object?>;
  final items = root['items'] as List<Object?>;
  final sites = <int, List<Map<String, Object?>>>{};
  for (final it in items) {
    final list = ((it as Map)['sites'] as List).cast<Map<String, Object?>>();
    it['sites'] = list;
    for (final s in list) {
      if (s['site'] == 'bangumi') sites[int.parse('${s['id']}')] = list;
    }
  }
  edit(sites, items);
  return Uint8List.fromList(utf8.encode(jsonEncode(root)));
}

Map<String, Object?> link(String site, String id) => {'site': site, 'id': id};

class Rig {
  Rig(String name)
      : clock = FakeClock(DateTime.utc(2026, 11, 18, 4)),
        home = MoHome(Directory('${tmp.path}/$name')..createSync(recursive: true)) {
    up = MoUpstream(
        MoUpstreamConfig(developer: 'tester', homepage: 'https://example.com/moduo-server', overrides: fake.overrides, maxAttempts: 2),
        clock: clock.call,
        sleep: clock.sleep);
    aux = MoAuxiliary.open(home.auxiliaryPath);
    ctx = MoJobContext(home: home, normalizer: normalizer, upstream: up, aux: aux, clock: clock.call, siteLimits: limits);
  }

  /// With a live catalog and today's daily job done.
  static Future<Rig> ready(String name) async {
    final r = Rig(name);
    expect((await r.weekly()).switchedTo, isNotNull);
    expect((await moRunDaily(r.ctx)).$1, MoExit.ok);
    return r;
  }

  final FakeClock clock;
  final MoHome home;
  late final MoUpstream up;
  late final MoAuxiliary aux;
  late final MoJobContext ctx;
  MoSiteLedger get ledger => MoSiteLedger(aux);
  int get version => MoChangeLog(aux.db).version;

  Future<MoWeeklyResult> weekly() => moRunWeekly(
      ctx,
      MoWeeklyOptions(
        home: home,
        normalizer: normalizer,
        golden: {'items': [{'q': '葬送的芙莉莲', 'id': 400602, 'category': 'x'}]},
        check: const MoCheckOptions(minSubjects: 10),
        siteLimits: limits,
      ));

  Future<(int, String)> nextDay([Uint8List? data]) {
    clock.now = clock.now.add(const Duration(days: 1));
    if (data != null) fake.bangumiData = data;
    return moRunDaily(ctx);
  }

  T live<T>(T Function(Database db) f, [String? name]) {
    final db = sqlite3.open(home.path(name ?? home.current!), mode: OpenMode.readOnly);
    try {
      return f(db);
    } finally {
      db.dispose();
    }
  }

  String catalogSites([String? name]) => live(
      (db) => [for (final r in db.select('SELECT * FROM sites ORDER BY subject_id, site, site_id')) '${r['subject_id']} ${r['site']} ${r['site_id']}'].join('\n'), name);

  /// The ledger rows of subjects the catalog has, in the same shape as [catalogSites].
  String ledgerSites() {
    final ids = live((db) => {for (final r in db.select('SELECT id FROM subjects')) r['id']});
    return [
      for (final r in aux.db.select('SELECT * FROM site_links ORDER BY subject_id, site, site_id'))
        if (ids.contains(r['subject_id'])) '${r['subject_id']} ${r['site']} ${r['site_id']}',
    ].join('\n');
  }

  /// Everything in `site_links`, history included.
  String links() => [for (final r in aux.db.select('SELECT * FROM site_links ORDER BY site, site_id, subject_id')) jsonEncode(r.values)].join('\n');

  String? mikan(int id) => live((db) {
        final r = db.select("SELECT site_id FROM sites WHERE subject_id = ? AND site = 'mikan'", [id]);
        return r.isEmpty ? null : r.first['site_id'] as String;
      });

  /// `catalog sites <args>`; returns the exit code and what it printed.
  (int, String) cli(List<String> args) {
    final parser = ArgParser();
    moAddJobCommands(parser);
    final cmd = parser.parse(['sites', args.first, '--home', home.dir.path, ...args.skip(1)]).command!;
    final out = <String>[];
    final code = moRunSitesCommand(cmd, normalizer, out: out.add, clock: clock.call, limits: limits);
    return (code, out.join('\n'));
  }

  Future<({int status, Map<String, Object?> body})> health() async {
    final source = MoHomeSource.open(home, normalizer, clock: clock.call);
    try {
      final api = MoApiServer(source: source, log: (_) {}, ipOf: (_) => '198.51.100.1', clock: clock.call);
      final r = await api.handler(Request('GET', Uri.parse('http://localhost/v1/health'), headers: {'user-agent': 'curl/8'}));
      expect(r.headers['cache-control'], 'no-store');
      return (status: r.statusCode, body: jsonDecode(await r.readAsString()) as Map<String, Object?>);
    } finally {
      source.dispose();
    }
  }

  void dispose() {
    up.close();
    aux.dispose();
  }
}

void main() {
  setUpAll(() async {
    moLoadSqlite();
    normalizer = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    tmp = await Directory.systemTemp.createTemp('moduo_sites');
    miniJson = File('test/fixtures/bangumi-data-mini.json').readAsStringSync();
    fake = await FakeUpstream.start();
    fake.loadRecorded();
  });

  tearDownAll(() async {
    await fake.close();
    await tmp.delete(recursive: true);
  });

  setUp(() {
    fake.paths.clear();
    fake.faults.clear();
    fake.dumpName = 'dump-2026-11-17.210405Z.zip';
    fake.dump = File('test/fixtures/mini-dump.zip').readAsBytesSync();
    fake.bangumiData = edited((_, __) {});
  });

  group('每日更新', () {
    test('没变：库、账本、变更版本都不动，只记今天查过', () async {
      final r = await Rig.ready('same');
      expect(r.aux.db.select('SELECT status FROM site_batches').map((b) => b['status']), ['baseline']);
      final (before, links, version) = (r.catalogSites(), r.links(), r.version);
      expect(before, r.ledgerSites());
      final last = r.aux.lastOk('sites')!;

      final (code, note) = await r.nextDay();
      expect((code, r.catalogSites(), r.version), (MoExit.ok, before, version), reason: note);
      expect(r.links(), links);
      expect(r.aux.lastOk('sites')!.isAfter(last), isTrue);

      // 上游换了一版、编号没变：也不算一批，但记下上游动过。
      final changedAt = r.aux.get(MoSiteLedger.sourceChangedKey);
      await r.nextDay(edited((_, items) => (items.first! as Map)['officialSite'] = 'https://example.com/'));
      expect(r.aux.db.select('SELECT COUNT(*) AS n FROM site_batches').first['n'], 1);
      expect(r.aux.get(MoSiteLedger.sourceChangedKey), isNot(changedAt));
      expect((r.catalogSites(), r.version), (before, version));
      r.dispose();
    });

    test('加、删、换编号：只有这几部算变了', () async {
      final r = await Rig.ready('diff');
      final v = r.version;
      final (code, note) = await r.nextDay(edited((s, _) {
        s[400602]!.firstWhere((x) => x['site'] == 'mikan')['id'] = '9001'; // 换
        s[537738]!.removeWhere((x) => x['site'] == 'mikan'); // 删
        s[50]!.add(link('mikan', '9002')); // 加
      }));
      expect(code, MoExit.ok, reason: note);
      expect(note, contains('加 2 条，删 2 条'));
      expect((r.mikan(400602), r.mikan(537738), r.mikan(50)), ('9001', null, '9002'));
      expect(r.catalogSites(), r.ledgerSites());
      final c = MoChangeLog(r.aux.db);
      expect(c.version, v + 1);
      final all = r.live((db) => [for (final x in db.select('SELECT id FROM subjects')) x['id'] as int]);
      expect(c.changes(v, all).changed!.toSet(), {400602, 537738, 50});
      r.dispose();
    });

    test('上游先建条目、后来才补编号：补上的第二天加进来，并进变更', () async {
      // 568244 在库里，上游一开始只有 Bangumi 编号（换季时就是这样）。
      fake.bangumiData = edited((s, _) => s[568244]!.removeWhere((x) => x['site'] != 'bangumi'));
      final r = await Rig.ready('late');
      expect(r.mikan(568244), isNull);
      await r.nextDay();
      expect(r.mikan(568244), isNull, reason: '上游没补，我们也没有');
      final v = r.version;

      final (code, _) = await r.nextDay(edited((s, _) => s[568244]!
        ..removeWhere((x) => x['site'] != 'bangumi')
        ..add(link('mikan', '4106'))));
      expect(code, MoExit.ok);
      expect(r.mikan(568244), '4106');
      expect(MoChangeLog(r.aux.db).changes(v, [568244, 400602]).changed, [568244]);
      final row = r.aux.db.select("SELECT * FROM site_links WHERE subject_id = 568244 AND site = 'mikan'").single;
      expect((row['source'], row['batch'], row['check_state'], row['checked_at']), ('bangumi-data', 2, 'unchecked', null));
      expect(DateTime.parse(row['added_at'] as String).difference(r.clock.now).abs(), lessThan(const Duration(hours: 1)));
      r.dispose();
    });

    test('每日新补的条目当天就有编号（条目比编号晚到）', () async {
      // 511936 不在小样本库里，由每日增量补进来；编号在账本里等着。
      fake.bangumiData = edited((_, items) => items.add({
            'title': 'x',
            'sites': [link('bangumi', '511936'), link('mikan', '9100')],
          }));
      final r = Rig('arrive');
      expect((await r.weekly()).switchedTo, isNotNull);
      expect(r.mikan(511936), isNull);
      expect(r.ledger.links(), contains((subjectId: 511936, site: 'mikan', siteId: '9100')));
      expect((await moRunDaily(r.ctx)).$2, contains('新补条目 2'));
      expect(r.mikan(511936), '9100');

      // 重建后新导出里还没有它：补回来时编号也在。
      fake.dumpName = 'dump-2026-11-24.210405Z.zip';
      r.clock.now = r.clock.now.add(const Duration(days: 7));
      expect((await r.weekly()).switchedTo, 'catalog-2026-11-24.db');
      expect(r.mikan(511936), '9100');
      expect(r.catalogSites(), r.ledgerSites());
      r.dispose();
    });

    test('可疑的一版不收（部数太少、删得太多），旧的照用；同一版天天来只记一行；人看过可以强行收', () async {
      final r = await Rig.ready('refuse');
      final (before, v) = (r.catalogSites(), r.version);
      final good = r.home.bangumiData.readAsBytesSync();

      var (code, note) = await r.nextDay(edited((_, items) => items.removeRange(5, items.length)));
      expect((code, note.contains('只有 5 部')), (MoExit.upstreamDown, true), reason: note);
      (code, note) = await r.nextDay(Uint8List.fromList(utf8.encode('<html>')));
      expect(code, MoExit.upstreamDown);

      final bad = edited((s, _) {
        for (final l in s.values) {
          l.removeWhere((x) => x['site'] == 'mikan');
        }
      });
      (code, note) = await r.nextDay(bad);
      expect((code, note.contains('没收')), (MoExit.importFailed, true), reason: note);
      await r.nextDay();
      expect(r.aux.db.select("SELECT COUNT(*) AS n FROM site_batches WHERE status = 'refused'").first['n'], 1);
      expect((r.catalogSites(), r.version, r.aux.lastStatus('sites')), (before, v, 'failed'));
      expect(r.home.bangumiData.readAsBytesSync(), good, reason: '上一份能用的没被盖掉');

      final file = ['--file', r.home.refusedBangumiData.path];
      expect(r.cli(['apply', ...file]).$2, allOf(contains('删 16 条'), contains('没有执行')));
      expect(r.cli(['apply', ...file, '--yes']).$1, MoExit.importFailed);
      expect(r.catalogSites(), before);
      expect(r.cli(['apply', ...file, '--yes', '--force']).$1, MoExit.ok);
      expect(r.mikan(400602), isNull);
      r.dispose();
    });

    test('两边各算各的：编号取不到时增量照做、旧编号照用；Bangumi 挂了编号照样更新', () async {
      final r = await Rig.ready('apart');
      final before = r.catalogSites();
      fake.faults[dataPath] = List.generate(2, (_) => serverError);
      var (code, _) = await r.nextDay();
      expect((code, r.aux.lastStatus('daily'), r.aux.lastStatus('sites')), (MoExit.upstreamDown, 'ok', 'failed'));
      expect(r.catalogSites(), before);

      final v = r.version;
      fake.faults['/calendar'] = List.generate(2, (_) => serverError);
      (code, _) = await r.nextDay(edited((s, _) => s[50]!.add(link('mikan', '9002'))));
      expect((code, r.aux.lastStatus('daily'), r.aux.lastStatus('sites')), (MoExit.upstreamDown, 'failed', 'ok'));
      expect(r.mikan(50), '9002');
      expect(MoChangeLog(r.aux.db).changes(v, [50, 8]).changed, [50]);
      r.dispose();
    });

    test('第一次带账本启动：先用机器上已有的那份当起点，当天取到的差异单独算第 2 批', () async {
      final r = Rig('upgrade');
      r.home.bangumiData.writeAsBytesSync(edited((_, __) {}));
      fake.bangumiData = edited((s, _) => s[50]!.add(link('mikan', '9002')));
      expect((await r.weekly()).switchedTo, isNotNull);
      expect([for (final b in r.aux.db.select('SELECT status, added FROM site_batches ORDER BY id')) (b['status'], b['added'])], [('baseline', 487), ('applied', 1)]);
      expect(r.mikan(50), '9002');
      r.dispose();
    });
  });

  group('退回', () {
    test('先显示、加 --yes 才执行；连退两批，每次都和当时逐条一致、来历也在；停住、恢复', () async {
      final r = await Rig.ready('rollback');
      r.aux.db.execute("UPDATE site_links SET check_state = 'ok', checked_at = '2026-11-18T05:00:00Z', check_note = '页上的链接一致' WHERE subject_id = 400602 AND site = 'mikan'");
      final (links1, sites1) = (r.links(), r.catalogSites());
      await r.nextDay(edited((s, _) => s[400602]!.firstWhere((x) => x['site'] == 'mikan')['id'] = '9001'));
      final (links2, sites2) = (r.links(), r.catalogSites());
      final third = edited((s, _) {
        s[400602]!.firstWhere((x) => x['site'] == 'mikan')['id'] = '9001';
        s[50]!.add(link('mikan', '9002'));
        s[537738]!.removeWhere((x) => x['site'] == 'mikan');
      });
      await r.nextDay(third);
      final (links3, sites3, v3) = (r.links(), r.catalogSites(), r.version);

      var (code, out) = r.cli(['rollback']);
      expect(code, MoExit.ok);
      expect(out, allOf(contains('退回第 3 批'), contains('- 50 '), contains('mikan 9002'), contains('+ 537738 '), contains('没有执行')));
      expect((r.links(), r.catalogSites(), r.version, r.ledger.held), (links3, sites3, v3, false));

      (code, out) = r.cli(['rollback', '--yes']);
      expect((code, r.links(), r.catalogSites(), r.ledger.held), (MoExit.ok, links2, sites2, true), reason: out);
      expect(MoChangeLog(r.aux.db).changes(v3, [50, 537738, 400602]).changed, [50, 537738]);

      (code, out) = r.cli(['rollback', '--yes']);
      expect((code, r.links(), r.catalogSites()), (MoExit.ok, links1, sites1), reason: '核对结果也原样回来');
      expect(r.cli(['rollback', '--yes']).$1, MoExit.switchFailed, reason: '起点不能退');
      expect(r.cli(['show', '400602']).$2, allOf(contains('mikan 3141'), contains('对过，一致'), contains('以前就有'), contains('第 2 批'), contains('已退回')));
      expect(r.cli(['batches']).$2, allOf(contains('停着'), contains('起点'), contains('已退回')));

      // 停着：上游还是那一版，不写回来；每周重建和整库退回也照账本。
      await r.nextDay();
      expect((r.catalogSites(), r.aux.lastStatus('sites')), (sites1, 'held'));
      fake.dumpName = 'dump-2026-11-24.210405Z.zip';
      r.clock.now = r.clock.now.add(const Duration(days: 3));
      expect((await r.weekly()).switchedTo, 'catalog-2026-11-24.db');
      expect(r.catalogSites(), r.ledgerSites());
      expect(r.mikan(400602), '3141');

      (code, out) = r.cli(['resume']);
      expect(out, allOf(contains('会加 2 条，删 2 条'), contains('+ 400602 葬送的芙莉莲  mikan 9001'), contains('没有执行')));
      expect(r.ledger.held, isTrue);
      expect(r.cli(['resume', '--yes']).$1, MoExit.ok);
      expect(r.catalogSites(), r.ledgerSites(), reason: '恢复本身不改编号');
      await r.nextDay();
      expect(r.catalogSites(), sites3, reason: '下一次每日任务照上游更新');
      expect(r.cli(['resume', '--yes']).$2, contains('没有停着'));
      r.dispose();
    });

    test('整库退回上一版：编号仍和账本一致', () async {
      final r = await Rig.ready('catalog');
      fake.dumpName = 'dump-2026-11-24.210405Z.zip';
      r.clock.now = r.clock.now.add(const Duration(days: 7));
      expect((await r.weekly()).switchedTo, 'catalog-2026-11-24.db');
      await r.nextDay(edited((s, _) => s[50]!.add(link('mikan', '9002'))));
      expect(r.catalogSites('catalog-2026-11-17.db'), isNot(contains('50 mikan 9002')));

      final parser = ArgParser();
      moAddJobCommands(parser);
      expect(await moRunJobCommand(parser.parse(['rollback', '--home', r.home.dir.path]).command!, normalizer), MoExit.ok);
      expect(r.home.current, 'catalog-2026-11-17.db');
      expect(r.mikan(50), '9002');
      expect(r.catalogSites(), r.ledgerSites());
      r.dispose();
    });
  });

  group('健康检查', () {
    test('都新：200；编号、增量 50 小时没成功：503；停着会变成过旧', () async {
      final r = await Rig.ready('health');
      final t0 = r.clock.now;
      var h = await r.health();
      expect((h.status, h.body['status']), (200, 'ok'));
      expect(h.body['catalog'], {'ok': true, 'data_version': '2026-11-17'});
      expect((h.body['sites'] as Map)['held'], isFalse);
      Object? part(String k, String f) => (h.body[k] as Map)[f];

      // 只失败一天：还不算过旧，但看得到。
      fake.faults[dataPath] = List.generate(4, (_) => serverError);
      await r.nextDay();
      h = await r.health();
      expect((h.status, part('sites', 'last_run'), part('sites', 'ok')), (200, 'failed', true));
      // 再失败，过了 50 小时：只有编号过旧。
      await r.nextDay();
      r.clock.now = t0.add(const Duration(hours: 51));
      h = await r.health();
      expect((h.status, h.body['status'], part('sites', 'ok'), part('daily', 'ok'), part('catalog', 'ok')), (503, 'stale', false, true, true));
      expect(jsonEncode(h.body), isNot(contains('上游')), reason: '不给错误原文');
      await r.nextDay();
      expect((await r.health()).status, 200);

      // 停着。
      await r.nextDay(edited((s, _) => s[50]!.add(link('mikan', '9002'))));
      expect(r.cli(['rollback', '--yes']).$1, MoExit.ok);
      await r.nextDay();
      await r.nextDay();
      await r.nextDay();
      h = await r.health();
      expect((h.status, part('sites', 'held'), part('sites', 'ok'), part('sites', 'last_run'), part('daily', 'ok')), (503, true, false, 'held', true));
      r.cli(['resume', '--yes']);

      // 每日增量。
      for (var i = 0; i < 3; i++) {
        fake.faults['/calendar'] = List.generate(2, (_) => serverError);
        await r.nextDay();
      }
      h = await r.health();
      expect((h.status, part('daily', 'ok'), part('daily', 'last_run'), part('sites', 'ok')), (503, false, 'failed', true));

      r.dispose();
    });

    test('资料导出超过 10 天：503；两个界限都可以改', () async {
      final r = await Rig.ready('health-catalog');
      late ({int status, Map<String, Object?> body}) h;
      Object? part(String k, String f) => (h.body[k] as Map)[f];
      r.clock.now = DateTime.utc(2026, 11, 26, 20);
      await moRunDaily(r.ctx);
      r.clock.now = DateTime.utc(2026, 11, 27);
      h = await r.health();
      expect((h.status, part('catalog', 'ok')), (200, true), reason: '正好 10 天');
      r.clock.now = DateTime.utc(2026, 11, 27, 1);
      h = await r.health();
      expect((h.status, part('catalog', 'ok')), (503, false));
      expect(moHealth(r.aux, dumpDate: '2026-11-17', now: r.clock.now, limits: const MoHealthLimits(catalog: Duration(days: 30))).ok, isTrue);
      expect(moHealth(r.aux, dumpDate: '2026-11-17', now: r.clock.now.add(const Duration(hours: 9)), limits: const MoHealthLimits(catalog: Duration(days: 30), job: Duration(hours: 8))).ok, isFalse);
      r.dispose();
    });
  });
}
