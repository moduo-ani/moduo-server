import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Argon2id, SecretKey;
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/account/crypto.dart';
import 'package:moduo_server/account/deleted.dart';
import 'package:moduo_server/account/mailer.dart';
import 'package:moduo_server/account/rules.dart';
import 'package:moduo_server/account/service.dart';
import 'package:moduo_server/account/store.dart';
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
import 'package:yaml/yaml.dart';

/// 摩多账号：进程内起整个接口服务，账号库在内存里（隐私检查那一组用文件），假时钟、假发信。
void main() {
  late Directory out;
  late Database catalogDb;
  late MoNormalizer normalizer;

  setUpAll(() async {
    moLoadSqlite();
    normalizer = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
    out = await Directory.systemTemp.createTemp('moduo_account');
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

  group('密码学', () {
    test('Argon2id 和 RFC 9106 的测试向量一致', () async {
      final a = Argon2id(parallelism: 4, memory: 32, iterations: 3, hashLength: 32);
      final k = await a.deriveKey(
        secretKey: SecretKey(List.filled(32, 1)),
        nonce: List.filled(16, 2),
        optionalSecret: List.filled(8, 3),
        associatedData: List.filled(12, 4),
      );
      expect(_hex(await k.extractBytes()), '0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659');
    });

    test('线上参数算出来的和参考实现（argon2-cffi）一样，能认参考实现写的 PHC 串', () async {
      final a = Argon2id(parallelism: 1, memory: 19456, iterations: 2, hashLength: 32);
      final k = await a.deriveKey(secretKey: SecretKey(utf8.encode('correct horse battery')), nonce: List.generate(16, (i) => i + 1));
      expect(_hex(await k.extractBytes()), 'a903209fd0415c69b5146e616e054b4c1fdce3da6ca3860429031baba8361793');
      final h = MoPasswordHasher(inIsolate: false);
      expect(await h.verify('pass word 8', r'$argon2id$v=19$m=19456,t=2,p=1$EBESExQVFhcYGRobHB0eHw$KJyrHIUcWWhWRvp4UdNFIjTgFgS5lXKl0Wtm0Rp3ZwI'), isTrue);
      expect(await h.verify('pass word 9', r'$argon2id$v=19$m=19456,t=2,p=1$EBESExQVFhcYGRobHB0eHw$KJyrHIUcWWhWRvp4UdNFIjTgFgS5lXKl0Wtm0Rp3ZwI'), isFalse);
      // 参数不一样的老串照样认，并且算「旧了」
      const small = r'$argon2id$v=19$m=64,t=1,p=1$EBESExQVFhcYGRobHB0eHw$XrbSyKrI7asnrZTjDvYMtUkIs4dG0arWRlmrZw3iHFo';
      expect(await h.verify('pass word 8', small), isTrue);
      expect(h.outdated(small), isTrue);
    });

    test('散列：每次盐不同；在 isolate 里算也对；算的人太多回 busy', () async {
      final h = MoPasswordHasher(running: 1, waiting: 0);
      final a = await h.hash('pass word 8'), b = await h.hash('pass word 8');
      expect(a, isNot(b));
      expect(a, startsWith(r'$argon2id$v=19$m=19456,t=2,p=1$'));
      expect(await h.verify('pass word 8', a), isTrue);
      expect(h.outdated(a), isFalse);
      final first = h.hash('x' * 8);
      await expectLater(h.hash('y' * 8), throwsA(isA<MoHasherBusy>()));
      await first;
      expect(await h.verify('whatever1', null), isFalse);
    });

    test('邮箱：加密每次不同、能解开、改一个字节就解不开；查找值不分大小写、换钥匙就变', () {
      final k = MoAccountKeys(List.filled(32, 7));
      final a = k.encrypt('a@example.com'), b = k.encrypt('a@example.com');
      expect(a, isNot(b));
      expect(k.decrypt(a), 'a@example.com');
      expect(utf8.decode(a, allowMalformed: true), isNot(contains('example')));
      final bad = Uint8List.fromList(a)..[20] ^= 1;
      expect(() => k.decrypt(bad), throwsA(anything));
      expect(k.look(moNormalizeEmail(' A@Example.COM ')), k.look('a@example.com'));
      expect(MoAccountKeys(List.filled(32, 8)).look('a@example.com'), isNot(k.look('a@example.com')));
      expect(() => MoAccountKeys(List.filled(31, 7)), throwsArgumentError);
      expect(moNewAccountId(), matches(RegExp(r'^[A-Za-z0-9_\-]{22}$')));
      expect(moNewToken(), matches(RegExp(r'^[A-Za-z0-9_\-]{43}$')));
      expect(moNewCode(), matches(RegExp(r'^[0-9]{6}$')));
    });
  });

  group('规则', () {
    test('昵称', () {
      for (final ok in ['小明', 'Neo_1', 'a b', '追番-2026', '一二三四五六七八九十一二三四五六']) {
        expect(moCheckNickname(ok), ok, reason: ok);
      }
      expect(moCheckNickname('＿Ｎｅｏ　１'), '_Neo 1');
      expect(moCheckNickname('  小明 '), '小明');
      for (final bad in [
        '', ' ', '一二三四五六七八九十一二三四五六七', '😀', 'a.b', 'a@b', 'a  b', 'Ｍｏｄｕｏ', '摩多迷', '摩多官方', '官方小号',
        'ＡＤＭＩＮ', 'Ad Min', 'ad_min', '管理员', '管理員小王', 'System', '客服1', null, 3,
      ]) {
        expect(moCheckNickname(bad), isNull, reason: '$bad');
      }
      expect(moCheckNickname('管\uF9E4员'), isNull, reason: '兼容汉字，看着就是「理」');
      expect(moCheckNickname('山\uFA11'), '山\uFA11');
    });

    test('密码 8～128 个字，不管大小写和符号', () {
      expect(moPasswordOk('abcdefgh'), isTrue);
      expect(moPasswordOk('一二三四五六七八'), isTrue);
      expect(moPasswordOk('abcdefg'), isFalse);
      expect(moPasswordOk('a' * 129), isFalse);
      expect(moPasswordOk(12345678), isFalse);
    });

    test('记录的值', () {
      expect(moCheckRecordValue('status', 3), 3);
      expect(moCheckRecordValue('status', null), isNull);
      expect(moCheckRecordValue('ep:42', 2), 2);
      expect(moCheckRecordValue('progress', {'episode_id': 5, 'position_sec': 61}), {'episode_id': 5, 'position_sec': 61});
      for (final (f, v) in [
        ('status', 6), ('status', 0), ('rating', 0), ('rating', 11), ('rating', 7.5), ('ep:42', 1), ('ep:42', '2'),
        ('progress', {'episode_id': 5, 'position_sec': 61, 'file': 'a.mkv'}), ('progress', {'episode_id': 0, 'position_sec': 1}),
        ('progress', {'episode_id': 5, 'position_sec': 90000}), ('download', 1),
      ]) {
        expect(() => moCheckRecordValue(f, v), throwsFormatException, reason: '$f $v');
      }
      expect(moFieldOk('ep:0'), isFalse);
      expect(moFieldOk('ep:abc'), isFalse);
      expect(moFieldOk('ep:100000001'), isFalse);
    });
  });

  group('接口', () {
    late _Env env;
    setUp(() => env = _Env(catalogDb, normalizer));
    tearDown(() => env.dispose());

    test('注册：收验证码才建号；错 5 次作废；10 分钟过期；重发后用新票', () async {
      var r = await env.call('POST', '/v1/account/register', {'email': ' Neo@Example.com', 'password': 'pass word 8', 'nickname': '小明'});
      expect(r.status, 202);
      final t1 = (r.body as Map)['ticket'] as String;
      final code = await env.lastCode('neo@example.com', MoMailKind.registerCode);
      expect(env.count('users'), 0);
      for (var i = 0; i < 4; i++) {
        r = await env.call('POST', '/v1/account/register/confirm', {'email': 'neo@example.com', 'ticket': t1, 'code': _other(code)});
        expect(r.body, _errorCode('code_invalid'));
      }
      r = await env.call('POST', '/v1/account/register/confirm', {'email': 'neo@example.com', 'ticket': t1, 'code': code, 'platform': 'windows'});
      expect(r.status, 201);
      expect((r.body as Map)['token'], isA<String>());
      final acc = (r.body as Map)['account'] as Map;
      expect(acc['nickname'], '小明');
      expect(acc['email'], 'neo@example.com');
      expect((acc['sessions'] as List).single, containsPair('platform', 'windows'));
      expect(env.count('codes'), 0);

      // 错 5 次作废
      env.later(const Duration(minutes: 1, seconds: 1));
      final t2 = await env.register('b@example.com');
      final c2 = await env.lastCode('b@example.com', MoMailKind.registerCode);
      for (var i = 0; i < 5; i++) {
        await env.call('POST', '/v1/account/register/confirm', {'email': 'b@example.com', 'ticket': t2, 'code': _other(c2)});
      }
      r = await env.call('POST', '/v1/account/register/confirm', {'email': 'b@example.com', 'ticket': t2, 'code': c2});
      expect(r.body, _errorCode('code_invalid'));

      // 过期
      env.later(const Duration(minutes: 2));
      final t3 = await env.register('c@example.com');
      final c3 = await env.lastCode('c@example.com', MoMailKind.registerCode);
      env.later(const Duration(minutes: 10));
      r = await env.call('POST', '/v1/account/register/confirm', {'email': 'c@example.com', 'ticket': t3, 'code': c3});
      expect(r.body, _errorCode('code_invalid'));

      // 重发以后用新票：旧码不认，新码能用
      final t4 = await env.register('c@example.com');
      final c4 = await env.lastCode('c@example.com', MoMailKind.registerCode);
      env.later(const Duration(minutes: 1, seconds: 1));
      final t5 = await env.register('c@example.com');
      final c5 = await env.lastCode('c@example.com', MoMailKind.registerCode);
      if (c4 != c5) {
        r = await env.call('POST', '/v1/account/register/confirm', {'email': 'c@example.com', 'ticket': t5, 'code': c4});
        expect(r.body, _errorCode('code_invalid'));
      }
      expect(t4, isNot(t5));
      r = await env.call('POST', '/v1/account/register/confirm', {'email': 'c@example.com', 'ticket': t5, 'code': c5});
      expect(r.status, 201);
    });

    test('注册：邮箱早就注册过时回答一样、照样算散列，信里说直接登录；格式不对的照实说', () async {
      await env.signUp('neo@example.com');
      env.later(const Duration(minutes: 1, seconds: 1));
      final hashesBefore = env.hasher.calls;
      final a = await env.call('POST', '/v1/account/register', {'email': 'NEO@example.com', 'password': 'another pw', 'nickname': '别人'});
      env.later(const Duration(minutes: 2));
      final b = await env.call('POST', '/v1/account/register', {'email': 'new@example.com', 'password': 'another pw', 'nickname': '别人'});
      expect(a.status, b.status);
      for (final x in [a, b]) {
        expect((x.body as Map).keys, ['ok', 'ticket']);
        expect((x.body as Map)['ticket'], matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      }
      expect(a.headers, b.headers);
      expect(env.hasher.calls - hashesBefore, 2);
      await env.service.mail.idle();
      final toNeo = env.mailer.sent.where((m) => m.to == 'neo@example.com').toList();
      expect(toNeo.last.kind, MoMailKind.alreadyRegistered);
      expect(toNeo.last.code, isNull);
      expect(env.count('users'), 1);

      expect((await env.call('POST', '/v1/account/register', {'email': 'x', 'password': 'pass word 8', 'nickname': '小明'})).body,
          _errorCode('bad_email'));
      expect((await env.call('POST', '/v1/account/register', {'email': 'x@y.z', 'password': 'short', 'nickname': '小明'})).body,
          _errorCode('bad_password'));
      expect((await env.call('POST', '/v1/account/register', {'email': 'x@y.z', 'password': 'pass word 8', 'nickname': '摩多官方'})).body,
          _errorCode('bad_nickname'));
    });

    test('登录：错了只说邮箱或密码不对；连错 5 次后等 1 分钟起翻倍，最长 1 小时；对了清零', () async {
      await env.signUp('neo@example.com');
      final unknown = await env.call('POST', '/v1/account/login', {'email': 'nobody@example.com', 'password': 'pass word 8'});
      final wrong = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'wrong pw 1'});
      expect(unknown.status, 403);
      expect(unknown.body, wrong.body);
      for (var i = 0; i < 3; i++) {
        await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'wrong pw 1'});
      }
      // 第 5 次错了以后要等
      var r = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'wrong pw 1'});
      expect(r.status, 403);
      final waits = <int>[];
      for (var i = 0; i < 8; i++) {
        r = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'});
        expect(r.status, 429, reason: '这个地址等着的时候，对的密码也不认');
        final w = int.parse(r.headers['retry-after']!);
        waits.add(w);
        env.later(Duration(seconds: w));
        if (i < 7) await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'wrong pw 1'});
      }
      expect(waits, [60, 120, 240, 480, 960, 1920, 3600, 3600]);
      r = await env.call('POST', '/v1/account/login', {'email': 'NEO@example.com', 'password': 'pass word 8', 'platform': 'Windows 11 Pro'});
      expect(r.status, 200);
      expect(((r.body as Map)['account'] as Map)['sessions'], hasLength(2));
      expect(env.store.db.select('SELECT platform FROM sessions').map((x) => x['platform']), ['windows', 'other']);
      // 清零了
      r = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'wrong pw 1'});
      expect(r.status, 403);
    });

    test('同一 IP：每分钟 10 次，每小时错 30 次', () async {
      await env.signUp('neo@example.com');
      var last = 0;
      for (var i = 0; i < 11; i++) {
        last = (await env.call('POST', '/v1/account/login', {'email': 'u$i@example.com', 'password': 'pass word 8'}, ip: '203.0.113.9')).status;
      }
      expect(last, 429);
      expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'})).status, 200,
          reason: '别的 IP 不受影响');
      for (var i = 0; i < 30; i++) {
        if (i % 9 == 0) env.later(const Duration(seconds: 61));
        await env.call('POST', '/v1/account/login', {'email': 'v$i@example.com', 'password': 'pass word 8'}, ip: '203.0.113.10');
      }
      env.later(const Duration(seconds: 61));
      expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'}, ip: '203.0.113.10')).status,
          429);
      env.later(const Duration(hours: 1));
      expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'}, ip: '203.0.113.10')).status,
          200);
    });

    test('两种掉线：退出、退出其他电脑、改密码、重设密码回 401；注销回 410；两年后不再记得', () async {
      final a = await env.signUp('neo@example.com');
      final b = await env.login('neo@example.com');
      final c = await env.login('neo@example.com');
      expect((await env.call('GET', '/v1/account', null)).body, _errorCode('session_invalid'));
      expect((await env.call('GET', '/v1/account', null, token: 'x' * 43)).body, _errorCode('session_invalid'));

      expect((await env.call('POST', '/v1/account/logout', null, token: c)).status, 204);
      expect((await env.call('GET', '/v1/account', null, token: c)).status, 401);

      final d = await env.login('neo@example.com');
      expect((await env.call('POST', '/v1/account/sessions/revoke-others', null, token: a)).status, 204);
      expect((await env.call('GET', '/v1/account', null, token: b)).body, _errorCode('session_invalid'));
      expect((await env.call('GET', '/v1/account', null, token: d)).status, 401);
      expect((await env.call('GET', '/v1/account', null, token: a)).status, 200);

      // 改密码：旧密码错了 403，不是 401
      final e = await env.login('neo@example.com');
      var r = await env.call('POST', '/v1/account/password', {'password': 'wrong pw 1', 'new_password': 'new pass 9'}, token: a);
      expect(r.body, _errorCode('wrong_password'));
      expect(r.status, 403);
      r = await env.call('POST', '/v1/account/password', {'password': 'pass word 8', 'new_password': 'short'}, token: a);
      expect(r.body, _errorCode('bad_password'));
      r = await env.call('POST', '/v1/account/password', {'password': 'pass word 8', 'new_password': 'new pass 9'}, token: a);
      expect(r.status, 204);
      expect((await env.call('GET', '/v1/account', null, token: e)).status, 401);
      expect((await env.call('GET', '/v1/account', null, token: a)).status, 200);
      expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'})).status, 403);
      final f = await env.login('neo@example.com', password: 'new pass 9');

      // 重设密码：全部登出
      env.later(const Duration(minutes: 1, seconds: 1));
      r = await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
      expect(r.status, 202);
      final code = await env.lastCode('neo@example.com', MoMailKind.resetCode);
      r = await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'third pw 10'});
      expect(r.status, 200);
      final g = (r.body as Map)['token'] as String;
      expect((await env.call('GET', '/v1/account', null, token: a)).status, 401);
      expect((await env.call('GET', '/v1/account', null, token: f)).status, 401);
      expect((await env.call('GET', '/v1/account', null, token: g)).status, 200);
      r = await env.call('POST', '/v1/account/password/reset', {'email': 'neo@example.com', 'code': code, 'new_password': 'fourth pw 11'});
      expect(r.body, _errorCode('code_invalid'), reason: '验证码只能用一次');

      // 注销：这台和别的台都回 410
      env.later(const Duration(minutes: 1, seconds: 1));
      final h = await env.login('neo@example.com', password: 'third pw 10');
      r = await env.call('POST', '/v1/account/delete', {'password': 'pass word 8'}, token: g);
      expect(r.body, _errorCode('wrong_password'));
      r = await env.call('POST', '/v1/account/delete', {'password': 'third pw 10'}, token: g);
      expect(r.status, 204);
      for (final t in [g, h]) {
        r = await env.call('GET', '/v1/account', null, token: t);
        expect(r.status, 410);
        expect(r.body, _errorCode('account_gone'));
      }
      expect((await env.call('GET', '/v1/account', null, token: a)).status, 401, reason: '早就失效的还是 401');
      env.later(const Duration(days: 731));
      env.service.sweep();
      expect((await env.call('GET', '/v1/account', null, token: h)).status, 401);
    });

    test('找回密码：邮箱没注册过照样回 202、不发信', () async {
      await env.signUp('neo@example.com');
      env.later(const Duration(minutes: 1, seconds: 1));
      final before = env.mailer.sent.length;
      final a = await env.call('POST', '/v1/account/password/forgot', {'email': 'nobody@example.com'});
      final b = await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
      expect(a.status, 202);
      expect(a.body, b.body);
      await env.service.mail.idle();
      expect(env.mailer.sent.sublist(before).map((m) => m.to), ['neo@example.com']);
      final r = await env.call('POST', '/v1/account/password/reset', {'email': 'nobody@example.com', 'code': '123456', 'new_password': 'new pass 9'});
      expect(r.body, _errorCode('code_invalid'));
    });

    test('换邮箱：要密码；新邮箱收验证码，旧邮箱收通知；新邮箱被占用时信里说、回答一样', () async {
      final a = await env.signUp('neo@example.com');
      await env.signUp('taken@example.com');
      env.later(const Duration(minutes: 1, seconds: 1));
      var r = await env.call('POST', '/v1/account/email', {'password': 'wrong pw 1', 'new_email': 'new@example.com'}, token: a);
      expect(r.body, _errorCode('wrong_password'));
      r = await env.call('POST', '/v1/account/email', {'password': 'pass word 8', 'new_email': 'NEO@example.com'}, token: a);
      expect(r.body, _errorCode('same_email'));
      final taken = await env.call('POST', '/v1/account/email', {'password': 'pass word 8', 'new_email': 'taken@example.com'}, token: a);
      final fresh = await env.call('POST', '/v1/account/email', {'password': 'pass word 8', 'new_email': 'new@example.com'}, token: a);
      expect(taken.status, 202);
      expect(taken.body, fresh.body);
      await env.service.mail.idle();
      expect(env.mailer.sent.where((m) => m.to == 'taken@example.com').last.kind, MoMailKind.emailTaken);
      final code = await env.lastCode('new@example.com', MoMailKind.emailCode);
      r = await env.call('POST', '/v1/account/email/confirm', {'code': _other(code)}, token: a);
      expect(r.body, _errorCode('code_invalid'));
      r = await env.call('POST', '/v1/account/email/confirm', {'code': code}, token: a);
      expect(r.status, 204);
      await env.service.mail.idle();
      expect(env.mailer.sent.last.to, 'neo@example.com');
      expect(env.mailer.sent.last.kind, MoMailKind.emailChanged);
      expect(((await env.call('GET', '/v1/account', null, token: a)).body as Map)['email'], 'new@example.com');
      expect((await env.call('GET', '/v1/account', null, token: a)).status, 200, reason: '换邮箱不登出');
      expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'})).status, 403);
      await env.login('new@example.com');
      // 旧邮箱现在可以注册新账号
      env.later(const Duration(minutes: 1, seconds: 1));
      await env.signUp('neo@example.com');
    });

    test('账号编号：注册时生成，登录、重设、换邮箱、导出都是同一个，两个账号不一样，注销后跟着删', () async {
      Future<String> idOf(String token) async => ((await env.call('GET', '/v1/account', null, token: token)).body as Map)['id'] as String;
      final ticket = await env.register('neo@example.com');
      final code = await env.lastCode('neo@example.com', MoMailKind.registerCode);
      final r = await env.call('POST', '/v1/account/register/confirm', {'email': 'neo@example.com', 'ticket': ticket, 'code': code});
      final a = (r.body as Map)['token'] as String;
      final id = ((r.body as Map)['account'] as Map)['id'] as String;
      expect(id, matches(RegExp(r'^[A-Za-z0-9_\-]{22}$')));
      expect(id, isNot(contains('neo')));
      final other = await env.signUp('other@example.com');
      expect(await idOf(other), isNot(id));
      final login = await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'});
      expect(((login.body as Map)['account'] as Map)['id'], id);

      env.later(const Duration(minutes: 1, seconds: 1));
      await env.call('POST', '/v1/account/email', {'password': 'pass word 8', 'new_email': 'new@example.com'}, token: a);
      final c = await env.lastCode('new@example.com', MoMailKind.emailCode);
      expect((await env.call('POST', '/v1/account/email/confirm', {'code': c}, token: a)).status, 204);
      expect(await idOf(a), id, reason: '换了邮箱，编号不变');

      env.later(const Duration(minutes: 1, seconds: 1));
      await env.call('POST', '/v1/account/password/forgot', {'email': 'new@example.com'});
      final rc = await env.lastCode('new@example.com', MoMailKind.resetCode);
      final reset = await env.call('POST', '/v1/account/password/reset', {'email': 'new@example.com', 'code': rc, 'new_password': 'new pass 9'});
      expect(((reset.body as Map)['account'] as Map)['id'], id);
      final t = (reset.body as Map)['token'] as String;
      final exp = await env.call('GET', '/v1/account/export', null, token: t);
      expect(((exp.body as Map)['account'] as Map)['id'], id);

      expect((await env.call('POST', '/v1/account/delete', {'password': 'new pass 9'}, token: t)).status, 204);
      expect(env.store.db.select('SELECT COUNT(*) AS n FROM users WHERE uid = ?', [id]).first['n'], 0);
      expect(env.store.db.select('SELECT * FROM gone').map((r) => r.values.join()).join(), isNot(contains(id)));
      env.later(const Duration(minutes: 2));
      final again = await env.signUp('new@example.com');
      expect(await idOf(again), isNot(id), reason: '同一邮箱重新注册是新账号');
    });

    test('昵称、关联 Bangumi 用户编号；账号信息里有登录着的电脑', () async {
      final a = await env.signUp('neo@example.com');
      expect((await env.call('PATCH', '/v1/account', {'nickname': '管理员'}, token: a)).body, _errorCode('bad_nickname'));
      expect((await env.call('PATCH', '/v1/account', {'nickname': '新名字'}, token: a)).status, 204);
      expect((await env.call('PUT', '/v1/account/bangumi', {'user_id': 123, 'token': 'abc'}, token: a)).status, 400,
          reason: '只收编号，令牌不收');
      expect((await env.call('PUT', '/v1/account/bangumi', {'user_id': 123}, token: a)).status, 204);
      var me = (await env.call('GET', '/v1/account', null, token: a)).body as Map;
      expect(me['nickname'], '新名字');
      expect(me['bangumi_user_id'], 123);
      expect(me.keys, unorderedEquals(['id', 'nickname', 'email', 'created_on', 'bangumi_user_id', 'sessions']));
      final s = (me['sessions'] as List).single as Map;
      expect(s.keys, unorderedEquals(['id', 'platform', 'created_on', 'last_used_on', 'current']));
      expect(s['current'], isTrue);
      expect((await env.call('DELETE', '/v1/account/bangumi', null, token: a)).status, 204);
      me = (await env.call('GET', '/v1/account', null, token: a)).body as Map;
      expect(me['bangumi_user_id'], isNull);
    });

    test('同步：增量拉取、新的覆盖旧的、旧的回给客户端、未来时间按服务器算、乱填的不收', () async {
      final a = await env.signUp('neo@example.com');
      final b = await env.login('neo@example.com');
      final t0 = env.now.millisecondsSinceEpoch;
      var r = await env.call('POST', '/v1/account/changes', {
        'items': [
          {'subject_id': 400602, 'field': 'status', 'value': 3, 'changed_at': t0},
          {'subject_id': 400602, 'field': 'rating', 'value': 9, 'changed_at': t0},
          {'subject_id': 400602, 'field': 'ep:1001', 'value': 2, 'changed_at': t0},
          {'subject_id': 400602, 'field': 'progress', 'value': {'episode_id': 1002, 'position_sec': 754, 'duration_sec': 1420}, 'changed_at': t0},
        ]
      }, token: a);
      expect(r.status, 200);
      expect(r.body, {'epoch': env.store.epoch, 'version': 4, 'rejected': []});

      r = await env.call('GET', '/v1/account/changes?since=0', null, token: b);
      expect((r.body as Map)['version'], 4);
      expect((r.body as Map)['more'], isFalse);
      expect((r.body as Map)['items'], hasLength(4));

      // 另一台改得更早：不收，回服务器上的
      r = await env.call('POST', '/v1/account/changes', {
        'items': [
          {'subject_id': 400602, 'field': 'status', 'value': 2, 'changed_at': t0 - 1000},
          {'subject_id': 400602, 'field': 'rating', 'value': 8, 'changed_at': t0},
          {'subject_id': 400602, 'field': 'ep:1001', 'value': 2, 'changed_at': t0},
          {'subject_id': 400602, 'field': 'ep:1003', 'value': 2, 'changed_at': t0 + 1},
        ]
      }, token: b);
      expect(r.body, {
        'epoch': env.store.epoch,
        'version': 5,
        'rejected': [
          {'subject_id': 400602, 'field': 'status', 'value': 3, 'changed_at': t0},
          {'subject_id': 400602, 'field': 'rating', 'value': 9, 'changed_at': t0},
        ]
      });
      // 改得更晚的、清掉的（null）
      r = await env.call('POST', '/v1/account/changes', {
        'items': [
          {'subject_id': 400602, 'field': 'status', 'value': null, 'changed_at': t0 + 5000},
          {'subject_id': 1, 'field': 'status', 'value': 1, 'changed_at': t0 + 86400000 * 3},
        ]
      }, token: b);
      expect((r.body as Map)['version'], 7);
      r = await env.call('GET', '/v1/account/changes?since=5', null, token: a);
      final items = (r.body as Map)['items'] as List;
      expect(items[0], {'subject_id': 400602, 'field': 'status', 'value': null, 'changed_at': t0 + 5000});
      expect((items[1] as Map)['changed_at'], t0, reason: '比服务器晚一天以上的按服务器时间');

      // 分页
      r = await env.call('GET', '/v1/account/changes?since=0&limit=3', null, token: a);
      expect((r.body as Map)['more'], isTrue);
      expect((r.body as Map)['items'], hasLength(3));
      final v = (r.body as Map)['version'] as int;
      r = await env.call('GET', '/v1/account/changes?since=$v&limit=3', null, token: a);
      expect((r.body as Map)['more'], isFalse);
      expect((r.body as Map)['version'], 7);

      for (final bad in <Map<String, Object?>>[
        {'subject_id': 1, 'field': 'status', 'value': 7, 'changed_at': t0},
        {'subject_id': 0, 'field': 'status', 'value': 1, 'changed_at': t0},
        {'subject_id': 1, 'field': 'download', 'value': 1, 'changed_at': t0},
        {'subject_id': 1, 'field': 'status', 'value': 1, 'changed_at': t0, 'file': 'x.mkv'},
        {'subject_id': 1, 'field': 'status', 'changed_at': t0},
        {'subject_id': 1, 'field': 'status', 'value': 1, 'changed_at': 'now'},
        {'subject_id': 1, 'field': 'progress', 'value': {'episode_id': 1, 'position_sec': 1, 'path': 'D:/x'}, 'changed_at': t0},
      ]) {
        r = await env.call('POST', '/v1/account/changes', {'items': [bad]}, token: a);
        expect(r.status, 400, reason: '$bad');
      }
      r = await env.call('POST', '/v1/account/changes', {
        'items': [for (var i = 0; i < 501; i++) {'subject_id': i + 1, 'field': 'status', 'value': 1, 'changed_at': t0}]
      }, token: a);
      expect(r.status, 400);
      r = await env.call('POST', '/v1/account/changes', null, token: a, raw: '{"items":[${List.filled(9000, '"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"').join(',')}]}');
      expect(r.status, 413);
      expect((await env.call('GET', '/v1/account/changes?since=-1', null, token: a)).status, 400);
      expect(env.store.user(1)!['version'], 7, reason: '不合格的一条都没写');
    });

    test('导出：账号信息和全部记录；每小时 5 次', () async {
      final a = await env.signUp('neo@example.com');
      await env.call('POST', '/v1/account/changes', {
        'items': [
          {'subject_id': 7, 'field': 'status', 'value': 2, 'changed_at': 1},
        ]
      }, token: a);
      var r = await env.call('GET', '/v1/account/export', null, token: a);
      expect(r.status, 200);
      expect(r.headers['content-disposition'], contains('attachment'));
      final b = r.body as Map;
      expect((b['account'] as Map)['email'], 'neo@example.com');
      expect(b['records'], [
        {'subject_id': 7, 'field': 'status', 'value': 2, 'changed_at': 1}
      ]);
      for (var i = 0; i < 4; i++) {
        r = await env.call('GET', '/v1/account/export', null, token: a);
      }
      expect(r.status, 200);
      expect((await env.call('GET', '/v1/account/export', null, token: a)).status, 429);
    });

    test('注销：当场删光，同一邮箱能重新注册', () async {
      final a = await env.signUp('neo@example.com');
      final keep = await env.signUp('other@example.com');
      await env.call('POST', '/v1/account/changes', {
        'items': [
          {'subject_id': 7, 'field': 'status', 'value': 2, 'changed_at': 1},
        ]
      }, token: a);
      env.later(const Duration(minutes: 1, seconds: 1));
      await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'});
      expect(env.count('codes'), 1);
      expect((await env.call('POST', '/v1/account/delete', {'password': 'pass word 8'}, token: a)).status, 204);
      expect(env.store.db.select('SELECT COUNT(*) AS n FROM records').first['n'], 0);
      expect(env.store.db.select('SELECT COUNT(*) AS n FROM sessions').first['n'], 1);
      expect(env.store.db.select('SELECT COUNT(*) AS n FROM codes').first['n'], 0);
      expect(env.store.db.select('SELECT COUNT(*) AS n FROM mail_log WHERE email_look = ?', [env.service.keys.look('neo@example.com')]).first['n'], 0);
      expect(env.count('users'), 1);
      expect((await env.call('GET', '/v1/account', null, token: keep)).status, 200);
      expect((await env.call('POST', '/v1/account/login', {'email': 'neo@example.com', 'password': 'pass word 8'})).status, 403);
      env.later(const Duration(minutes: 2));
      await env.signUp('neo@example.com');
    });

    test('发信限频：同一邮箱 1 分钟 1 封、1 小时 5 封，同一 IP 每天 10 封，全站每天 200 封；超了回答一样', () async {
      final r1 = await env.call('POST', '/v1/account/password/forgot', {'email': 'nobody@example.com'});
      await env.signUp('neo@example.com');
      final base = env.mailer.sent.length;
      var n = 0;
      Future<void> ask() => env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '192.0.2.${5 + n++ ~/ 3}');
      env.later(const Duration(minutes: 1, seconds: 1));
      await ask();
      final r2 = await env.call('POST', '/v1/account/password/forgot', {'email': 'neo@example.com'}, ip: '192.0.2.5');
      expect(r2.body, r1.body);
      expect(r2.status, 202);
      await env.service.mail.idle();
      expect(env.mailer.sent.length - base, 1, reason: '1 分钟内第二封不发');
      for (var i = 0; i < 6; i++) {
        env.later(const Duration(minutes: 1, seconds: 1));
        await ask();
      }
      await env.service.mail.idle();
      expect(env.mailer.sent.length - base, 5, reason: '一小时 5 封，注册那封另算');

      // 同一 IP 每天 10 封
      final before = env.mailer.sent.length;
      for (var i = 0; i < 12; i++) {
        if (i % 9 == 0) env.later(const Duration(minutes: 1, seconds: 1));
        await env.call('POST', '/v1/account/register', {'email': 'p$i@example.com', 'password': 'pass word 8', 'nickname': '小明'}, ip: '192.0.2.77');
      }
      await env.service.mail.idle();
      expect(env.mailer.sent.length - before, 10);
    });

    test('全站每天 200 封', () async {
      final e = _Env(catalogDb, normalizer, limits: const MoAccountLimits(mailPerDay: 3, attemptsPerIpPerMinute: 100));
      for (var i = 0; i < 5; i++) {
        await e.call('POST', '/v1/account/register', {'email': 's$i@example.com', 'password': 'pass word 8', 'nickname': '小明'}, ip: '192.0.2.${i + 1}');
      }
      await e.service.mail.idle();
      expect(e.mailer.sent, hasLength(3));
      e.dispose();
    });

    test('发信服务停了：注册照样回 202，已有账号照样登录', () async {
      await env.signUp('neo@example.com');
      env.mailer.fail = true;
      expect((await env.call('POST', '/v1/account/register', {'email': 'x@example.com', 'password': 'pass word 8', 'nickname': '小明'})).status, 202);
      await env.login('neo@example.com');
      await env.service.mail.idle();
      expect(env.mailLog.where((l) => l.contains('发信失败')), hasLength(3));
      expect(env.mailLog.join(), isNot(contains('example.com')));
    });

    test('两年没用的登录清掉；用过的不清；账号本身不删', () async {
      final a = await env.signUp('neo@example.com');
      final b = await env.login('neo@example.com');
      env.later(const Duration(days: 400));
      await env.call('GET', '/v1/account', null, token: a);
      env.later(const Duration(days: 340));
      env.service.sweep();
      expect((await env.call('GET', '/v1/account', null, token: b)).status, 401);
      expect((await env.call('GET', '/v1/account', null, token: a)).status, 200);
      env.later(const Duration(days: 800));
      env.service.sweep();
      expect((await env.call('GET', '/v1/account', null, token: a)).status, 401);
      expect(env.count('users'), 1);
      await env.login('neo@example.com');
    });

    test('访问日志只有路径模板；番剧资料的接口不读登录信息', () async {
      final a = await env.signUp('neo@example.com');
      env.later(const Duration(days: 3));
      final withToken = await env.call('GET', '/v1/calendar', null, token: a);
      final without = await env.call('GET', '/v1/calendar', null);
      expect(withToken.status, 200);
      expect(withToken.body, without.body);
      expect(env.store.db.select('SELECT last_used_on FROM sessions').first['last_used_on'], isNot(env.today),
          reason: '番剧资料的请求不碰账号');
      await env.call('GET', '/v1/account/changes?since=0', null, token: a);
      expect(env.store.db.select('SELECT last_used_on FROM sessions').first['last_used_on'], env.today);
      for (final l in env.logs) {
        expect(l, isNot(contains('example.com')));
        expect(l, isNot(contains(a)));
        expect(l, isNot(contains('since')));
      }
      expect(env.logs.where((l) => l.contains(' /v1/account/changes ')), isNotEmpty);
      expect(env.logs.where((l) => l.contains(' /v1/account/register/confirm ')), isNotEmpty);
    });
  });

  group('账号库的标记', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('moduo_account_epoch'));
    tearDown(() async => dir.delete(recursive: true));

    Map<String, Object?> status(int subject, int value, int at) =>
        {'subject_id': subject, 'field': 'status', 'value': value, 'changed_at': at};

    test('拉取和上传都带；重启不变；换了以后两边都是新的，版本号和记录不动', () async {
      var env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      final a = await env.signUp('neo@example.com');
      final push = await env.call('POST', '/v1/account/changes', {'items': [status(1, 3, 1000)]}, token: a);
      final pull = await env.call('GET', '/v1/account/changes?since=0', null, token: a);
      final first = (pull.body as Map)['epoch'];
      expect(first, matches(RegExp(r'^[A-Za-z0-9_-]{22}$')));
      expect((push.body as Map)['epoch'], first);
      env.dispose();

      env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      expect(((await env.call('GET', '/v1/account/changes?since=0', null, token: a)).body as Map)['epoch'], first);

      // 服务开着时由另一个连接换：下一次请求就是新的。
      final other = MoAccountStore.open(dir);
      final renewed = other.renewEpoch();
      other.dispose();
      expect(renewed, isNot(first));
      final after = (await env.call('GET', '/v1/account/changes?since=0', null, token: a)).body as Map;
      expect(after, {...pull.body as Map, 'epoch': renewed});
      final pushed = (await env.call('POST', '/v1/account/changes', {'items': [status(2, 3, 1000)]}, token: a)).body as Map;
      expect(pushed, {'epoch': renewed, 'version': 2, 'rejected': <Object?>[]});
      env.dispose();
    });

    test('从备份恢复：版本号又涨过去了，光看版本号漏掉；标记不同，整个比一遍能补回来', () async {
      var env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      final a = await env.signUp('neo@example.com');
      final b = await env.login('neo@example.com');
      await env.call('POST', '/v1/account/changes', {'items': [status(1, 3, 1000)]}, token: a);
      final backup = File('${dir.path}/backup.db');
      env.store.db.execute('VACUUM INTO ?', [backup.path]);
      // 备份以后 a 又发了一条，存下版本号 2。
      final sent = (await env.call('POST', '/v1/account/changes', {'items': [status(2, 3, 2000)]}, token: a)).body as Map;
      expect(sent['version'], 2);
      env.dispose();

      for (final f in ['accounts.db', 'accounts.db-wal', 'accounts.db-shm']) {
        final old = File('${dir.path}/$f');
        if (old.existsSync()) old.deleteSync();
      }
      backup.renameSync('${dir.path}/accounts.db');
      final store = MoAccountStore.open(dir);
      expect(store.epoch, sent['epoch'], reason: '标记跟着备份回来，不换就看不出来');
      store.renewEpoch();
      env = _Env(catalogDb, normalizer, store: store);
      // b 先发了两条，版本号涨到 3，超过 a 存的 2。
      await env.call('POST', '/v1/account/changes', {'items': [status(3, 3, 3000), status(4, 3, 3000)]}, token: b);
      final pull = (await env.call('GET', '/v1/account/changes?since=2', null, token: a)).body as Map;
      expect(pull['version'], 3);
      expect((pull['items'] as List).map((i) => (i as Map)['subject_id']), [4], reason: '光按版本号拉，3 漏了，2 也不知道丢了');
      expect(pull['epoch'], isNot(sent['epoch']));
      // 整个比一遍：拉全部，把服务器上没有的传上去。
      final all = (await env.call('GET', '/v1/account/changes?since=0', null, token: a)).body as Map;
      expect((all['items'] as List).map((i) => (i as Map)['subject_id']), [1, 3, 4]);
      await env.call('POST', '/v1/account/changes', {'items': [status(2, 3, 2000)]}, token: a);
      expect(env.count('records'), 4);
      env.dispose();
    });

    test('以前建的库没有标记：打开时补上，再开不变', () {
      final db = sqlite3.open('${dir.path}/accounts.db')
        ..execute('CREATE TABLE gone(token_hash BLOB PRIMARY KEY, until INTEGER NOT NULL)')
        ..execute("INSERT INTO gone VALUES(x'01', 5)");
      db.dispose();
      var store = MoAccountStore.open(dir);
      final epoch = store.epoch;
      expect(epoch, hasLength(22));
      expect(store.one('SELECT until FROM gone')!['until'], 5);
      store.dispose();
      store = MoAccountStore.open(dir);
      expect(store.epoch, epoch);
      store.dispose();
      final other = MoAccountStore.memory();
      expect(other.epoch, isNot(epoch));
      other.dispose();
    });

    test('openapi 里写的字段和实际回的一样', () async {
      final env = _Env(catalogDb, normalizer);
      final a = await env.signUp('neo@example.com');
      final op = ((loadYaml(File('api/openapi.yaml').readAsStringSync()) as Map)['paths'] as Map)['/v1/account/changes'] as Map;
      for (final (method, body) in [('POST', {'items': [status(1, 3, 1000)]}), ('GET', null)]) {
        final r = await env.call(method, '/v1/account/changes', body, token: a);
        final schema = (((((op[method.toLowerCase()] as Map)['responses'] as Map)['200'] as Map)['content'] as Map)['application/json'] as Map)['schema'] as Map;
        expect((r.body as Map).keys.toSet(), (schema['properties'] as Map).keys.toSet());
        expect((r.body as Map).keys.toSet(), (schema['required'] as List).toSet());
      }
      env.dispose();
    });
  });

  group('注销名单', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('moduo_account_deleted'));
    tearDown(() async => dir.delete(recursive: true));

    File list() => File('${dir.path}/${MoDeletedList.fileName}');
    Future<ProcessResult> command(String d, [String flag = '--after-restore']) => Process.run(
        Platform.resolvedExecutable, ['run', 'bin/server.dart', '--accounts', d, flag],
        stdoutEncoding: utf8, stderrEncoding: utf8);
    void restore(File backup) {
      for (final f in ['accounts.db', 'accounts.db-wal', 'accounts.db-shm']) {
        final old = File('${dir.path}/$f');
        if (old.existsSync()) old.deleteSync();
      }
      backup.copySync('${dir.path}/accounts.db');
    }

    test('恢复旧备份再跑命令：注销过的登不上、记录没了，别的账号和重新注册的不受影响', () async {
      var env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      final gone = await env.signUp('gone@example.com');
      env.later(const Duration(minutes: 2));
      final keep = await env.signUp('keep@example.com');
      final item = {'subject_id': 1, 'field': 'status', 'value': 3, 'changed_at': 1000};
      await env.call('POST', '/v1/account/changes', {'items': [item]}, token: gone);
      await env.call('POST', '/v1/account/changes', {'items': [item]}, token: keep);
      final uid = ((await env.call('GET', '/v1/account', null, token: gone)).body as Map)['id'] as String;
      final backup = File('${dir.path}/backup.db');
      env.store.db.execute('VACUUM INTO ?', [backup.path]);

      env.later(const Duration(minutes: 2));
      expect((await env.call('POST', '/v1/account/delete', {'password': 'pass word 8'}, token: gone)).status, 204);
      expect(list().readAsStringSync(), '$uid\t${env.now.millisecondsSinceEpoch ~/ 1000}\n');
      final now = env.now;
      env.dispose();

      restore(backup);
      // 不跑命令：账号真的回来了。
      env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir))..now = now;
      expect((await env.call('GET', '/v1/account', null, token: gone)).status, 200);
      final before = env.store.epoch;
      env.dispose();

      restore(backup);
      final r = await command(dir.path);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(r.stdout, contains('照注销名单删了 1 个账号'));
      env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir))..now = now;
      expect(env.store.epoch, isNot(before));
      expect(r.stdout, contains('$before → ${env.store.epoch}'));
      final old = await env.call('GET', '/v1/account', null, token: gone);
      expect(old.status, 410);
      expect((await env.call('POST', '/v1/account/login', {'email': 'gone@example.com', 'password': 'pass word 8', 'platform': 'windows'})).status, 403);
      expect((await env.call('GET', '/v1/account', null, token: keep)).status, 200);
      final kept = (await env.call('GET', '/v1/account/changes?since=0', null, token: keep)).body as Map;
      expect(kept['items'], [item]);
      expect((env.count('users'), env.count('records'), env.count('sessions')), (1, 1, 1));

      // 同一邮箱重新注册是新编号；再跑一遍命令不会删它。
      env.later(const Duration(minutes: 2));
      final again = await env.signUp('gone@example.com');
      env.dispose();
      final twice = await command(dir.path, '--new-epoch');
      expect(twice.stdout, contains('照注销名单删了 0 个账号'), reason: '旧名字也做同样的事');
      env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      expect((await env.call('GET', '/v1/account', null, token: again)).status, 200);
      env.dispose();
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('命令：没有库、没有名单、名单读不懂都报错，库不动、不新建', () async {
      final missing = '${dir.path}/none';
      expect((await command(missing)).exitCode, 64);
      expect(Directory(missing).existsSync(), isFalse);

      final store = MoAccountStore.open(dir);
      final epoch = store.epoch;
      store.dispose();
      list().deleteSync();
      final r = await command(dir.path);
      expect(r.exitCode, 66);
      expect(r.stderr, contains('没有注销名单'));
      expect(list().existsSync(), isFalse);
      list().writeAsStringSync('不是编号\n');
      expect((await command(dir.path)).exitCode, isNot(0));
      final after = sqlite3.open('${dir.path}/accounts.db');
      expect(after.select("SELECT value FROM meta WHERE key = 'epoch'").first['value'], epoch);
      after.dispose();
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('名单里只有编号和时间；31 天后删掉，没到期的留着', () async {
      final env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      Future<void> close(String email) async {
        final t = await env.signUp(email);
        env.later(const Duration(minutes: 2));
        expect((await env.call('POST', '/v1/account/delete', {'password': 'pass word 8'}, token: t)).status, 204);
      }

      await close('first@example.com');
      env.later(const Duration(days: 1));
      await close('second@example.com');
      expect(list().readAsLinesSync(), everyElement(matches(RegExp(r'^[A-Za-z0-9_-]{22}\t\d{10}$'))));
      expect(list().readAsLinesSync(), hasLength(2));
      final second = list().readAsLinesSync().last;
      env.later(const Duration(days: 29, hours: 23));
      env.service.sweep();
      expect(list().readAsLinesSync(), hasLength(2), reason: '第一个注销 30 天多，还没满 31 天');
      env.later(const Duration(hours: 2));
      env.service.sweep();
      expect(list().readAsLinesSync(), [second]);
      env.dispose();
    });

    test('名单写不进去就不注销；没删成就不留在名单里', () async {
      final env = _Env(catalogDb, normalizer, store: MoAccountStore.open(dir));
      final t = await env.signUp('neo@example.com');
      final user = env.store.db.select('SELECT * FROM users').first;
      env.store.db.execute("CREATE TRIGGER stop BEFORE DELETE ON users BEGIN SELECT RAISE(ABORT, 'x'); END");
      expect(() => env.store.closeAccount(user, now: 1, until: 2), throwsA(anything));
      expect(env.store.deleted.read(), isEmpty);
      env.store.db.execute('DROP TRIGGER stop');
      final blocked = Directory('${list().path}.new')..createSync();
      expect(() => env.store.closeAccount(user, now: 1, until: 2), throwsA(anything));
      blocked.deleteSync();
      expect((await env.call('GET', '/v1/account', null, token: t)).status, 200);
      expect(env.store.deleted.read(), isEmpty);
      env.dispose();
    });
  });

  test('隐私检查：跑完一整套，库文件里搜不到邮箱、密码、IP、凭证、验证码', () async {
    final dir = await Directory.systemTemp.createTemp('moduo_account_privacy');
    final store = MoAccountStore.open(dir);
    final env = _Env(catalogDb, normalizer, store: store);
    const ip = '198.51.100.233';
    final a = await env.signUp('Privacy.Check@Example.org', ip: ip, password: 'Secret Pass 77');
    final b = await env.login('privacy.check@example.org', password: 'Secret Pass 77', ip: ip);
    await env.call('PUT', '/v1/account/bangumi', {'user_id': 98765}, token: a);
    await env.call('POST', '/v1/account/changes', {
      'items': [
        {'subject_id': 400602, 'field': 'progress', 'value': {'episode_id': 5, 'position_sec': 100}, 'changed_at': 1},
      ]
    }, token: a);
    env.later(const Duration(minutes: 1, seconds: 1));
    await env.call('POST', '/v1/account/password/forgot', {'email': 'privacy.check@example.org'}, ip: ip);
    final code = await env.lastCode('privacy.check@example.org', MoMailKind.resetCode);
    env.later(const Duration(minutes: 2));
    await env.call('POST', '/v1/account/email', {'password': 'Secret Pass 77', 'new_email': 'Second.Mail@Example.net'}, token: b, ip: ip);
    final emailCode = await env.lastCode('second.mail@example.net', MoMailKind.emailCode);
    env.dispose();
    final bytes = <int>[];
    for (final f in dir.listSync().whereType<File>()) {
      bytes.addAll(f.readAsBytesSync());
    }
    final text = latin1.decode(bytes);
    for (final s in [
      'privacy.check', 'Privacy.Check', 'example.org', 'second.mail', 'example.net', 'Secret Pass 77', ip, '198.51.100', a, b, code,
      emailCode,
    ]) {
      expect(text.contains(s), isFalse, reason: '库里出现了 $s');
    }
    final db = sqlite3.open('${dir.path}/accounts.db', mode: OpenMode.readOnly);
    final cols = {
      for (final t in db.select("SELECT name FROM sqlite_master WHERE type = 'table'").map((r) => r['name'] as String))
        t: db.select('PRAGMA table_info($t)').map((r) => r['name'] as String).toList()
    };
    db.dispose();
    expect(cols, {
      'meta': ['key', 'value'],
      'users': ['id', 'uid', 'email_enc', 'email_look', 'pass_hash', 'nickname', 'bangumi_uid', 'version', 'created_on'],
      'sessions': ['id', 'user_id', 'token_hash', 'platform', 'created_on', 'last_used_on'],
      'records': ['user_id', 'subject_id', 'field', 'value', 'changed_at', 'version'],
      'codes': ['id', 'purpose', 'email_look', 'user_id', 'code_hash', 'payload_enc', 'ticket_hash', 'expires_at', 'tries'],
      'gone': ['token_hash', 'until'],
      'mail_log': ['email_look', 'kind', 'real', 'at'],
    });
    await dir.delete(recursive: true);
  });
}

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// 和 [code] 不一样的另一个 6 位数。
String _other(String code) => ((int.parse(code) + 1) % 1000000).toString().padLeft(6, '0');

Matcher _errorCode(String code) => predicate((Object? b) => b is Map && (b['error'] as Map?)?['code'] == code, 'error.code == $code');

class _CountingHasher extends MoPasswordHasher {
  _CountingHasher() : super(params: const MoArgonParams(memory: 64, iterations: 1), inIsolate: false);
  int calls = 0;
  @override
  Future<String> hash(String password) {
    calls++;
    return super.hash(password);
  }

  @override
  Future<bool> verify(String password, String? stored) {
    calls++;
    return super.verify(password, stored);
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
