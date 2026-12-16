/// `catalog import`: Bangumi export zip (+ bangumi-data) → `catalog-<dump date>.db`.
///
/// Memory stays flat: the zip members are streamed line by line (see [MoZipReader]); the only
/// thing kept between passes is the set of anime subject ids. The database is written to a
/// temporary file and renamed when everything (including the self-check) has passed.
library;

import 'dart:convert';
import 'dart:io';

import 'package:moduo_protocol/normalize.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'bangumi_data.dart';
import 'check.dart';
import 'aliases.dart';
import 'infobox.dart';
import 'people.dart';
import 'studios.dart';
import 'schema.dart';
import 'zip_lines.dart';

class MoImportOptions {
  const MoImportOptions({
    required this.archive,
    required this.outDir,
    this.bangumiData,
    this.manualAliases,
    this.dumpDate,
    this.normalizer = const MoNormalizer(),
    this.check = const MoCheckOptions(),
    this.log,
  });

  final File archive;
  final Directory outDir;
  final File? bangumiData;

  /// The hand-kept alias table (`data/aliases-manual.tsv`), see [moReadManualAliases].
  final File? manualAliases;

  /// `2026-11-10`; taken from the archive name (`dump-2026-11-10.210405Z.zip`) when null.
  final String? dumpDate;
  final MoNormalizer normalizer;
  final MoCheckOptions check;
  final void Function(String line)? log;
}

class MoImportResult {
  MoImportResult({
    required this.dbFile,
    required this.subjects,
    required this.episodes,
    required this.relations,
    required this.aliases,
    required this.sites,
    required this.bangumiDataMatched,
    required this.elapsed,
    required this.problems,
    this.persons = 0,
    this.characters = 0,
    this.subjectPersons = 0,
    this.subjectCharacters = 0,
    this.casts = 0,
  });
  final File dbFile;
  final int subjects;
  final int episodes;
  final int relations;
  final int aliases;
  final int sites;
  final int bangumiDataMatched;
  final int persons;
  final int characters;
  final int subjectPersons;
  final int subjectCharacters;
  final int casts;
  final Duration elapsed;

  /// Self-check failures; empty means the new database was kept.
  final List<String> problems;
  bool get ok => problems.isEmpty;
}

/// `dump-2026-11-10.210405Z.zip` → `2026-11-10`.
String? moDumpDateOf(String fileName) => RegExp(r'(\d{4}-\d{2}-\d{2})').firstMatch(fileName)?[1];

