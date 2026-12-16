import 'package:moduo_server/catalog/people.dart';
import 'package:test/test.dart';

/// 条目上推出来的字段（原作类型、季度、导演和制作公司的名字）和人物、角色资料表的解析。
void main() {
  group('原作类型', () {
    test('先看官方标签；小说改的用户标签里有轻小说就算轻小说改', () {
      expect(moSourceTypeOf(metaTags: ['TV', '漫画改'], tags: const {}), (type: 'manga', basis: MoSourceBasis.metaTags));
      expect(moSourceTypeOf(metaTags: ['小说改'], tags: const {'轻小说改': 1})?.type, 'light_novel');
      expect(moSourceTypeOf(metaTags: ['小说改'], tags: const {'网文': 10})?.type, 'novel');
      expect(moSourceTypeOf(metaTags: ['动画改'], tags: const {})?.type, 'other');
    });

    test('没有官方标签时看用户标签（至少 3 人用过，取人数最多的）', () {
      expect(moSourceTypeOf(metaTags: ['TV'], tags: const {'原创': 5, '漫改': 3}), (type: 'original', basis: MoSourceBasis.tags));
      expect(moSourceTypeOf(metaTags: const [], tags: const {'轻改': 12, '小说改': 4})?.type, 'light_novel');
      expect(moSourceTypeOf(metaTags: const [], tags: const {'原创': 2}), isNull, reason: '两个人用过的不算');
    });

    test('再看资料表的「原作」：只认出一种才算', () {
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '山田鐘人・アベツカサ（小学館「週刊少年サンデー」連載中）'),
          (type: 'manga', basis: MoSourceBasis.infobox));
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '矢立肇')?.type, 'original');
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '某某（電撃文庫）')?.type, 'novel');
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '漫画和小説都有'), isNull);
      expect(moSourceTypeOf(metaTags: const [], tags: const {}, original: '尾田栄一郎'), isNull);
    });

    test('「原作」人物的职业：都是漫画家算漫画改，都是作家算小说改，公司和混着的不算', () {
      expect(moSourceTypeOfCareers([(type: 1, career: ['mangaka'])]), 'manga');
      expect(moSourceTypeOfCareers([(type: 1, career: ['writer', 'producer'])]), 'novel');
      expect(moSourceTypeOfCareers([(type: 1, career: ['mangaka']), (type: 1, career: ['writer'])]), isNull);
      expect(moSourceTypeOfCareers([(type: 2, career: ['mangaka'])]), isNull);
      expect(moSourceTypeOfCareers(const []), isNull);
    });
  });

  test('季度：首播日期所在的季，季度最后一个月 15 号以后开播的算下一季；只有年份的没有', () {
    expect(moSeasonOf('2023-09-29'), '2023-10', reason: '9 月底开播的算 10 月番');
    expect(moSeasonOf('2023-09-15'), '2023-10');
    expect(moSeasonOf('2023-09-14'), '2023-07');
    expect(moSeasonOf('2023-12-20'), '2024-01', reason: '12 月下旬开播的算第二年 1 月');
    expect(moSeasonOf('2024-03-31'), '2024-04');
    expect(moSeasonOf('2024-01-05'), '2024-01');
    expect(moSeasonOf('2024-02-28'), '2024-01', reason: '只看季度最后一个月');
    expect(moSeasonOf('2024-06'), '2024-04', reason: '只有年月的照季度');
    expect(moSeasonOf('2024'), isNull);
    expect(moSeasonOf(null), isNull);
  });

  test('资料表里的名字：按常见分隔符拆开，括号里的注去掉，去重', () {
    expect(moSplitCredit('渡辺信一郎'), ['渡辺信一郎']);
    expect(moSplitCredit('A、B / C，A'), ['A', 'B', 'C']);
    expect(moSplitCredit('斎藤圭一郎(OP1&2)'), ['斎藤圭一郎']);
    expect(moSplitCredit('サンライズ × バンダイ'), ['サンライズ', 'バンダイ']);
    expect(moSplitCredit(''), isEmpty);
    expect(moSplitCredit(null), isEmpty);
  });

  test('人物资料表：简体中文名、别名、性别、生日、血型、身高', () {
    final f = MoPeopleFields.parse('{{Infobox Crt\r\n|简体中文名= 水树奈奈\r\n|别名={\r\n[第二中文名|]\r\n[日文名|近藤奈々 (こんどう なな)]\r\n'
        '[罗马字|Mizuki Nana]\r\n}\r\n|性别= 女\r\n|生日= 1980年1月21日\r\n|血型= O型\r\n|身高= 153cm\r\n|体重= \r\n}}');
    expect(f.nameCn, '水树奈奈');
    expect(f.aliases(), ['近藤奈々 (こんどう なな)', 'Mizuki Nana']);
    expect(f.gender, '女');
    expect(f.birthday, '1980年1月21日');
    expect(f.birth, (year: 1980, month: 1, day: 21));
    expect(f.bloodType, 'O');
    expect(f.height, '153cm');
    expect(f.weight, isNull);
  });

  test('生日：只有年、只有月日、前面是虚构纪年的不取年', () {
    expect(moParseBirthday('1959年'), (year: 1959, month: null, day: null));
    expect(moParseBirthday('12月5日'), (year: null, month: 12, day: 5));
    expect(moParseBirthday('皇历2000年7月10日'), (year: null, month: 7, day: 10));
    expect(moParseBirthday('1993-01-18'), (year: 1993, month: 1, day: 18));
    expect(moParseBirthday('不明'), (year: null, month: null, day: null));
    expect(moParseBirthday(null), (year: null, month: null, day: null));
  });
}
