/// 番剧页「关联」第二版：正篇判断和固定排法（主线内容永远置顶，OVA 放下面）。例子的数字取自真实条目。
library;

import 'package:moduo_match/moduo_match.dart';
import 'package:test/test.dart';

MoRelatedItem _i(int id, String relation, String platform, String? date, {int eps = 12, String name = ''}) =>
    MoRelatedItem(id: id, relation: relation, platform: platform, date: date, eps: eps, name: name);

List<(int, String)> _ids(List<MoRelatedItem> l) => [for (final i in l) (i.id, i.group)];

void main() {
  group('是不是正篇', () {
    test('电视动画、网络动画的各季是；OVA、剧场版、其他不是', () {
      expect(moNotMainStory(const MoStoryFacts(platform: 'TV', eps: 24, minutes: 23)), isNull);
      expect(moNotMainStory(const MoStoryFacts(platform: 'WEB', eps: 26, minutes: 20)), isNull);
      for (final p in ['OVA', '剧场版', '其他', '']) {
        expect(moNotMainStory(MoStoryFacts(platform: p, eps: 2, minutes: 25)), 'platform');
      }
    });

    test('猫猫的呢喃：网络短篇，记了主线故事（药屋少女的呢喃），每集 1.6 分钟', () {
      expect(moNotMainStory(const MoStoryFacts(platform: 'WEB', eps: 24, minutes: 1.6, listsMainStory: true)), 'side-short');
      // 第三季还没写集数。
      expect(moNotMainStory(const MoStoryFacts(platform: 'WEB', minutes: 2.1, listsMainStory: true)), 'side');
    });

    test('外传系列（超电磁炮记了主线故事魔禁，但 24 集、每集 24 分钟）算它自己那条线的正篇', () {
      expect(moNotMainStory(const MoStoryFacts(platform: 'TV', eps: 24, minutes: 24, listsMainStory: true)), isNull);
    });

    test('鬼灭之刃 那田蜘蛛山篇：电视播的总集篇，记了全集', () {
      expect(moNotMainStory(const MoStoryFacts(platform: 'TV', eps: 1, minutes: 138, listsFullVersion: true)), 'recap');
      expect(moNotMainStory(const MoStoryFacts(platform: 'TV', nameCn: 'Re：从零开始的异世界生活 新编集版', eps: 13)), 'recap');
    });

    test('进击的巨人 最终季 完结篇 前篇：电视单集 61 分钟，没有总集篇的记号，是正篇', () {
      expect(moNotMainStory(const MoStoryFacts(platform: 'TV', eps: 1, minutes: 61)), isNull);
    });

    test('名字里的记号：新编集版、特别篇、OVA、SP 是；SPY×FAMILY、迷你裙不是', () {
      for (final n in ['某某 特别篇', '某某 OVA', '某某SP', '某某 番外']) {
        expect(moNotMainStory(MoStoryFacts(platform: 'TV', nameCn: n, eps: 13, minutes: 24)), 'name', reason: n);
      }
      for (final n in ['SPY×FAMILY', '木头风纪委员和迷你裙JK的故事', 'SPECIAL A']) {
        expect(moNotMainStory(MoStoryFacts(platform: 'TV', name: n, eps: 12, minutes: 24)), isNull, reason: n);
      }
    });

    test('泡面番整个系列都短（没记主线故事）照样是正篇', () {
      expect(moNotMainStory(const MoStoryFacts(platform: 'TV', eps: 12, minutes: 3.5)), isNull);
    });

    test('网络动画没写时长：前作写了且不短（仙逆 年番3）是，不然不是', () {
      expect(moNotMainStory(const MoStoryFacts(platform: 'WEB', fullLengthWebNeighbor: true)), isNull);
      expect(moNotMainStory(const MoStoryFacts(platform: 'WEB')), 'web-unknown');
      // 电视动画没写时长照算（还没播的下一季）。
      expect(moNotMainStory(const MoStoryFacts(platform: 'TV')), isNull);
    });

    test('时长的写法', () {
      expect(moDurationMinutes('24:00'), 24);
      expect(moDurationMinutes('00:24:30'), 24.5);
      expect(moDurationMinutes('1:30:00'), 90);
      expect(moDurationMinutes('24m'), 24);
      expect(moDurationMinutes('约 24 分'), 24);
      expect(moDurationMinutes(''), isNull);
      expect(moDurationMinutes(null), isNull);
      expect(moMedianMinutes(['01:30', '01:40', null, 'x', '02:00']), closeTo(1.67, 0.01));
      expect(moMedianMinutes([null, '']), isNull);
    });
  });

  group('番外还是其他（不在线上、不是剧场版的）', () {
    test('总集篇、衍生、相同世界观进其他；OVA、番外篇、网络短篇进番外；关系名不动', () {
      MoRelatedItem it(String relation, String platform, {String name = ''}) => MoRelatedItem(id: 1, relation: relation, platform: platform, name: name);
      expect(moSideGroup(it('总集篇', 'TV')), 'other');
      expect(moSideGroup(it('续集', 'TV', name: '鬼灭之刃 游郭篇 特別编集版')), 'other');
      expect(moSideGroup(it('衍生', 'TV')), 'other');
      expect(moSideGroup(it('相同世界观', 'TV')), 'other');
      expect(moSideGroup(it('番外篇', 'TV')), 'extra');
      expect(moSideGroup(it('续集', 'OVA')), 'extra');
      expect(moSideGroup(it('相同世界观', 'OVA')), 'extra');
      // 猫猫的呢喃：Bangumi 记的是衍生，每集 1.6 分钟。
      expect(moSideGroup(it('衍生', 'WEB'), const MoStoryFacts(platform: 'WEB', eps: 24, minutes: 1.6)), 'extra');
      expect(moSideGroup(it('', 'TV')), 'extra', reason: '线上走到的、不是总集篇的');
    });
  });

  group('固定排法', () {
    // 药屋少女的呢喃：第一季 → 第二季 → 第三季；剧场版记成番外篇；猫猫的呢喃记成衍生。
    final s1 = _i(420628, '', 'TV', '2023-10-21', eps: 24);
    final s2 = _i(486347, '续集', 'TV', '2025-01-10', eps: 24);
    final s3 = _i(568244, '', 'TV', '2026-10-02');
    final movie = _i(599894, '番外篇', '剧场版', '2026-12-11', eps: 1);
    final neko = _i(461203, '衍生', 'WEB', '2023-10-23', eps: 24);

    test('正篇的页面：后续 → 剧场版 → 番外，每项带分组', () {
      final l = moRelatedLayout(
        subjectId: 420628,
        currentIsMain: true,
        line: [s3, s2, s1],
        relations: [neko, s2, movie],
        facts: {461203: const MoStoryFacts(platform: 'WEB', eps: 24, minutes: 1.6, listsMainStory: true)},
      );
      expect(_ids(l), [(486347, 'sequel'), (568244, 'sequel'), (599894, 'movie'), (461203, 'extra')]);
      expect(l.first.relation, '续集', reason: '线上的条目用直接关联里的关系名');
      expect(l.last.relation, '衍生', reason: '关系名照 Bangumi，只是排进番外');
      // 不知道单集时长时（官方来源），记成衍生的网络番进其他。
      final noFacts = moRelatedLayout(subjectId: 420628, currentIsMain: true, line: [s3, s2, s1], relations: [neko, s2, movie]);
      expect(noFacts.last.group, 'other');
    });

    test('番外的页面（猫猫的呢喃）：所属正篇整条排最前，不含自己', () {
      final l = moRelatedLayout(
        subjectId: 461203,
        currentIsMain: false,
        line: [s1, s2, s3],
        relations: [_i(420628, '主线故事', 'TV', '2023-10-21', eps: 24), _i(533096, '续集', 'WEB', '2025-01-13', eps: 24)],
        mainIds: {420628},
      );
      expect(_ids(l), [(420628, 'main'), (486347, 'main'), (568244, 'main'), (533096, 'extra')]);
    });

    test('主线故事指向正篇（外传系列指回本传）进其他；指向不是正篇的进番外', () {
      final l = moRelatedLayout(
        subjectId: 2585,
        currentIsMain: true,
        line: [_i(2585, '', 'TV', '2009-10-02')],
        relations: [_i(1014, '主线故事', 'TV', '2008-10-04'), _i(9, '主线故事', 'OVA', '2010-01-01'), _i(8, '相同世界观', 'TV', '2019-07-12'), _i(7, '角色出演', 'TV', null)],
        mainIds: {1014},
      );
      expect(_ids(l), [(9, 'extra'), (1014, 'other'), (8, 'other')]);
    });

    test('沿线走到的剧场版也收；成人向按开关；当前这部不列', () {
      final adult = MoRelatedItem(id: 5, relation: '续集', platform: 'OVA', date: '2024-01-01', nsfw: true);
      final l = moRelatedLayout(
        subjectId: 420628,
        currentIsMain: true,
        line: [s1, s2],
        lineRest: [_i(331559, '', '剧场版', '2021-12-24', eps: 1), _i(420628, '', 'TV', '2023-10-21')],
        relations: [adult],
        includeNsfw: false,
      );
      expect(_ids(l), [(486347, 'sequel'), (331559, 'movie')]);
    });

    test('分组带进 JSON 再读回来', () {
      final l = moRelatedLayout(subjectId: 420628, currentIsMain: true, line: [s1, s2], relations: const []);
      final back = MoRelatedItem.fromJson(l.single.toJson());
      expect((back.id, back.group), (486347, 'sequel'));
      expect(MoRelatedItem.fromJson(const {'id': 1, 'group': '乱写'}).group, '');
    });
  });

  group('官方来源的退路（只有直接关联）', () {
    test('正篇：前传续集里是正篇的分前后，OVA 续集放番外，不知道时长的衍生放其他', () {
      final l = moRelatedLayoutFromRelations(subjectId: 486347, relations: [
        _i(420628, '前传', 'TV', '2023-10-21', eps: 24),
        _i(568244, '续集', 'TV', '2026-10-02'),
        _i(533096, '衍生', 'WEB', '2025-01-13', eps: 24),
        _i(9, '续集', 'OVA', '2025-06-01', eps: 1),
        _i(599894, '番外篇', '剧场版', '2026-12-11', eps: 1),
      ]);
      expect(_ids(l), [(420628, 'prequel'), (568244, 'sequel'), (599894, 'movie'), (9, 'extra'), (533096, 'other')]);
    });

    test('作品类型不知道的前传、续集：按关系名分进前传、后续，不进番外', () {
      final l = moRelatedLayoutFromRelations(subjectId: 486347, relations: [
        _i(420628, '前传', '', '2023-10-21', eps: 0),
        _i(568244, '续集', '', null, eps: 0),
        _i(9, '番外篇', '', null, eps: 0),
        _i(8, '衍生', '', null, eps: 0),
      ]);
      expect(_ids(l), [(420628, 'prequel'), (568244, 'sequel'), (9, 'extra'), (8, 'other')]);
      // 番外页上，类型不知道的主线故事照样是正篇。
      final side = moRelatedLayoutFromRelations(subjectId: 461203, relations: [_i(420628, '主线故事', '', null, eps: 0)]);
      expect(_ids(side), [(420628, 'main')]);
    });

    test('番外：记了主线故事的，那一部是所属正篇', () {
      final l = moRelatedLayoutFromRelations(subjectId: 461203, relations: [
        _i(420628, '主线故事', 'TV', '2023-10-21', eps: 24),
        _i(533096, '续集', 'WEB', '2025-01-13', eps: 24),
      ]);
      expect(_ids(l), [(420628, 'main'), (533096, 'extra')]);
    });
  });

  group('摩多服务的条目换形状', () {
    test('新版服务端的 related、main_story 带成 layout、main_story', () {
      final v1 = {
        'id': 461203,
        'name': 'x',
        'main_story': false,
        'relations': const [],
        'series': [
          {'id': 420628, 'name': 'A', 'name_cn': '药屋', 'platform': 'TV', 'date': '2023-10-21', 'eps': 24, 'poster': null, 'nsfw': false},
        ],
        'related': [
          {'id': 420628, 'name': 'A', 'name_cn': '药屋', 'platform': 'TV', 'date': '2023-10-21', 'eps': 24, 'poster': 'p/420628/0123456789ab', 'nsfw': false, 'relation': '主线故事', 'group': 'main'},
        ],
      };
      final r = moModuoRelated(v1, Uri.parse('https://img.example'))!;
      expect(r['main_story'], isFalse);
      final layout = [for (final i in r['layout'] as List) MoRelatedItem.fromJson((i as Map).cast())];
      expect((layout.single.group, layout.single.relation, layout.single.imageUrl), ('main', '主线故事', 'https://img.example/p/420628/0123456789ab/m.jpg'));
      // 旧版服务端没有 related：没有 layout，客户端照旧归类。
      expect((moModuoRelated({...v1}..remove('related'), null)!).containsKey('layout'), isFalse);
    });
  });
}