Future<MoImportResult> moImportCatalog(MoImportOptions o) async {
  final sw = Stopwatch()..start();
  void log(String s) => o.log?.call(s);
  final date = o.dumpDate ?? moDumpDateOf(p.basename(o.archive.path)) ?? 'unknown';
  o.outDir.createSync(recursive: true);
  final finalPath = p.join(o.outDir.path, 'catalog-$date.db');
  final tmpPath = '$finalPath.tmp';
  for (final f in [tmpPath, '$tmpPath-journal']) {
    if (File(f).existsSync()) File(f).deleteSync();
  }
  final zip = await MoZipReader.open(o.archive);
  for (final need in moRequiredMembers) {
    if (!zip.entries.containsKey(need)) throw MoZipFormatException('导出里没有 $need（文件名可能改了）');
  }

  final db = sqlite3.open(tmpPath);
  final problems = <String>[];
  var subjects = 0, episodes = 0, relations = 0, aliases = 0, sites = 0, matched = 0;
  var persons = 0, characters = 0, subjectPersons = 0, subjectCharacters = 0, casts = 0;
  try {
    db.execute('PRAGMA journal_mode = OFF');
    db.execute('PRAGMA synchronous = OFF');
    db.execute('PRAGMA temp_store = MEMORY');
    for (final s in moCatalogSchema) {
      db.execute(s);
    }

    // 1. subjects (type 2) and their aliases. Novels tagged as light novels are noted on the way
    //    (a novel source becomes light_novel when the anime is adapted from one of them).
    final anime = <int>{};
    final lightNovels = <int>{};
    final pending = <int, _Pending>{};
    db.execute('BEGIN');
    final insSubject = db.prepare('INSERT INTO subjects(id, name, name_cn, platform, platform_name, date, eps, air_weekday, summary, '
        'score, rating_total, rank, collects, nsfw, series, tags, meta_tags, rating_count, wish, collect, doing, on_hold, dropped, '
        'season, source_type, source_basis) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)');
    final insAlias = db.prepare("INSERT OR IGNORE INTO aliases(subject_id, alias, norm, kind, season, source) VALUES(?,?,?,?,?,'bangumi')");
    var lines = 0;
    await for (final line in await zip.lines('subject.jsonlines')) {
      lines++;
      // Cheap filter before parsing: anime subjects have "type":2.
      if (!line.contains('"type":2') && !line.contains('"type": 2')) {
        if (line.contains('轻小说') && line.contains('"type":1')) _noteLightNovel(line, lightNovels);
        continue;
      }
      final j = jsonDecode(line) as Map<String, Object?>;
      if (j['type'] != 2) continue;
      final id = (j['id'] as num).toInt();
      final box = MoInfobox.parse(j['infobox'] as String?);
      final name = (j['name'] as String?) ?? '';
      final nameCn = (j['name_cn'] as String?) ?? '';
      final platform = (j['platform'] as num?)?.toInt();
      final fav = (j['favorite'] as Map?)?.cast<String, Object?>() ?? const {};
      final collects = fav.values.whereType<num>().fold<int>(0, (a, v) => a + v.toInt());
      int favOf(String k) => (fav[k] as num?)?.toInt() ?? 0;
      final allTags = j['tags'] as List? ?? const [];
      final tags = [
        for (final t in allTags.take(15))
          if (t is Map && t['name'] is String) {'name': t['name'], 'count': t['count']},
      ];
      final tagCounts = {
        for (final t in allTags)
          if (t is Map && t['name'] is String) t['name'] as String: (t['count'] as num?)?.toInt() ?? 0,
      };
      final metaTags = [for (final m in (j['meta_tags'] as List? ?? const [])) if (m is String) m];
      final scoreDetails = ((j['score_details'] as Map?) ?? const {}).cast<Object?, Object?>();
      final rawDate = (j['date'] as String?)?.trim();
      final date = rawDate == null || rawDate.isEmpty || rawDate == '0000-00-00'
          ? moParseInfoboxDate(box.first('放送开始') ?? box.first('上映年度') ?? box.first('发售日'))
          : rawDate;
      final source = moSourceTypeOf(metaTags: metaTags, tags: tagCounts, original: box.first('原作'));
      pending[id] = _Pending(
        directors: moSplitCredit(box.first('导演') ?? box.first('总导演')),
        studios: moSplitCredit(box.first('动画制作')),
        sourceType: source?.type,
      );
      insSubject.execute([
        id,
        name,
        nameCn,
        platform,
        platform == null ? null : moPlatformNames[platform] ?? '其他',
        date,
        moParseEpisodeCount(box.first('话数')),
        moParseWeekday(box.first('放送星期')),
        (j['summary'] as String?) ?? '',
        (j['score'] as num?)?.toDouble(),
        ((j['score_details'] as Map?) ?? const {}).values.whereType<num>().fold<int>(0, (a, v) => a + v.toInt()),
        (j['rank'] as num?)?.toInt(),
        collects,
        j['nsfw'] == true ? 1 : 0,
        j['series'] == true ? 1 : 0,
        jsonEncode(tags),
        jsonEncode(j['meta_tags'] ?? const []),
        jsonEncode([for (var k = 1; k <= 10; k++) (scoreDetails['$k'] as num?)?.toInt() ?? 0]),
        favOf('wish'),
        favOf('done'),
        favOf('doing'),
        favOf('on_hold'),
        favOf('dropped'),
        moSeasonOf(date),
        source?.type,
        source == null ? null : moSourceBasisName(source.basis),
      ]);
      anime.add(id);
      subjects++;
      final seen = <String>{};
      void addAlias(String? text, String kind) {
        final t = text?.trim() ?? '';
        if (t.isEmpty) return;
        final n = o.normalizer.normalize(t);
        if (n.text.isEmpty || !seen.add(n.text)) return;
        insAlias.execute([id, t, n.text, kind, n.season]);
        aliases++;
      }

      addAlias(nameCn, 'name_cn');
      addAlias(name, 'name');
      for (final v in box.all('中文名')) {
        addAlias(v, 'cn');
      }
      for (final v in box.all('别名')) {
        addAlias(v, 'alias');
      }
      if (subjects % 5000 == 0) log('  条目 $subjects（已读 $lines 行）');
    }
    insSubject.dispose();
    insAlias.dispose();
    db.execute('COMMIT');
    log('条目 $subjects、别名 $aliases（导出里共 $lines 行）');

    // 2. episodes of those subjects.
    db.execute('BEGIN');
    final insEp = db.prepare('INSERT INTO episodes(id, subject_id, type, sort, disc, name, name_cn, airdate, duration) VALUES(?,?,?,?,?,?,?,?,?)');
    await for (final line in await zip.lines('episode.jsonlines')) {
      final sid = _subjectIdOf(line);
      if (sid == null || !anime.contains(sid)) continue;
      final j = jsonDecode(line) as Map<String, Object?>;
      final airdate = (j['airdate'] as String?)?.trim();
      insEp.execute([
        (j['id'] as num).toInt(),
        sid,
        (j['type'] as num?)?.toInt() ?? 0,
        (j['sort'] as num?)?.toDouble() ?? 0,
        (j['disc'] as num?)?.toInt() ?? 0,
        (j['name'] as String?) ?? '',
        (j['name_cn'] as String?) ?? '',
        airdate == null || airdate.isEmpty ? null : airdate,
        (j['duration'] as String?)?.trim(),
      ]);
      episodes++;
      if (episodes % 50000 == 0) log('  章节 $episodes');
    }
    insEp.dispose();
    // ep: the number within the subject for main episodes (Bangumi's `ep`), by sort order.
    db.execute('''
UPDATE episodes SET ep = r.n FROM (
  SELECT id, ROW_NUMBER() OVER (PARTITION BY subject_id ORDER BY sort, id) AS n FROM episodes WHERE type = 0
) AS r WHERE episodes.id = r.id''');
    db.execute('COMMIT');
    log('章节 $episodes');

    // 3. relations between anime subjects.
    db.execute('BEGIN');
    final insRel = db.prepare('INSERT INTO relations(subject_id, related_id, relation_type, ord) VALUES(?,?,?,?)');
    await for (final line in await zip.lines('subject-relations.jsonlines')) {
      final sid = _subjectIdOf(line);
      if (sid == null || !anime.contains(sid)) continue;
      final j = jsonDecode(line) as Map<String, Object?>;
      final rid = (j['related_subject_id'] as num?)?.toInt();
      if (rid != null && lightNovels.contains(rid) && (j['relation_type'] as num?)?.toInt() == 1) pending[sid]?.fromLightNovel = true;
      if (rid == null || !anime.contains(rid)) continue;
      insRel.execute([sid, rid, (j['relation_type'] as num?)?.toInt() ?? 0, (j['order'] as num?)?.toInt() ?? 0]);
      relations++;
    }
    insRel.dispose();
    db.execute('COMMIT');
    log('关系 $relations');

    // 4–8. staff, characters, voice casts, then the persons and characters they need.
    final people = await _importPeople(db, zip, anime, pending, log);
    persons = people.persons;
    characters = people.characters;
    subjectPersons = people.subjectPersons;
    subjectCharacters = people.subjectCharacters;
    casts = people.casts;
    final derived = _deriveSubjectFields(db, pending, people.info);
    log('原作类型：${derived.sources}；有导演的 ${derived.directors}、有制作公司的 ${derived.studios}');

    // 9. bangumi-data: site ids and broadcast times.
    final bd = o.bangumiData;
    if (bd != null) {
      final r = moMergeBangumiData(db, bd.readAsStringSync(), anime, normalizer: o.normalizer);
      sites = r.sites;
      matched = r.matched;
      log('bangumi-data：对上 $matched 部，站点 id $sites 条，新增别名 ${r.aliases} 条');
    }

    // 10. the hand-kept alias table.
    final manual = o.manualAliases;
    if (manual != null) {
      final r = moAddManualAliases(db, moReadManualAliases(manual.readAsStringSync()), anime, o.normalizer);
      log('手工别名：新增 ${r.added} 条${r.unknown.isEmpty ? '' : '，库里没有的条目 ${r.unknown.join('、')}'}');
    }
    aliases = db.select('SELECT COUNT(*) AS n FROM aliases').first['n'] as int;
    final bySource = {for (final r in db.select('SELECT source, COUNT(*) AS n FROM aliases GROUP BY source')) r['source'] as String: r['n'] as int};

    // 11. indexes, FTS, meta.
    for (final s in moCatalogIndexes) {
      db.execute(s);
    }
    final topStudios = moTopStudios(db, date);
    log('常见制作公司（${moTopStudiosSince(date)} 起）：${[for (final s in topStudios) '${s['name']} ${s['works']}'].join('、')}');
    final insMeta = db.prepare('INSERT INTO meta(key, value) VALUES(?, ?)');
    for (final e in {
      'schema_version': '$moCatalogSchemaVersion',
      'dump_date': date,
      'dump_file': p.basename(o.archive.path),
      'imported_at': DateTime.now().toUtc().toIso8601String(),
      'subjects': '$subjects',
      'episodes': '$episodes',
      'relations': '$relations',
      'aliases': '$aliases',
      for (final e in bySource.entries) 'aliases_${e.key}': '${e.value}',
      'sites': '$sites',
      'persons': '$persons',
      'characters': '$characters',
      'subject_persons': '$subjectPersons',
      'subject_characters': '$subjectCharacters',
      'character_casts': '$casts',
      'source_types': jsonEncode(derived.sources),
      'subjects_with_directors': '${derived.directors}',
      'subjects_with_studios': '${derived.studios}',
      'top_studios': jsonEncode(topStudios),
      'bangumi_data': bd == null ? 'none' : p.basename(bd.path),
      't2s': o.normalizer.t2s.isEmpty ? 'none' : '${o.normalizer.t2s.length}',
      'attribution': '条目、章节、人物和角色资料来自 Bangumi 番组计划（https://bgm.tv/），CC BY-SA 3.0；经过筛选、格式转换和归一化。'
          '站点 id 对照和部分别名来自 bangumi-data（https://github.com/bangumi-data/bangumi-data），CC BY 4.0。',
    }.entries) {
      insMeta.execute([e.key, e.value]);
    }
    insMeta.dispose();

    problems.addAll(moCheckCatalog(db, o.check));
    db.execute('ANALYZE');
  } finally {
    db.dispose();
  }
  if (problems.isEmpty) {
    if (File(finalPath).existsSync()) File(finalPath).deleteSync();
    File(tmpPath).renameSync(finalPath);
  } else {
    log('自检没通过，新库没有换上：${problems.join('；')}');
  }
  sw.stop();
  return MoImportResult(
    dbFile: File(problems.isEmpty ? finalPath : tmpPath),
    subjects: subjects,
    episodes: episodes,
    relations: relations,
    aliases: aliases,
    sites: sites,
    bangumiDataMatched: matched,
    persons: persons,
    characters: characters,
    subjectPersons: subjectPersons,
    subjectCharacters: subjectCharacters,
    casts: casts,
    elapsed: sw.elapsed,
    problems: problems,
  );
}

