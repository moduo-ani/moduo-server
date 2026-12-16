/// Signs the address list for `/v1/meta` (run offline, on the machine that keeps the private key —
/// never on the server).
///
/// ```
/// dart run tool/sign_endpoints.dart keygen <名字>                 # 写 <名字>.seed（私钥，保密）和 <名字>.pub
/// dart run tool/sign_endpoints.dart sign --seed k.seed --key-id moduo-2026 --in payload.json --out endpoints.json
/// ```
/// `payload.json`: `{"version": 1, "issued_at": "…", "expires_at": "…", "api": [...], "images": [...]}`.
/// The server serves `endpoints.json` with `bin/server.dart --endpoints endpoints.json`.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:args/args.dart';
import 'package:moduo_server/api/endpoints.dart';

Future<void> main(List<String> argv) async {
  final parser = ArgParser();
  parser.addCommand('keygen');
  parser.addCommand('sign')
    ..addOption('seed', mandatory: true)
    ..addOption('key-id', mandatory: true)
    ..addOption('in', mandatory: true)
    ..addOption('out', mandatory: true);
  final a = parser.parse(argv);
  final cmd = a.command;
  switch (cmd?.name) {
    case 'keygen':
      final name = cmd!.rest.single;
      final r = Random.secure();
      final seed = List<int>.generate(32, (_) => r.nextInt(256));
      File('$name.seed').writeAsStringSync('${base64.encode(seed)}\n');
      File('$name.pub').writeAsStringSync('${await moPublicKeyOf(seed)}\n');
      stdout.writeln('写了 $name.seed（私钥，不要放进仓库和服务器）和 $name.pub');
    case 'sign':
      final seed = base64.decode(File(cmd!['seed'] as String).readAsStringSync().trim());
      final payload = jsonDecode(File(cmd['in'] as String).readAsStringSync()) as Map<String, Object?>;
      final signed = await moSignEndpoints(payload, seed, cmd['key-id'] as String);
      File(cmd['out'] as String).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(signed));
      stdout.writeln('签好了：版本 ${payload['version']}，接口 ${(payload['api'] as List).length} 个，图片 ${(payload['images'] as List).length} 个');
    default:
      stderr.writeln('用法：sign_endpoints <keygen|sign>\n${parser.usage}');
      exitCode = 64;
  }
}
