/// Offline comparison with responses recorded from the Bangumi official API (the app's test
/// fixtures, `app/test/fixtures/bangumi/`). Sends no requests.
///
/// ```
/// dart run tool/compare_bangumi.dart --db build/catalog-2026-11-10.db --fixtures ../moduo/app/test/fixtures/bangumi
/// ```
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:moduo_protocol/normalize.dart';
import 'package:moduo_server/catalog/catalog.dart';
import 'package:moduo_server/catalog/sqlite_loader.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:moduo_server/search/search.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main(List<String> argv) {
  final a = (ArgParser()
        ..addOption('db', mandatory: true)
        ..addOption('fixtures', mandatory: true)
        ..addOption('keyword', defaultsTo: '葬送的芙莉莲', help: 'search-keyword.json 当时的搜索词（录样本时没记下，按结果推断）')
        ..addOption('recorded-at', defaultsTo: '2026-11-14T14:07:39Z', help: '每日放送录下的时间'))
      .parse(argv);
  moLoadSqlite();
  final db = sqlite3.open(a['db'] as String, mode: OpenMode.readOnly);
  final n = MoNormalizer(t2s: moLoadT2s(File('data/TSCharacters.txt')));
  final at = DateTime.parse(a['recorded-at'] as String);
  final catalog = MoCatalog(db, clock: () => at);
  final search = MoCatalogSearch(db, normalizer: n);
  Object? load(String f) => jsonDecode(File(p.join(a['fixtures'] as String, f)).readAsStringSync());
  String name(Map m) => ((m['name_cn'] as String?)?.isNotEmpty ?? false) ? m['name_cn'] as String : m['name'] as String;

  // 1. Search.
  final official = [for (final m in ((load('search-keyword.json') as Map)['data'] as List).cast<Map>()) m['id'] as int];
  final ours = [for (final h in search.search(a['keyword'] as String, limit: 20)) h.id];
  stdout.writeln('搜索「${a['keyword']}」：官方 ${official.length} 条，我们 ${ours.length} 条');
  stdout.writeln('  官方：$official');
  stdout.writeln('  我们：${ours.take(10).toList()}');
  stdout.writeln('  官方的在我们前 ${official.length} 条里：${official.where((id) => ours.take(official.length).contains(id)).length}，'
      '第一条一致：${official.isNotEmpty && ours.isNotEmpty && official.first == ours.first}');
  final missing = official.where((id) => !ours.contains(id)).toList();
  if (missing.isNotEmpty) stdout.writeln('  官方有、我们没有：$missing');

  // 2. Calendar.
  final cal = (load('calendar.json') as List).cast<Map>();
  final offDay = <int, int>{
    for (final d in cal)
      for (final it in (d['items'] as List).cast<Map>()) it['id'] as int: (d['weekday'] as Map)['id'] as int,
  };
  final ourDay = <int, int>{
    for (final d in catalog.calendar())
      for (final it in (d['items'] as List).cast<Map>()) it['id'] as int: d['weekday'] as int,
  };
  final both = offDay.keys.where(ourDay.containsKey).toList();
  final sameDay = both.where((id) => offDay[id] == ourDay[id]).length;
  stdout.writeln('每日放送（按 ${a['recorded-at']}）：官方 ${offDay.length} 部，我们 ${ourDay.length} 部，'
      '共有 ${both.length}（星期一致 $sameDay）');
  final offOnly = offDay.keys.where((id) => !ourDay.containsKey(id)).toList();
  stdout.writeln('  官方有、我们没有 ${offOnly.length}：');
  for (final id in offOnly) {
    final s = db.select('SELECT name_cn, name, date, platform_name, nsfw FROM subjects WHERE id = ?', [id]);
    final last = db.select('SELECT max(airdate) d FROM episodes WHERE subject_id = ? AND type = 0 AND airdate IS NOT NULL', [id]);
    stdout.writeln('    $id ${s.isEmpty ? '（库里没有）' : '${name(s.first)} ${s.first['date']} ${s.first['platform_name']}'
        '${s.first['nsfw'] == 1 ? ' NSFW' : ''} 最近一集 ${last.first['d']}'}');
  }
  for (final id in both.where((id) => offDay[id] != ourDay[id])) {
    stdout.writeln('  星期不一致：$id 官方 ${offDay[id]} 我们 ${ourDay[id]}');
  }
  stdout.writeln('  我们有、官方没有 ${ourDay.keys.where((id) => !offDay.containsKey(id)).length} 部');

  // 3. Season browse (2026-10 TV, by rank).
  final browse = load('browse-2026-10-tv.json') as Map;
  final offSeason = [for (final m in (browse['data'] as List).cast<Map>()) m['id'] as int];
  final ourSeason = {for (final m in catalog.season(2026, 10, platform: 'TV', limit: 200)) m['id'] as int};
  final notOurs = offSeason.where((id) => !ourSeason.contains(id)).toList();
  stdout.writeln('季度 2026-10 TV：官方 total ${browse['total']}（录了 ${offSeason.length} 条），我们 ${ourSeason.length} 部，'
      '官方这 ${offSeason.length} 条里我们有 ${offSeason.length - notOurs.length}');
  for (final id in notOurs) {
    final s = db.select('SELECT name_cn, name, date, platform_name, nsfw FROM subjects WHERE id = ?', [id]);
    stdout.writeln('    没有：$id ${s.isEmpty ? '（库里没有）' : '${name(s.first)} ${s.first['date']} ${s.first['platform_name']}${s.first['nsfw'] == 1 ? ' NSFW' : ''}'}');
  }
  db.dispose();
}