/// The export members the importer reads; a missing one fails the import (the member names may have changed).
const moRequiredMembers = [
  'subject.jsonlines',
  'episode.jsonlines',
  'subject-relations.jsonlines',
  'person.jsonlines',
  'character.jsonlines',
  'subject-persons.jsonlines',
  'subject-characters.jsonlines',
  'person-characters.jsonlines',
];

/// What the subject pass leaves for the people passes: the infobox's director and studio names (used
/// when no person is credited), the source type when the subject itself says it, and whether it is
/// adapted from a light novel.
class _Pending {
  _Pending({required this.directors, required this.studios, required this.sourceType});
  final List<String> directors;
  final List<String> studios;
  final String? sourceType;
  bool fromLightNovel = false;
  final directorIds = <int>[];
  final chiefDirectorIds = <int>[];
  final studioIds = <int>[];
  final productionIds = <int>[];
  final originalIds = <int>[];
}

/// A novel (`"type":1`, platform 1002) whose tags include 轻小说.
void _noteLightNovel(String line, Set<int> out) {
  final j = jsonDecode(line) as Map<String, Object?>;
  if (j['type'] != 1 || j['platform'] != 1002) return;
  final tags = j['tags'] as List? ?? const [];
  if (tags.any((t) => t is Map && t['name'] == '轻小说')) out.add((j['id'] as num).toInt());
}

