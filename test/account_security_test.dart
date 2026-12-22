/// 账号的几处安全：交错着来的请求、限次、上限、注册的票。每条写的是应该怎样。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/account/crypto.dart';
import 'package:moduo_server/account/mailer.dart';
import 'package:moduo_server/account/service.dart';
import 'package:moduo_server/account/store.dart';
import 'package:moduo_server/api/rate_limit.dart';
import 'package:moduo_server/api/server.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/check.dart';
import 'package:moduo_server/catalog/importer.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/search/search.dart';
import 'package:shelf/shelf.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory out;
  late Database catalogDb;
  late MoNormalizer normalizer;
  late _Env env;

  setUpAll(() async {
    moLoadSqlite();
    normalizer = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    out = await Directory.systemTemp.createTemp('moduo_account_security');
    final r = await moImportCatalog(MoImportOptions(
      archive: File('test/fixtures/mini-dump.zip'),
      bangumiData: File('test/fixtures/bangumi-data-mini.json'),
      outDir: out,
      dumpDate: '2026-11-10',
      normalizer: normalizer,
      check: const MoCheckOptions(minSubjects: 10),
    ));
    catalogDb = sqlite3.open(r.dbFile.path, mode: OpenMode.readOnly);
  });

  tearDownAll(() async {
    catalogDb.dispose();
    await out.delete(recursive: true);
  });

  setUp(() => env = _Env(catalogDb, normalizer));
  tearDown(() => env.dispose());

  test('改密码的同时用旧密码登录：改完以后旧密码登的那台不能还登录着', () async {
    final a = await env.signUp('neo@example.com');
    env.hasher.hold = Completer<void>();
    // 旧密码对，散列算完了，还没发凭证
    final late_ = env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'}, ip: '203.0.113.5');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final gate = env.hasher.hold!;
    env.hasher.hold = null;
    final r = await env.call('POST', '/v1/account/password', {'password': 'pass word 8', 'new_password': 'new pass 9'}, token: a);
    expect(r.status, 204);
    gate.complete();
    expect((await late_).status, 403);
    expect(env.count('sessions'), 1);
  });

  test('重设密码的同时有人用旧密码在改密码：以重设的为准', () async {
    final a = await env.signUp('neo@example.com');
    env.later(const Duration(minutes: 2));
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
    final code = await env.lastCode('neo@example.com', MoMailKind.resetCode);
    env.hasher.hold = Completer<void>();
    final other = env.call('POST', '/v1/account/password', {'password': 'pass word 8', 'new_password': 'thief pass 1'}, token: a);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final gate = env.hasher.hold!;
    env.hasher.hold = null;
    final r = await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'owner pass 1'});
    expect(r.status, 200);
    gate.complete();
    await other;
    expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'owner pass 1'})).status, 200);
    expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'thief pass 1'})).status, 403);
  });

  test('重设密码的同时有人用旧密码在换邮箱、注销：都不算数', () async {
    final a = await env.signUp('neo@example.com');
    for (final (path, body) in [
      ('/v1/account/email', {'password': 'pass word 8', 'new_email': 'thief@example.com'}),
      ('/v1/account/delete', {'password': 'pass word 8'}),
    ]) {
      env.later(const Duration(minutes: 2));
      final token = path.endsWith('delete') ? await env.login('neo@example.com') : a;
      await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
      final code = await env.lastCode('neo@example.com', MoMailKind.resetCode);
      env.hasher.hold = Completer<void>();
      final other = env.call('POST', path, body, token: token);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final gate = env.hasher.hold!;
      env.hasher.hold = null;
      final r = await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'pass word 8'});
      expect(r.status, 200);
      gate.complete();
      expect((await other).status, 401, reason: path);
    }
    await env.service.mail.idle();
    expect(env.mailer.sent.where((m) => m.to == 'thief@example.com'), isEmpty);
    expect(env.count('users'), 1);
  });

  test('被退出的那台，先占着的请求后来才发完：不算数', () async {
    final a = await env.signUp('neo@example.com');
    final b = await env.login('neo@example.com');
    final body = StreamController<List<int>>();
    final slow = env.server.handler(Request('POST', Uri.parse('http://localhost/v1/account/changes'),
        body: body.stream, headers: {'user-agent': 'Moduo/0.1.0', 'authorization': 'Bearer $b'}));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((await env.call('POST', '/v1/account/sessions/revoke-others', null, token: a)).status, 204);
    body.add(utf8.encode('{"items":[{"subject_id":1,"field":"status","value":5,"changed_at":1}]}'));
    await body.close();
    expect((await (await slow).readAsString()), contains('session_invalid'));
    expect(env.count('records'), 0);
  });

  test('同时猜一个邮箱的密码：也只核对连错的那 5 次', () async {
    await env.signUp('neo@example.com');
    env.later(const Duration(minutes: 2));
    final before = env.hasher.calls;
    await Future.wait([
      for (var i = 0; i < 10; i++) env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'guess no $i'}, ip: '203.0.113.5'),
    ]);
    expect(env.hasher.calls - before, lessThanOrEqualTo(5));
  });

  test('算散列的人太多时重设密码：验证码不能就这么用掉', () async {
    await env.signUp('neo@example.com');
    env.later(const Duration(minutes: 2));
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
    final code = await env.lastCode('neo@example.com', MoMailKind.resetCode);
    env.hasher.busy = true;
    var r = await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'owner pass 1'});
    expect(r.status, 503);
    env.hasher.busy = false;
    r = await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'owner pass 1'});
    expect(r.status, 200, reason: '${r.body}');
  });

  test('同一个验证码同时填两次：只有一次算数', () async {
    await env.signUp('neo@example.com');
    env.later(const Duration(minutes: 2));
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
    final code = await env.lastCode('neo@example.com', MoMailKind.resetCode);
    final r = await Future.wait([
      for (final p in ['owner pass 1', 'owner pass 2'])
        env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': p}),
    ]);
    expect([for (final x in r) x.status]..sort(), [200, 400]);
    expect(env.count('sessions'), 1);
  });

  test('几台同时登录、散列参数正好要换新：都登得上，密码不变', () async {
    await env.signUp('neo@example.com');
    env.later(const Duration(minutes: 2));
    env.hasher.renew = true;
    final r = await Future.wait([for (var i = 0; i < 3; i++) env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'})]);
    expect([for (final x in r) x.status], [200, 200, 200]);
    env.hasher.renew = false;
    await env.login('neo@example.com');
  });

  test('登录着的人反复改密码：有限次（一次要算两遍散列，会把别人的登录挤成 503）', () async {
    final a = await env.signUp('neo@example.com');
    final got = <int>{};
    for (var i = 0; i < 60; i++) {
      got.add((await env.call('POST', '/v1/account/password', {'password': 'pass word 8', 'new_password': 'pass word 8'}, token: a)).status);
    }
    expect(got, contains(429));
  });

  test('知道我的邮箱、一直输错密码的人：我照样登得上', () async {
    final a = await env.signUp('neo@example.com');
    var wrong = 0;
    for (var i = 0; i < 24 * 60; i++) {
      env.later(const Duration(minutes: 1));
      final r = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'guess no $i'}, ip: '203.0.113.66');
      if (r.status == 403) wrong++;
      if (i % 60 == 0) await env.login('neo@example.com', ip: '198.51.100.${1 + i ~/ 60}');
    }
    expect(wrong, inInclusiveRange(20, 60), reason: '一个地址一天能核对几次');
    await env.login('neo@example.com');
    expect((await env.call('POST', '/v1/account/password', {'password': 'pass word 8', 'new_password': 'pass word 9'}, token: a)).status, 204);
  });

  test('许多地址一起猜一个邮箱：一天 100 次以后要重设密码，已经登录的不受影响', () async {
    final a = await env.signUp('neo@example.com');
    env.later(const Duration(minutes: 2));
    for (var i = 0; i < 100; i++) {
      if (i % 20 == 0) env.later(const Duration(minutes: 1));
      final r = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'guess no $i'}, ip: '203.0.113.${i ~/ 4}');
      expect(r.status, 403);
    }
    Future<({int status, Map<String, String> headers, Object? body})> right() =>
        env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'}, ip: '198.51.100.9');
    final hashes = env.hasher.calls;
    var r = await right();
    expect(r.status, 429);
    expect(((r.body as Map)['error'] as Map)['code'], 'too_many_tries');
    expect(int.parse(r.headers['retry-after']!), inInclusiveRange(80000, 86400));
    expect(env.hasher.calls, hashes, reason: '不用核对');
    // 没注册过的邮箱也一样，看不出来
    for (var i = 0; i < 100; i++) {
      await env.call('POST', '/v1/account/login', {'email': 'nobody@example.com', 'password': 'guess no $i'}, ip: '203.0.113.${100 + i ~/ 4}');
    }
    final no = await env.call('POST', '/v1/account/login', {'email': 'nobody@example.com', 'password': 'pass word 8'}, ip: '198.51.100.9');
    expect(no.body, r.body);
    // 登录着的那台照样用，也能改密码
    expect((await env.call('GET', '/v1/account', null, token: a)).status, 200);
    expect((await env.call('POST', '/v1/account/password', {'password': 'pass word 8', 'new_password': 'pass word 8'}, token: a)).status, 204);
    // 重设密码以后，别的电脑又能用密码登录
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '198.51.100.9');
    final code = await env.lastCode('neo@example.com', MoMailKind.resetCode);
    r = await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'pass word 8'}, ip: '198.51.100.9');
    expect(r.status, 200);
    expect((await right()).status, 200);
  });

  test('有人把当天的注册信发满了：忘了密码的人还收得到验证码', () async {
    await env.signUp('neo@example.com');
    for (var i = 0; i < 210; i++) {
      if (i % 10 == 0) env.later(const Duration(seconds: 61));
      await env.register('junk$i@example.net', ip: '203.0.113.${i ~/ 10}');
    }
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '198.51.100.77');
    await env.service.mail.idle();
    expect(env.mailer.sent.where((m) => m.kind == MoMailKind.resetCode), hasLength(1));
  });

  test('拿没注册过的邮箱点忘记密码：不占全站的次数，信也不发', () async {
    await env.signUp('neo@example.com');
    for (var i = 0; i < 130; i++) {
      if (i % 10 == 0) env.later(const Duration(seconds: 61));
      await env.call('POST', '/v1/account/password/forgot', {'email': 'junk$i@example.net'}, ip: '203.0.113.${i ~/ 10}');
    }
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '198.51.100.77');
    await env.service.mail.idle();
    expect([for (final m in env.mailer.sent) if (m.kind == MoMailKind.resetCode) m.to], ['neo@example.com']);
  });

  test('点了忘记密码才发现没注册过，接着注册：收得到信', () async {
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
    await env.signUp('neo@example.com');
  });

  test('一个邮箱一天最多收几封：换着 IP 也不能一天发一百多封（验证码只有 6 位，每封能猜 5 次）', () async {
    await env.signUp('neo@example.com');
    env.mailer.sent.clear();
    for (var i = 0; i < 130; i++) {
      env.later(const Duration(minutes: 11));
      await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '203.0.113.${i ~/ 9}');
    }
    await env.service.mail.idle();
    expect(env.mailer.sent.length, 20);
  });

  test('一个地址用不光别人邮箱一天能收的信', () async {
    await env.signUp('neo@example.com');
    env.mailer.sent.clear();
    for (var i = 0; i < 60; i++) {
      env.later(const Duration(minutes: 13));
      await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '203.0.113.66');
    }
    await env.service.mail.idle();
    expect(env.mailer.sent.length, 3);
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '198.51.100.77');
    await env.service.mail.idle();
    expect(env.mailer.sent.length, 4);
  });

  test('有人拿我的邮箱把注册信点满、又把密码锁住：我照样收得到重设密码的信', () async {
    await env.signUp('neo@example.com');
    env.later(const Duration(days: 1));
    env.mailer.sent.clear();
    for (var i = 0; i < 40; i++) {
      env.later(const Duration(minutes: 13));
      await env.register('neo@example.com', ip: '203.0.113.${i % 4}');
    }
    await env.service.mail.idle();
    expect(env.mailer.sent, hasLength(10));
    for (var i = 0; i < 100; i++) {
      await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'guess no $i'}, ip: '203.0.113.${i ~/ 4}');
    }
    final r = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'}, ip: '198.51.100.9');
    expect(r.status, 429);
    await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '198.51.100.9');
    final code = await env.lastCode('neo@example.com', MoMailKind.resetCode);
    expect((await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'pass word 8'}, ip: '198.51.100.9')).status, 200);
  });

  test('自己反复重设：不再算在邮箱头上，全站的次数照算', () async {
    env.dispose();
    env = _Env(catalogDb, normalizer, limits: const MoAccountLimits(resetMailPerDay: 3));
    await env.signUp('neo@example.com');
    for (var i = 0; i < 5; i++) {
      env.later(const Duration(minutes: 2));
      final ip = '198.51.100.${10 + i}', before = env.mailer.sent.length;
      await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: ip);
      await env.service.mail.idle();
      if (env.mailer.sent.length == before) continue;
      await env.call('POST', '/v1/account/password/reset',
          {'email': 'neo@example.com', 'code': env.mailer.sent.last.code, 'new_password': 'pass word 8'}, ip: ip);
    }
    expect(env.mailer.sent.where((m) => m.kind == MoMailKind.resetCode), hasLength(3));
  });

  test('6 个地址一起猜密码、点注册、点忘记密码，连着三天：我每小时从别处都登得上，或者当场收得到信、重设了登上', () async {
    await env.signUp('neo@example.com');
    var shut = 0;
    for (var minute = 0; minute < 3 * 24 * 60; minute++) {
      env.later(const Duration(minutes: 1));
      for (var k = 0; k < 6; k++) {
        final ip = '203.0.113.$k';
        await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'guess $minute $k'}, ip: ip);
        if (minute % 6 != k) continue;
        await env.call('POST', '/v1/account/register', {'email': 'neo@example.com', 'password': 'attacker pass', 'nickname': '别人'}, ip: ip);
        await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: ip);
      }
      if (minute < 24 * 60 || minute % 60 != 0) continue;
      final mine = '198.51.100.${minute ~/ 60}';
      final r = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'}, ip: mine);
      if (r.status == 200) continue;
      await env.service.mail.idle();
      final before = env.mailer.sent.length;
      env.later(const Duration(seconds: 61));
      await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: mine);
      await env.service.mail.idle();
      if (env.mailer.sent.length == before) {
        shut++;
        continue;
      }
      final done = await env.call('POST', '/v1/account/password/reset',
          {'email': 'neo@example.com', 'code': env.mailer.sent.last.code, 'new_password': 'pass word 8'}, ip: mine);
      expect(done.status, 200);
    }
    expect(shut, 0);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('忘了密码：注册过和没注册过，做的事一样多（注册过的多写一次盘，要等落盘，快慢看得出来）', () async {
    int written() => env.store.db.select('SELECT total_changes() AS n').first['n'] as int;
    await env.signUp('neo@example.com');
    env.later(const Duration(minutes: 2));
    Future<int> once(String email) async {
      final before = written();
      await env.call('POST', '/v1/account/password/forgot', {'email': email});
      return written() - before;
    }

    final no = await once('nobody@example.com'), yes = await once('neo@example.com');
    expect(no, yes);
  });

  test('IPv6：同一户（/64）算一个', () async {
    var last = 0;
    for (var i = 0; i < 12; i++) {
      last = (await env.call('POST', '/v1/account/login', {'email': 'u$i@example.com', 'password': 'pass word 8'}, ip: '2001:db8:1:2::${i.toRadixString(16)}')).status;
    }
    expect(last, 429);
  });

  test('限次按什么算：IPv4 整个地址，IPv6 前 64 位', () {
    expect(moIpKey('198.51.100.7'), '198.51.100.7');
    expect(moIpKey('2001:db8:1:2::1'), moIpKey('2001:db8:1:2:ffff:ffff:ffff:ffff'));
    expect(moIpKey('2001:db8:1:2::1'), isNot(moIpKey('2001:db8:1:3::1')));
    expect(moIpKey('::ffff:198.51.100.7'), '198.51.100.7');
    expect(moIpKey('unknown'), 'unknown');
  });

  group('上限', () {
    Map<String, Object?> eps(int from, int n, {int value = 2, int at = 1}) => {
          'items': [
            for (var i = from; i < from + n; i++) {'subject_id': 1 + i ~/ 12, 'field': 'ep:${1 + i}', 'value': value, 'changed_at': at},
          ]
        };

    test('一个账号能存的条数：会超过的一批整个不收，已经有的照样能改', () async {
      env.dispose();
      env = _Env(catalogDb, normalizer, limits: const MoAccountLimits(maxRecords: 1000));
      final a = await env.signUp('neo@example.com');
      Future<({int status, Map<String, String> headers, Object? body})> push(Object? body) => env.call('POST', '/v1/account/changes', body, token: a);
      expect((await push(eps(0, 500))).status, 200);
      expect((await push(eps(500, 499))).status, 200);
      final r = await push(eps(990, 20, at: 5));
      expect((r.status, ((r.body as Map)['error'] as Map)['code']), (409, 'records_full'));
      expect(env.count('records'), 999, reason: '一条都没写');
      final page = (await env.call('GET', '/v1/account/changes?since=0&limit=1000', null, token: a)).body as Map;
      expect(page['version'], 999);
      expect([for (final x in page['items'] as List) (x as Map)['changed_at']], everyElement(1));
      expect((await push(eps(999, 1))).status, 200, reason: '正好满');
      expect((await push(eps(1000, 1))).status, 409);
      final changed = await push(eps(0, 500, value: 0, at: 9));
      expect(changed.status, 200);
      expect((changed.body as Map)['rejected'], isEmpty);
      expect(env.count('records'), 1000);
    });

    test('20 万条够看得最多的人用；一分钟内拉得完', () {
      const limits = MoAccountLimits();
      expect(limits.maxRecords, 200000);
      expect(limits.pullsPerMinute * 1000, greaterThanOrEqualTo(limits.maxRecords));
    });

    test('登录的台数：最多 50 台，去掉的是最久没用的', () async {
      final a = await env.signUp('neo@example.com');
      final b = await env.login('neo@example.com');
      final all = <String>[];
      for (var i = 0; i < 60; i++) {
        if (i % 9 == 0) env.later(const Duration(hours: 5));
        expect((await env.call('GET', '/v1/account', null, token: a)).status, 200, reason: '一直在用的那台留着');
        all.add(await env.login('neo@example.com'));
      }
      expect(env.count('sessions'), 50);
      expect((await env.call('GET', '/v1/account', null, token: b)).status, 401);
      expect((await env.call('GET', '/v1/account', null, token: all.first)).status, 401);
      expect((await env.call('GET', '/v1/account', null, token: all.last)).status, 200);
    });

    test('导出分段发，不整个攒在内存里；内容和条数都对，访问日志里有大小', () async {
      final a = await env.signUp('neo@example.com');
      for (var i = 0; i < 2500; i += 500) {
        await env.call('POST', '/v1/account/changes', eps(i, 500), token: a);
      }
      final res = await env.server.handler(Request('GET', Uri.parse('http://localhost/v1/account/export'),
          headers: {'user-agent': 'Moduo/0.1.0', 'authorization': 'Bearer $a'}));
      expect(res.contentLength, isNull);
      final parts = await res.read().toList();
      expect(parts.length, greaterThanOrEqualTo(4));
      final n = parts.fold(0, (n, p) => n + p.length);
      expect(parts.map((p) => p.length).reduce((a, b) => a > b ? a : b), lessThan(n ~/ 2));
      final j = jsonDecode(utf8.decode([for (final p in parts) ...p])) as Map;
      expect((j['account'] as Map)['email'], 'neo@example.com');
      final keys = {for (final r in j['records'] as List) '${(r as Map)['subject_id']}|${r['field']}'};
      expect(keys, {for (var i = 0; i < 2500; i++) '${1 + i ~/ 12}|ep:${1 + i}'});
      expect(env.logs.last, contains('GET /v1/account/export 200'));
      expect(env.logs.last, contains(' ${n}B '));
    });
  });

  group('注册的票', () {
    Future<({int status, Map<String, String> headers, Object? body})> confirm(String email, Object? ticket, String code, {String ip = '198.51.100.1'}) =>
        env.call('POST', '/v1/account/register/confirm', {'email': email, if (ticket != null) 'ticket': ticket, 'code': code, 'platform': 'windows'}, ip: ip);
    Future<int> login(String password, {String ip = '198.51.100.1'}) async =>
        (await env.call('POST', '/v1/account/login', {'email': 'victim@example.com', 'password': password}, ip: ip)).status;

    test('别人拿我的邮箱也点了注册：哪个码先填、后填都一样，账号的密码是我填的那个', () async {
      final mine = await env.register('victim@example.com', password: 'my own pass');
      final first = await env.lastCode('victim@example.com', MoMailKind.registerCode);
      env.later(const Duration(seconds: 61));
      final his = await env.register('victim@example.com', password: 'attacker pass', ip: '203.0.113.66');
      final second = await env.lastCode('victim@example.com', MoMailKind.registerCode);
      expect(his, isNot(mine));
      // 邮箱里最新的是他那次的码：配我的票不认，不会建成他的
      if (second != first) expect((await confirm('victim@example.com', mine, second)).status, 400);
      expect((await confirm('victim@example.com', mine, first)).status, 201);
      expect(await login('attacker pass', ip: '203.0.113.66'), 403);
      expect(await login('my own pass'), 200);
      // 建成以后，他那张也作废
      expect(env.count('codes'), 0);
      expect((await confirm('victim@example.com', his, second, ip: '203.0.113.66')).status, 400);
    });

    test('他在我之后不停地点，也动不了我那张', () async {
      final mine = await env.register('victim@example.com', password: 'my own pass');
      final code = await env.lastCode('victim@example.com', MoMailKind.registerCode);
      for (var i = 0; i < 4; i++) {
        env.later(const Duration(seconds: 61));
        final his = await env.register('victim@example.com', password: 'attacker pass', ip: '203.0.113.66');
        for (var n = 0; n < 5; n++) {
          await confirm('victim@example.com', his, '00000$n', ip: '203.0.113.66');
        }
      }
      expect((await confirm('victim@example.com', mine, code)).status, 201);
    });

    test('重发带着原来的票：票不变，新码能用、旧码作废；超了限次没发的，上一封的码照样能用，密码照最后填的', () async {
      Future<String> again(String t, String password) async {
        final r = await env.call('POST', '/v1/account/register', {'email': 'neo@example.com', 'password': password, 'nickname': '小明', 'ticket': t});
        expect(r.status, 202);
        return (r.body as Map)['ticket'] as String;
      }

      final t = await env.register('neo@example.com');
      final first = await env.lastCode('neo@example.com', MoMailKind.registerCode);
      env.later(const Duration(seconds: 61));
      expect(await again(t, 'pass word 9'), t);
      final second = await env.lastCode('neo@example.com', MoMailKind.registerCode);
      if (first != second) expect((await confirm('neo@example.com', t, first)).status, 400);
      // 一分钟内再点一次：不发信
      final mails = env.mailer.sent.length;
      expect(await again(t, 'pass word 10'), t);
      await env.service.mail.idle();
      expect(env.mailer.sent.length, mails);
      expect((await confirm('neo@example.com', t, second)).status, 201);
      await env.login('neo@example.com', password: 'pass word 10');
      // 乱填的票不用，回一张新的
      env.later(const Duration(seconds: 61));
      final r = await env.call('POST', '/v1/account/register', {'email': 'new@example.com', 'password': 'pass word 8', 'nickname': '小明', 'ticket': 'x'});
      expect((r.body as Map)['ticket'], hasLength(43));
    });

    test('没带票、票不对、换了邮箱：都不认，也不算进我那张的次数', () async {
      final t = await env.register('neo@example.com');
      final code = await env.lastCode('neo@example.com', MoMailKind.registerCode);
      for (final x in [null, '', 7, 'A' * 43]) {
        expect((await confirm('neo@example.com', x, code)).status, 400);
      }
      expect((await confirm('other@example.com', t, code)).status, 400);
      expect((await confirm('neo@example.com', t, code)).status, 201);
    });

    test('邮箱早就注册过：回答、写库一样多，票填什么都不认', () async {
      await env.signUp('neo@example.com');
      env.later(const Duration(minutes: 2));
      Future<int> work(Future<void> Function() f) async {
        int n() => env.store.db.select('SELECT total_changes() AS n').first['n'] as int;
        final before = n();
        await f();
        return n() - before;
      }

      late String known, fresh;
      expect(await work(() async => known = await env.register('neo@example.com')), await work(() async => fresh = await env.register('new@example.com')));
      expect(await work(() => confirm('neo@example.com', known, '000000')), await work(() => confirm('new@example.com', fresh, '000000')));
      expect((await confirm('neo@example.com', known, '000000')).status, 400);
      expect(env.count('users'), 1);
    });

    test('以前建的库没有票那一列：打开时补上，账号和记录都在', () async {
      final dir = await Directory.systemTemp.createTemp('moduo_account_old');
      final old = sqlite3.open('${dir.path}/accounts.db');
      old
        ..execute('CREATE TABLE codes(id INTEGER PRIMARY KEY, purpose TEXT NOT NULL, email_look BLOB NOT NULL, user_id INTEGER, code_hash BLOB NOT NULL, '
            'payload_enc BLOB, expires_at INTEGER NOT NULL, tries INTEGER NOT NULL DEFAULT 0)')
        ..execute('CREATE TABLE mail_log(email_look BLOB, at INTEGER NOT NULL)')
        ..execute('CREATE TABLE users(id INTEGER PRIMARY KEY, uid TEXT NOT NULL UNIQUE, email_enc BLOB NOT NULL, email_look BLOB NOT NULL UNIQUE, '
            "pass_hash TEXT NOT NULL, nickname TEXT NOT NULL, bangumi_uid INTEGER, version INTEGER NOT NULL DEFAULT 0, created_on TEXT NOT NULL)")
        ..execute("INSERT INTO users(uid, email_enc, email_look, pass_hash, nickname, created_on) VALUES('u', x'01', x'02', 'h', '小明', '2026-12-01')")
        ..dispose();
      final e = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      expect(e.count('users'), 1);
      await e.signUp('neo@example.com');
      e.dispose();
      MoAccountStore.open(dir).dispose();
      await dir.delete(recursive: true);
    });
  });

  group('钥匙', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('moduo_account_keys'));
    tearDown(() async => dir.delete(recursive: true));

    test('主钥匙文件别的用户也能读写：不认', () {
      final f = File('${dir.path}/account.key')..writeAsBytesSync(List.filled(32, 7));
      for (final mode in [0x1A0, 0x180]) {
        MoAccountKeys.load(f, mode: mode); // 640、600
      }
      for (final mode in [0x1A4, 0x1A2, 0x1FF]) {
        expect(() => MoAccountKeys.load(f, mode: mode), throwsStateError, reason: mode.toRadixString(8));
      }
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['644', f.path]);
        expect(() => MoAccountKeys.load(f), throwsStateError);
      }
    });

    test('启动：找不到发信钥匙、主钥匙不对都不启动，不建库，也不把信写到本机目录', () async {
      final db = catalogDb.select('PRAGMA database_list').first['file'] as String;
      final key = File('${dir.path}/account.key')..writeAsBytesSync(List.filled(32, 7));
      final settings = File('${dir.path}/mail.json')
        ..writeAsStringSync(jsonEncode({
          'key_file': '${dir.path}/none/mail-key.txt', 'from': 'a@example.test', //
          'templates': {for (final k in MoMailKind.values) k.name: 1},
        }));
      if (!Platform.isWindows) Process.runSync('chmod', ['600', key.path]);
      Future<ProcessResult> start(List<String> args) => Process.run(
          Platform.resolvedExecutable, ['run', 'bin/server.dart', '--db', db, '--port', '0', '--accounts', '${dir.path}/accounts', ...args],
          stdoutEncoding: utf8, stderrEncoding: utf8);
      var r = await start(['--account-key', key.path, '--mail-settings', settings.path, '--mailer', 'fake:${dir.path}/mail']);
      expect(r.exitCode, 66);
      expect(r.stderr, contains('没有发信钥匙文件'));
      key.writeAsBytesSync(List.filled(31, 7));
      r = await start(['--account-key', key.path, '--mailer', 'fake:${dir.path}/mail']);
      expect(r.exitCode, 66);
      expect(r.stderr, contains('32 字节'));
      r = await start(['--account-key', key.path]);
      expect(r.exitCode, 64);
      expect(Directory('${dir.path}/accounts').existsSync(), isFalse);
      expect(Directory('${dir.path}/mail').existsSync(), isFalse);
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}

/// 数着算了几次；[hold] 给了就等它，用来把两个请求交错开。
class _CountingHasher extends MoPasswordHasher {
  _CountingHasher() : super(params: const MoArgonParams(memory: 64, iterations: 1), inIsolate: false);
  int calls = 0;
  Completer<void>? hold;
  bool busy = false;

  /// 当成存的都是旧参数。
  bool renew = false;
  @override
  bool outdated(String stored) => renew || super.outdated(stored);

  @override
  Future<String> hash(String password) {
    if (busy) throw const MoHasherBusy();
    calls++;
    return super.hash(password);
  }

  @override
  Future<bool> verify(String password, String? stored) async {
    calls++;
    final h = hold;
    final ok = await super.verify(password, stored);
    if (h != null) await h.future;
    return ok;
  }
}

class _Env {
  _Env(Database catalogDb, MoNormalizer normalizer, {MoAccountStore? store, MoAccountLimits limits = const MoAccountLimits()})
      : store = store ?? MoAccountStore.memory() {
    service = MoAccountService(
      store: this.store,
      keys: MoAccountKeys(List.filled(32, 7)),
      mailer: mailer,
      hasher: hasher,
      limits: limits,
      clock: () => now,
      log: mailLog.add,
      mailRetry: Duration.zero,
    );
    server = MoApiServer(
      catalog: MoCatalog(catalogDb, clock: () => now),
      search: MoCatalogSearch(catalogDb, normalizer: normalizer),
      config: MoApiConfig(account: service),
      log: (r) => logs.add(r.toString()),
      ipOf: (r) => r.headers['x-test-ip'] ?? '198.51.100.1',
      clock: () => now,
    );
  }

  final MoAccountStore store;
  final mailer = MoMemoryMailer();
  final hasher = _CountingHasher();
  late final MoAccountService service;
  late final MoApiServer server;
  final logs = <String>[];
  final mailLog = <String>[];
  var now = DateTime.utc(2026, 12, 21, 3);

  String get today => now.toIso8601String().substring(0, 10);
  void later(Duration d) => now = now.add(d);
  int count(String table) => store.db.select('SELECT COUNT(*) AS n FROM $table').first['n'] as int;
  void dispose() {
    service.stop();
    store.dispose();
  }

  Future<({int status, Map<String, String> headers, Object? body})> call(String method, String path, Object? json,
      {String? token, String? raw, String ip = '198.51.100.1'}) async {
    final res = await server.handler(Request(method, Uri.parse('http://localhost$path'),
        body: raw ?? (json == null ? null : jsonEncode(json)),
        headers: {'user-agent': 'Moduo/0.1.0', 'x-test-ip': ip, if (token != null) 'authorization': 'Bearer $token'}));
    final text = await res.readAsString();
    return (status: res.statusCode, headers: res.headers, body: text.isEmpty ? null : jsonDecode(text));
  }

  Future<String> lastCode(String to, MoMailKind kind) async {
    await service.mail.idle();
    return mailer.sent.lastWhere((m) => m.to == to && m.kind == kind).code!;
  }

  /// 点一次注册，回那张票。
  Future<String> register(String email, {String ip = '198.51.100.1', String password = 'pass word 8'}) async {
    final r = await call('POST', '/v1/account/register', {'email': email, 'password': password, 'nickname': '小明'}, ip: ip);
    expect(r.status, 202);
    return (r.body as Map)['ticket'] as String;
  }

  /// 注册并确认，回凭证。
  Future<String> signUp(String email, {String ip = '198.51.100.1', String password = 'pass word 8'}) async {
    final ticket = await register(email, ip: ip, password: password);
    final code = await lastCode(moNormalizeEmail(email), MoMailKind.registerCode);
    final r = await call('POST', '/v1/account/register/confirm', {'email': email, 'ticket': ticket, 'code': code, 'platform': 'windows'}, ip: ip);
    expect(r.status, 201, reason: '${r.body}');
    return (r.body as Map)['token'] as String;
  }

  Future<String> login(String email, {String password = 'pass word 8', String ip = '198.51.100.1'}) async {
    final r = await call('POST', '/v1/account/login', {'email': email, 'password': password, 'platform': 'windows'}, ip: ip);
    expect(r.status, 200, reason: '${r.body}');
    return (r.body as Map)['token'] as String;
  }
}
