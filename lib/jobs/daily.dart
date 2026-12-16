/// The daily increment (what the weekly export does not have):
///
/// 1. `GET /calendar` — kept in `auxiliary.db`; its weekday overrides ours for those subjects.
/// 2. `GET /v0/subjects?type=2&year=&month=` for the months of this season and the next.
/// 3. Subjects in either list that the catalog lacks: fetched (`/v0/subjects/{id}` when the list
///    entry is not a full subject) with their episodes, written into the live catalog and kept in
///    `auxiliary.db` so they survive the weekly rebuild until the export has them.
/// 4. Main episodes of the calendar's subjects refreshed (new episodes, air dates).
/// 5. Covers of every subject seen with `images` updated when new or changed (no extra calls for
///    the subject itself).
library;

import 'dart:convert';

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

import '../catalog/api_subject.dart';
import '../posters/covers.dart';
import '../state/auxiliary.dart';
import '../upstream/bangumi_api.dart';
import '../upstream/upstream.dart';

class MoDailyReport {
  int calendar = 0;
  int months = 0;
  int added = 0;
  int refreshed = 0;
  int weekdays = 0;
  int coversFetched = 0;
  int errors = 0;
  bool aborted = false;
  String? abortReason;
  @override
  String toString() => '每日放送 $calendar 部，月份列表 $months 部；新补条目 $added，刷新章节 $refreshed，改星期 $weekdays，'
      '新取封面 $coversFetched，出错 $errors${aborted ? '；中止：$abortReason' : ''}';
}

/// The first months of this season and the next one (Japan time), e.g. 2026-11 → 2026-10…2027-03.
List<(int year, int month)> moSeasonMonths(DateTime now, {int seasons = 2}) {
  final jst = now.toUtc().add(const Duration(hours: 9));
  final start = jst.year * 12 + ((jst.month - 1) ~/ 3) * 3; // months since year 0, zero-based
  return [for (var i = 0; i < seasons * 3; i++) ((start + i) ~/ 12, (start + i) % 12 + 1)];
}

class MoDailyJob {
  MoDailyJob({
    required this.catalog,
    required this.dumpDate,
    required this.aux,
    required this.api,
    required this.covers,
    required this.normalizer,
    DateTime Function()? clock,
    this.log,
    this.maxConsecutiveFailures = 10,
  }) : _clock = clock ?? DateTime.now;

  /// The live catalog, opened read-write.
  final Database catalog;
  final String dumpDate;
  final MoAuxiliary aux;
  final MoBangumiApi api;
  final MoCoverJob covers;
  final MoNormalizer normalizer;
  final DateTime Function() _clock;
  final void Function(String line)? log;
  final int maxConsecutiveFailures;

