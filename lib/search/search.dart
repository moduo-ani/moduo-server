/// Catalog search: normalize the query, recall in four tiers —
/// exact, prefix, contains, trigram-similar — then rank by tier, similarity, season match,
/// collection count and date. Used by the command line and by `/v1/search`.
library;

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

enum MoMatchTier { exact, prefix, contains, similar }

class MoSearchHit {
  MoSearchHit({
    required this.id,
    required this.name,
    required this.nameCn,
    required this.date,
    required this.platform,
    required this.collects,
    required this.tier,
    required this.similarity,
    required this.alias,
    required this.seasonMatch,
    this.nsfw = false,
  });
  final int id;
  final String name;
  final String nameCn;
  final String? date;
  final String? platform;
  final int collects;
  final MoMatchTier tier;
  final double similarity;

  /// The alias that matched (original spelling).
  final String alias;

  /// Query and alias carry the same season marker (or neither has one).
  final bool seasonMatch;

  /// Marked NSFW in the catalog.
  final bool nsfw;
}

class MoCatalogSearch {
  MoCatalogSearch(this.db, {this.normalizer = const MoNormalizer()});
  final Database db;
  final MoNormalizer normalizer;

  /// Below this share of shared trigrams a fuzzy candidate is dropped.
  static const minSimilarity = 0.5;

  List<MoSearchHit> search(String query, {int limit = 10}) => this.query(query, limit: limit).hits;

