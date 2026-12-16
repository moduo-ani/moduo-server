/// Read side of the catalog database: what the `/v1` endpoints return.
///
/// Field names follow Bangumi's snake_case. `poster` is the poster path (`p/{id}/{hash}`) or null. NSFW subjects
/// stay in the database and every item carries `nsfw`. Lists leave them out unless the request
/// asks (`nsfw: true` on the method); a single subject by id is always returned. With
/// [MoCatalog.allowNsfw] off (a deployment switch) they are never returned.
library;

import 'dart:convert';

import 'package:moduo_match/related.dart';
import 'package:sqlite3/sqlite3.dart';

import 'bangumi_data.dart';
import 'people.dart';
import 'story.dart';
import 'studios.dart';

class MoCatalog {
  MoCatalog(this.db, {this.allowNsfw = true, DateTime Function()? clock, this.posterOf}) : _clock = clock ?? DateTime.now;

  final Database db;

  /// NSFW subjects may be returned at all (per request for lists). Off: hidden everywhere.
  final bool allowNsfw;
  final DateTime Function() _clock;

  /// The poster path of a subject (`p/{id}/{hash}`, from auxiliary.db), or null without one.
  final String? Function(int id)? posterOf;

  /// Filter for a list: NSFW only when allowed and asked for.
  String _list(bool nsfw, [String t = 's']) => allowNsfw && nsfw ? '' : ' AND $t.nsfw = 0';

  /// Filter for a lookup by id: NSFW whenever allowed.
  String _single([String t = 's']) => _list(true, t);

  static const _cols = 's.id, s.name, s.name_cn, s.date, s.platform_name, s.eps, s.score, s.rating_total, s.rank, s.collects, s.air_weekday, '
      's.air_begin, s.air_end, s.broadcast, s.summary, s.tags, s.nsfw';

  /// `GET /v1/studios`: the common animation studios (most anime in the five years before the export).
  List<Map<String, Object?>> topStudios() => moStoredTopStudios(db);

  Map<String, String> meta() => {for (final r in db.select('SELECT key, value FROM meta')) r['key'] as String: r['value'] as String};

  /// Original spellings of a subject's other names (not name / name_cn), at most [max]: Bangumi's
  /// first, then bangumi-data's, then the hand-kept ones.
  List<String> aliasesOf(int id, Row s, {int max = 8}) {
    final skip = {s['name'], s['name_cn']};
    return [
      for (final r in db.select(
          "SELECT alias FROM aliases WHERE subject_id = ? AND kind NOT IN ('name', 'name_cn') "
          "ORDER BY CASE source WHEN 'bangumi' THEN 0 WHEN 'bangumi-data' THEN 1 ELSE 2 END, id",
          [id]))
        if (!skip.contains(r['alias'])) r['alias'] as String,
    ].take(max).toList();
  }

  /// The fields shared by search results and lists.
  Map<String, Object?> brief(Row s, {bool withAliases = true}) {
    final id = s['id'] as int;
    return {
      'id': id,
      'name': s['name'],
      'name_cn': s['name_cn'],
      if (withAliases) 'aliases': aliasesOf(id, s),
      'date': s['date'],
      'platform': s['platform_name'],
      'eps': s['eps'],
      'score': s['score'],
      'rank': s['rank'],
      'rating_total': s['rating_total'],
      'poster': posterOf?.call(id),
      'nsfw': s['nsfw'] == 1,
    };
  }

  Row? _row(int id) {
    final rows = db.select('SELECT $_cols FROM subjects s WHERE s.id = ?${_single()}', [id]);
    return rows.isEmpty ? null : rows.first;
  }

  /// Whether the subject is airing now (used for shorter cache times).
  bool isAiring(Row s) {
    final now = _clock().toUtc();
    final begin = DateTime.tryParse((s['air_begin'] as String?) ?? '');
    final end = DateTime.tryParse((s['air_end'] as String?) ?? '');
    if (begin != null && !begin.isAfter(now) && (end == null || !end.isBefore(now))) return true;
    final from = _day(now.subtract(const Duration(days: 10))), to = _day(now.add(const Duration(days: 10)));
    return db.select('SELECT 1 FROM episodes WHERE subject_id = ? AND type = 0 AND airdate BETWEEN ? AND ? LIMIT 1', [s['id'], from, to]).isNotEmpty;
  }

