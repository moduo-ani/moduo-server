/// `catalog sites …`: look up where a site id came from, take back a bad batch, and go on again.
/// `rollback`, `resume` and `apply` only show what they would do until `--yes` is given. Nothing here
/// contacts an upstream.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

import '../state/auxiliary.dart';
import '../state/site_ledger.dart';
import 'home.dart';
import 'runner.dart';
import 'sites.dart';
import 'weekly.dart';

void moAddSiteCommands(ArgParser parser) {
  ArgParser add(String name) => parser.addCommand(name)..addOption('home', mandatory: true, help: '服务数据目录');
  add('show');
  add('batches').addOption('limit', defaultsTo: '20');
  for (final name in ['rollback', 'resume']) {
    add(name)
      ..addFlag('yes', negatable: false, help: '真的执行；不加只显示会改哪几条')
      ..addFlag('all', negatable: false, help: '逐条全列出来（默认最多 50 条）');
  }
  add('apply')
    ..addOption('file', mandatory: true, help: '本机的 bangumi-data（例如没收的那份 bangumi-data.refused.json）')
    ..addFlag('force', negatable: false, help: '删得太多也收')
    ..addFlag('yes', negatable: false, help: '真的执行；不加只显示会改哪几条')
    ..addFlag('all', negatable: false, help: '逐条全列出来（默认最多 50 条）');
}

int moRunSitesCommand(ArgResults sites, MoNormalizer normalizer,
    {void Function(String line)? out, DateTime Function()? clock, MoSiteLimits limits = const MoSiteLimits()}) {
  final void Function(String) say = out ?? stdout.writeln;
  final now = clock ?? DateTime.now;
  final cmd = sites.command;
  if (cmd == null) {
    say('用法：catalog sites <show <条目号> | batches | rollback | resume | apply> --home <目录>');
    return MoExit.usage;
  }
  final home = MoHome(Directory(cmd['home'] as String));
  if (!File(home.auxiliaryPath).existsSync()) {
    say('${home.dir.path} 里没有 auxiliary.db');
    return MoExit.usage;
  }

  final writes = cmd.options.contains('yes') && cmd['yes'] as bool;
  final lock = writes ? MoJobLock.tryAcquire(home) : null;
  if (writes && lock == null) {
    say('另一个任务正在跑（daemon 会一直占着，先停它），这次没执行');
    return MoExit.busy;
  }
  final aux = MoAuxiliary.open(home.auxiliaryPath);
  Database? catalog;
  try {
    final ledger = MoSiteLedger(aux);
    if (ledger.isEmpty && cmd.name != 'apply') {
      say('还没有编号账本（第一次每日任务时建）');
      return MoExit.ok;
    }
    final live = home.current;
    if (live != null) {
      catalog = sqlite3.open(home.path(live), mode: writes ? OpenMode.readWrite : OpenMode.readOnly)..execute('PRAGMA busy_timeout = 5000');
    }
    String name(int id) {
      final r = catalog?.select('SELECT name, name_cn FROM subjects WHERE id = ?', [id]);
      if (r == null || r.isEmpty) return '（库里没有）';
      final cn = r.first['name_cn'] as String;
      return cn.isEmpty ? r.first['name'] as String : cn;
    }

    void list(String mark, List<MoSiteLink> rows) {
      final all = cmd['all'] as bool;
      for (final l in all ? rows : rows.take(50)) {
        say('$mark ${l.subjectId} ${name(l.subjectId)}  ${l.site} ${l.siteId}');
      }
      if (!all && rows.length > 50) say('$mark 还有 ${rows.length - 50} 条，加 --all 全列');
    }

    // After the ledger changed: the live catalog and the change versions follow.
    void follow() {
      final db = catalog;
      if (db == null) return;
      final p = moProjectSites(db, ledger);
      say('在用的库：加 ${p.added} 条，删 ${p.removed} 条');
      moRecordChanges(aux, db, clock: now, log: say);
    }

    switch (cmd.name) {
      case 'show':
        final id = cmd.rest.length == 1 ? int.tryParse(cmd.rest.single) : null;
        if (id == null) {
          say('用法：catalog sites show <条目号> --home <目录>');
          return MoExit.usage;
        }
        _show(aux.db, id, name(id), say);
        return MoExit.ok;

      case 'batches':
        if (ledger.held) say('自动更新停着（退回过），sites resume 恢复');
        for (final b in aux.db.select('SELECT * FROM site_batches ORDER BY id DESC LIMIT ?', [int.parse(cmd['limit'] as String)])) {
          say('第 ${b['id']} 批 ${_status[b['status']]} ${b['fetched_at']} ${b['source']} ${(b['sha256'] as String).substring(0, 12)}  '
              '共 ${b['links']} 条，加 ${b['added']}，删 ${b['removed']}'
              '${b['note'] == null ? '' : '；${b['note']}'}${b['rolled_back_at'] == null ? '' : '；${b['rolled_back_at']} 退回'}');
        }
        return MoExit.ok;

      case 'rollback':
        final plan = ledger.rollbackPlan();
        if (plan == null) {
          say('没有可以退回的批（起点那一批不能退）');
          return MoExit.switchFailed;
        }
        say('退回第 ${plan.batch} 批（${plan.fetchedAt} 进来的）：去掉它加的 ${plan.gone.length} 条，放回它删的 ${plan.back.length} 条');
        list('-', plan.gone);
        list('+', plan.back);
        if (!writes) {
          say('退回以后自动更新会停住，直到 sites resume。没有执行，确认后加 --yes');
          return MoExit.ok;
        }
        ledger.rollback(now: now());
        follow();
        say('已退回。自动更新停住了，sites resume 恢复');
        return MoExit.ok;

      case 'resume':
        if (!ledger.held) {
          say('自动更新没有停着，不用恢复');
          return MoExit.ok;
        }
        final file = home.bangumiData;
        if (file.existsSync()) {
          final d = ledger.diff(file.readAsBytesSync(), minItems: limits.minItems);
          say('恢复以后，下一次每日任务会按上游更新。照最近取到的那份（${file.lastModifiedSync().toUtc().toIso8601String()}），会加 ${d.added.length} 条，删 ${d.removed.length} 条：');
          list('+', d.added);
          list('-', d.removed);
        }
        if (!writes) {
          say('没有执行，确认后加 --yes');
          return MoExit.ok;
        }
        ledger.resume();
        say('已恢复自动更新（下一次每日任务生效）');
        return MoExit.ok;

      case 'apply':
        final file = File(cmd['file'] as String);
        if (!file.existsSync()) {
          say('没有这个文件：${file.path}');
          return MoExit.usage;
        }
        final bytes = file.readAsBytesSync();
        try {
          if (!writes) {
            final d = ledger.diff(bytes, minItems: limits.minItems);
            say('会加 ${d.added.length} 条，删 ${d.removed.length} 条');
            list('+', d.added);
            list('-', d.removed);
            say('没有执行，确认后加 --yes');
            return MoExit.ok;
          }
          final r = moTakeBangumiData(home, ledger, bytes, now: now(), limits: limits, force: cmd['force'] as bool);
          say('$r');
          if (r.outcome == MoSiteOutcome.refused || r.outcome == MoSiteOutcome.held) return MoExit.importFailed;
          follow();
          return MoExit.ok;
        } on FormatException catch (e) {
          say('这份文件不能用：${e.message}');
          return MoExit.importFailed;
        }
    }
    return MoExit.usage;
  } finally {
    catalog?.dispose();
    aux.dispose();
    lock?.release();
  }
}

