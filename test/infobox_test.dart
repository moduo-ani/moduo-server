import 'package:moduo_server/catalog/bangumi_data.dart';
import 'package:moduo_server/catalog/infobox.dart';
import 'package:moduo_server/catalog/t2s.dart';
import 'package:test/test.dart';

void main() {
  test('infobox：普通字段、多行列表、带键的列表项只留值、一行写完的列表', () {
    final b = MoInfobox.parse('{{Infobox animanga/TVAnime\r\n|中文名= Code Geass 反叛的鲁路修R2\r\n|别名={\r\n[叛逆的鲁路修R2]\r\n'
        '[英文名|Code Geass: Lelouch of the Rebellion R2]\r\n}\r\n|话数= 25\r\n|放送开始= 2008年4月6日\r\n|放送星期= 星期日\r\n'
        '|其他={[a][键|b]}\r\n}}');
    expect(b.first('中文名'), 'Code Geass 反叛的鲁路修R2');
    expect(b.all('别名'), ['叛逆的鲁路修R2', 'Code Geass: Lelouch of the Rebellion R2']);
    expect(b.all('其他'), ['a', 'b']);
    expect(moParseEpisodeCount(b.first('话数')), 25);
    expect(moParseInfoboxDate(b.first('放送开始')), '2008-04-06');
    expect(moParseWeekday(b.first('放送星期')), 7);
    expect(MoInfobox.parse(null).fields, isEmpty);
  });

  test('日期、星期、话数的各种写法', () {
    expect(moParseInfoboxDate('2023-09-29'), '2023-09-29');
    expect(moParseInfoboxDate('2023年9月'), '2023-09');
    expect(moParseInfoboxDate('2023年'), '2023');
    expect(moParseInfoboxDate('未定'), isNull);
    expect(moParseWeekday('周五'), 5);
    expect(moParseWeekday('金曜日'), 5);
    expect(moParseWeekday('Monday'), 1);
    expect(moParseWeekday('不定'), isNull);
    expect(moParseEpisodeCount('全12话'), 12);
    expect(moParseEpisodeCount('未知'), isNull);
  });

  test('bangumi-data 的放送星期按日本时间算', () {
    // 2023-09-29 14:00 UTC = 9-29 23:00 日本时间，周五。
    expect(moBroadcastWeekday('R/2023-09-29T14:00:00.000Z/P7D', null), 5);
    // 15:30 UTC 已经是日本时间的第二天。
    expect(moBroadcastWeekday('R/2023-09-29T15:30:00.000Z/P7D', null), 5, reason: '日本时间周六 0:30 按电视表算周五 24:30');
    expect(moBroadcastSlot('R/2023-09-29T15:30:00.000Z/P7D', null)?.time, '24:30');
    expect(moBroadcastSlot('R/2023-09-29T19:59:00.000Z/P7D', null), (weekday: 5, time: '28:59'));
    expect(moBroadcastSlot('R/2023-09-29T20:00:00.000Z/P7D', null), (weekday: 6, time: '05:00'));
    expect(moBroadcastSlot(null, '2023-09-29'), (weekday: 5, time: null));
    expect(moBroadcastWeekday(null, '2023-09-29T14:00:00.000Z'), 5);
    expect(moBroadcastWeekday('R/2023-09-29T14:00:00.000Z/P0D', null), isNull, reason: '不是每周放送、又没有开播时间：不猜');
  });

  test('OpenCC 单字表：只留单字、取第一个候选、跳过注释', () {
    final t = moParseT2s('# 注释\n藥\t药\n乾\t干 乾\n說明\t说明\n只\t只\n');
    expect(t[0x85E5], 0x836F);
    expect(t['乾'.runes.first], '干'.runes.first);
    expect(t.length, 2);
  });
}
