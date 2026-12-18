/// Merges bangumi-data (https://github.com/bangumi-data/bangumi-data, CC BY 4.0) into the catalog:
/// site ids (mikan, …) into `sites`, `begin` / `broadcast` into the subject, and `title` plus every
/// `titleTranslate` entry (en, zh-Hans, zh-Hant, …) into `aliases` (source `bangumi-data`). The
/// broadcast weekday (Japan time) replaces the infobox one when present — it is the more reliable source.
library;

import 'dart:convert';

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

import 'aliases.dart';

({int matched, int sites, int aliases}) moMergeBangumiData(Database db, String json, Set<int> anime,
    {MoNormalizer normalizer = const MoNormalizer(), bool fts = false}) {
  final root = jsonDecode(json) as Map<String, Object?>;
  final items = (root['items'] as List?) ?? const [];
  var matched = 0, sites = 0, aliases = 0;
  db.execute('BEGIN');
  final insSite = db.prepare('INSERT OR IGNORE INTO sites(subject_id, site, site_id) VALUES(?,?,?)');
  final upd = db.prepare('UPDATE subjects SET air_begin = ?, air_end = ?, broadcast = ?, air_weekday = COALESCE(?, air_weekday) WHERE id = ?');
  for (final raw in items) {
    final ids = moSiteIdsOf(raw);
    if (raw is! Map || ids == null || !anime.contains(ids.subjectId)) continue;
    final bgm = ids.subjectId;
    matched++;
    for (final (site, id) in ids.links) {
      insSite.execute([bgm, site, id]);
      sites++;
    }
    final begin = raw['begin'] as String?;
    final end = raw['end'] as String?;
    final broadcast = raw['broadcast'] as String?;
    upd.execute([begin == null || begin.isEmpty ? null : begin, end == null || end.isEmpty ? null : end, broadcast, moBroadcastWeekday(broadcast, begin), bgm]);
    if (raw['title'] case final String t) {
      if (moInsertAlias(db, normalizer, bgm, t, kind: 'title', source: 'bangumi-data', fts: fts)) aliases++;
    }
    if (raw['titleTranslate'] case final Map tr) {
      for (final e in tr.entries) {
        for (final t in (e.value is List ? e.value as List : const [])) {
          if (t is String && moInsertAlias(db, normalizer, bgm, t, kind: 'translate:${e.key}', source: 'bangumi-data', fts: fts)) aliases++;
        }
      }
    }
  }
  insSite.dispose();
  upd.dispose();
  db.execute('COMMIT');
  return (matched: matched, sites: sites, aliases: aliases);
}

/// The Bangumi subject id of one bangumi-data item and its ids on other sites; null when the item has
/// no Bangumi id.
({int subjectId, List<(String site, String id)> links})? moSiteIdsOf(Object? item) {
  if (item is! Map) return null;
  final list = (item['sites'] as List?) ?? const [];
  int? bgm;
  for (final s in list) {
    if (s is Map && s['site'] == 'bangumi') bgm = int.tryParse('${s['id']}');
  }
  if (bgm == null) return null;
  return (
    subjectId: bgm,
    links: [
      for (final s in list)
        if (s is Map && s['site'] != 'bangumi')
          if ((s['site'], s['id']) case (final String site, final Object id) when '$id'.isNotEmpty) (site, '$id'),
    ],
  );
}

/// Broadcast slot in Japan time from bangumi-data `broadcast` (`R/2023-09-29T14:00:00.000Z/P7D`,
/// weekly only) or else the begin time. Follows Japanese TV listings (and Bangumi's calendar):
/// before 05:00 counts as the previous day, written past 24 — Saturday 01:30 is Friday `25:30`.
/// [time] is null when only a date is known.
({int weekday, String? time})? moBroadcastSlot(String? broadcast, String? begin) {
  String? start;
  if (broadcast != null && broadcast.startsWith('R/')) {
    final parts = broadcast.split('/');
    if (parts.length >= 3 && parts[2] == 'P7D') start = parts[1];
  }
  start ??= begin;
  if (start == null || start.isEmpty) return null;
  final t = DateTime.tryParse(start);
  if (t == null) return null;
  if (!start.contains('T')) return (weekday: t.weekday, time: null);
  var jst = t.toUtc().add(const Duration(hours: 9));
  var hour = jst.hour;
  if (hour < 5) {
    jst = jst.subtract(const Duration(days: 1));
    hour += 24;
  }
  return (weekday: jst.weekday, time: '${hour.toString().padLeft(2, '0')}:${jst.minute.toString().padLeft(2, '0')}');
}

/// Weekday (Mon 1 … Sun 7) of [moBroadcastSlot].
int? moBroadcastWeekday(String? broadcast, String? begin) => moBroadcastSlot(broadcast, begin)?.weekday;
