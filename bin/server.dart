/// The `/v1` API: on one catalog database (`--db`), or on the live catalog of a server home
/// (`--home`, reopened within seconds when the weekly job switches; posters come from its
/// auxiliary.db).
///
/// ```
/// dart run bin/server.dart --db build/catalog-2026-11-10.db --port 8080
/// dart run bin/server.dart --home var --serve-posters --port 8080
/// ```
library;

import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/api/rate_limit.dart';
import 'package:moduo_server/api/endpoints.dart';
import 'package:moduo_server/api/health.dart';
import 'package:moduo_server/api/server.dart';
import 'package:moduo_server/api/source.dart';
import 'package:moduo_server/account/crypto.dart';
import 'package:moduo_server/account/deleted.dart';
import 'package:moduo_server/account/mailer.dart';
import 'package:moduo_server/account/service.dart';
import 'package:moduo_server/account/store.dart';
import 'package:moduo_server/account/tencent_mail.dart';
import 'package:moduo_server/api/updates.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/match/match_service.dart';
import 'package:moduo_server/match/overrides.dart';
import 'package:moduo_server/jobs/home.dart';
import 'package:moduo_server/posters/posters.dart';
import 'package:moduo_server/search/search.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as io;
import 'package:sqlite3/sqlite3.dart';