  Future<MoDailyReport> run() async {
    final r = MoDailyReport();
    var failures = 0;
    // Upstream failure on one item: counted; too many in a row stops the job.
    bool failed(Object e, String what) {
      r.errors++;
      log?.call('  $what：$e');
      if (e is MoUpstreamError && ++failures >= maxConsecutiveFailures) {
        r
          ..aborted = true
          ..abortReason = '上游连续失败 $failures 次';
        return true;
      }
      return false;
    }

    // 1. calendar.
    final cal = await api.calendar();
    final weekdayOf = <int, int>{};
    final images = <int, Object?>{};
    for (final e in cal.entries) {
      for (final it in e.value) {
        final id = (it['id'] as num).toInt();
        weekdayOf[id] = e.key;
        images[id] = it['images'];
      }
    }
    r.calendar = weekdayOf.length;
    final now = _clock().toUtc().toIso8601String();
    aux.db.execute('BEGIN');
    aux.db.execute('DELETE FROM calendar');
    for (final e in weekdayOf.entries) {
      aux.db.execute('INSERT INTO calendar(subject_id, weekday, seen_at) VALUES(?,?,?)', [e.key, e.value, now]);
    }
    aux.db.execute('COMMIT');

    // 2. this season and the next.
    final full = <int, Map<String, Object?>>{};
    for (final (y, m) in moSeasonMonths(_clock())) {
      try {
        for (final s in await api.month(y, m)) {
          if (s['type'] != null && s['type'] != 2) continue;
          final id = (s['id'] as num).toInt();
          full[id] = s;
          images[id] = s['images'];
        }
        failures = 0;
      } on MoUpstreamError catch (e) {
        if (failed(e, '$y-$m 的条目列表')) return r;
      }
    }
    r.months = full.length;

    // 3. subjects the catalog lacks.
    final seen = {...weekdayOf.keys, ...full.keys};
    final known = _known(seen);
    final added = <int>{};
    for (final id in seen.where((id) => !known.contains(id)).toList()..sort()) {
      try {
        final s = full[id] ?? await api.subject(id);
        if (s == null || (s['type'] != null && s['type'] != 2)) continue; // hidden (NSFW) or not anime
        final eps = await api.episodes(id, type: null);
        catalog.execute('BEGIN');
        try {
          if (moPutApiSubject(catalog, normalizer, s)) {
            moPutApiEpisodes(catalog, id, eps);
            added.add(id);
          }
          catalog.execute('COMMIT');
        } on Object {
          catalog.execute('ROLLBACK');
          rethrow;
        }
        aux.db.execute('INSERT OR REPLACE INTO increments(subject_id, subject, episodes, added_at, dump_date) VALUES(?,?,?,?,?)',
            [id, jsonEncode(s), jsonEncode(eps), now, dumpDate]);
        images[id] ??= s['images'];
        failures = 0;
      } on MoUpstreamError catch (e) {
        if (failed(e, '补条目 $id')) return r;
      }
    }
    r.added = added.length;

    // Weekday from the calendar (Bangumi's own) wins over bangumi-data / infobox.
    for (final e in weekdayOf.entries) {
      catalog.execute('UPDATE subjects SET air_weekday = ? WHERE id = ? AND (air_weekday IS NULL OR air_weekday <> ?)', [e.value, e.key, e.value]);
      r.weekdays += catalog.updatedRows;
    }

    // 4. main episodes of what is airing.
    for (final id in weekdayOf.keys.where((id) => known.contains(id)).toList()..sort()) {
      try {
        final eps = await api.episodes(id, type: 0);
        failures = 0;
        if (eps.isEmpty) continue; // never wipe what we have because upstream returned nothing
        catalog.execute('BEGIN');
        moPutApiEpisodes(catalog, id, eps, onlyType: 0);
        catalog.execute('COMMIT');
        r.refreshed++;
        failures = 0;
      } on MoUpstreamError catch (e) {
        if (failed(e, '刷新章节 $id')) return r;
      }
    }

    // 5. covers of everything seen.
    for (final e in images.entries) {
      if (!known.contains(e.key) && !added.contains(e.key)) continue;
      try {
        final o = await covers.apply(e.key, e.value);
        if (o == MoCoverOutcome.fetched) r.coversFetched++;
        if (o == MoCoverOutcome.error) r.errors++;
        failures = 0;
      } on MoUpstreamError catch (err) {
        aux.coverError(e.key, _clock(), err.message);
        if (failed(err, '封面 ${e.key}')) return r;
      }
    }
    catalog.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('increment_at', ?)", [now]);
    return r;
  }

  Set<int> _known(Iterable<int> ids) {
    final list = ids.toList();
    final out = <int>{};
    for (var i = 0; i < list.length; i += 500) {
      final chunk = list.sublist(i, i + 500 > list.length ? list.length : i + 500);
      for (final row in catalog.select('SELECT id FROM subjects WHERE id IN (${List.filled(chunk.length, '?').join(',')})', chunk)) {
        out.add(row['id'] as int);
      }
    }
    return out;
  }
}

/// After a weekly rebuild: increments the new export already has are dropped; the others are put
/// into the new catalog again. Returns how many of each.
({int dropped, int kept}) moReapplyIncrements(Database catalog, MoAuxiliary aux, MoNormalizer normalizer, String dumpDate) {
  var dropped = 0, kept = 0;
  for (final row in aux.db.select('SELECT subject_id, subject, episodes FROM increments ORDER BY subject_id')) {
    final id = row['subject_id'] as int;
    if (catalog.select('SELECT 1 FROM subjects WHERE id = ?', [id]).isNotEmpty) {
      aux.db.execute('DELETE FROM increments WHERE subject_id = ?', [id]);
      dropped++;
      continue;
    }
    catalog.execute('BEGIN');
    moPutApiSubject(catalog, normalizer, (jsonDecode(row['subject'] as String) as Map).cast<String, Object?>());
    moPutApiEpisodes(catalog, id, [for (final e in jsonDecode(row['episodes'] as String) as List) (e as Map).cast<String, Object?>()]);
    catalog.execute('COMMIT');
    aux.db.execute('UPDATE increments SET dump_date = ? WHERE subject_id = ?', [dumpDate, id]);
    kept++;
  }
  return (dropped: dropped, kept: kept);
}
