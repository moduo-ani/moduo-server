import 'package:moduo_match/moduo_match.dart';
import 'package:test/test.dart';

/// 内存里的目录：搜索按名字里含不含关键词（去掉季数写法以后）。
class _Catalog implements MoMatchCatalog {
  _Catalog(this.subjects, {this.episodesOf = const {}, this.relationsOf = const {}});
  final List<MoBgmSubject> subjects;
  final Map<int, List<MoBgmEpisode>> episodesOf;
  final Map<int, List<MoBgmRelation>> relationsOf;
  final calls = <String>[];

  @override
  Future<List<MoBgmSubject>> search(String keyword, {int? yearFrom, int? yearTo}) async {
    calls.add('search $keyword');
    final k = moNormalizeTitleForMatch(keyword);
    return [
      for (final s in subjects)
        if ([s.name, s.nameCn, ...s.aliases].any((n) => moNormalizeTitleForMatch(n).contains(k) || k.contains(moNormalizeTitleForMatch(n))))
          if (yearFrom == null || (s.year != null && s.year! >= yearFrom && s.year! <= (yearTo ?? 9999))) s,
    ].take(10).toList();
  }

  @override
  Future<MoBgmSubject?> subject(int id) async => subjects.where((s) => s.id == id).firstOrNull;
  @override
  Future<List<MoBgmEpisode>> episodes(int subjectId) async {
    calls.add('episodes $subjectId');
    return episodesOf[subjectId] ?? const [];
  }

  @override
  Future<List<MoBgmRelation>> relations(int subjectId) async => relationsOf[subjectId] ?? const [];
}

List<MoBgmEpisode> _eps(int idBase, int from, int to, {int sortBase = 0}) => [
      for (var n = from; n <= to; n++) MoBgmEpisode(id: idBase + n, type: 0, sort: (sortBase + n).toDouble(), ep: n.toDouble()),
    ];

MoRecFile _f(String path, double? ep, {String title = '银魂', int? season, int? year, String? kind = 'episode'}) =>
    MoRecFile(relPath: path, episode: ep, kind: kind, season: season, year: year, searchTitles: [title]);

