/// The weekly rebuild:
///
/// 1. read `aux/latest.json` of bangumi/Archive; same file as last time → nothing to do;
/// 2. download the zip, checking size and sha256 against latest.json;
/// 3. refresh bangumi-data and the site id ledger (the last good copy is used when the new one is
///    unusable or its site ids are refused);
/// 4. import into `catalog-<dump date>.db` with the self-check (counts, samples, no more than 5 %
///    fewer subjects than the live catalog, search golden set);
/// 5. put back the increments the new export does not have yet, and take the site ids from the ledger;
/// 6. switch atomically, keep the two catalogs before it, delete older ones.
///
/// Any failure leaves the live catalog serving and returns a non-zero exit code.
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../catalog/check.dart';
import '../catalog/importer.dart';
import '../search/golden.dart';
import '../state/auxiliary.dart';
import '../state/site_ledger.dart';
import '../upstream/upstream.dart';
import 'daily.dart';
import 'home.dart';
import 'sites.dart';

/// Default places (not contacted in tests).
final moArchiveLatestUrl = Uri.parse('https://raw.githubusercontent.com/bangumi/Archive/master/aux/latest.json');
/// bangumi-data's built data.json in its GitHub repository (the npm package on jsDelivr has the same file
/// and can be given with `--bangumi-data-url` where GitHub is slow).
final moBangumiDataUrl = Uri.parse('https://raw.githubusercontent.com/bangumi-data/bangumi-data/master/dist/data.json');

/// Exit codes shared by the job commands.
abstract final class MoExit {
  static const ok = 0;
  static const busy = 2;
  static const download = 3;
  static const importFailed = 4;
  static const switchFailed = 5;
  static const upstreamDown = 6;
  static const usage = 64;
  static const config = 78;
}

class MoLatestExport {
  MoLatestExport({required this.name, required this.size, required this.sha256, required this.url});
  final String name;
  final int size;
  final String sha256;
  final Uri url;

  /// Accepts the GitHub release-asset shape (`name`, `size`, `browser_download_url`, `digest:
  /// "sha256:…"`) and a plain `sha256` / `url`. Throws [FormatException] when a field is missing.
  static MoLatestExport parse(Object? json) {
    if (json is! Map) throw const FormatException('latest.json 不是对象');
    final name = json['name'];
    final size = json['size'];
    final url = json['browser_download_url'] ?? json['url'];
    var sha = json['sha256'] ?? json['digest'];
    if (sha is String && sha.startsWith('sha256:')) sha = sha.substring(7);
    if (name is! String || !RegExp(r'^dump-\d{4}-\d{2}-\d{2}[\w.]*\.zip$').hasMatch(name)) throw FormatException('latest.json 的文件名不对：$name');
    if (size is! int || size <= 0) throw FormatException('latest.json 的大小不对：$size');
    if (sha is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha.toLowerCase())) throw const FormatException('latest.json 没有 sha256');
    final u = url is String ? Uri.tryParse(url) : null;
    if (u == null || u.scheme != 'https') throw FormatException('latest.json 的下载地址不对：$url');
    return MoLatestExport(name: name, size: size, sha256: sha.toLowerCase(), url: u);
  }
}

class MoWeeklyOptions {
  const MoWeeklyOptions({
    required this.home,
    required this.normalizer,
    this.latestUrl,
    this.bangumiDataUrl,
    this.manualAliases,
    this.golden,
    this.minGoldenTop1 = 0.90,
    this.check = const MoCheckOptions(),
    this.siteLimits = const MoSiteLimits(),
    this.keep = 2,
    this.archive,
  });

  /// A copy of the export latest.json names, already on disk: used instead of downloading once its size and sha256
  /// match latest.json. It is left in place afterwards.
  final File? archive;
  final MoHome home;
  final MoNormalizer normalizer;
  final Uri? latestUrl;
  final Uri? bangumiDataUrl;
  final File? manualAliases;

  /// The golden set (`test/fixtures/golden.json` decoded); skipped when null.
  final Map<String, Object?>? golden;
  final double minGoldenTop1;
  final MoCheckOptions check;
  final MoSiteLimits siteLimits;
  final int keep;
}

class MoWeeklyResult {
  MoWeeklyResult(this.exitCode, this.message, {this.switchedTo});
  final int exitCode;
  final String message;
  final String? switchedTo;
  bool get ok => exitCode == MoExit.ok;
  @override
  String toString() => message;
}

