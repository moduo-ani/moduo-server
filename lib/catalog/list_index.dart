/// The columns lists filter and sort by, kept in memory. `/v1/browse` and `/v1/calendar` used to
/// read every subject of the catalog for each request (tens to hundreds of milliseconds, with every
/// other request waiting); from here they pick the ids in well under a millisecond and only read
/// the rows they return.
///
/// Nothing is cached per request, so asking with ever different parameters gains nothing. The
/// daily jobs write to the live catalog: [version] is SQLite's `data_version` when the build began.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

class MoListIndex {
  MoListIndex._(this.version, this._epFrom, this._epTo);

  final int version;

  /// First-run episodes are kept for these dates only (`YYYY-MM-DD`).
  final String _epFrom, _epTo;

  final _id = <int>[], _nsfw = <bool>[], _rank = <int?>[], _collects = <int>[];
  final _date = <String?>[], _platform = <String?>[], _season = <String?>[], _source = <String?>[];
  final _airBegin = <String?>[], _airEnd = <String?>[];
  final _at = <int, int>{};
  final _tags = <String, List<int>>{};
  final _studioId = <int, List<int>>{}, _studioName = <String, List<int>>{}, _studioNameCn = <String, List<int>>{};
  final _episodes = <(int, String)>[];
  late final Map<String, Int32List> _order;

  int get length => _id.length;

  static int versionOf(Database db) => db.select('PRAGMA data_version').first.columnAt(0) as int;

  static MoListIndex build(Database db, DateTime now) {
    final b = begin(db, now);
    for (final _ in b.steps) {}
    return b.index;
  }

  /// The same work in small steps (a few milliseconds each), for building while requests are served.
  /// [index] is complete once [steps] has run to its end.
  static ({MoListIndex index, Iterable<void> steps}) begin(Database db, DateTime now) {
    String day(int d) => now.toUtc().add(Duration(days: d)).toIso8601String().substring(0, 10);
    final x = MoListIndex._(versionOf(db), day(-15), day(45));
    return (index: x, steps: x._fill(db));
  }

  Iterable<void> _fill(Database db) sync* {
    final same = <String, String>{};
    String? one(Object? s) => s == null ? null : same[s as String] ??= s;
    for (var after = -1;;) {
      final rows = db.select(
          'SELECT id, nsfw, rank, collects, date, platform_name, season, source_type, air_begin, air_end, tags FROM subjects WHERE id > ? ORDER BY id LIMIT 500', [after]);
      if (rows.isEmpty) break;
      for (final r in rows) {
        final n = _id.length;
        after = r['id'] as int;
        _at[after] = n;
        _id.add(after);
        _nsfw.add(r['nsfw'] != 0);
        _rank.add(r['rank'] as int?);
        _collects.add(r['collects'] as int);
        _date.add(r['date'] as String?);
        _platform.add(one(r['platform_name']));
        _season.add(one(r['season']));
        _source.add(one(r['source_type']));
        _airBegin.add(r['air_begin'] as String?);
        _airEnd.add(r['air_end'] as String?);
        for (final t in _tagsOf(r['tags'])) {
          if (t is! Map || t['name'] is! String) continue;
          final l = _tags[t['name']] ??= [];
          if (l.isEmpty || l.last != n) l.add(n);
        }
      }
      yield null;
    }
    for (final r in db.select("SELECT subject_id, person_id, name, name_cn FROM subject_credits WHERE kind = 'studio'")) {
      final n = _at[r['subject_id']];
      if (n == null) continue;
      if (r['person_id'] case final int p) (_studioId[p] ??= []).add(n);
      (_studioName[_fold(r['name'] as String)] ??= []).add(n);
      (_studioNameCn[r['name_cn'] as String] ??= []).add(n);
    }
    yield null;
    final last = db.select('SELECT MAX(id) AS n FROM episodes').first['n'] as int? ?? 0;
    const step = 50000;
    for (var from = 0; from <= last; from += step) {
      for (final r in db.select('SELECT subject_id, airdate FROM episodes WHERE id >= ? AND id < ? AND type = 0 AND airdate BETWEEN ? AND ?',
          [from, from + step, _epFrom, _epTo])) {
        _episodes.add((r['subject_id'] as int, r['airdate'] as String));
      }
      yield null;
    }
    int collects(int a, int b) => _collects[b] != _collects[a] ? _collects[b] - _collects[a] : a - b;
    int nullsLast<T extends Comparable<Object>>(T? a, T? b) => a == null ? (b == null ? 0 : 1) : (b == null ? -1 : a.compareTo(b));
    final order = <String, Int32List>{};
    for (final (name, by) in <(String, int Function(int, int))>[
      ('popular', collects),
      ('rank', (a, b) => switch (nullsLast<num>(_rank[a], _rank[b])) { 0 => collects(a, b), final c => c }),
      ('date', (a, b) => switch (nullsLast<String>(_date[a], _date[b])) { 0 => collects(a, b), final c => c }),
    ]) {
      order[name] = Int32List.fromList([for (var i = 0; i < _id.length; i++) i])..sort(by);
      yield null;
    }
    _order = order;
  }

