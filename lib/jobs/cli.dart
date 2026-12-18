/// Command-line side of the jobs (`bin/catalog.dart covers | daily | weekly | rollback | status |
/// daemon | sites`). Every job needs `--home`; jobs that contact Bangumi also need `--developer` and
/// `--homepage` (the User-Agent Bangumi asks for) and refuse to start without them.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../catalog/check.dart';
import '../state/auxiliary.dart';
import '../state/site_ledger.dart';
import '../upstream/upstream.dart';
import 'home.dart';
import 'runner.dart';
import 'scheduler.dart';
import 'sites_cli.dart';
import 'weekly.dart';

const moJobCommands = {'covers', 'daily', 'weekly', 'rollback', 'status', 'daemon', 'sites'};

void moAddJobCommands(ArgParser parser) {
  void home(ArgParser c) => c.addOption('home', mandatory: true, help: '服务数据目录（current.json、各版库、auxiliary.db、posters/）');
  void upstream(ArgParser c) => c
    ..addOption('developer', defaultsTo: '', help: 'Bangumi 开发者 ID（用户名），写进 User-Agent；不设不启动')
    ..addOption('homepage', defaultsTo: '', help: '项目主页，写进 User-Agent；不设不启动')
    ..addOption('api-interval-ms', defaultsTo: '1000', help: '两次 api.bgm.tv 请求至少间隔')
    ..addOption('image-interval-ms', defaultsTo: '1000', help: '两次 lain.bgm.tv 请求至少间隔');
  void bangumiData(ArgParser c) => c.addOption('bangumi-data-url', defaultsTo: moBangumiDataUrl.toString());
  void weekly(ArgParser c) => c
    ..addOption('latest-url', defaultsTo: moArchiveLatestUrl.toString(), help: 'bangumi/Archive 的 aux/latest.json')
    ..addOption('manual-aliases', defaultsTo: p.join('data', 'aliases-manual.tsv'))
    ..addOption('golden', defaultsTo: p.join('test', 'fixtures', 'golden.json'), help: '金标（自检用；文件不在就跳过）')
    ..addOption('min-subjects', defaultsTo: '10000')
    ..addOption('archive', help: '本机已有的这一期导出（大小和 sha256 要和 latest.json 一致），有它就不下载');
  void covers(ArgParser c) => c
    ..addOption('max-items', help: '本次最多看多少部')
    ..addOption('max-minutes', help: '本次最多跑多少分钟');

  for (final (name, parts) in [
    ('covers', [home, upstream, covers]),
    ('daily', [home, upstream, bangumiData]),
    ('weekly', [home, upstream, bangumiData, weekly]),
    ('rollback', [home]),
    ('status', [home]),
    ('daemon', [home, upstream, bangumiData, weekly]),
  ]) {
    final c = parser.addCommand(name);
    for (final add in parts) {
      add(c);
    }
  }
  moAddSiteCommands(parser.addCommand('sites'));
  final d = parser.commands['daemon']!;
  d.addOption('covers-hours', defaultsTo: '6', help: '每天补封面最多跑几小时');
}