Future<MoWeeklyResult> moWeekly(MoWeeklyOptions o, MoUpstream up, MoAuxiliary aux, {DateTime Function()? clock, void Function(String)? log}) async {
  final now = clock ?? DateTime.now;
  void say(String s) => log?.call(s);
  final home = o.home;

  // 1. latest.json.
  final MoLatestExport latest;
  try {
    latest = MoLatestExport.parse(await up.getJson(o.latestUrl ?? moArchiveLatestUrl));
  } on Object catch (e) {
    if (e is! MoUpstreamError && e is! FormatException) rethrow;
    return MoWeeklyResult(MoExit.download, '读 latest.json 失败：$e');
  }
  final current = home.current;
  if (aux.get('dump_name') == latest.name && current != null) {
    return MoWeeklyResult(MoExit.ok, '导出没变（${latest.name}），不重建');
  }
  final date = moDumpDateOf(latest.name)!;
  if (current == 'catalog-$date.db') {
    return MoWeeklyResult(MoExit.importFailed, '新导出 ${latest.name} 和在用的库同一天（$current），不覆盖在用的库');
  }

  // 2. download with size + sha256 (or check the copy already on disk).
  final local = o.archive;
  if (local != null) {
    final problem = await _checkLocalArchive(local, latest);
    if (problem != null) return MoWeeklyResult(MoExit.download, '本机的导出不能用：$problem');
    say('用本机的 ${local.path}（大小和 sha256 和 latest.json 一致）');
  }
  home.downloads.createSync(recursive: true);
  final zip = local ?? File(p.join(home.downloads.path, latest.name));
  final part = File('${zip.path}.part');
  if (local == null) say('下载 ${latest.name}（${(latest.size / 1024 / 1024).toStringAsFixed(0)} MB）');
  if (local == null) try {
    final sink = part.openWrite();
    final hashOut = _DigestSink();
    final hasher = sha256.startChunkedConversion(hashOut);
    var got = 0;
    try {
      await up.download(latest.url, sink, onChunk: (c) {
        hasher.add(c);
        got += c.length;
      });
    } finally {
      await sink.close();
      hasher.close();
    }
    if (got != latest.size) throw MoUpstreamError('大小不对：收到 $got 字节，latest.json 说 ${latest.size}');
    final hex = hashOut.value.toString();
    if (hex != latest.sha256) throw MoUpstreamError('sha256 不对：$hex，latest.json 说 ${latest.sha256}');
    if (zip.existsSync()) zip.deleteSync();
    part.renameSync(zip.path);
  } on MoUpstreamError catch (e) {
    if (part.existsSync()) part.deleteSync();
    return MoWeeklyResult(MoExit.download, '下载导出失败：${e.message}');
  }

  // 3. bangumi-data.
  final ledger = MoSiteLedger(aux);
  File? bd = home.bangumiData.existsSync() ? home.bangumiData : null;
  try {
    final r = moTakeBangumiData(home, ledger, await up.getBytes(o.bangumiDataUrl ?? moBangumiDataUrl, accept: 'application/json'),
        now: now(), limits: o.siteLimits);
    say('bangumi-data：$r');
    if (home.bangumiData.existsSync()) bd = home.bangumiData;
  } on Object catch (e) {
    if (e is! MoUpstreamError && e is! FormatException && e is! TypeError) rethrow;
    say('bangumi-data 没取到能用的（$e），${bd == null ? '这次没有' : '用上次的'}');
  }
  if (bd == null) return MoWeeklyResult(MoExit.importFailed, '没有能用的 bangumi-data，不重建');

  // 4. import + self-check.
  int? previous;
  if (current != null) {
    final db = sqlite3.open(home.path(current), mode: OpenMode.readOnly);
    previous = db.select('SELECT COUNT(*) AS n FROM subjects').first['n'] as int;
    db.dispose();
  }
  final golden = o.golden;
  final MoImportResult imported;
  try {
    imported = await moImportCatalog(MoImportOptions(
      archive: zip,
      outDir: home.dir,
      bangumiData: bd,
      manualAliases: o.manualAliases,
      normalizer: o.normalizer,
      log: (s) => say('  $s'),
      check: MoCheckOptions(
        minSubjects: o.check.minSubjects,
        samples: o.check.samples,
        previousSubjects: previous,
        maxDrop: o.check.maxDrop,
        extra: golden == null
            ? null
            : (db) {
                final g = moRunGolden(db, o.normalizer, golden);
                say('  金标：第一条命中 ${g.top1}/${g.total}');
                return g.top1 < g.total * o.minGoldenTop1
                    ? ['金标第一条命中 ${g.top1}/${g.total}，低于 ${(o.minGoldenTop1 * 100).toStringAsFixed(0)}%']
                    : const [];
              },
      ),
    ));
  } on Object catch (e) {
    _cleanTmp(home, date);
    return MoWeeklyResult(MoExit.importFailed, '导入失败：$e');
  }
  if (!imported.ok) {
    _cleanTmp(home, date);
    return MoWeeklyResult(MoExit.importFailed, '自检没通过：${imported.problems.join('；')}');
  }

  // 5. increments the export does not have yet.
  final name = p.basename(imported.dbFile.path);
  final db = sqlite3.open(imported.dbFile.path);
  try {
    final r = moReapplyIncrements(db, aux, o.normalizer, date);
    say('增量：新导出已有 ${r.dropped} 部，补回 ${r.kept} 部');
    final s = moProjectSites(db, ledger);
    say('站点编号按账本对齐：加 ${s.added} 条，删 ${s.removed} 条');
  } finally {
    db.dispose();
  }

  // 6. switch, keep two before.
  try {
    home.switchTo(name, now: now());
  } on Object catch (e) {
    return MoWeeklyResult(MoExit.switchFailed, '切换失败：$e');
  }
  aux
    ..set('dump_name', latest.name)
    ..set('dump_date', date);
  final gone = home.prune(keep: o.keep);
  if (local == null && zip.existsSync()) zip.deleteSync();
  return MoWeeklyResult(MoExit.ok, '换上 $name（条目 ${imported.subjects}${previous == null ? '' : '，原来 $previous'}）'
      '${gone.isEmpty ? '' : '；删掉 ${gone.join('、')}'}', switchedTo: name);
}

void _cleanTmp(MoHome home, String date) {
  for (final f in ['catalog-$date.db.tmp', 'catalog-$date.db.tmp-journal']) {
    final file = File(home.path(f));
    if (file.existsSync()) file.deleteSync();
  }
}

/// Why [file] is not the export [latest] describes, or null when its size and sha256 match.
Future<String?> _checkLocalArchive(File file, MoLatestExport latest) async {
  if (!file.existsSync()) return '没有这个文件';
  final size = file.lengthSync();
  if (size != latest.size) return '大小 $size 字节，latest.json 说 ${latest.size}';
  final hex = (await sha256.bind(file.openRead()).first).toString();
  if (hex != latest.sha256) return 'sha256 是 $hex，latest.json 说 ${latest.sha256}';
  return null;
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