  /// `GET /v1/subjects/{id}`; null when unknown (or NSFW with [allowNsfw] off).
  ///
  /// `relations` items carry what the series page shows (platform, date, eps, poster) besides the
  /// relation. With [withSeries] the body also has `main_story`, `series` (the main-story line) and
  /// `related` (everything laid out for the series page), see [_related]. [withSeries] off skips
  /// them (matching reads subjects many times and never looks at them).
  ({Map<String, Object?> body, bool airing})? subject(int id, {bool withSeries = true}) {
    final s = _row(id);
    if (s == null) return null;
    final relations = [
      for (final r in db.select(
          'SELECT r.related_id, r.relation_type, t.name, t.name_cn, t.nsfw, t.platform_name, t.date, t.eps FROM relations r '
          'JOIN subjects t ON t.id = r.related_id '
          'WHERE r.subject_id = ?${_single('t')} ORDER BY r.ord, r.related_id',
          [id]))
        {
          'id': r['related_id'],
          'relation_type': r['relation_type'],
          'relation': moRelationLabels[r['relation_type']] ?? '其他',
          'name': r['name'],
          'name_cn': r['name_cn'],
          'nsfw': r['nsfw'] == 1,
          'platform': r['platform_name'],
          'date': r['date'],
          'eps': r['eps'],
          'poster': posterOf?.call(r['related_id'] as int),
        },
    ];
    final sites = {for (final r in db.select('SELECT site, site_id FROM sites WHERE subject_id = ? ORDER BY site', [id])) r['site'] as String: r['site_id']};
    final x = db.select('SELECT rating_count, wish, collect, doing, on_hold, dropped, season, source_type FROM subjects WHERE id = ?', [id]).first;
    final ratingCount = (jsonDecode(x['rating_count'] as String) as List).cast<int>();
    return (
      body: {
        ...brief(s),
        'summary': s['summary'],
        'air_weekday': s['air_weekday'],
        'air_time': moAirTime(s['broadcast'] as String?, s['air_begin'] as String?),
        'tags': jsonDecode(s['tags'] as String),
        'rank': s['rank'],
        'collects': s['collects'],
        'rating_count': {for (var k = 0; k < 10; k++) '${k + 1}': k < ratingCount.length ? ratingCount[k] : 0},
        'collection': {'wish': x['wish'], 'collect': x['collect'], 'doing': x['doing'], 'on_hold': x['on_hold'], 'dropped': x['dropped']},
        'season': x['season'],
        'source_type': x['source_type'],
        'source_type_name': moSourceTypeNames[x['source_type']],
        'directors': credits(id, 'director'),
        'studios': credits(id, 'studio'),
        'relations': relations,
        if (withSeries) ..._related(id, relations),
        'sites': sites,
        'source_url': 'https://bgm.tv/subject/$id',
      },
      airing: isAiring(s),
    );
  }

  /// How many subjects the walk for the series page's layout collects (main stories are then
  /// capped at [moSeriesMax]).
  static const _walkMax = 40;

  /// Breadth-first along prequel (2) and sequel (3) relations from [start] (itself first), both
  /// directions as Bangumi records them on each subject, at most [max] subjects, each once.
  List<int> _walk(int start, [int max = _walkMax]) {
    final seen = <int>{start};
    final queue = <int>[start];
    final step = db.prepare('SELECT related_id FROM relations WHERE subject_id = ? AND relation_type IN (2, 3) ORDER BY ord, related_id');
    try {
      for (var i = 0; i < queue.length && seen.length < max; i++) {
        for (final r in step.select([queue[i]])) {
          final next = r['related_id'] as int;
          if (seen.length >= max) break;
          if (seen.add(next)) queue.add(next);
        }
      }
    } finally {
      step.dispose();
    }
    return queue;
  }

  /// Brief rows of [ids] (NSFW by the lookup-by-id rule), keyed by id.
  Map<int, Row> _lineRows(Iterable<int> ids) {
    final want = ids.toSet().toList();
    if (want.isEmpty) return const {};
    return {
      for (final r in db.select(
          'SELECT s.id, s.name, s.name_cn, s.platform_name, s.date, s.eps, s.nsfw FROM subjects s '
          'WHERE s.id IN (${List.filled(want.length, '?').join(',')})${_single()}',
          want))
        r['id'] as int: r,
    };
  }

