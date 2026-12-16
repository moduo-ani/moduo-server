/// Writes subjects and episodes from Bangumi API responses (`/v0/subjects/{id}`,
/// `/v0/episodes`) into a finished catalog: the daily increment between two exports, and putting
/// those increments back into a freshly built catalog that does not have them yet.
///
/// Subjects already in the catalog are left alone (the export is the source of truth); only their
/// episodes can be refreshed.
library;

import 'dart:convert';

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

import 'aliases.dart';
import 'infobox.dart';
import 'people.dart';
import 'schema.dart';

/// The v0 infobox (`[{key, value}]`, value a string or `[{k?, v}]`) as a [MoInfobox].
MoInfobox moInfoboxOfApi(Object? infobox) {
  final fields = <String, List<String>>{};
  for (final f in (infobox is List ? infobox : const [])) {
    if (f is! Map || f['key'] is! String) continue;
    final key = f['key'] as String;
    final v = f['value'];
    final values = v is String
        ? [v]
        : [
            for (final i in (v is List ? v : const []))
              if (i is Map && i['v'] is String) i['v'] as String,
          ];
    (fields[key] ??= []).addAll(values.map((s) => s.trim()).where((s) => s.isNotEmpty));
  }
  return MoInfobox(fields);
}

/// Inserts a subject from a v0 response unless the catalog has it. Returns whether it was added.
bool moPutApiSubject(Database db, MoNormalizer normalizer, Map<String, Object?> s) {
  final id = (s['id'] as num).toInt();
  if (db.select('SELECT 1 FROM subjects WHERE id = ?', [id]).isNotEmpty) return false;
  final box = moInfoboxOfApi(s['infobox']);
  final platformName = s['platform'] as String?;
  final platform = platformName == null ? null : moPlatformNames.entries.where((e) => e.value == platformName).map((e) => e.key).firstOrNull;
  final rating = (s['rating'] as Map?) ?? const {};
  final collection = (s['collection'] as Map?) ?? const {};
  final rawDate = (s['date'] as String?)?.trim();
  final date = rawDate == null || rawDate.isEmpty ? moParseInfoboxDate(box.first('放送开始') ?? box.first('上映年度')) : rawDate;
  final eps = (s['total_episodes'] as num?)?.toInt() ?? (s['eps'] as num?)?.toInt();
  final ratingCount = ((rating['count'] as Map?) ?? const {}).cast<Object?, Object?>();
  int col(String k) => (collection[k] as num?)?.toInt() ?? 0;
  final allTags = s['tags'] as List? ?? const [];
  final source = moSourceTypeOf(
    metaTags: [for (final m in (s['meta_tags'] as List? ?? const [])) if (m is String) m],
    tags: {
      for (final t in allTags)
        if (t is Map && t['name'] is String) t['name'] as String: (t['count'] as num?)?.toInt() ?? 0,
    },
    original: box.first('原作'),
  );
  db.execute(
      'INSERT INTO subjects(id, name, name_cn, platform, platform_name, date, eps, air_weekday, summary, score, rating_total, rank, collects, nsfw, series, tags, meta_tags, '
      'rating_count, wish, collect, doing, on_hold, dropped, season, source_type, source_basis) '
      'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
      [
        id,
        (s['name'] as String?) ?? '',
        (s['name_cn'] as String?) ?? '',
        platform,
        platformName == null ? null : (moPlatformNames.containsValue(platformName) ? platformName : '其他'),
        date,
        eps == null || eps <= 0 ? moParseEpisodeCount(box.first('话数')) : eps,
        moParseWeekday(box.first('放送星期')),
        (s['summary'] as String?) ?? '',
        (rating['score'] as num?)?.toDouble(),
        (rating['total'] as num?)?.toInt() ?? 0,
        (rating['rank'] as num?)?.toInt(),
        collection.values.whereType<num>().fold<int>(0, (a, v) => a + v.toInt()),
        s['nsfw'] == true ? 1 : 0,
        s['series'] == true ? 1 : 0,
        jsonEncode([
          for (final t in allTags.take(15))
            if (t is Map && t['name'] is String) {'name': t['name'], 'count': t['count']},
        ]),
        jsonEncode(s['meta_tags'] ?? const []),
        jsonEncode([for (var k = 1; k <= 10; k++) (ratingCount['$k'] as num?)?.toInt() ?? 0]),
        col('wish'),
        col('collect'),
        col('doing'),
        col('on_hold'),
        col('dropped'),
        moSeasonOf(date),
        source?.type,
        source == null ? null : moSourceBasisName(source.basis),
      ]);
  // Directors and studios from the infobox (the API's subject has no person ids; the next export brings them).
  for (final (kind, names) in [('director', moSplitCredit(box.first('导演') ?? box.first('总导演'))), ('studio', moSplitCredit(box.first('动画制作')))]) {
    for (final (i, n) in names.indexed) {
      db.execute('INSERT OR IGNORE INTO subject_credits(subject_id, kind, ord, person_id, name, name_cn) VALUES(?,?,?,NULL,?,?)', [id, kind, i, n, '']);
    }
  }
  void alias(String? t, String kind) {
    if (t != null) moInsertAlias(db, normalizer, id, t, kind: kind, source: 'bangumi', fts: true);
  }

  alias(s['name_cn'] as String?, 'name_cn');
  alias(s['name'] as String?, 'name');
  for (final v in box.all('中文名')) {
    alias(v, 'cn');
  }
  for (final v in box.all('别名')) {
    alias(v, 'alias');
  }
  return true;
}

/// Replaces a subject's episodes of the types present in [episodes] (all of [onlyType] when given,
/// even if the list is empty) and renumbers `ep` for main episodes, as the importer does.
int moPutApiEpisodes(Database db, int subjectId, List<Map<String, Object?>> episodes, {int? onlyType}) {
  final types = onlyType != null ? {onlyType} : {for (final e in episodes) (e['type'] as num?)?.toInt() ?? 0};
  for (final t in types) {
    db.execute('DELETE FROM episodes WHERE subject_id = ? AND type = ?', [subjectId, t]);
  }
  final ins = db.prepare('INSERT OR REPLACE INTO episodes(id, subject_id, type, sort, disc, name, name_cn, airdate, duration) VALUES(?,?,?,?,?,?,?,?,?)');
  var n = 0;
  for (final e in episodes) {
    final type = (e['type'] as num?)?.toInt() ?? 0;
    if (onlyType != null && type != onlyType) continue;
    final airdate = (e['airdate'] as String?)?.trim();
    ins.execute([
      (e['id'] as num).toInt(),
      subjectId,
      type,
      (e['sort'] as num?)?.toDouble() ?? 0,
      (e['disc'] as num?)?.toInt() ?? 0,
      (e['name'] as String?) ?? '',
      (e['name_cn'] as String?) ?? '',
      airdate == null || airdate.isEmpty ? null : airdate,
      (e['duration'] as String?)?.trim(),
    ]);
    n++;
  }
  ins.dispose();
  db.execute('''
UPDATE episodes SET ep = r.n FROM (
  SELECT id, ROW_NUMBER() OVER (ORDER BY sort, id) AS n FROM episodes WHERE subject_id = ? AND type = 0
) AS r WHERE episodes.id = r.id''', [subjectId]);
  return n;
}