  /// Ranked hits [offset]..[offset]+[limit] and the total number of matching subjects.
  /// [platforms] keeps only those platform names (TV / OVA / 剧场版 / WEB / 其他); [includeNsfw]
  /// false drops subjects marked NSFW — after ranking, so the other hits keep the same order
  /// either way. [yearFrom] / [yearTo] keep subjects first aired in that range (or undated).
  ({List<MoSearchHit> hits, int total, MoNormalized normalized}) query(String query,
      {int limit = 10, int offset = 0, Set<String>? platforms, bool includeNsfw = true, int? yearFrom, int? yearTo}) {
    final q = normalizer.normalize(query);
    if (q.text.isEmpty) return (hits: const <MoSearchHit>[], total: 0, normalized: q);
    // alias row id → (tier, similarity)
    final found = <int, ({int subject, String alias, String norm, int? season, MoMatchTier tier, double sim})>{};
    // The query's trigrams, worked out once: up to 2000 candidates are compared with them.
    late final grams = moTrigrams(_stripSeason(q.text));
    double similarity(String norm) {
      if (grams.isEmpty) return 0;
      final c = moTrigrams(_stripSeason(norm));
      return grams.where(c.contains).length / grams.length;
    }

    void take(ResultSet rows, MoMatchTier tier) {
      for (final r in rows) {
        final id = r['id'] as int;
        if (found.containsKey(id)) continue;
        final norm = r['norm'] as String;
        // 相似度不算季数标记（「季2」）：季数单独参与排序，不然错一个字加上季数，三元组就少了一大半。
        final sim = tier == MoMatchTier.exact ? 1.0 : similarity(norm);
        found[id] = (subject: r['subject_id'] as int, alias: r['alias'] as String, norm: norm, season: r['season'] as int?, tier: tier, sim: sim);
      }
    }

    const cols = 'a.id, a.subject_id, a.alias, a.norm, a.season';
    take(db.select('SELECT $cols FROM aliases a WHERE a.norm = ?', [q.text]), MoMatchTier.exact);
    take(db.select('SELECT $cols FROM aliases a WHERE a.norm > ? AND a.norm < ? LIMIT 200', [q.text, '${q.text}\u{10FFFF}']), MoMatchTier.prefix);
    final runes = q.text.runes.length;
    if (runes < 3) {
      // Trigram cannot see words shorter than three characters: scan (the alias table is small).
      take(db.select('SELECT $cols FROM aliases a WHERE instr(a.norm, ?) > 0 LIMIT 500', [q.text]), MoMatchTier.contains);
    } else {
      take(db.select('SELECT $cols FROM alias_fts f JOIN aliases a ON a.id = f.rowid WHERE alias_fts MATCH ? LIMIT 500', [_phrase(q.text)]),
          MoMatchTier.contains);
      final any = moTrigrams(q.text).map(_phrase).join(' OR ');
      take(db.select('SELECT $cols FROM alias_fts f JOIN aliases a ON a.id = f.rowid WHERE alias_fts MATCH ? LIMIT 2000', [any]),
          MoMatchTier.similar);
    }

    // Best alias per subject.
    final best = <int, ({String alias, int? season, MoMatchTier tier, double sim})>{};
    for (final f in found.values) {
      if (f.tier == MoMatchTier.similar && f.sim < minSimilarity) continue;
      final old = best[f.subject];
      if (old == null || f.tier.index < old.tier.index || (f.tier == old.tier && f.sim > old.sim)) {
        best[f.subject] = (alias: f.alias, season: f.season, tier: f.tier, sim: f.sim);
      }
    }
    if (best.isEmpty) return (hits: const <MoSearchHit>[], total: 0, normalized: q);
    final ids = best.keys.toList();
    final info = <int, Row>{};
    for (var i = 0; i < ids.length; i += 500) {
      final chunk = ids.sublist(i, i + 500 > ids.length ? ids.length : i + 500);
      for (final r in db.select(
          'SELECT id, name, name_cn, date, platform_name, collects, nsfw FROM subjects WHERE id IN (${List.filled(chunk.length, '?').join(',')})', chunk)) {
        if (platforms != null && !platforms.contains(r['platform_name'])) continue;
        info[r['id'] as int] = r;
      }
    }
    final hits = [
      for (final e in best.entries)
        if (info[e.key] case final r?)
          MoSearchHit(
            id: e.key,
            name: r['name'] as String,
            nameCn: r['name_cn'] as String,
            date: r['date'] as String?,
            platform: r['platform_name'] as String?,
            collects: r['collects'] as int,
            tier: e.value.tier,
            similarity: e.value.sim,
            alias: e.value.alias,
            seasonMatch: e.value.season == q.season,
            nsfw: r['nsfw'] == 1,
          ),
    ]..sort((a, b) {
        if (a.tier != b.tier) return a.tier.index - b.tier.index;
        final s = b.similarity.compareTo(a.similarity);
        if (s != 0 && (a.similarity - b.similarity).abs() > 0.05) return s;
        if (a.seasonMatch != b.seasonMatch) return a.seasonMatch ? -1 : 1;
        if (a.collects != b.collects) return b.collects - a.collects;
        if (a.date != b.date) return (b.date ?? '').compareTo(a.date ?? '');
        return a.id - b.id;
      });
    // 先排好全部再去掉 NSFW：带不带它们，其余条目的先后都一样（相似度那一步不是严格的全序）。
    // 年份范围（识别时按文件夹里的年份缩小）也在排好以后筛：不影响其余条目的先后。没有日期的留着。
    bool inYears(MoSearchHit h) {
      final y = h.date == null || h.date!.length < 4 ? null : int.tryParse(h.date!.substring(0, 4));
      return y == null || ((yearFrom == null || y >= yearFrom) && (yearTo == null || y <= yearTo));
    }

    final shown = [for (final h in hits) if ((includeNsfw || !h.nsfw) && inYears(h)) h];
    return (hits: shown.skip(offset).take(limit).toList(), total: shown.length, normalized: q);
  }

  static String _phrase(String s) => '"${s.replaceAll('"', '""')}"';

  static final _season = RegExp(MoNormalizer.seasonMarker + r'\d+');
  static String _stripSeason(String s) {
    final t = s.replaceAll(_season, '');
    return t.isEmpty ? s : t;
  }
}