  Map<String, Object?> _lineJson(Row r) => {
        'id': r['id'],
        'name': r['name'],
        'name_cn': r['name_cn'],
        'platform': r['platform_name'],
        'date': r['date'],
        'eps': r['eps'],
        'poster': posterOf?.call(r['id'] as int),
        'nsfw': r['nsfw'] == 1,
      };

  static MoRelatedItem _item(Map<String, Object?> m) => MoRelatedItem(
        id: m['id'] as int,
        relation: (m['relation'] as String?) ?? '',
        name: (m['name'] as String?) ?? '',
        nameCn: (m['name_cn'] as String?) ?? '',
        platform: (m['platform'] as String?) ?? '',
        date: m['date'] as String?,
        eps: (m['eps'] as int?) ?? 0,
        nsfw: m['nsfw'] == true,
      );

  /// The series page's part of a subject. Relations stay Bangumi's (`relations` is untouched and every
  /// `related` item keeps Bangumi's relation name); what is added only says where to show each one:
  ///
  /// - `series`: the whole prequel / sequel line through this subject (itself included), as Bangumi
  ///   records it: breadth-first, at most [moSeriesMax], sorted by first-air date. Unchanged meaning.
  /// - `main_story`: whether this subject is a main story ([moNotMainStory]) — display grouping only.
  /// - `related`: [moRelatedLayout] — in page order, each with its display `group`. For a subject
  ///   that is not a main story the `main` group is the line of the main story it belongs to,
  ///   found only through relations Bangumi records ([MoStoryJudge.parentOf]); none when there is none.
  ///
  /// NSFW subjects follow the lookup-by-id rule.
  Map<String, Object?> _related(int id, List<Map<String, Object?>> relations) {
    final ownLine = _walk(id, moSeriesMax);
    final ownRows = _lineRows(ownLine);
    final series = [for (final l in ownLine) if (ownRows[l] case final r?) _lineJson(r)]..sort((a, b) => moRelatedCompare(_item(a), _item(b)));

    final judge = MoStoryJudge(db);
    final main = judge.isMain(id);
    final anchor = main ? id : judge.parentOf(id, _walk);
    final walked = anchor == null ? const <int>[] : _walk(anchor);
    final lineIds = [for (final w in walked) if (judge.isMain(w)) w].take(moSeriesMax).toList();
    final restIds = [for (final w in walked) if (w != id && !judge.isMain(w)) w];
    final rows = _lineRows([...lineIds, ...restIds]);
    final line = [for (final l in lineIds) if (rows[l] case final r?) _item(_lineJson(r))];
    final rest = [for (final l in restIds) if (rows[l] case final r?) _item(_lineJson(r))];
    final direct = [for (final r in relations) _item(r)];
    final layout = moRelatedLayout(
      subjectId: id,
      currentIsMain: main,
      line: line,
      lineRest: rest,
      relations: direct,
      mainIds: {for (final r in direct) if (judge.isMain(r.id)) r.id},
      facts: {for (final r in [...direct, ...rest]) if (judge.facts(r.id) case final f?) r.id: f},
    );
    return {
      'main_story': main,
      'series': series,
      'related': [
        for (final i in layout)
          {
            'id': i.id,
            'name': i.name,
            'name_cn': i.nameCn,
            'platform': i.platform.isEmpty ? null : i.platform,
            'date': i.date,
            'eps': i.eps > 0 ? i.eps : null,
            'poster': posterOf?.call(i.id),
            'nsfw': i.nsfw,
            'relation': i.relation.isEmpty ? null : i.relation,
            'group': i.group,
          },
      ],
    };
  }

  /// `POST /v1/subjects/batch`: brief items in the order asked; unknown ids (and NSFW ones unless
  /// [nsfw]) are left out.
  List<Map<String, Object?>> batch(List<int> ids, {bool nsfw = false}) {
    if (ids.isEmpty) return const [];
    final rows = {
      for (final r in db.select('SELECT $_cols FROM subjects s WHERE s.id IN (${List.filled(ids.length, '?').join(',')})${_list(nsfw)}', ids))
        r['id'] as int: r,
    };
    return [for (final id in ids) if (rows[id] case final r?) brief(r, withAliases: false)];
  }