Future<int> moRunJobCommand(ArgResults cmd, MoNormalizer normalizer) async {
  if (cmd.name == 'sites') return moRunSitesCommand(cmd, normalizer);
  final home = MoHome(Directory(cmd['home'] as String));
  void log(String s) => stdout.writeln('${DateTime.now().toUtc().toIso8601String().substring(0, 19)}Z $s');

  switch (cmd.name) {
    case 'rollback':
      final lock = MoJobLock.tryAcquire(home);
      if (lock == null) return _busy();
      try {
        final to = home.rollbackTarget;
        if (to == null) {
          stderr.writeln('没有更早的库可以退回');
          return MoExit.switchFailed;
        }
        moAlignSites(home, to, log: log);
        home.rollback(now: DateTime.now());
        log('退回到 $to（服务会在几秒内换上）');
        return MoExit.ok;
      } finally {
        lock.release();
      }
    case 'status':
      final aux = MoAuxiliary.open(home.auxiliaryPath);
      try {
        stdout.writeln('在用：${home.current ?? '没有'}；各版：${home.versions().join('、')}');
        stdout.writeln('上次导出：${aux.get('dump_name') ?? '没有'}');
        for (final r in aux.db.select('SELECT state, COUNT(*) AS n FROM covers GROUP BY state')) {
          stdout.writeln('封面 ${r['state']}：${r['n']}');
        }
        final ledger = MoSiteLedger(aux);
        stdout.writeln('站点编号：${ledger.isEmpty ? '还没有账本' : '${ledger.links().length} 条'}${ledger.held ? '；自动更新停着（sites resume 恢复）' : ''}');
        stdout.writeln('增量条目：${aux.db.select('SELECT COUNT(*) AS n FROM increments').first['n']}');
        for (final r in aux.db.select('SELECT job, started_at, finished_at, status, note FROM runs ORDER BY id DESC LIMIT 5')) {
          stdout.writeln('${r['job']} ${r['started_at']} → ${r['finished_at'] ?? '…'} ${r['status'] ?? ''} ${r['note'] ?? ''}');
        }
      } finally {
        aux.dispose();
      }
      return MoExit.ok;
  }

  final config = MoUpstreamConfig(
    developer: cmd['developer'] as String,
    homepage: cmd['homepage'] as String,
    apiInterval: Duration(milliseconds: int.parse(cmd['api-interval-ms'] as String)),
    imageInterval: Duration(milliseconds: int.parse(cmd['image-interval-ms'] as String)),
  );
  final problem = config.problem;
  if (problem != null) {
    stderr.writeln('不启动：$problem。Bangumi 要求 User-Agent 写明开发者 ID、应用名、版本和项目主页。');
    return MoExit.config;
  }
  final lock = MoJobLock.tryAcquire(home);
  if (lock == null) return _busy();
  final up = MoUpstream(config, log: log);
  final aux = MoAuxiliary.open(home.auxiliaryPath);
  final bdUrl = cmd.options.contains('bangumi-data-url') ? Uri.parse(cmd['bangumi-data-url'] as String) : null;
  final ctx = MoJobContext(home: home, normalizer: normalizer, upstream: up, aux: aux, bangumiDataUrl: bdUrl, log: log);
  var stopping = false;
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    log('收到停止信号，做完手上这一部就停');
    stopping = true;
  });
  try {
    switch (cmd.name) {
      case 'covers':
        final maxItems = cmd['max-items'] == null ? null : int.parse(cmd['max-items'] as String);
        final maxMinutes = cmd['max-minutes'] == null ? null : int.parse(cmd['max-minutes'] as String);
        final (code, note) = await moRunCovers(ctx,
            maxItems: maxItems, maxDuration: maxMinutes == null ? null : Duration(minutes: maxMinutes), stop: () => stopping);
        log(note);
        return code;
      case 'daily':
        final (code, note) = await moRunDaily(ctx);
        log(note);
        return code;
      case 'weekly':
        final r = await moRunWeekly(ctx, _weeklyOptions(cmd, home, normalizer));
        log(r.message);
        return r.exitCode;
      case 'daemon':
        final daemon = MoDaemon(
          clock: DateTime.now,
          sleep: (d) => Future<void>.delayed(d),
          log: log,
          config: MoDaemonConfig(coversBudget: Duration(minutes: (double.parse(cmd['covers-hours'] as String) * 60).round())),
          weekly: () async {
            final r = await moRunWeekly(ctx, _weeklyOptions(cmd, home, normalizer));
            log(r.message);
            return r.switchedTo != null ? MoJobStatus.ok : (r.ok ? MoJobStatus.skipped : MoJobStatus.failed);
          },
          daily: () async {
            final (code, note) = await moRunDaily(ctx);
            log(note);
            return code == MoExit.ok ? MoJobStatus.ok : MoJobStatus.failed;
          },
          covers: (budget) async {
            final (code, note) = await moRunCovers(ctx, maxDuration: budget, stop: () => stopping);
            log(note);
            return code == MoExit.ok ? MoJobStatus.ok : MoJobStatus.failed;
          },
        );
        final lastDaily = aux.lastOk('daily');
        await daemon.run(
          stop: () => stopping,
          weeklyNow: home.current == null,
          dailyNow: lastDaily == null || aux.lastStatus('sites') == null || DateTime.now().difference(lastDaily) > const Duration(hours: 24),
        );
        return MoExit.ok;
    }
    return MoExit.usage;
  } finally {
    await sigint.cancel();
    up.close();
    aux.dispose();
    lock.release();
  }
}

/// Brings the site ids of the catalog [name] in line with the ledger (before a rollback makes an
/// older catalog the live one).
void moAlignSites(MoHome home, String name, {void Function(String line)? log}) {
  final aux = MoAuxiliary.open(home.auxiliaryPath);
  final db = sqlite3.open(home.path(name))..execute('PRAGMA busy_timeout = 5000');
  try {
    final r = moProjectSites(db, MoSiteLedger(aux));
    log?.call('$name 的站点编号按账本对齐：加 ${r.added} 条，删 ${r.removed} 条');
  } finally {
    db.dispose();
    aux.dispose();
  }
}

MoWeeklyOptions _weeklyOptions(ArgResults cmd, MoHome home, MoNormalizer normalizer) {
  final goldenFile = File(cmd['golden'] as String);
  final manual = cmd['manual-aliases'] as String;
  return MoWeeklyOptions(
    home: home,
    normalizer: normalizer,
    latestUrl: Uri.parse(cmd['latest-url'] as String),
    bangumiDataUrl: Uri.parse(cmd['bangumi-data-url'] as String),
    manualAliases: manual.isEmpty ? null : File(manual),
    golden: goldenFile.existsSync() ? jsonDecode(goldenFile.readAsStringSync()) as Map<String, Object?> : null,
    check: MoCheckOptions(minSubjects: int.parse(cmd['min-subjects'] as String)),
    archive: cmd['archive'] == null ? null : File(cmd['archive'] as String),
  );
}

int _busy() {
  stderr.writeln('另一个任务正在跑（jobs.lock），这次不跑');
  return MoExit.busy;
}
