/// 发信。只在注册、忘了密码、换邮箱时发；发不出去不耽误登录。
///
/// 这里是接口和假的实现；真的发信在 tencent_mail.dart，换家只换那一层。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

enum MoMailKind {
  /// 注册的验证码。
  registerCode,

  /// 有人拿已经注册过的邮箱注册：「直接登录就行」。
  alreadyRegistered,

  /// 忘了密码的验证码。
  resetCode,

  /// 换邮箱：发到新邮箱的验证码。
  emailCode,

  /// 换邮箱：新邮箱已经是别的账号的。
  emailTaken,

  /// 换邮箱：发到旧邮箱的通知。
  emailChanged,
}

class MoMail {
  const MoMail(this.to, this.kind, {this.code});
  final String to;
  final MoMailKind kind;
  final String? code;
}

/// 发信服务说不行。只带错误码，不带邮箱，可以写进日志。
class MoMailSendError implements Exception {
  const MoMailSendError(this.code);
  final String code;
  @override
  String toString() => 'MoMailSendError: $code';
}

abstract class MoMailer {
  Future<void> send(MoMail mail);
}

/// 测试用：存在内存里。
class MoMemoryMailer implements MoMailer {
  final sent = <MoMail>[];
  bool fail = false;
  @override
  Future<void> send(MoMail mail) async {
    if (fail) throw const SocketException('假的发信失败');
    sent.add(mail);
  }
}

/// 本机跑：每封信写成一个 JSON 文件。**文件里有邮箱原文，只给本机开发用。**
class MoDirMailer implements MoMailer {
  MoDirMailer(this.dir);
  final Directory dir;
  int _n = 0;
  @override
  Future<void> send(MoMail mail) async {
    dir.createSync(recursive: true);
    final name = '${DateTime.now().toUtc().millisecondsSinceEpoch}-${_n++}-${mail.kind.name}.json';
    File(p.join(dir.path, name))
        .writeAsStringSync(jsonEncode({'to': mail.to, 'kind': mail.kind.name, if (mail.code != null) 'code': mail.code}));
  }
}

/// 排队发：接口不等发信，发不出去隔一会儿再试，试 3 次放弃。日志只记哪一种信和错误码。
class MoMailQueue {
  MoMailQueue(this.mailer, {this.log, this.retry = const Duration(seconds: 30)});
  final MoMailer mailer;
  final void Function(String line)? log;
  final Duration retry;
  final _pending = <Future<void>>{};

  void add(MoMail mail) {
    late final Future<void> f;
    f = _run(mail).whenComplete(() => _pending.remove(f));
    _pending.add(f);
  }

  Future<void> _run(MoMail mail) async {
    for (var i = 0; i < 3; i++) {
      try {
        await mailer.send(mail);
        return;
      } on Object catch (e) {
        final why = e is MoMailSendError ? e.code : '${e.runtimeType}';
        log?.call('发信失败（${mail.kind.name}），第 ${i + 1} 次：$why');
        if (i < 2) await Future<void>.delayed(retry);
      }
    }
  }

  /// 测试用：等排着的都发完或放弃。
  Future<void> idle() async {
    while (_pending.isNotEmpty) {
      await Future.wait(_pending.toList());
    }
  }
}