  /// `GET /v1/subjects/{id}/episodes`; null when the subject is unknown.
  /// [type] null: all types.
  ({List<Map<String, Object?>> items, bool airing})? episodes(int id, {int? type = 0}) {
    final s = _row(id);
    if (s == null) return null;
    return (
      items: [
        for (final r in db.select(
            'SELECT id, type, sort, ep, name, name_cn, airdate, duration FROM episodes WHERE subject_id = ?${type == null ? '' : ' AND type = ?'} '
            'ORDER BY type, sort, id',
            [id, if (type != null) type]))
          {
            'id': r['id'],
            'type': r['type'],
            'sort': _num(r['sort']),
            'ep': _num(r['ep']),
            'name': r['name'],
            'name_cn': r['name_cn'],
            'airdate': r['airdate'],
            'duration': r['duration'],
          },
      ],
      airing: isAiring(s),
    );
  }

  /// `GET /v1/calendar`: subjects airing now, by weekday (Japan time, Mon 1 … Sun 7).
  ///
  /// Without Bangumi's own calendar, "airing" means: bangumi-data says the run covers today, or a
  /// main episode airs within ten days of today. The weekday comes from bangumi-data, then the
  /// infobox, then the weekday of the latest such episode.
  List<Map<String, Object?>> calendar({bool nsfw = false}) {
    final now = _clock().toUtc();
    final nowIso = now.toIso8601String();
    final from = _day(now.subtract(const Duration(days: 10))), to = _day(now.add(const Duration(days: 10)));
    final rows = db.select('''
SELECT $_cols, (SELECT MAX(e.airdate) FROM episodes e WHERE e.subject_id = s.id AND e.type = 0 AND e.airdate BETWEEN ? AND ?) AS near
FROM subjects s
WHERE ((s.air_begin IS NOT NULL AND s.air_begin <= ? AND (s.air_end IS NULL OR s.air_end >= ?))
   OR EXISTS (SELECT 1 FROM episodes e WHERE e.subject_id = s.id AND e.type = 0 AND e.airdate BETWEEN ? AND ?))${_list(nsfw)}
ORDER BY s.collects DESC''', [from, to, nowIso, nowIso, from, to]);
    final days = {for (var d = 1; d <= 7; d++) d: <Map<String, Object?>>[]};
    for (final s in rows) {
      var wd = s['air_weekday'] as int?;
      if (wd == null && s['near'] is String) wd = DateTime.tryParse(s['near'] as String)?.weekday;
      if (wd == null) continue;
      days[wd]!.add({
        ...brief(s, withAliases: false),
        'air_time': moAirTime(s['broadcast'] as String?, s['air_begin'] as String?),
        'collects': s['collects'],
      });
    }
    return [for (final e in days.entries) {'weekday': e.key, 'items': e.value}];
  }

  /// `GET /v1/seasons/{year}-{month}`: subjects whose season ([moSeasonOf] of the first-air date) is
  /// [year]-[month] (1 / 4 / 7 / 10). [sort] `popular` (collections) or `date`.
  List<Map<String, Object?>> season(int year, int month, {String? platform, String sort = 'popular', int limit = 100, int offset = 0, bool nsfw = false}) {
    final args = <Object?>['$year-${month.toString().padLeft(2, '0')}'];
    var where = 's.season = ?${_list(nsfw)}';
    if (platform != null) {
      where += ' AND s.platform_name = ?';
      args.add(platform);
    }
    final order = sort == 'date' ? 's.date ASC, s.collects DESC' : 's.collects DESC, s.date ASC';
    args
      ..add(limit)
      ..add(offset);
    return [for (final s in db.select('SELECT $_cols FROM subjects s WHERE $where ORDER BY $order LIMIT ? OFFSET ?', args)) brief(s, withAliases: false)];
  }