typedef _PersonInfo = ({String name, String nameCn, int? type, List<String> career});

Future<({int persons, int characters, int subjectPersons, int subjectCharacters, int casts, Map<int, _PersonInfo> info})> _importPeople(
    Database db, MoZipReader zip, Set<int> anime, Map<int, _Pending> pending, void Function(String) log) async {
  final wantPersons = <int>{};
  final wantCharacters = <int>{};
  var subjectPersons = 0, subjectCharacters = 0, casts = 0, persons = 0, characters = 0;

  // Staff of anime subjects.
  db.execute('BEGIN');
  final insSp = db.prepare('INSERT OR IGNORE INTO subject_persons(subject_id, person_id, position, appear_eps) VALUES(?,?,?,?)');
  await for (final line in await zip.lines('subject-persons.jsonlines')) {
    final sid = _intField(line, '"subject_id":');
    if (sid == null || !anime.contains(sid)) continue;
    final pid = _intField(line, '"person_id":'), pos = _intField(line, '"position":');
    if (pid == null || pos == null) continue;
    String? eps;
    if (!line.contains('"appear_eps":""')) eps = ((jsonDecode(line) as Map)['appear_eps'] as String?)?.trim();
    insSp.execute([sid, pid, pos, eps == null || eps.isEmpty ? null : eps]);
    subjectPersons++;
    wantPersons.add(pid);
    final pend = pending[sid]!;
    switch (pos) {
      case moPositionDirector:
        pend.directorIds.add(pid);
      case moPositionChiefDirector:
        pend.chiefDirectorIds.add(pid);
      case moPositionStudio:
        pend.studioIds.add(pid);
      case moPositionProduction:
        pend.productionIds.add(pid);
      case moPositionOriginal:
        pend.originalIds.add(pid);
    }
    if (subjectPersons % 200000 == 0) log('  制作人员 $subjectPersons');
  }
  insSp.dispose();
  db.execute('COMMIT');

  // Characters in anime subjects.
  db.execute('BEGIN');
  final insSc = db.prepare('INSERT OR IGNORE INTO subject_characters(subject_id, character_id, type, ord) VALUES(?,?,?,?)');
  await for (final line in await zip.lines('subject-characters.jsonlines')) {
    final sid = _intField(line, '"subject_id":');
    if (sid == null || !anime.contains(sid)) continue;
    final cid = _intField(line, '"character_id":');
    if (cid == null) continue;
    insSc.execute([sid, cid, _intField(line, '"type":') ?? 0, _intField(line, '"order":') ?? 0]);
    subjectCharacters++;
    wantCharacters.add(cid);
  }
  insSc.dispose();
  db.execute('COMMIT');

  // Who voices them, per subject.
  db.execute('BEGIN');
  final insCast = db.prepare('INSERT OR IGNORE INTO character_casts(subject_id, character_id, person_id, type) VALUES(?,?,?,?)');
  await for (final line in await zip.lines('person-characters.jsonlines')) {
    final sid = _intField(line, '"subject_id":');
    if (sid == null || !anime.contains(sid)) continue;
    final pid = _intField(line, '"person_id":'), cid = _intField(line, '"character_id":');
    if (pid == null || cid == null) continue;
    insCast.execute([sid, cid, pid, _intField(line, '"type":') ?? 0]);
    casts++;
    wantPersons.add(pid);
    wantCharacters.add(cid);
  }
  insCast.dispose();
  db.execute('COMMIT');
  log('制作人员 $subjectPersons、角色 $subjectCharacters、配音 $casts');

  // The persons and characters those rows point to.
  final info = <int, _PersonInfo>{};
  db.execute('BEGIN');
  final insPerson = db.prepare('INSERT INTO persons(id, name, name_cn, aliases, type, career, gender, birthday, birth_year, birth_month, birth_day, '
      'blood_type, height, summary, collects) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)');
  await for (final line in await zip.lines('person.jsonlines')) {
    final id = _intField(line, '"id":');
    if (id == null || !wantPersons.contains(id)) continue;
    final j = jsonDecode(line) as Map<String, Object?>;
    final f = MoPeopleFields.parse(j['infobox'] as String?);
    final career = [for (final c in (j['career'] as List? ?? const [])) if (c is String) c];
    final b = f.birth;
    final name = (j['name'] as String?) ?? '';
    final type = (j['type'] as num?)?.toInt();
    insPerson.execute([
      id,
      name,
      f.nameCn,
      jsonEncode(f.aliases()),
      type,
      jsonEncode(career),
      f.gender,
      f.birthday,
      b.year,
      b.month,
      b.day,
      f.bloodType,
      f.height,
      (j['summary'] as String?) ?? '',
      (j['collects'] as num?)?.toInt() ?? 0,
    ]);
    info[id] = (name: name, nameCn: f.nameCn, type: type, career: career);
    persons++;
  }
  insPerson.dispose();
  db.execute('COMMIT');

  db.execute('BEGIN');
  final insChar = db.prepare('INSERT INTO characters(id, name, name_cn, aliases, role, gender, birthday, birth_year, birth_month, birth_day, '
      'blood_type, height, weight, bwh, summary, collects) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)');
  await for (final line in await zip.lines('character.jsonlines')) {
    final id = _intField(line, '"id":');
    if (id == null || !wantCharacters.contains(id)) continue;
    final j = jsonDecode(line) as Map<String, Object?>;
    final f = MoPeopleFields.parse(j['infobox'] as String?);
    final b = f.birth;
    insChar.execute([
      id,
      (j['name'] as String?) ?? '',
      f.nameCn,
      jsonEncode(f.aliases()),
      (j['role'] as num?)?.toInt(),
      f.gender,
      f.birthday,
      b.year,
      b.month,
      b.day,
      f.bloodType,
      f.height,
      f.weight,
      f.bwh,
      (j['summary'] as String?) ?? '',
      (j['collects'] as num?)?.toInt() ?? 0,
    ]);
    characters++;
  }
  insChar.dispose();
  db.execute('COMMIT');
  log('人物 $persons（要 ${wantPersons.length}）、角色 $characters（要 ${wantCharacters.length}）');

  // Rows pointing at persons or characters the export does not have (a handful) are dropped.
  db.execute('BEGIN');
  db.execute('DELETE FROM subject_persons WHERE person_id NOT IN (SELECT id FROM persons)');
  db.execute('DELETE FROM subject_characters WHERE character_id NOT IN (SELECT id FROM characters)');
  db.execute('DELETE FROM character_casts WHERE person_id NOT IN (SELECT id FROM persons) OR character_id NOT IN (SELECT id FROM characters)');
  db.execute('COMMIT');
  // Counted from the tables: duplicates in the export were ignored on insert.
  int rows(String table) => db.select('SELECT COUNT(*) AS n FROM $table').first['n'] as int;
  subjectPersons = rows('subject_persons');
  subjectCharacters = rows('subject_characters');
  casts = rows('character_casts');
  return (
    persons: persons,
    characters: characters,
    subjectPersons: subjectPersons,
    subjectCharacters: subjectCharacters,
    casts: casts,
    info: info,
  );
}

