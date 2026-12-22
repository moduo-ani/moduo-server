/// `/v1/match`：认是哪部番。
///
/// 客户端只发解析出的作品名、季、年份、类型、正片集号（[MoMatchQuery]），服务端先查改正表，再用共用包
/// `moduo_match` 搜索、打分、判定；自动认出时回认出的那部和对集要用的续集链，客户端拿它在本机对集。
library;

import 'package:moduo_match/moduo_match.dart';
import 'package:moduo_protocol/normalize.dart';

import '../catalog/catalog.dart';
import '../search/search.dart';
import 'match_catalog.dart';
import 'overrides.dart';

class MoMatchService {
  MoMatchService({required this.normalizer, this.overrides});

  final MoNormalizer normalizer;
  final MoMatchOverridesFile? overrides;

  /// 回复里最多几个候选。
  static const int maxCandidates = 5;

  MoMatchOverrides get _table => overrides?.current ?? MoMatchOverrides.empty;

  /// 共用包的版本加改正表的修订号（`1.0.0+o.3f9a1c2b`）。变了客户端就重认待确认和认不出的组。
  String get version => '$moMatchVersion+o.${_table.revision}';

  /// 认一组，回 `/v1/match` 的一个结果（不含 `matcher_version`）。[pause] 见 [MoServerMatchCatalog.pause]。
  Future<Map<String, Object?>> match(MoCatalog catalog, MoCatalogSearch search, MoMatchQuery query,
      {required bool nsfw, Future<void> Function()? pause}) async {
    final data = MoServerMatchCatalog(catalog, search, nsfw: nsfw, pause: pause);
    final matcher = MoMatcher(data);
    final o = await matcher.match(query);
    final hit = _table.find(query, normalizer);
    var state = o.state;
    var reason = o.reason;
    var candidates = o.candidates;
    if (hit != null) {
      if (hit.subjectId != null) {
        final s = await data.subject(hit.subjectId!);
        if (s != null) {
          state = MoRecState.auto;
          reason = null;
          candidates = [
            MoRecCandidate(subject: s, score: 1, nameScore: 1, detail: '改正表第 ${hit.line} 行'),
            ...o.candidates.where((c) => c.subject.id != s.id),
          ];
        }
      } else {
        state = MoRecState.pending;
        reason = hit.verdict == 'not_anime' ? MoMatchReason.notAnime : MoMatchReason.overridePending;
      }
    }
    final best = state == MoRecState.auto ? candidates.first : null;
    final chain = best == null ? null : await matcher.chain(best.subject, query);
    return {
      'state': state.name,
      'subject_id': best?.subject.id,
      'score': double.parse((candidates.isEmpty ? 0.0 : candidates.first.score).toStringAsFixed(3)),
      'reason': reason,
      'candidates': [for (final c in candidates.take(maxCandidates)) c.toMatchJson()],
      'chain': chain?.toJson(),
    };
  }
}
