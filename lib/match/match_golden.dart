/// 认番金标（`test/fixtures/match_golden.json`）：81 个作品组，只有解析出的字段（作品名、季、年份、类型、
/// 集号）和期望的结论。期望来自搬到服务端之前客户端的结果（2026-11-18，自动认对 75、待确认 6、认错 0），
/// 改正表补的组改成核过的条目。
library;

import 'package:moduo_match/moduo_match.dart';

import '../catalog/catalog.dart';
import '../search/search.dart';
import 'match_service.dart';

class MoMatchGoldenResult {
  MoMatchGoldenResult();
  int total = 0;

  /// 期望自动认出、也认成了同一部。
  int autoRight = 0;

  /// 认成了别的条目（期望自动认出、或者期望待确认却自动认了）。
  final wrong = <String>[];

  /// 和期望不同但不算错的（期望自动认出，现在待确认或认不出）。
  final changed = <String>[];

  /// 期望待确认、也待确认。
  int pendingSame = 0;
  final byState = <String, int>{};
}

Future<MoMatchGoldenResult> moRunMatchGolden(MoMatchService service, MoCatalog catalog, MoCatalogSearch search, List<Object?> golden) async {
  final r = MoMatchGoldenResult();
  for (final raw in golden) {
    final g = raw as Map;
    final q = MoMatchQuery.fromJson(g['query']);
    final want = g['expect'] as Map;
    final got = await service.match(catalog, search, q, nsfw: false);
    r.total++;
    final state = got['state'] as String;
    r.byState[state] = (r.byState[state] ?? 0) + 1;
    final label = '${g['work']}（期望 ${want['state']} ${want['id'] ?? ''}，现在 $state ${got['subject_id'] ?? ''}${got['reason'] == null ? '' : ' ${got['reason']}'}）';
    if (want['state'] == 'auto') {
      if (state == 'auto' && got['subject_id'] == want['id']) {
        r.autoRight++;
      } else if (state == 'auto') {
        r.wrong.add(label);
      } else {
        r.changed.add(label);
      }
    } else {
      if (state == 'auto') {
        r.wrong.add(label);
      } else if (state == want['state']) {
        r.pendingSame++;
      } else {
        r.changed.add(label);
      }
    }
  }
  return r;
}