/// Source types the subject itself did not say (from the careers of its 原作 persons), light novels,
/// and the director / studio credits. Returns how many subjects got each source type and basis, and how
/// many have directors and studios.
({Map<String, int> sources, int directors, int studios}) _deriveSubjectFields(Database db, Map<int, _Pending> pending, Map<int, _PersonInfo> info) {
  db.execute('BEGIN');
  final setSource = db.prepare('UPDATE subjects SET source_type = ?, source_basis = ? WHERE id = ?');
  final setLightNovel = db.prepare("UPDATE subjects SET source_type = 'light_novel' WHERE id = ?");
  final insCredit = db.prepare('INSERT INTO subject_credits(subject_id, kind, ord, person_id, name, name_cn) VALUES(?,?,?,?,?,?)');
  var directors = 0, studios = 0;
  for (final e in pending.entries) {
    final id = e.key, p = e.value;
    var type = p.sourceType;
    if (type == null) {
      final byCareer = moSourceTypeOfCareers([
        for (final pid in p.originalIds)
          if (info[pid] case final i?) (type: i.type, career: i.career),
      ]);
      if (byCareer != null) {
        type = byCareer == 'novel' && p.fromLightNovel ? 'light_novel' : byCareer;
        setSource.execute([type, moSourceBasisName(MoSourceBasis.staff), id]);
      }
    } else if (type == 'novel' && p.fromLightNovel) {
      setLightNovel.execute([id]);
    }

    bool credit(String kind, List<int> ids, List<String> names, {bool companiesOnly = false}) {
      var ord = 0;
      for (final pid in ids) {
        final i = info[pid];
        if (i == null || (companiesOnly && i.type != 2)) continue;
        insCredit.execute([id, kind, ord++, pid, i.name, i.nameCn]);
        if (ord >= 10) break;
      }
      if (ord > 0) return true;
      for (final n in names) {
        insCredit.execute([id, kind, ord++, null, n, '']);
      }
      return ord > 0;
    }

    final d = p.directorIds.isNotEmpty ? p.directorIds : p.chiefDirectorIds;
    if (credit('director', d, p.directors)) directors++;
    var s = credit('studio', p.studioIds, const []);
    if (!s && p.studios.isNotEmpty) s = credit('studio', const [], p.studios);
    if (!s) s = credit('studio', p.productionIds, const [], companiesOnly: true);
    if (s) studios++;
  }
  setSource.dispose();
  setLightNovel.dispose();
  insCredit.dispose();
  db.execute('COMMIT');
  final sources = <String, int>{
    for (final r in db.select("SELECT COALESCE(source_type, 'unknown') AS t, COUNT(*) AS n FROM subjects GROUP BY t ORDER BY n DESC")) r['t'] as String: r['n'] as int,
    for (final r in db.select("SELECT 'basis:' || COALESCE(source_basis, 'none') AS b, COUNT(*) AS n FROM subjects GROUP BY b ORDER BY n DESC"))
      r['b'] as String: r['n'] as int,
  };
  return (sources: sources, directors: directors, studios: studios);
}

/// `"key":123` without parsing the whole line; null when absent.
int? _intField(String line, String key) {
  final i = line.indexOf(key);
  if (i < 0) return null;
  var k = i + key.length;
  while (k < line.length && line.codeUnitAt(k) == 0x20) {
    k++;
  }
  var n = 0, digits = 0;
  while (k < line.length) {
    final c = line.codeUnitAt(k);
    if (c < 0x30 || c > 0x39) break;
    n = n * 10 + (c - 0x30);
    k++;
    digits++;
  }
  return digits == 0 ? null : n;
}

/// `"subject_id":123` without parsing the whole line (most episode lines belong to other types).
int? _subjectIdOf(String line) {
  final i = line.indexOf('"subject_id":');
  if (i < 0) return null;
  var k = i + 13;
  while (k < line.length && line.codeUnitAt(k) == 0x20) {
    k++;
  }
  var n = 0, digits = 0;
  while (k < line.length) {
    final c = line.codeUnitAt(k);
    if (c < 0x30 || c > 0x39) break;
    n = n * 10 + (c - 0x30);
    k++;
    digits++;
  }
  return digits == 0 ? null : n;
}
