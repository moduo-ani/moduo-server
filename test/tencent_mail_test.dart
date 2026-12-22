import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:moduo_server/account/mailer.dart';
import 'package:moduo_server/account/tencent_mail.dart';
import 'package:test/test.dart';

/// 腾讯云邮件推送：签名、请求体、出错和钥匙文件。用本机假的接口，不真发信。
void main() {
  final templates = {for (final k in MoMailKind.values) k: 100 + k.index};
  final clock = DateTime.utc(2026, 12, 21, 8, 30);

  group('签名', () {
    // 腾讯云文档「签名方法 v3」的例子。文档不给 SecretKey 原文，只给了由它算出来的当天钥匙，从那一步往后逐个对。
    const payload = r'{"Limit": 1, "Filters": [{"Values": ["\u672a\u547d\u540d"], "Name": "instance-name"}]}';
    const dateKey = 'da98fb70dcf6b112dc21038d1eeeb3a95c74b4dcb12c1131f864f6066bd02be0';

    test('和官方文档的例子一致', () {
      final toSign = moTc3StringToSign(
        service: 'cvm',
        host: 'cvm.tencentcloudapi.com',
        action: 'DescribeInstances',
        contentType: 'application/json; charset=utf-8',
        payload: payload,
        timestamp: 1551113065,
      );
      expect(
        toSign,
        'TC3-HMAC-SHA256\n1551113065\n2019-02-25/cvm/tc3_request\n'
        '7019a55be8395899b900fb5564e4200d984910f34794a27cb3fb7d10ff6a1e84',
      );
      final key = [for (var i = 0; i < dateKey.length; i += 2) int.parse(dateKey.substring(i, i + 2), radix: 16)];
      expect(
        moTc3Signature(dateKey: key, service: 'cvm', stringToSign: toSign),
        '10b1a37a7301a02ca19a647ad722d5e43b4b3cff309d421d85b46093f6ab6c4f',
      );
    });

    // 期望值用 Python 标准库另算的。
    test('从 SecretKey 算起、请求体里有中文', () {
      expect(
        moTc3Authorization(
          secretId: 'AKIDtest',
          secretKey: 'test-key',
          service: 'ses',
          host: 'ses.tencentcloudapi.com',
          action: 'SendEmail',
          contentType: 'application/json; charset=utf-8',
          payload: '{"Subject":"摩多"}',
          timestamp: 1766305800,
        ),
        'TC3-HMAC-SHA256 Credential=AKIDtest/2025-12-21/ses/tc3_request, '
        'SignedHeaders=content-type;host;x-tc-action, Signature=7f74ac2ce718ed36a8f218fc85e6b6909b71b3d262df471ee5a1aa157e2d8aee',
      );
    });
  });

  group('假的发信接口', () {
    late HttpServer server;
    late List<({HttpHeaders headers, String host, String body, String method, String path})> seen;
    late FutureOr<void> Function(HttpRequest req, String body) reply;
    late Directory tmp;

    setUp(() async {
      seen = [];
      reply = (req, body) {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'Response': {'MessageId': 'qcloudses-1', 'RequestId': 'r1'}
          }));
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decodeStream(req);
        seen.add((
          headers: req.headers,
          host: req.headers.value(HttpHeaders.hostHeader)!,
          body: body,
          method: req.method,
          path: req.uri.path,
        ));
        await reply(req, body);
        await req.response.close();
      });
      tmp = await Directory.systemTemp.createTemp('moduo_mail');
    });

    tearDown(() async {
      await server.close(force: true);
      await tmp.delete(recursive: true);
    });

    MoTencentMailer mailer({Duration timeout = const Duration(seconds: 5)}) => MoTencentMailer(
          MoTencentMailSettings(
            keyFile: '${tmp.path}/key.txt',
            from: '摩多 <noreply@mail.example.test>',
            templates: templates,
            endpoint: Uri.parse('http://127.0.0.1:${server.port}/'),
          ),
          const MoTencentMailKey('AKIDtest', 'test-key'),
          clock: () => clock,
          timeout: timeout,
        );

    test('验证码信：头、签名、请求体都对', () async {
      final m = mailer();
      await m.send(const MoMail('a@example.test', MoMailKind.registerCode, code: '123456'));
      m.close();
      expect(seen, hasLength(1));
      final r = seen.single;
      expect(r.method, 'POST');
      expect(r.path, '/');
      expect(r.headers.value('X-TC-Action'), 'SendEmail');
      expect(r.headers.value('X-TC-Version'), '2020-10-02');
      expect(r.headers.value('X-TC-Region'), 'ap-hongkong');
      final ts = clock.millisecondsSinceEpoch ~/ 1000;
      expect(r.headers.value('X-TC-Timestamp'), '$ts');
      expect(r.headers.value(HttpHeaders.contentTypeHeader), 'application/json; charset=utf-8');
      // 拿收到的原样请求体和 Host 重算一遍签名：发出去的就是签过的。
      expect(
        r.headers.value(HttpHeaders.authorizationHeader),
        moTc3Authorization(
          secretId: 'AKIDtest',
          secretKey: 'test-key',
          service: 'ses',
          host: r.host,
          action: 'SendEmail',
          contentType: 'application/json; charset=utf-8',
          payload: r.body,
          timestamp: ts,
        ),
      );
      final j = jsonDecode(r.body) as Map;
      expect(j['FromEmailAddress'], '摩多 <noreply@mail.example.test>');
      expect(j['Destination'], ['a@example.test']);
      expect(j['Subject'], '摩多注册验证码');
      expect(j['TriggerType'], 1);
      expect(j['Template'], {'TemplateID': 100, 'TemplateData': '{"code":"123456"}'});
      expect(j.containsKey('Simple'), isFalse);
    });

    test('六种信各用各的模板；没有验证码的信模板变量是空的', () async {
      final m = mailer();
      for (final k in MoMailKind.values) {
        await m.send(MoMail('a@example.test', k, code: k.name.endsWith('Code') ? '654321' : null));
      }
      m.close();
      expect(seen.map((r) => (jsonDecode(r.body) as Map)['Template']['TemplateID']), [100, 101, 102, 103, 104, 105]);
      final data = seen.map((r) => (jsonDecode(r.body) as Map)['Template']['TemplateData']).toList();
      expect(data, ['{"code":"654321"}', '{}', '{"code":"654321"}', '{"code":"654321"}', '{}', '{}']);
      expect(seen.map((r) => (jsonDecode(r.body) as Map)['Subject']).toSet(), hasLength(6));
    });

    test('接口回错：抛错码；排队发试 3 次，日志里没有邮箱', () async {
      reply = (req, body) => req.response.write(jsonEncode({
            'Response': {
              'Error': {'Code': 'FailedOperation.FrequencyLimit', 'Message': 'x'},
              'RequestId': 'r2'
            }
          }));
      final m = mailer();
      await expectLater(
        m.send(const MoMail('a@example.test', MoMailKind.resetCode, code: '111111')),
        throwsA(isA<MoMailSendError>().having((e) => e.code, 'code', 'FailedOperation.FrequencyLimit')),
      );
      final lines = <String>[];
      final q = MoMailQueue(m, log: lines.add, retry: Duration.zero);
      q.add(const MoMail('b@example.test', MoMailKind.resetCode, code: '222222'));
      await q.idle();
      m.close();
      expect(seen, hasLength(4));
      expect(lines, hasLength(3));
      expect(lines, everyElement(contains('FailedOperation.FrequencyLimit')));
      expect(lines.join(), isNot(contains('@')));
    });

    test('HTTP 不是 200、回的不是 JSON、没有 MessageId 都算失败', () async {
      final m = mailer();
      reply = (req, body) => req.response.statusCode = 500;
      await expectLater(m.send(const MoMail('a@example.test', MoMailKind.emailChanged)), throwsA(isA<MoMailSendError>()));
      reply = (req, body) => req.response.write('<html>');
      await expectLater(m.send(const MoMail('a@example.test', MoMailKind.emailChanged)), throwsA(isA<MoMailSendError>()));
      reply = (req, body) => req.response.write('{"Response":{"RequestId":"r3"}}');
      await expectLater(m.send(const MoMail('a@example.test', MoMailKind.emailChanged)), throwsA(isA<MoMailSendError>()));
      m.close();
    });

    test('接口不回：到时间算失败', () async {
      reply = (req, body) => Future<void>.delayed(const Duration(seconds: 2));
      final m = mailer(timeout: const Duration(milliseconds: 300));
      await expectLater(m.send(const MoMail('a@example.test', MoMailKind.emailTaken)), throwsA(isA<TimeoutException>()));
      m.close();
    });

    test('挑发信方式：没设置走本机目录；有设置就走腾讯云，钥匙文件不在时不退回本机目录', () {
      final fallback = MoMemoryMailer();
      final lines = <String>[];
      expect(moPickMailer(settings: null, fallback: fallback, log: lines.add), same(fallback));
      final settings = MoTencentMailSettings(keyFile: '${tmp.path}/key.txt', from: 'a@example.test', templates: templates);
      expect(() => moPickMailer(settings: settings, fallback: fallback, log: lines.add), throwsA(isA<MoMailKeyError>()));
      expect(() => moPickMailer(settings: null, fallback: null), throwsA(isA<MoMailKeyError>()));
      expect(lines, isEmpty);
      final key = File('${tmp.path}/key.txt')..writeAsStringSync('SecretId=AKIDtest\nSecretKey=test-key\n');
      if (!Platform.isWindows) Process.runSync('chmod', ['640', key.path]);
      final m = moPickMailer(settings: settings, fallback: fallback, log: lines.add);
      expect(m, isA<MoTencentMailer>());
      expect((m as MoTencentMailer).key.secretId, 'AKIDtest');
      m.close();
      expect(lines.join(), isNot(contains('test-key')));
    });
  });

  group('钥匙文件和设置', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('moduo_mailkey'));
    tearDown(() async => tmp.delete(recursive: true));

    File keyFile(String text) {
      final f = File('${tmp.path}/key.txt')..writeAsStringSync(text);
      if (!Platform.isWindows) Process.runSync('chmod', ['640', f.path]);
      return f;
    }

    test('认两行，空行和 # 行不管，前后空格去掉', () {
      final k = MoTencentMailKey.load(keyFile('# 发信钥匙\n\n SecretId = AKIDabc \r\nSecretKey=xyz=\n'));
      expect(k.secretId, 'AKIDabc');
      expect(k.secretKey, 'xyz=');
    });

    test('缺一行、有不认识的行：不认', () {
      expect(() => MoTencentMailKey.load(keyFile('SecretId=AKIDabc\n')), throwsA(isA<MoMailKeyError>()));
      expect(() => MoTencentMailKey.load(keyFile('SecretId=AKIDabc\nSecretKey=\n')), throwsA(isA<MoMailKeyError>()));
      expect(() => MoTencentMailKey.load(keyFile('AKIDabc\nxyz\n')), throwsA(isA<MoMailKeyError>()));
    });

    test('权限位：别的用户能读、能写都不行', () {
      expect(moKeyModeOk(0x81A0), isTrue); // 100640
      expect(moKeyModeOk(0x8180), isTrue); // 100600
      expect(moKeyModeOk(0x81A4), isFalse); // 100644
      expect(moKeyModeOk(0x81A2), isFalse); // 100642
    });

    test('别的用户也能读：不认（Windows 上不查）', () {
      final f = keyFile('SecretId=AKIDabc\nSecretKey=xyz\n');
      Process.runSync('chmod', ['644', f.path]);
      final err = throwsA(isA<MoMailKeyError>().having((e) => e.message, 'message', isNot(contains('xyz'))));
      expect(() => MoTencentMailKey.load(f), err);
    }, skip: Platform.isWindows ? 'Windows 没有这种权限位' : null);

    test('设置：六种模板都要有，标题有默认、可以改', () {
      final j = {
        'key_file': '/etc/moduo/mail-key.txt',
        'from': '摩多 <noreply@mail.example.test>',
        'templates': {for (final k in MoMailKind.values) k.name: 10 + k.index},
        'subjects': {'resetCode': '重设密码'},
      };
      final s = MoTencentMailSettings.fromJson(j);
      expect(s.region, 'ap-hongkong');
      expect(s.endpoint.toString(), 'https://ses.tencentcloudapi.com/');
      expect(s.templates[MoMailKind.emailChanged], 15);
      expect(s.subjects[MoMailKind.resetCode], '重设密码');
      expect(s.subjects[MoMailKind.registerCode], '摩多注册验证码');
      final missing = {...j, 'templates': {'registerCode': 1}};
      expect(() => MoTencentMailSettings.fromJson(missing), throwsFormatException);
      expect(() => MoTencentMailSettings.fromJson({...j}..remove('from')), throwsFormatException);
    });
  });
}
