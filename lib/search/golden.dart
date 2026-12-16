/// The search golden set (`test/fixtures/golden.json`): queries with the subject id they must find.
/// Used by `tool/golden_eval.dart`, the golden test and the weekly self-check.
library;

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

import 'search.dart';

class MoGoldenResult {
  MoGoldenResult(this.total, this.top1, this.top3, this.byCategory, this.misses, this.negatives);
  final int total;
  final int top1;
  final int top3;
  final Map<String, (int total, int top1, int top3)> byCategory;
  final List<String> misses;
  final List<String> negatives;
}

MoGoldenResult moRunGolden(Database db, MoNormalizer normalizer, Map<String, Object?> golden) {
  final search = MoCatalogSearch(db, normalizer: normalizer);
  var top1 = 0, top3 = 0;
  final byCat = <String, (int, int, int)>{};
  final misses = <String>[];
  for (final raw in golden['items'] as List) {
    final it = raw as Map<String, Object?>;
    final q = it['q'] as String, want = it['id'] as int, cat = it['category'] as String;
    final hits = search.search(q, limit: 10);
    final rank = hits.indexWhere((h) => h.id == want);
    final c = byCat[cat] ?? (0, 0, 0);
    byCat[cat] = (c.$1 + 1, c.$2 + (rank == 0 ? 1 : 0), c.$3 + (rank >= 0 && rank < 3 ? 1 : 0));
    if (rank == 0) top1++;
    if (rank >= 0 && rank < 3) top3++;
    if (rank != 0) {
      final norm = normalizer.normalize(q).text;
      final hasAlias = db.select('SELECT 1 FROM aliases WHERE subject_id = ? AND norm = ? LIMIT 1', [want, norm]).isNotEmpty;
      final top = [for (final h in hits.take(3)) '${h.id} ${h.nameCn.isEmpty ? h.name : h.nameCn}（${h.tier.name}）'].join('；');
      misses.add('[$cat] 「$q」 期望 $want，${rank < 0 ? '前 10 条里没有' : '排第 ${rank + 1}'}；'
          '${hasAlias ? '库里有这个写法' : '库里没有这个写法'}；前 3：$top');
    }
  }
  final negatives = <String>[
    for (final raw in (golden['negatives'] as List? ?? const []))
      () {
        final q = (raw as Map)['q'] as String;
        final hits = search.search(q, limit: 3);
        return '「$q」→ ${hits.isEmpty ? '没有结果' : [for (final h in hits) '${h.id} ${h.nameCn.isEmpty ? h.name : h.nameCn}（${h.tier.name}）'].join('；')}';
      }(),
  ];
  return MoGoldenResult((golden['items'] as List).length, top1, top3, byCat, misses, negatives);
}

