import 'package:moduo_protocol/normalize.dart';
import 'package:test/test.dart';

void main() {
  const n = MoNormalizer();
  String norm(String s) => n.normalize(s).text;

  test('全半角、大小写、空格和标点', () {
    expect(norm('ＦＡＴＥ／ｓｔａｙ　ｎｉｇｈｔ'), 'fatestaynight');
    expect(norm('Code Geass: Hangyaku no Lelouch'), 'codegeasshangyakunolelouch');
    expect(norm('葬送的芙莉莲 ～●●的魔法～'), '葬送的芙莉莲的魔法');
    expect(norm('！？・「」'), '');
  });

  test('片假名转平假名；半角片假名先转全角（浊音合成一个字）', () {
    expect(norm('フリーレン'), 'ふりーれん');
    expect(norm('ｶﾞﾝﾀﾞﾑ'), 'がんだむ');
    expect(norm('ガンダム'), norm('がんだむ'));
  });

  test('季数写法统一，数字另外返回', () {
    for (final s in ['药屋少女的呢喃 第二季', '药屋少女的呢喃 第2季', '药屋少女的呢喃 第2期', '药屋少女的呢喃 Season 2', '药屋少女的呢喃 2nd Season', '药屋少女的呢喃 S2']) {
      final r = n.normalize(s);
      expect(r.text, '药屋少女的呢喃季2', reason: s);
      expect(r.season, 2, reason: s);
    }
    expect(n.normalize('某科学的超电磁炮 第十二期').season, 12);
    expect(n.normalize('四季').season, isNull);
    expect(n.normalize('sss').season, isNull);
  });

  test('罗马数字：Ⅱ 和单独的 ii、iii 转成数字，单个 i / v / x 不动', () {
    expect(norm('Fate/Zero Ⅱ'), 'fatezero2');
    expect(norm('Rozen Maiden III'), 'rozenmaiden3');
    expect(norm('Kingdom IV'), 'kingdom4');
    expect(norm('Mix'), 'mix');
    expect(norm('Gundam X'), 'gundamx');
  });

  test('繁简：给了字表就转，没给就不动', () {
    const t = MoNormalizer(t2s: {0x85E5: 0x836F, 0x5C11: 0x5C11}); // 藥 → 药
    expect(t.normalize('藥屋').text, '药屋');
    expect(norm('藥屋'), '藥屋');
  });

  test('三元组相似度', () {
    expect(moTrigramSimilarity('葬送的芙莉莲', '葬送的芙莉莲'), 1);
    expect(moTrigramSimilarity('葬送的芙丽莲', '葬送的芙莉莲'), lessThan(1));
    expect(moTrigramSimilarity('葬送的芙丽莲', '葬送的芙莉莲'), greaterThan(0));
  });
}
