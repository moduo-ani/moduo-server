/// 番剧页资料头的几样资料：季度、原作类型、导演和制作公司、评分分布、收藏人数。官方来源的从条目自己带的东西推，
/// 摩多服务的照它算好的读。
library;

import 'package:moduo_match/moduo_match.dart';
import 'package:test/test.dart';

void main() {
  group('季度', () {
    test('首播日期所在的季；季度最后一个月 15 号以后开播的算下一季', () {
      expect(moSeasonOf('2026-10-04'), '2026-10');
      expect(moSeasonOf('2026-11-30'), '2026-10');
      expect(moSeasonOf('2023-09-29'), '2023-10', reason: '9 月 29 日开播的是 10 月番');
      expect(moSeasonOf('2023-09-14'), '2023-07');
      expect(moSeasonOf('2023-09-15'), '2023-10');
      expect(moSeasonOf('2025-12-20'), '2026-01', reason: '跨年');
      expect(moSeasonOf('2024-03-31'), '2024-04');
      expect(moSeasonOf('2024-06-01'), '2024-04');
    });

    test('只有年月时照月份；只有年份、没有日期、写错时没有季度', () {
      expect(moSeasonOf('2009-09'), '2009-07');
      expect(moSeasonOf('2009'), isNull);
      expect(moSeasonOf(null), isNull);
      expect(moSeasonOf(''), isNull);
      expect(moSeasonOf('2009-13-01'), isNull);
    });
  });

  group('原作类型（官方来源）', () {
    test('先看官方标签：原创、漫画改、小说改、游戏改；动画改、影视改算「其他」', () {
      expect(moSourceTypeOf(metaTags: ['TV', '原创', '日本'], tags: const {}), 'original');
      expect(moSourceTypeOf(metaTags: ['漫画改'], tags: const {'原创': 99}), 'manga', reason: '官方标签优先');
      expect(moSourceTypeOf(metaTags: ['游戏改'], tags: const {}), 'game');
      expect(moSourceTypeOf(metaTags: ['影视改'], tags: const {}), 'other');
    });

    test('小说改的：用户标签里有轻小说改、轻改时算轻小说改', () {
      expect(moSourceTypeOf(metaTags: ['小说改'], tags: const {}), 'novel');
      expect(moSourceTypeOf(metaTags: ['小说改'], tags: const {'轻小说改': 1}), 'light_novel');
      expect(moSourceTypeOf(metaTags: const [], tags: const {'轻改': 40}), 'light_novel');
    });

    test('没有官方标签时看至少 3 人用过的用户标签，取用的人最多的', () {
      expect(moSourceTypeOf(metaTags: const [], tags: const {'漫改': 2}), isNull, reason: '不到 3 人');
      expect(moSourceTypeOf(metaTags: const [], tags: const {'漫画改': 30, '原创': 5}), 'manga');
      expect(moSourceTypeOf(metaTags: const [], tags: const {'网文改': 3}), 'novel');
    });

    test('最后看资料表「原作」一栏的写法；说法不止一种时推不出', () {
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '矢立肇'), 'original');
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '某某（週刊少年ジャンプ連載）'), 'manga');
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '某某（電撃文庫）'), 'novel');
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: 'ゲームの小説'), isNull, reason: '游戏和小说都对上');
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '某某'), isNull);
    });
  });

  group('名字', () {
    test('有中文名用中文名；公司的中文名是全称（含原名）时用原名', () {
      expect(const MoCredit(id: 1, name: '早川千尋', nameCn: '早川千寻').displayName, '早川千寻');
      expect(const MoCredit(name: 'MAPPA').displayName, 'MAPPA');
      expect(const MoCredit(id: 37702, name: '若鸿文化', nameCn: '杭州若鸿文化股份有限公司').displayName, '若鸿文化');
      expect(const MoCredit(id: 3045, name: '東映アニメーション', nameCn: '东映动画').displayName, '东映动画');
    });

    test('资料表里的一串名字：按顿号、斜线、逗号分，去掉括号里的注，最多 5 个', () {
      expect(moSplitCredits('山田尚子、石原立也（第3话）'), ['山田尚子', '石原立也']);
      expect(moSplitCredits('A / B，C;D × E、F'), ['A', 'B', 'C', 'D', 'E']);
      expect(moSplitCredits('  '), isEmpty);
    });
  });

  group('从条目推（官方来源）', () {
    final official = <String, Object?>{
      'id': 1,
      'date': '2023-09-29',
      'meta_tags': ['TV', '漫画改'],
      'tags': [
        {'name': '轻小说改', 'count': 1},
      ],
      'rating': {
        'score': 7.8,
        'total': 30,
        'count': {'1': 0, '2': 0, '3': 1, '4': 1, '5': 2, '6': 3, '7': 6, '8': 10, '9': 5, '10': 2},
      },
      'collection': {'wish': 1204, 'collect': 2108, 'doing': 3452, 'on_hold': 136, 'dropped': 58},
      'infobox': [
        {'key': '导演', 'value': '早川千尋'},
        {'key': '动画制作', 'value': '白砂動画、青灯工作室'},
      ],
    };

    test('季度、原作类型、导演和制作公司的名字（没有 id）、评分分布、收藏人数', () {
      final f = MoSubjectFacts.fromJson(official);
      expect(f.season, '2023-10');
      expect(f.sourceType, 'manga');
      expect([for (final d in f.directors) (d.id, d.name)], [(null, '早川千尋')]);
      expect([for (final s in f.studios) s.name], ['白砂動画', '青灯工作室']);
      expect(f.ratingCount, [0, 0, 1, 1, 2, 3, 6, 10, 5, 2]);
      expect(f.collection!.doing, 3452);
      expect(f.collection!.onHold, 136);
      expect(f.fromService, isFalse);
    });

    test('没有「导演」时用「总导演」；什么都没有时是空的', () {
      final f = MoSubjectFacts.fromJson({
        'infobox': [
          {'key': '总导演', 'value': '甲'},
        ],
      });
      expect([for (final d in f.directors) d.name], ['甲']);
      expect(MoSubjectFacts.fromJson(const {}).isEmpty, isTrue);
      expect(MoSubjectFacts.fromJson(const {'rating': {'count': {'1': 0}}}).ratingCount, isNull, reason: '没人评分时没有分布');
    });

    test('用 /persons 补上人物 id：导演看「导演」，制作公司看「动画制作」，没有时看列为「制作」的公司；那边没有的项留资料表的名字', () {
      final f = MoSubjectFacts.fromJson(official).withPersons([
        (id: 11, name: '早川千尋', type: 1, relation: '导演'),
        (id: 11, name: '早川千尋', type: 1, relation: '导演'),
        (id: 12, name: '某作曲', type: 1, relation: '音乐'),
        (id: 21, name: '某公司', type: 2, relation: '制作'),
      ]);
      expect([for (final d in f.directors) (d.id, d.name)], [(11, '早川千尋')], reason: '同一个人只算一次');
      expect([for (final s in f.studios) (s.id, s.name)], [(21, '某公司')]);
      final g = MoSubjectFacts.fromJson(official).withPersons([(id: 31, name: '甲', type: 1, relation: '原画')]);
      expect([for (final s in g.studios) s.name], ['白砂動画', '青灯工作室']);
      expect(g.directors.single.id, isNull);
    });
  });

  group('摩多服务的条目', () {
    test('换形状时带着算好的几项；存缓存后读回来一样', () {
      final shaped = moModuoSubject({
        'id': 9,
        'name': 'X',
        'name_cn': '',
        'date': '2023-09-29',
        'platform': 'TV',
        'season': '2023-10',
        'source_type': 'light_novel',
        'directors': [
          {'id': 11, 'name': '早川千尋', 'name_cn': '早川千寻'},
        ],
        'studios': [
          {'id': 21, 'name': '白砂動画', 'name_cn': '白砂动画'},
        ],
        'rating': {'score': 7.8, 'total': 30, 'rank': 312},
        'rating_count': {'1': 0, '2': 0, '3': 1, '4': 1, '5': 2, '6': 3, '7': 6, '8': 10, '9': 5, '10': 2},
        'collection': {'wish': 1, 'collect': 2, 'doing': 3, 'on_hold': 4, 'dropped': 5},
      }, null);
      final item = MoBgmCatalogItem.fromJson(shaped);
      final f = item.facts;
      expect(f.fromService, isTrue);
      expect(f.season, '2023-10');
      expect(f.sourceType, 'light_novel');
      expect(f.directors.single.id, 11);
      expect(f.directors.single.displayName, '早川千寻');
      expect(f.studios.single.displayName, '白砂动画');
      expect(f.ratingCount!.reduce((a, b) => a + b), 30);
      expect(f.collection!.dropped, 5);
      final again = MoBgmCatalogItem.fromJson(item.toJson()).facts;
      expect(again.season, f.season);
      expect(again.sourceType, f.sourceType);
      expect(again.directors, f.directors);
      expect(again.studios, f.studios);
      expect(again.ratingCount, f.ratingCount);
      expect(again.collection!.wish, 1);
    });

    test('季度为空（只知道年份）、推不出原作时就是空的', () {
      final f = MoSubjectFacts.fromJson(const {'mo_season': null, 'mo_source_type': null, 'mo_directors': []});
      expect(f.season, isNull);
      expect(f.sourceType, isNull);
      expect(f.directors, isEmpty);
      expect(f.fromService, isTrue);
    });
  });
}
