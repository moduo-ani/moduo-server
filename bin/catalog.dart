/// Catalog command line: `import`, `search`, `check` and the jobs — `covers`, `daily`,
/// `weekly`, `rollback`, `status`, `daemon`, `sites` (see `lib/jobs/cli.dart`).
///
/// ```
/// dart run bin/catalog.dart import --archive dump-2026-11-10.210405Z.zip --bangumi-data data.json --out build
/// dart run bin/catalog.dart search --db build/catalog-2026-11-10.db 芙莉莲
/// dart run bin/catalog.dart check --db build/catalog-2026-11-10.db
/// dart run bin/catalog.dart weekly --home var --developer <Bangumi 用户名> --homepage <项目主页>
/// dart run bin/catalog.dart daemon --home var --developer … --homepage …
/// ```
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/check.dart';
import 'package:moduo_server/catalog/importer.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/jobs/cli.dart';
import 'package:moduo_server/search/search.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

Future<void> main(List<String> argv) async {
  final parser = ArgParser()
    ..addOption('sqlite', help: 'sqlite3 库文件（Windows 上的 sqlite3.dll）')
    ..addOption('t2s', help: '繁→简单字表（OpenCC 格式）', defaultsTo: p.join('data', 'TSCharacters.txt'));
  parser.addCommand('import')
    ..addOption('archive', mandatory: true, help: 'Bangumi 数据导出 zip')
    ..addOption('bangumi-data', help: 'bangumi-data 的 data.json')
    ..addOption('manual-aliases', defaultsTo: p.join('data', 'aliases-manual.tsv'), help: '手工别名表（空字符串表示不用）')
    ..addOption('out', defaultsTo: 'build', help: '输出目录')
    ..addOption('dump-date', help: '导出日期（默认从文件名里取）')
    ..addOption('min-subjects', defaultsTo: '10000', help: '自检：动画条目至少多少个');
  parser.addCommand('search')
    ..addOption('db', mandatory: true)
    ..addOption('limit', defaultsTo: '10');
  parser.addCommand('check')
    ..addOption('db', mandatory: true)
    ..addOption('min-subjects', defaultsTo: '10000');
  moAddJobCommands(parser);

  final ArgResults args;
  try {
    args = parser.parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n用法：catalog <import|search|check|covers|daily|weekly|rollback|status|daemon|sites> [选项]\n${parser.usage}');
    exitCode = 64;
    return;
  }
  final cmd = args.command;
  if (cmd == null) {
    stderr.writeln('用法：catalog <import|search|check|covers|daily|weekly|rollback|status|daemon|sites> [选项]\n${parser.usage}');
    exitCode = 64;
    return;
  }
  moLoadSqlite(explicit: args['sqlite'] as String?);
  final caps = moSqliteCapabilities();
  if (!caps.trigram) {
    stderr.writeln('SQLite ${caps.version} 不支持 FTS5 trigram（要 3.34 以上、编进 FTS5）');
    exitCode = 69;
    return;
  }
  final t2s = moLoadT2s(File(args['t2s'] as String));
  final normalizer = MoNormalizer(t2s: t2s);

  if (moJobCommands.contains(cmd.name)) {
    exitCode = await moRunJobCommand(cmd, normalizer);
    return;
  }
  switch (cmd.name) {
    case 'import':
      final archive = File(cmd['archive'] as String);
      final bd = cmd['bangumi-data'] as String?;
      stdout.writeln('SQLite ${caps.version}（${moSqlitePath ?? '系统自带'}）；繁简表 ${t2s.isEmpty ? '没有' : '${t2s.length} 字'}');
      final r = await moImportCatalog(MoImportOptions(
        archive: archive,
        outDir: Directory(cmd['out'] as String),
        bangumiData: bd == null ? null : File(bd),
        manualAliases: (cmd['manual-aliases'] as String).isEmpty ? null : File(cmd['manual-aliases'] as String),
        dumpDate: cmd['dump-date'] as String?,
        normalizer: normalizer,
        check: MoCheckOptions(minSubjects: int.parse(cmd['min-subjects'] as String)),
        log: stdout.writeln,
      ));
      final size = r.dbFile.lengthSync();
      stdout.writeln('条目 ${r.subjects}，章节 ${r.episodes}，关系 ${r.relations}，别名 ${r.aliases}，'
          '站点 id ${r.sites}（bangumi-data 对上 ${r.bangumiDataMatched} 部）');
      stdout.writeln('库 ${r.dbFile.path}，${(size / 1024 / 1024).toStringAsFixed(1)} MB；'
          '耗时 ${(r.elapsed.inMilliseconds / 1000).toStringAsFixed(1)} 秒；峰值内存 ${(ProcessInfo.maxRss / 1024 / 1024).toStringAsFixed(0)} MB');
      if (!r.ok) {
        stderr.writeln('自检没通过：${r.problems.join('；')}');
        exitCode = 1;
      }
    case 'search':
      final db = sqlite3.open(cmd['db'] as String, mode: OpenMode.readOnly);
      try {
        final q = cmd.rest.join(' ');
        final sw = Stopwatch()..start();
        final hits = MoCatalogSearch(db, normalizer: normalizer).search(q, limit: int.parse(cmd['limit'] as String));
        sw.stop();
        stdout.writeln('「$q」 → ${normalizer.normalize(q)}，${hits.length} 条，${sw.elapsedMilliseconds} ms');
        for (final h in hits) {
          final title = h.nameCn.isNotEmpty ? h.nameCn : h.name;
          stdout.writeln('${h.id}\t$title\t${h.date ?? ''}\t${h.platform ?? ''}\t${h.tier.name} ${h.similarity.toStringAsFixed(2)}\t别名：${h.alias}');
        }
      } finally {
        db.dispose();
      }
    case 'check':
      final db = sqlite3.open(cmd['db'] as String, mode: OpenMode.readOnly);
      try {
        final problems = moCheckCatalog(db, MoCheckOptions(minSubjects: int.parse(cmd['min-subjects'] as String)));
        if (problems.isEmpty) {
          stdout.writeln('自检通过');
        } else {
          stderr.writeln('自检没通过：${problems.join('；')}');
          exitCode = 1;
        }
      } finally {
        db.dispose();
      }
  }
}
