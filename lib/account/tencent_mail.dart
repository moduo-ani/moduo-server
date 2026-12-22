/// 用腾讯云邮件推送（SES）发信。
///
/// 钥匙放在服务器上一个单独的文件里（SecretId 和 SecretKey 两行），不进仓库，不进日志。
/// 每种信对应控制台里审核过的一个模板，验证码通过模板变量 {{code}} 填进去。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'key_file.dart';
import 'mailer.dart';

export 'key_file.dart' show moKeyModeOk;

/// 钥匙文件不对：缺行、别人也能读。服务直接不启动。
class MoMailKeyError implements Exception {
  const MoMailKeyError(this.message);
  final String message;
  @override
  String toString() => 'MoMailKeyError: $message';
}

class MoTencentMailKey {
  const MoTencentMailKey(this.secretId, this.secretKey);
  final String secretId;
  final String secretKey;

  /// 读钥匙文件：
  /// ```
  /// SecretId=...
  /// SecretKey=...
  /// ```
  /// 空行和 # 开头的行不管。不是 Windows 时，文件要是别的用户也能读就不认。
  static MoTencentMailKey load(File file) {
    final problem = moKeyFileProblem(file);
    if (problem != null) throw MoMailKeyError(problem);
    final values = <String, String>{};
    for (final raw in file.readAsLinesSync()) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final eq = line.indexOf('=');
      if (eq <= 0) throw MoMailKeyError('${file.path} 里有一行不是「名字=值」');
      values[line.substring(0, eq).trim()] = line.substring(eq + 1).trim();
    }
    final id = values['SecretId'] ?? '';
    final key = values['SecretKey'] ?? '';
    if (id.isEmpty || key.isEmpty) throw MoMailKeyError('${file.path} 要有 SecretId 和 SecretKey 两行');
    return MoTencentMailKey(id, key);
  }
}

/// 发信设置（不含钥匙，可以公开）：
/// ```json
/// {
///   "key_file": "/etc/moduo/mail-key.txt",
///   "region": "ap-hongkong",
///   "from": "摩多 <noreply@mail.example.com>",
///   "templates": {"registerCode": 1, "alreadyRegistered": 2, "resetCode": 3,
///                 "emailCode": 4, "emailTaken": 5, "emailChanged": 6},
///   "subjects": {"registerCode": "摩多验证码"}
/// }
/// ```
/// templates 六种信都要有；subjects 可以不写，用下面的默认标题。
class MoTencentMailSettings {
  MoTencentMailSettings({
    required this.keyFile,
    required this.from,
    required this.templates,
    this.region = 'ap-hongkong',
    this.replyTo,
    Map<MoMailKind, String>? subjects,
    Uri? endpoint,
  })  : subjects = {...moDefaultMailSubjects, ...?subjects},
        endpoint = endpoint ?? Uri.parse('https://ses.tencentcloudapi.com/');

  final String keyFile;
  final String region;
  final String from;
  final String? replyTo;
  final Map<MoMailKind, int> templates;
  final Map<MoMailKind, String> subjects;
  final Uri endpoint;

  static MoTencentMailSettings fromJson(Map<String, Object?> j) {
    String need(String k) {
      final v = j[k];
      if (v is! String || v.trim().isEmpty) throw FormatException('发信设置缺 $k');
      return v.trim();
    }

    final t = j['templates'];
    if (t is! Map) throw const FormatException('发信设置缺 templates');
    final templates = <MoMailKind, int>{};
    for (final kind in MoMailKind.values) {
      final id = t[kind.name];
      if (id is! int || id <= 0) throw FormatException('发信设置 templates 缺 ${kind.name}');
      templates[kind] = id;
    }
    final s = j['subjects'];
    final subjects = <MoMailKind, String>{};
    if (s is Map) {
      for (final kind in MoMailKind.values) {
        final v = s[kind.name];
        if (v is String && v.trim().isNotEmpty) subjects[kind] = v.trim();
      }
    }
    final region = j['region'];
    final replyTo = j['reply_to'];
    final endpoint = j['endpoint'];
    return MoTencentMailSettings(
      keyFile: need('key_file'),
      from: need('from'),
      templates: templates,
      region: region is String && region.isNotEmpty ? region : 'ap-hongkong',
      replyTo: replyTo is String && replyTo.isNotEmpty ? replyTo : null,
      subjects: subjects,
      endpoint: endpoint is String && endpoint.isNotEmpty ? Uri.parse(endpoint) : null,
    );
  }