  /// One subject with unreadable tags must not take the whole list (or the server) down.
  static List<Object?> _tagsOf(Object? json) {
    try {
      final v = jsonDecode(json as String);
      return v is List ? v : const [];
    } on Object {
      return const [];
    }
  }

  /// SQLite's NOCASE: only A–Z.
  static String _fold(String s) => s.replaceAllMapped(_upper, (m) => m[0]!.toLowerCase());
  static final _upper = RegExp('[A-Z]+');

  /// The page of ids and how many there are in all.
  ({List<int> ids, int total}) browse({
    String? from,
    String? before,
    String? platform,
    List<String> tags = const [],
    String? studio,
    String? sourceType,
    String? season,
    required String sort,
    required int limit,
    required int offset,
    required bool nsfw,
  }) {
    // How many of the lists asked for (tags, studio) a subject is in.
    var lists = 0;
    final hits = tags.isEmpty && studio == null ? null : Uint8List(length);
    void need(Iterable<int> l) {
      lists++;
      for (final n in l) {
        if (hits![n] == lists - 1) hits[n] = lists;
      }
    }

    tags.forEach((t) => need(_tags[t] ?? const []));
    if (studio != null) {
      final id = int.tryParse(studio);
      need(id != null ? _studioId[id] ?? const [] : [...?_studioName[_fold(studio)], ...?_studioNameCn[studio]]);
    }
    final ids = <int>[];
    var total = 0;
    for (final n in _order[sort] ?? _order['rank']!) {
      if (hits != null && hits[n] != lists) continue;
      if (!nsfw && _nsfw[n]) continue;
      if (platform != null && _platform[n] != platform) continue;
      if (season != null && _season[n] != season) continue;
      // 小说改 includes light novels; light_novel alone is only those.
      if (sourceType != null && _source[n] != sourceType && !(sourceType == 'novel' && _source[n] == 'light_novel')) continue;
      final date = _date[n];
      if (from != null && (date == null || date.compareTo(from) < 0)) continue;
      if (before != null && (date == null || date.compareTo(before) >= 0)) continue;
      if (total >= offset && ids.length < limit) ids.add(_id[n]);
      total++;
    }
    return (ids: ids, total: total);
  }

  /// Whether [from]..[to] lies inside the dates kept.
  bool covers(String from, String to) => from.compareTo(_epFrom) >= 0 && to.compareTo(_epTo) <= 0;

  /// Subjects whose run covers [now] (ISO 8601) or with a first-run episode in [from]..[to], and
  /// the latest such episode's date where there is one.
  Map<int, String?> airing({required String now, required String from, required String to, required bool nsfw}) {
    final near = <int, String>{};
    for (final (s, d) in _episodes) {
      if (d.compareTo(from) < 0 || d.compareTo(to) > 0) continue;
      final old = near[s];
      if (old == null || d.compareTo(old) > 0) near[s] = d;
    }
    return {
      for (var n = 0; n < length; n++)
        if ((nsfw || !_nsfw[n]) &&
            (near.containsKey(_id[n]) || (_airBegin[n] != null && _airBegin[n]!.compareTo(now) <= 0 && (_airEnd[n] == null || _airEnd[n]!.compareTo(now) >= 0))))
          _id[n]: near[_id[n]],
    };
  }
}
