import 'package:moduo_match/moduo_match.dart';
import 'package:test/test.dart';

MoRelatedItem _r(int id, String relation, {String platform = 'TV', String? date, int type = 2, bool nsfw = false}) =>
    MoRelatedItem(id: id, relation: relation, platform: platform, date: date, type: type, nsfw: nsfw, name: 'n$id');

MoRelatedItem _s(int id, {String platform = 'TV', String? date, bool nsfw = false}) =>
    MoRelatedItem(id: id, platform: platform, date: date, nsfw: nsfw, name: 'n$id');

List<int> _ids(List<MoRelatedItem> l) => [for (final i in l) i.id];

void main() {
  group('归类（摩多服务：有整条线）', () {
    // 第一季 → 第二季 → 本作（第三季）→ 剧场版 → 第四季；第一季不是直接关联，只在整条线上。
    final series = [
      _s(1, date: '2015-04-01'),
      _s(2, date: '2017-04-01'),
      _s(3, date: '2019-04-01'),
      _s(4, platform: '剧场版', date: '2020-08-01'),
      _s(5, date: '2022-10-01'),
    ];
    final relations = [
      _r(2, '前传', date: '2017-04-01'),
      _r(4, '续集', platform: '剧场版', date: '2020-08-01'),
      _r(5, '续集', date: '2022-10-01'),
    ];

    test('第三季的页面看得到整条线：前传是第一、二季，后续是第四季，剧场版单独一组', () {
      final g = moRelatedGroups(subjectId: 3, relations: relations, series: series);
      expect(_ids(g.prequels), [1, 2]);
      expect(_ids(g.sequels), [5]);
      expect(_ids(g.movies), [4]);
      expect(g.others, isEmpty);
      expect(g.total, 4);
    });

    test('剧场版散在各种关系里：续集、前传、番外篇、主线故事、不同演绎里的都归剧场版；「其他」「角色出演」里的不显示', () {
      final g = moRelatedGroups(subjectId: 3, series: series, relations: [
        ...relations,
        _r(10, '前传', platform: '剧场版', date: '2016-01-01'),
        _r(11, '番外篇', platform: '剧场版', date: '2021-01-01'),
        _r(12, '主线故事', platform: '剧场版', date: '2010-01-01'),
        _r(13, '不同演绎', platform: '剧场版', date: '2012-01-01'),
        _r(14, '其他', platform: '剧场版', date: '2013-01-01'),
        _r(15, '角色出演', platform: '剧场版', date: '2014-01-01'),
        _r(16, '联动', platform: '剧场版'),
      ]);
      expect(_ids(g.movies), [12, 13, 10, 4, 11]);
      expect(_ids(g.prequels), [1, 2]);
      expect(_ids(g.sequels), [5]);
      expect(g.others, isEmpty);
    });

    test('「其他」组：只收七种关系，按开播日期排，没有日期的最后', () {
      final g = moRelatedGroups(subjectId: 3, series: series, relations: [
        _r(20, '番外篇', platform: 'OVA', date: '2019-12-01'),
        _r(21, '总集篇', platform: 'TV'),
        _r(22, '全集', platform: 'OVA', date: '2018-01-01'),
        _r(23, '主线故事', date: '2014-01-01'),
        _r(24, '相同世界观', date: '2020-01-01'),
        _r(25, '不同演绎', date: '2011-01-01'),
        _r(26, '衍生', platform: 'WEB', date: '2021-01-01'),
        _r(27, '改编'),
        _r(28, '不同世界观'),
        _r(29, '其他'),
        _r(30, '将来新加的关系'),
      ]);
      expect(_ids(g.others), [25, 23, 22, 20, 24, 26, 21]);
    });

    test('同一部只出现一次：整条线上的优先于「其他」，剧场版优先于前传 / 后续；当前这部不列', () {
      final g = moRelatedGroups(subjectId: 3, series: series, relations: [
        ...relations,
        _r(1, '番外篇', date: '2015-04-01'),
        _r(4, '番外篇', platform: '剧场版', date: '2020-08-01'),
        _r(3, '续集'),
      ]);
      expect(_ids(g.prequels), [1, 2]);
      expect(_ids(g.movies), [4]);
      expect(g.others, isEmpty);
      final all = [...g.prequels, ...g.sequels, ...g.movies, ...g.others].map((e) => e.id).toList();
      expect(all.toSet().length, all.length);
      expect(all, isNot(contains(3)));
    });

    test('整条线封顶以后没收进去的前传 / 续集按关系名放；当前这部不在线上时整条线不用', () {
      final cut = moRelatedGroups(subjectId: 3, series: series, relations: [...relations, _r(40, '续集', date: '2030-01-01')]);
      expect(_ids(cut.sequels), [5, 40]);
      final off = moRelatedGroups(subjectId: 99, series: series, relations: relations);
      expect(_ids(off.prequels), [2]);
      expect(_ids(off.sequels), [5]);
      expect(_ids(off.movies), [4]);
    });

    test('整条线上关系项有的字段（海报）用关系项的', () {
      final g = moRelatedGroups(
          subjectId: 3,
          series: series,
          relations: [const MoRelatedItem(id: 2, relation: '前传', imageUrl: 'https://img/2.jpg', name: 'n2')]);
      expect(g.prequels.last.imageUrl, 'https://img/2.jpg');
      expect(g.prequels.last.date, '2017-04-01');
      expect(g.prequels.last.platform, 'TV');
    });

    test('成人向：设置关着时不列，开着时列', () {
      final rel = [_r(50, '番外篇', nsfw: true), _r(51, '番外篇')];
      final line = [...series, _s(6, date: '2024-01-01', nsfw: true)];
      final off = moRelatedGroups(subjectId: 3, series: line, relations: rel, includeNsfw: false);
      expect(_ids(off.others), [51]);
      expect(_ids(off.sequels), [5]);
      final on = moRelatedGroups(subjectId: 3, series: line, relations: rel);
      expect(_ids(on.others), [50, 51]);
      expect(_ids(on.sequels), [5, 6]);
    });

    test('一部番 139 条关联（最多的那种）：不显示的都去掉，每部只出现一次，组内按日期排', () {
      const labels = [
        ('续集', 20), ('前传', 20), ('主线故事', 12), ('不同演绎', 12), ('其他', 15), ('番外篇', 12), ('相同世界观', 10),
        ('角色出演', 10), ('衍生', 8), ('不同世界观', 7), ('全集', 5), ('总集篇', 5), ('联动', 2), ('改编', 1),
      ];
      var id = 1000;
      final rel = <MoRelatedItem>[];
      for (final (label, n) in labels) {
        for (var i = 0; i < n; i++) {
          id++;
          rel.add(_r(id, label, platform: id % 5 == 0 ? '剧场版' : (id % 3 == 0 ? 'OVA' : 'TV'), date: id % 7 == 0 ? null : '${1960 + id % 60}-01-01'));
        }
      }
      expect(rel.length, 139);
      final g = moRelatedGroups(subjectId: 1, relations: rel, series: [_s(1, date: '1965-01-01')]);
      final hidden = {for (final r in rel) if (moRelatedHidden.contains(r.relation)) r.id};
      final all = [...g.prequels, ...g.sequels, ...g.movies, ...g.others];
      expect(all.map((e) => e.id).toSet().length, all.length);
      expect(all.where((e) => hidden.contains(e.id)), isEmpty);
      expect(all.length, 139 - hidden.length);
      expect(g.movies.every((m) => m.isMovie), isTrue);
      expect([...g.prequels, ...g.sequels, ...g.others].any((m) => m.isMovie), isFalse);
      for (final list in [g.prequels, g.sequels, g.movies, g.others]) {
        expect(list, [...list]..sort(moRelatedCompare));
      }
    });
  });

  group('归类（官方来源：没有整条线）', () {
    test('前传、后续只看关系名；不是动画的不列；作品类型不知道的按关系名放', () {
      final g = moRelatedGroups(subjectId: 3, relations: [
        _r(2, '前传', platform: ''),
        _r(5, '续集', platform: ''),
        _r(7, '续集', platform: '剧场版'),
        _r(8, '书籍', type: 1),
        _r(9, '番外篇', platform: '', type: 2),
        _r(10, '原作', type: 1),
      ]);
      expect(_ids(g.prequels), [2]);
      expect(_ids(g.sequels), [5]);
      expect(_ids(g.movies), [7]);
      expect(_ids(g.others), [9]);
    });

    test('本机资料补上作品类型以后，剧场版能认出来', () {
      final raw = _r(5, '续集', platform: '');
      final local = raw.withLocal(platform: '剧场版', date: '2020-01-01', eps: 1, nsfw: false);
      final g = moRelatedGroups(subjectId: 3, relations: [local]);
      expect(_ids(g.movies), [5]);
      expect(g.movies.single.date, '2020-01-01');
      // 自己有的不被本机的盖掉。
      expect(_r(5, '续集', platform: 'TV').withLocal(platform: '剧场版').platform, 'TV');
    });

    test('什么都没有时四组都是空的', () {
      expect(moRelatedGroups(subjectId: 1, relations: const []).isEmpty, isTrue);
      expect(moRelatedGroups(subjectId: 1, relations: [_r(2, '角色出演'), _r(3, '其他', platform: '剧场版')]).isEmpty, isTrue);
    });
  });

  group('官方关联接口的一项', () {
    test('读 id、关系、类型、名字、海报；没有作品类型和日期', () {
      final i = MoRelatedItem.fromJson({
        'id': 12,
        'type': 2,
        'name': 'A',
        'name_cn': '甲',
        'relation': '续集',
        'images': {'small': 's', 'grid': 'g', 'large': 'l', 'medium': 'm', 'common': 'c'},
      });
      expect((i.id, i.relation, i.type, i.displayName, i.imageUrl, i.platform, i.date), (12, '续集', 2, '甲', 'c', '', null));
      expect(MoRelatedItem.fromJson(i.toJson()).imageUrl, 'c');
    });
  });

  group('摩多服务的条目换形状', () {
    final base = Uri.parse('https://img.example/');
    final v1 = {
      'id': 3,
      'name': 'C',
      'name_cn': '丙',
      'platform': 'TV',
      'relations': [
        {'id': 2, 'relation_type': 2, 'relation': '前传', 'name': 'B', 'name_cn': '乙', 'nsfw': false, 'platform': 'TV', 'date': '2017-04-01', 'eps': 12, 'poster': 'p/2/0123456789ab'},
      ],
      'series': [
        {'id': 2, 'name': 'B', 'name_cn': '乙', 'platform': 'TV', 'date': '2017-04-01', 'eps': 12, 'poster': 'p/2/0123456789ab', 'nsfw': false},
        {'id': 3, 'name': 'C', 'name_cn': '丙', 'platform': 'TV', 'date': '2019-04-01', 'eps': 12, 'poster': null, 'nsfw': false},
      ],
    };

    test('新版服务端：条目里多一个 mo_related，读出来能直接归类', () {
      final s = moModuoSubject(v1, base);
      final related = s['mo_related'] as Map;
      final rel = [for (final r in related['relations'] as List) MoRelatedItem.fromJson((r as Map).cast())];
      final line = [for (final r in related['series'] as List) MoRelatedItem.fromJson((r as Map).cast())];
      expect(rel.single.imageUrl, 'https://img.example/p/2/0123456789ab/m.jpg');
      expect(rel.single.eps, 12);
      expect(line.last.imageUrl, isNull);
      final g = moRelatedGroups(subjectId: 3, relations: rel, series: line);
      expect(_ids(g.prequels), [2]);
      // 认番读的字段不变。
      expect(MoBgmSubject.fromJson(s).displayName, '丙');
      expect(moModuoRelations(v1), [
        {'id': 2, 'relation': '前传', 'type': 2, 'name': 'B', 'name_cn': '乙'},
      ]);
    });

    test('放送时间和收藏人数留到找番条目里；没有时为 null', () {
      final s = moModuoSubject({'id': 1, 'name': 'x', 'air_time': '25:30', 'collects': 42}, base);
      final item = MoBgmCatalogItem.fromJson(s.cast());
      expect((item.airTime, item.collects), ('25:30', 42));
      expect(MoBgmCatalogItem.fromJson(item.toJson()).airTime, '25:30');
      final none = MoBgmCatalogItem.fromJson(moModuoSubject({'id': 1, 'name': 'x', 'air_time': null}, base).cast());
      expect((none.airTime, none.collects), (null, null));
      expect(none.toJson().containsKey('air_time'), isFalse);
    });

    test('旧版服务端（没有 series）和列表里的精简条目：没有 mo_related', () {
      final old = {...v1}..remove('series');
      expect(moModuoSubject(old, base).containsKey('mo_related'), isFalse);
      expect(moModuoRelated(old, base), isNull);
      expect(moModuoSubject({'id': 1, 'name': 'x'}, base).containsKey('mo_related'), isFalse);
    });
  });
}