  /// `GET /v1/browse`: anime by first-air date range, platform and tags (all of them), sorted by
  /// rank (ranked first, then collections), date or collections. Returns the page and the total.
  ({List<Map<String, Object?>> items, int total}) browse({
    String? from,
    String? before,
    String? platform,
    List<String> tags = const [],
    String? studio,
    String? sourceType,
    String? season,
    String sort = 'rank',
    int limit = 50,
    int offset = 0,
    bool nsfw = false,
  }) {
    final where = <String>['1 = 1${_list(nsfw)}'];
    final args = <Object?>[];
    if (studio != null) {
      final sid = int.tryParse(studio);
      if (sid != null) {
        where.add("EXISTS (SELECT 1 FROM subject_credits c WHERE c.subject_id = s.id AND c.kind = 'studio' AND c.person_id = ?)");
        args.add(sid);
      } else {
        where.add("EXISTS (SELECT 1 FROM subject_credits c WHERE c.subject_id = s.id AND c.kind = 'studio' AND (c.name = ? COLLATE NOCASE OR c.name_cn = ?))");
        args
          ..add(studio)
          ..add(studio);
      }
    }
    if (sourceType != null) {
      // 小说改 includes light novels; light_novel alone is only those.
      if (sourceType == 'novel') {
        where.add("s.source_type IN ('novel', 'light_novel')");
      } else {
        where.add('s.source_type = ?');
        args.add(sourceType);
      }
    }
    if (season != null) {
      where.add('s.season = ?');
      args.add(season);
    }
    if (from != null) {
      where.add('s.date >= ?');
      args.add(from);
    }
    if (before != null) {
      where.add('s.date < ?');
      args.add(before);
    }
    if (platform != null) {
      where.add('s.platform_name = ?');
      args.add(platform);
    }
    for (final t in tags) {
      where.add("EXISTS (SELECT 1 FROM json_each(s.tags) j WHERE json_extract(j.value, '\$.name') = ?)");
      args.add(t);
    }
    final w = where.join(' AND ');
    final total = db.select('SELECT COUNT(*) AS n FROM subjects s WHERE $w', args).first['n'] as int;
    final order = switch (sort) {
      'date' => 's.date IS NULL, s.date ASC, s.collects DESC, s.id',
      'popular' => 's.collects DESC, s.id',
      _ => 's.rank IS NULL, s.rank ASC, s.collects DESC, s.id',
    };
    final rows = db.select('SELECT $_cols FROM subjects s WHERE $w ORDER BY $order LIMIT ? OFFSET ?', [...args, limit, offset]);
    return (items: [for (final s in rows) brief(s, withAliases: false)], total: total);
  }

  /// A subject's directors or studios ([kind] `director` / `studio`): persons credited with the job, or
  /// the names the infobox gives (`id` null) when no person is.
  List<Map<String, Object?>> credits(int subjectId, String kind) => [
        for (final r in db.select('SELECT person_id, name, name_cn FROM subject_credits WHERE subject_id = ? AND kind = ? ORDER BY ord', [subjectId, kind]))
          {'id': r['person_id'], 'name': r['name'], 'name_cn': r['name_cn']},
      ];

  static Map<String, Object?> _personRef(Row r, [String p = 'p']) => {'id': r['${p}_id'], 'name': r['${p}_name'], 'name_cn': r['${p}_name_cn']};

  /// `GET /v1/subjects/{id}/characters`: the characters of a subject (main characters first, then by
  /// Bangumi's order) with who voices them in it; null when the subject is unknown.
  List<Map<String, Object?>>? characters(int subjectId) {
    if (_row(subjectId) == null) return null;
    final actors = <int, List<Map<String, Object?>>>{};
    for (final r in db.select(
        'SELECT k.character_id, k.type, p.id AS p_id, p.name AS p_name, p.name_cn AS p_name_cn FROM character_casts k '
        'JOIN persons p ON p.id = k.person_id WHERE k.subject_id = ? ORDER BY k.type, p.collects DESC, p.id',
        [subjectId])) {
      (actors[r['character_id'] as int] ??= []).add({..._personRef(r), 'type': r['type']});
    }
    return [
      for (final r in db.select(
          'SELECT c.id, c.name, c.name_cn, c.role, sc.type FROM subject_characters sc JOIN characters c ON c.id = sc.character_id '
          'WHERE sc.subject_id = ? ORDER BY sc.type, sc.ord, c.id',
          [subjectId]))
        {
          'id': r['id'],
          'name': r['name'],
          'name_cn': r['name_cn'],
          'role': r['role'],
          'role_name': moCharacterRoles[r['role']],
          'relation_type': r['type'],
          'relation': moCharacterRelations[r['type']],
          'actors': actors[r['id']] ?? const [],
        },
    ];
  }

  /// How many works and voiced roles a person or character page lists at most.
  static const peopleListMax = 50;