  static MoTencentMailSettings load(File file) =>
      fromJson((jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>());
}

const moDefaultMailSubjects = <MoMailKind, String>{
  MoMailKind.registerCode: '摩多注册验证码',
  MoMailKind.alreadyRegistered: '这个邮箱已经注册过摩多',
  MoMailKind.resetCode: '摩多重设密码验证码',
  MoMailKind.emailCode: '摩多换邮箱验证码',
  MoMailKind.emailTaken: '这个邮箱已经用在别的摩多账号上',
  MoMailKind.emailChanged: '你的摩多账号换了邮箱',
};

const moSesService = 'ses';
const moSesVersion = '2020-10-02';
const moSesAction = 'SendEmail';

const _signedHeaders = 'content-type;host;x-tc-action';

String _tc3Date(int timestamp) =>
    DateTime.fromMillisecondsSinceEpoch(timestamp * 1000, isUtc: true).toIso8601String().substring(0, 10);

/// 腾讯云 API 3.0 签名（TC3-HMAC-SHA256）的待签字符串。签的头是 content-type、host、x-tc-action。
String moTc3StringToSign({
  required String service,
  required String host,
  required String action,
  required String contentType,
  required String payload,
  required int timestamp,
}) {
  final canonicalRequest = [
    'POST',
    '/',
    '',
    'content-type:${contentType.toLowerCase()}',
    'host:$host',
    'x-tc-action:${action.toLowerCase()}',
    '',
    _signedHeaders,
    sha256.convert(utf8.encode(payload)).toString(),
  ].join('\n');
  return [
    'TC3-HMAC-SHA256',
    '$timestamp',
    '${_tc3Date(timestamp)}/$service/tc3_request',
    sha256.convert(utf8.encode(canonicalRequest)).toString(),
  ].join('\n');
}

List<int> _mac(List<int> key, String text) => Hmac(sha256, key).convert(utf8.encode(text)).bytes;

/// 当天的钥匙：由 SecretKey 和日期算出来。
List<int> moTc3DateKey(String secretKey, int timestamp) => _mac(utf8.encode('TC3$secretKey'), _tc3Date(timestamp));

/// 用当天的钥匙给待签字符串签名。
String moTc3Signature({required List<int> dateKey, required String service, required String stringToSign}) =>
    Hmac(sha256, _mac(_mac(dateKey, service), 'tc3_request')).convert(utf8.encode(stringToSign)).toString();

/// 整个 Authorization 头。
String moTc3Authorization({
  required String secretId,
  required String secretKey,
  required String service,
  required String host,
  required String action,
  required String contentType,
  required String payload,
  required int timestamp,
}) {
  final signature = moTc3Signature(
    dateKey: moTc3DateKey(secretKey, timestamp),
    service: service,
    stringToSign: moTc3StringToSign(
      service: service,
      host: host,
      action: action,
      contentType: contentType,
      payload: payload,
      timestamp: timestamp,
    ),
  );
  return 'TC3-HMAC-SHA256 Credential=$secretId/${_tc3Date(timestamp)}/$service/tc3_request, '
      'SignedHeaders=$_signedHeaders, Signature=$signature';
}

class MoTencentMailer implements MoMailer {
  MoTencentMailer(
    this.settings,
    this.key, {
    HttpClient? client,
    DateTime Function()? clock,
    this.timeout = const Duration(seconds: 15),
  })  : _client = client ?? HttpClient(),
        _clock = clock ?? DateTime.now;

  final MoTencentMailSettings settings;
  final MoTencentMailKey key;
  final Duration timeout;
  final HttpClient _client;
  final DateTime Function() _clock;

  /// 请求体。只放模板号和验证码，信的文字在控制台的模板里。
  Map<String, Object?> body(MoMail mail) => {
        'FromEmailAddress': settings.from,
        'Destination': [mail.to],
        'Subject': settings.subjects[mail.kind],
        if (settings.replyTo != null) 'ReplyToAddresses': settings.replyTo,
        'Template': {
          'TemplateID': settings.templates[mail.kind],
          'TemplateData': jsonEncode({if (mail.code != null) 'code': mail.code}),
        },
        'TriggerType': 1,
      };

  @override
  Future<void> send(MoMail mail) => _send(mail).timeout(timeout);

  Future<void> _send(MoMail mail) async {
    final payload = jsonEncode(body(mail));
    final timestamp = _clock().toUtc().millisecondsSinceEpoch ~/ 1000;
    final e = settings.endpoint;
    final host = e.hasPort ? '${e.host}:${e.port}' : e.host;
    const contentType = 'application/json; charset=utf-8';
    final req = await _client.postUrl(settings.endpoint);
    req.headers
      ..set(HttpHeaders.contentTypeHeader, contentType)
      ..set('X-TC-Action', moSesAction)
      ..set('X-TC-Version', moSesVersion)
      ..set('X-TC-Region', settings.region)
      ..set('X-TC-Timestamp', '$timestamp')
      ..set(
        HttpHeaders.authorizationHeader,
        moTc3Authorization(
          secretId: key.secretId,
          secretKey: key.secretKey,
          service: moSesService,
          host: host,
          action: moSesAction,
          payload: payload,
          timestamp: timestamp,
          contentType: contentType,
        ),
      );
    final bytes = utf8.encode(payload);
    req.contentLength = bytes.length;
    req.add(bytes);
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    if (res.statusCode != 200) throw MoMailSendError('HTTP ${res.statusCode}');
    final Object? j;
    try {
      j = jsonDecode(text);
    } on FormatException {
      throw const MoMailSendError('回的不是 JSON');
    }
    final r = j is Map ? j['Response'] : null;
    if (r is! Map) throw const MoMailSendError('回的没有 Response');
    final err = r['Error'];
    if (err is Map) throw MoMailSendError('${err['Code'] ?? '未知错误'}');
    if (r['MessageId'] is! String) throw const MoMailSendError('回的没有 MessageId');
  }

  void close() => _client.close(force: true);
}

/// 照设置挑发信方式：给了设置就只用腾讯云，没给才写到本机目录（[fallback]，开发用）。
/// 给了设置，钥匙文件却不在或不对（缺行、权限太宽）时抛 [MoMailKeyError]，不退回去：那样邮箱和验证码会明文写在磁盘上，
/// 用户又收不到信。
MoMailer moPickMailer({
  required MoTencentMailSettings? settings,
  required MoMailer? fallback,
  void Function(String line)? log,
}) {
  if (settings == null) return fallback ?? (throw const MoMailKeyError('没有发信设置，也没有给写信的目录'));
  final keyFile = File(settings.keyFile);
  if (!keyFile.existsSync()) throw MoMailKeyError('没有发信钥匙文件 ${settings.keyFile}（路径不对，或者没有权限进那个目录）');
  final mailer = MoTencentMailer(settings, MoTencentMailKey.load(keyFile));
  log?.call('发信走腾讯云邮件推送（${settings.region}）');
  return mailer;
}