Future<void> main(List<String> argv) async {
  final parser = ArgParser()
    ..addOption('db', help: 'catalog-<日期>.db（和 --home 二选一）')
    ..addOption('home', help: '服务数据目录：用 current.json 指的库，换库时自动重开；海报信息来自 auxiliary.db')
    ..addFlag('serve-posters', defaultsTo: false, help: '自己发 /p/… 的海报文件（本机用；上线时由 Caddy 发）')
    ..addOption('endpoints', help: '签好名的地址表（tool/sign_endpoints.dart 生成），放进 /v1/meta')
    ..addOption('match-overrides', defaultsTo: p.join('data', 'match-overrides.tsv'), help: '认番改正表（变了自动重读；不在时按空表）')
    ..addFlag('match', defaultsTo: true, help: '提供认番接口 /v1/match（--no-match 关掉）')
    ..addOption('host', defaultsTo: '127.0.0.1', help: '只听本机；上线时由前面的 Caddy 转发')
    ..addOption('port', defaultsTo: '8080')
    ..addOption('sqlite', help: 'sqlite3 库文件')
    ..addOption('t2s', defaultsTo: p.join('data', 'TSCharacters.txt'), help: '繁→简单字表（要和建库时同一张）')
    ..addFlag('allow-nsfw', defaultsTo: true, help: 'NSFW 条目可以按请求返回（列表要带 nsfw=1，按 id 取直接返回）；--no-allow-nsfw 整体关掉')
    ..addFlag('trust-proxy', defaultsTo: false, help: '从 X-Forwarded-For 取客户端 IP（只在反向代理后面开）')
    ..addOption('search-per-minute', defaultsTo: '60')
    ..addOption('other-per-minute', defaultsTo: '300')
    ..addOption('match-per-minute', defaultsTo: '600', help: '认番每个 IP 每分钟最多几组')
    ..addOption('max-concurrent', defaultsTo: '64')
    ..addOption('health-job-hours', defaultsTo: '50', help: '/v1/health：每日增量、站点编号多少小时没成功算过旧')
    ..addOption('health-catalog-days', defaultsTo: '10', help: '/v1/health：资料导出超过多少天算过旧')
    ..addOption('accounts', help: '摩多账号的数据目录（accounts.db）；不给就没有 /v1/account 接口')
    ..addOption('account-key', help: '账号主钥匙文件（32 字节，放在数据目录和备份以外）；给了 --accounts 就必须给')
    ..addFlag('after-restore',
        negatable: false,
        aliases: ['new-epoch'],
        help: '只做一件事就退出：给 --accounts 的库照注销名单再删一遍，并换标记。从备份恢复账号库后必须跑一次')
    ..addOption('mailer', help: '发信：fake:<目录>（每封信写成一个文件，邮箱和验证码是明文，只给本机用）')
    ..addOption('mail-settings', help: '腾讯云邮件推送的设置（JSON，里面写钥匙文件在哪）；给了就不用 --mailer，钥匙文件不在就不启动')
    ..addOption('updates', help: '新集清单所在的目录（另一个程序写，这里只读），给 /v1/updates/mikan 用；不给就没有这个接口');
  final ArgResults a;
  try {
    a = parser.parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n${parser.usage}');
    exitCode = 64;
    return;
  }
  if (a['after-restore'] as bool) {
    final dir = a['accounts'] as String?;
    if (dir == null || !File(p.join(dir, 'accounts.db')).existsSync()) {
      stderr.writeln('--after-restore 要和 --accounts <目录> 一起给，目录里要有 accounts.db');
      exitCode = 64;
      return;
    }
    // 先看名单在不在：打开库会补一个空的，那样注销过的账号就悄悄回来了。
    final list = p.join(dir, MoDeletedList.fileName);
    if (!File(list).existsSync()) {
      stderr.writeln('没有注销名单 $list，什么都没做。先把最新的那份放回来');
      exitCode = 66;
      return;
    }
    moLoadSqlite(explicit: a['sqlite'] as String?);
    final store = MoAccountStore.open(Directory(dir));
    final old = store.epoch;
    final n = store.afterRestore(goneFor: const MoAccountLimits().goneFor);
    stdout.writeln('照注销名单删了 $n 个账号；账号库标记已换：$old → ${store.epoch}');
    store.dispose();
    return;
  }
  final dbPath = a['db'] as String?;
  final homePath = a['home'] as String?;
  if ((dbPath == null) == (homePath == null)) {
    stderr.writeln('--db 和 --home 要给一个，只给一个\n${parser.usage}');
    exitCode = 64;
    return;
  }
  moLoadSqlite(explicit: a['sqlite'] as String?);
  final normalizer = MoNormalizer(t2s: moLoadT2s(File(a['t2s'] as String)));
  final home = homePath == null ? null : MoHome(Directory(homePath));
  final endpointsFile = a['endpoints'] as String?;
  final updatesDir = a['updates'] as String?;
  final accountsDir = a['accounts'] as String?;
  MoAccountService? account;
  if (accountsDir != null) {
    final keyFile = a['account-key'] as String?;
    final mailer = a['mailer'] as String?;
    final mailSettings = a['mail-settings'] as String?;
    if (keyFile == null || (mailSettings == null && mailer == null) || (mailer != null && !mailer.startsWith('fake:'))) {
      stderr.writeln('给了 --accounts，就要给 --account-key，再给 --mail-settings <文件> 或者（只在本机）--mailer fake:<目录>');
      exitCode = 64;
      return;
    }
    // 钥匙、发信设置不对就不启动，先查好再开库。
    final MoAccountKeys keys;
    final MoMailer sender;
    try {
      keys = MoAccountKeys.load(File(keyFile));
      sender = moPickMailer(
        settings: mailSettings == null ? null : MoTencentMailSettings.load(File(mailSettings)),
        fallback: mailer == null ? null : MoDirMailer(Directory(mailer.substring(5))),
        log: stdout.writeln,
      );
    } on Exception catch (e) {
      stderr.writeln('账号接口开不了，没有启动：$e');
      exitCode = 66;
      return;
    } on StateError catch (e) {
      stderr.writeln('账号接口开不了，没有启动：${e.message}');
      exitCode = 66;
      return;
    }
    account = MoAccountService(
      store: MoAccountStore.open(Directory(accountsDir)),
      keys: keys,
      mailer: sender,
      log: stdout.writeln,
    )..start();
  }
  final config = MoApiConfig(
    account: account,
    updates: updatesDir == null ? null : MoUpdates(Directory(updatesDir), log: stdout.writeln),
    endpoints: endpointsFile == null ? null : moReadSignedEndpoints(File(endpointsFile).readAsStringSync()),
    posters: a['serve-posters'] as bool && home != null ? MoPosterStore(home.posters) : null,
    allowNsfw: a['allow-nsfw'] as bool,
    trustProxy: a['trust-proxy'] as bool,
    maxConcurrent: int.parse(a['max-concurrent'] as String),
    health: MoHealthLimits(
      job: Duration(hours: int.parse(a['health-job-hours'] as String)),
      catalog: Duration(days: int.parse(a['health-catalog-days'] as String)),
    ),
    limits: MoRateLimits(
      searchPerMinute: int.parse(a['search-per-minute'] as String),
      otherPerMinute: int.parse(a['other-per-minute'] as String),
      matchPerMinute: int.parse(a['match-per-minute'] as String),
    ),
  );
  final MoCatalogSource source;
  void Function() close;
  Timer? reload;
  if (home != null) {
    final MoHomeSource s;
    try {
      s = MoHomeSource.open(home, normalizer, allowNsfw: config.allowNsfw, log: stdout.writeln);
    } on StateError catch (e) {
      stderr.writeln(e.message);
      exitCode = 66;
      return;
    }
    source = s;
    close = s.dispose;
    reload = Timer.periodic(const Duration(seconds: 5), (_) => s.refresh());
  } else {
    final db = sqlite3.open(dbPath!, mode: OpenMode.readOnly);
    source = MoFixedSource(MoCatalog(db, allowNsfw: config.allowNsfw), MoCatalogSearch(db, normalizer: normalizer));
    source.catalog.warm();
    close = db.dispose;
  }
  config.posters?.ensurePlaceholder();
  final match = a['match'] as bool
      ? MoMatchService(
          normalizer: normalizer,
          overrides: MoMatchOverridesFile(File(a['match-overrides'] as String), normalizer,
              exists: (id) => source.catalog.subject(id, withSeries: false) != null, log: stdout.writeln),
        )
      : null;
  final api = MoApiServer(source: source, config: config, match: match);
  final server = await io.serve(api.handler, a['host'] as String, int.parse(a['port'] as String));
  stdout.writeln('摩多服务 ${server.address.host}:${server.port}，数据 ${source.catalog.meta()['dump_date']}'
      '${match == null ? '' : '，认番 ${match.version}'}');
  ProcessSignal.sigint.watch().listen((_) async {
    reload?.cancel();
    account?.stop();
    await server.close();
    close();
    exit(0);
  });
}