  /// `GET /v1/persons/{id}`: the person and, at most [peopleListMax] each, the anime they worked on (with
  /// their jobs, most collected first) and the characters they voice. Lists follow the list rule for
  /// NSFW subjects. Null when unknown, or (with [allowNsfw] off) when all their anime are NSFW.
  Map<String, Object?>? person(int id, {bool nsfw = false}) {
    final rows = db.select('SELECT * FROM persons WHERE id = ?', [id]);
    if (rows.isEmpty) return null;
    if (!allowNsfw && !_anyVisible('SELECT subject_id FROM subject_persons WHERE person_id = ? UNION SELECT subject_id FROM character_casts WHERE person_id = ?', [id, id])) {
      return null;
    }
    final p = rows.first;
    final worksTotal = db.select(
        'SELECT COUNT(DISTINCT x.subject_id) AS n FROM subject_persons x JOIN subjects s ON s.id = x.subject_id WHERE x.person_id = ?${_list(nsfw)}',
        [id]).first['n'] as int;
    final works = db.select(
        'SELECT s.id, s.name, s.name_cn, s.platform_name, s.date, s.eps, s.nsfw, group_concat(x.position) AS positions FROM subject_persons x '
        'JOIN subjects s ON s.id = x.subject_id WHERE x.person_id = ?${_list(nsfw)} '
        'GROUP BY s.id ORDER BY s.collects DESC, s.id LIMIT ?',
        [id, peopleListMax]);
    final rolesTotal = db.select(
        'SELECT COUNT(*) AS n FROM character_casts k JOIN subjects s ON s.id = k.subject_id WHERE k.person_id = ?${_list(nsfw)}', [id]).first['n'] as int;
    final roles = db.select(
        'SELECT c.id AS c_id, c.name AS c_name, c.name_cn AS c_name_cn, s.id AS s_id, s.name AS s_name, s.name_cn AS s_name_cn, s.nsfw AS s_nsfw, '
        'sc.type AS relation_type FROM character_casts k JOIN characters c ON c.id = k.character_id JOIN subjects s ON s.id = k.subject_id '
        'LEFT JOIN subject_characters sc ON sc.subject_id = k.subject_id AND sc.character_id = k.character_id '
        'WHERE k.person_id = ?${_list(nsfw)} ORDER BY s.collects DESC, s.id, c.id LIMIT ?',
        [id, peopleListMax]);
    final career = (jsonDecode(p['career'] as String) as List).cast<String>();
    return {
      'id': id,
      'name': p['name'],
      'name_cn': p['name_cn'],
      'aliases': jsonDecode(p['aliases'] as String),
      'type': p['type'],
      'type_name': moPersonTypes[p['type']],
      'career': career,
      'career_names': [for (final c in career) moCareerNames[c] ?? c],
      'gender': p['gender'],
      'birthday': p['birthday'],
      'birth_year': p['birth_year'],
      'birth_month': p['birth_month'],
      'birth_day': p['birth_day'],
      'blood_type': p['blood_type'],
      'height': p['height'],
      'summary': p['summary'],
      'collects': p['collects'],
      'works_total': worksTotal,
      'works': [
        for (final w in works)
          {
            'id': w['id'],
            'name': w['name'],
            'name_cn': w['name_cn'],
            'platform': w['platform_name'],
            'date': w['date'],
            'eps': w['eps'],
            'poster': posterOf?.call(w['id'] as int),
            'nsfw': w['nsfw'] == 1,
            'positions': [
              for (final pos in ((w['positions'] as String).split(',').map(int.parse).toSet().toList()..sort()))
                {'position': pos, 'name': moStaffPositions[pos] ?? '其他'},
            ],
          },
      ],
      'roles_total': rolesTotal,
      'roles': [
        for (final r in roles)
          {
            'character': {'id': r['c_id'], 'name': r['c_name'], 'name_cn': r['c_name_cn']},
            'subject': {'id': r['s_id'], 'name': r['s_name'], 'name_cn': r['s_name_cn'], 'nsfw': r['s_nsfw'] == 1},
            'relation_type': r['relation_type'],
            'relation': moCharacterRelations[r['relation_type']],
          },
      ],
      'source_url': 'https://bgm.tv/person/$id',
    };
  }