void main() {
  group('名字和季数', () {
    test('完全一样 1；包含关系只在短的占一半以上时才算像；其余按两字一组', () {
      expect(moTitleSimilarity('银魂', '银魂'), 1.0);
      expect(moTitleSimilarity('尼古喵喵', '尼古喵喵迷你动画'), closeTo(0.9, 0.001));
      expect(moTitleSimilarity('interstellar', 'interstellarbattleofanimeworlds'), lessThan(0.8));
      expect(moNormalizeTitleForMatch('Re:Zero 第四季'), 'rezero');
      expect(moNormalizeTitleForMatch('進擊的巨人'), '进击的巨人');
    });

    test('条目名里的季数', () {
      expect(moSubjectSeason(const MoBgmSubject(id: 1, name: 'x', nameCn: '药屋少女的呢喃 第三季')), 3);
      expect(moSubjectSeason(const MoBgmSubject(id: 1, name: 'Overlord II')), 2);
      expect(moSubjectSeason(const MoBgmSubject(id: 1, name: 'Yama no Susume')), isNull);
    });
  });

  group('判定', () {
    test('认出来：名字一样、集数都对得上', () async {
      final c = _Catalog([const MoBgmSubject(id: 10, name: 'Gintama', nameCn: '银魂', date: '2006-04-04', eps: 201, platform: 'TV')],
          episodesOf: {10: _eps(1000, 1, 201)});
      final r = await MoMatcher(c).recognize(MoRecGroup(groupDir: 'g', files: [for (var i = 1; i <= 12; i++) _f('$i.mkv', i.toDouble())]));
      expect(r.state, MoRecState.auto);
      expect(r.subject!.id, 10);
      expect(r.files['3.mkv']!.episodeNumber, 3);
    });

    test('名字不够像（低于 0.8）、类型对不上：待确认，原因分开', () async {
      final c = _Catalog([
        const MoBgmSubject(id: 20, name: 'Interstellar Battle', nameCn: '星际大战', date: '2014-01-01', eps: 12, platform: 'TV'),
      ], episodesOf: {20: _eps(2000, 1, 12)});
      final q = MoMatchQuery(titles: ['Interstellar'], movieLike: true, year: 2014);
      final o = await MoMatcher(c).match(q);
      expect(o.state, isNot(MoRecState.auto));
      // 名字分 0.8 以下：搜得到也不自动认。
      final q2 = MoMatchQuery(titles: ['星际大战'], movieLike: true, year: 2014);
      final o2 = await MoMatcher(c).match(q2);
      expect([o2.state, o2.reason], [MoRecState.pending, MoMatchReason.kindConflict]);
    });

    test('前两名太近：待确认，原因是 close', () async {
      final c = _Catalog([
        const MoBgmSubject(id: 30, name: 'Yama no Susume', nameCn: '向山进发', date: '2013-01-01', eps: 12, platform: 'TV'),
        const MoBgmSubject(id: 31, name: 'Yama no Susume Next Summit', nameCn: '向山进发 Next Summit', date: '2022-10-04', eps: 12, platform: 'TV'),
      ], episodesOf: {30: _eps(3000, 1, 12), 31: _eps(3100, 1, 12)});
      final o = await MoMatcher(c).match(MoMatchQuery(titles: ['向山进发', '向山进发 Next Summit'], episodes: [for (var i = 1; i <= 12; i++) i.toDouble()]));
      expect([o.state, o.reason], [MoRecState.pending, MoMatchReason.close]);
    });

    test('没有像样的候选：认不出', () async {
      final o = await MoMatcher(_Catalog(const [])).match(MoMatchQuery(titles: ['完全没有这部']));
      expect([o.state, o.reason], [MoRecState.unmatched, MoMatchReason.none]);
    });
  });

  group('续集和链', () {
    final subjects = [
      const MoBgmSubject(id: 40, name: 'Gintama', nameCn: '银魂', date: '2006-04-04', eps: 201, platform: 'TV'),
      const MoBgmSubject(id: 41, name: "Gintama'", nameCn: '银魂\'', date: '2011-04-04', eps: 51, platform: 'TV'),
      const MoBgmSubject(id: 42, name: 'Gintama 3', nameCn: '银魂 第三季', date: '2015-04-04', eps: 13, platform: 'TV'),
    ];
    final episodesOf = {
      40: [..._eps(4000, 1, 201), const MoBgmEpisode(id: 4999, type: 1, sort: 1)],
      41: _eps(4100, 1, 51, sortBase: 201),
      42: _eps(4200, 1, 13, sortBase: 252),
    };
    final relationsOf = {
      40: [const MoBgmRelation(id: 41, relation: '续集', type: 2)],
      41: [const MoBgmRelation(id: 40, relation: '前传', type: 2), const MoBgmRelation(id: 42, relation: '续集', type: 2)],
    };

    test('连续集数沿续集往后找；链里正好是对集要用的条目', () async {
      final c = _Catalog(subjects, episodesOf: episodesOf, relationsOf: relationsOf);
      final files = [_f('199.mkv', 199), _f('230.mkv', 230), _f('260.mkv', 260), _f('SP01.mkv', 1, kind: 'sp')];
      final m = MoMatcher(c);
      final direct = await m.mapEpisodes(subjects[0], files);
      expect([direct['199.mkv']!.subjectId, direct['230.mkv']!.subjectId, direct['260.mkv']!.subjectId], [40, 41, 42]);
      expect(direct['SP01.mkv']!.episodeId, 4999);

      final q = MoMatchQuery.ofGroup(MoRecGroup(groupDir: 'g', files: files));
      final chain = await m.chain(subjects[0], q);
      expect(chain.subjects.keys.toSet(), {40, 41, 42});
      // 走一遍 JSON（服务端回给客户端），客户端拿链在本机对集，结果和直接对一样。
      final back = MoMatchChain.fromJson(chain.toJson());
      final viaChain = await MoMatcher(back.catalog).mapEpisodes(subjects[0], files);
      for (final f in files) {
        expect(viaChain[f.relPath]!.episodeId, direct[f.relPath]!.episodeId, reason: f.relPath);
        expect(viaChain[f.relPath]!.subjectId, direct[f.relPath]!.subjectId, reason: f.relPath);
      }
    });

    test('不需要续集时链里只有它自己', () async {
      final c = _Catalog(subjects, episodesOf: episodesOf, relationsOf: relationsOf);
      final chain = await MoMatcher(c).chain(subjects[0], MoMatchQuery(titles: ['银魂'], episodes: [1, 2, 3]));
      expect(chain.subjects.keys, [40]);
      expect(chain.relations, isEmpty);
    });
  });

  group('请求', () {
    test('从作品组算出来；JSON 来回不变；集号不去重', () {
      final g = MoRecGroup(groupDir: 'g', files: [
        _f('a1.mkv', 1, season: 2, year: 2014),
        _f('b1.mkv', 1, season: 2, year: 2014),
        _f('a2.mkv', 2, season: 2, year: 2014),
        MoRecFile(relPath: 'x.mkv', episode: 3, kind: 'episode', season: 2, year: 2014, searchTitles: const ['Yama no Susume', '向山进发']),
      ]);
      final q = MoMatchQuery.ofGroup(g);
      expect(q.titles.first, '银魂');
      expect(q.queries().first, '银魂 第二季');
      final j = q.toJson();
      expect(j['episodes'], [1, 1, 2, 3]);
      expect(j['kind'], 'tv');
      expect(j.keys.toSet(), {'titles', 'season', 'year', 'kind', 'episodes'});
      final back = MoMatchQuery.fromJson(j);
      expect([back.titles, back.season, back.year, back.episodes, back.movieLike], [q.titles, 2, 2014, [1.0, 1.0, 2.0, 3.0], false]);
    });

    test('不合规矩的请求：抛 FormatException', () {
      for (final bad in [
        null,
        {'titles': []},
        {'titles': ['a' * 101]},
        {'titles': ['a'], 'season': 0},
        {'titles': ['a'], 'year': 1800},
        {'titles': ['a'], 'kind': 'ova'},
        {'titles': ['a'], 'episodes': ['1']},
        {'titles': ['a'], 'episodes': List.filled(501, 1)},
        {'titles': List.filled(9, 'a')},
      ]) {
        expect(() => MoMatchQuery.fromJson(bad), throwsFormatException, reason: '$bad');
      }
    });

    test('候选的 JSON 来回：条目、分数、分项', () {
      final c = MoRecCandidate(
        subject: const MoBgmSubject(id: 7, name: 'n', nameCn: '名', date: '2020-01-01', eps: 12, platform: 'TV', aliases: ['别']),
        score: 0.8312,
        nameScore: 1,
        parts: MoMatchParts(name: 1, season: 1, year: 0.6, type: 1, episodes: 1),
      );
      final back = MoRecCandidate.fromMatchJson(c.toMatchJson());
      expect([back.subject.id, back.subject.aliases, back.score, back.nameScore, back.parts!.year], [7, ['别'], 0.831, 1.0, 0.6]);
      expect(back.detail, contains('year 0.60'));
    });
  });
}