const _status = {'baseline': '起点', 'applied': '已用', 'refused': '没收', 'rolled_back': '已退回'};
const _check = {'unchecked': '没核对', 'ok': '对过，一致', 'mismatch': '对过，不一致', 'exception': '例外'};

void _show(Database db, int id, String name, void Function(String) say) {
  final status = {for (final b in db.select('SELECT id, status FROM site_batches')) b['id'] as int: b['status'] as String};
  String from(Row r, String column) {
    final b = r[column] as int;
    return status[b] == 'baseline' ? '起点（第 $b 批），${r['added_at']} 以前就有' : '第 $b 批，${r['added_at']}';
  }

  final now = db.select('SELECT * FROM site_links WHERE subject_id = ? ORDER BY site, site_id', [id]);
  say('$id $name：${now.length} 条');
  for (final r in now) {
    final checked = r['checked_at'] == null ? '' : '（${r['checked_at']}${r['check_note'] == null ? '' : '，${r['check_note']}'}）';
    say('  ${r['site']} ${r['site_id']}  来源 ${r['source']}，${from(r, 'batch')}；${_check[r['check_state']] ?? r['check_state']}$checked');
  }
  final past = db.select(
      'SELECT c.*, b.fetched_at, b.status FROM site_changes c JOIN site_batches b ON b.id = c.batch WHERE c.subject_id = ? ORDER BY c.batch, c.rowid', [id]);
  if (past.isEmpty) return;
  say('  以前的变化：');
  for (final r in past) {
    say('  第 ${r['batch']} 批 ${r['fetched_at']} ${r['op'] == 'add' ? '加' : '删'} ${r['site']} ${r['site_id']}${r['status'] == 'rolled_back' ? '（这一批已退回）' : ''}');
  }
}