  /// `GET /v1/characters/{id}`: the character and the anime it appears in (with its relation there and who
  /// voices it), most collected first, at most [peopleListMax]. NSFW subjects follow the list rule; null
  /// when unknown, or (with [allowNsfw] off) when it only appears in NSFW anime.
  Map<String, Object?>? character(int id, {bool nsfw = false}) {
    final rows = db.select('SELECT * FROM characters WHERE id = ?', [id]);
    if (rows.isEmpty) return null;
    if (!allowNsfw && !_anyVisible('SELECT subject_id FROM subject_characters WHERE character_id = ?', [id])) return null;
    final c = rows.first;
    final actors = <int, List<Map<String, Object?>>>{};
    for (final r in db.select(
        'SELECT k.subject_id, k.type, p.id AS p_id, p.name AS p_name, p.name_cn AS p_name_cn FROM character_casts k '
        'JOIN persons p ON p.id = k.person_id WHERE k.character_id = ? ORDER BY k.type, p.collects DESC, p.id',
        [id])) {
      (actors[r['subject_id'] as int] ??= []).add({..._personRef(r), 'type': r['type']});
    }
    final subjects = db.select(
        'SELECT s.id, s.name, s.name_cn, s.platform_name, s.date, s.eps, s.nsfw, sc.type FROM subject_characters sc JOIN subjects s ON s.id = sc.subject_id '
        'WHERE sc.character_id = ?${_list(nsfw)} ORDER BY s.collects DESC, s.id LIMIT ?',
        [id, peopleListMax]);
    final total = db.select(
        'SELECT COUNT(*) AS n FROM subject_characters sc JOIN subjects s ON s.id = sc.subject_id WHERE sc.character_id = ?${_list(nsfw)}', [id]).first['n'] as int;
    return {
      'id': id,
      'name': c['name'],
      'name_cn': c['name_cn'],
      'aliases': jsonDecode(c['aliases'] as String),
      'role': c['role'],
      'role_name': moCharacterRoles[c['role']],
      'gender': c['gender'],
      'birthday': c['birthday'],
      'birth_year': c['birth_year'],
      'birth_month': c['birth_month'],
      'birth_day': c['birth_day'],
      'blood_type': c['blood_type'],
      'height': c['height'],
      'weight': c['weight'],
      'bwh': c['bwh'],
      'summary': c['summary'],
      'collects': c['collects'],
      'subjects_total': total,
      'subjects': [
        for (final s in subjects)
          {
            'id': s['id'],
            'name': s['name'],
            'name_cn': s['name_cn'],
            'platform': s['platform_name'],
            'date': s['date'],
            'eps': s['eps'],
            'poster': posterOf?.call(s['id'] as int),
            'nsfw': s['nsfw'] == 1,
            'relation_type': s['type'],
            'relation': moCharacterRelations[s['type']],
            'actors': actors[s['id']] ?? const [],
          },
      ],
      'source_url': 'https://bgm.tv/character/$id',
    };
  }

  /// Whether any subject the query returns is not NSFW.
  bool _anyVisible(String subjectIds, List<Object?> args) =>
      db.select('SELECT 1 FROM subjects s WHERE s.id IN ($subjectIds) AND s.nsfw = 0 LIMIT 1', args).isNotEmpty;

  /// `GET /v1/sites/{site}/{site_id}` → Bangumi subject id, or null.
  int? siteToSubject(String site, String siteId) {
    final rows = db.select(
        'SELECT x.subject_id FROM sites x JOIN subjects s ON s.id = x.subject_id WHERE x.site = ? AND x.site_id = ?${_single()} ORDER BY x.subject_id LIMIT 1',
        [site, siteId]);
    return rows.isEmpty ? null : rows.first['subject_id'] as int;
  }

  static Object? _num(Object? v) => v is double && v == v.roundToDouble() ? v.toInt() : v;
  static String _day(DateTime t) => t.toIso8601String().substring(0, 10);
}

/// Broadcast time in Japan time (`23:00`, late night past 24 like `25:30`) from bangumi-data, or null.
/// Bangumi relation types between anime subjects (`relations.relation_type`) → the label the
/// official API uses (`/v0/subjects/{id}/subjects` `relation`).
const moRelationLabels = {
  1: '改编',
  2: '前传',
  3: '续集',
  4: '总集篇',
  5: '全集',
  6: '番外篇',
  7: '角色出演',
  8: '相同世界观',
  9: '不同世界观',
  10: '不同演绎',
  11: '衍生',
  12: '主线故事',
  14: '联动',
  99: '其他',
};

String? moAirTime(String? broadcast, String? begin) => moBroadcastSlot(broadcast, begin)?.time;
