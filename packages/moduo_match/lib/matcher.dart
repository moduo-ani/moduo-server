/// 认是哪部番（刮削）：搜索、打分、判定、续集和对集的规则。纯 Dart，不依赖 Flutter、数据库和网络。
///
/// 服务端（`/v1/match`）和客户端（来源不是摩多服务、或者服务连不上时在本机认）用的是这同一份，
/// 两边各自实现 [MoMatchCatalog]（服务端读本地库，客户端走 Bangumi 或摩多服务加缓存）。
/// 规则原样搬自客户端的 `MoRecognizer`。
library;

import 'dart:math' as math;

import 'chinese_variants.dart';
import 'models.dart';

/// 认番规则的版本。打分、判定、续集规则一改就要加：小版本变了客户端重认待确认和认不出的组，
/// 大版本变了连自动认出的也重认。
const String moMatchVersion = '1.0.0';

/// 识别用的一个文件（解析出的字段；客户端才有，不发给服务端）。
class MoRecFile {
  const MoRecFile({
    required this.relPath,
    this.title,
    this.season,
    this.episode,
    this.kind,
    this.year,
    this.searchTitles = const <String>[],
  });

  final String relPath;
  final String? title;
  final int? season;
  final double? episode;

  /// `MoReleaseKind.name`（episode、sp、ova、movie、extra…）；null 是解析不出。
  final String? kind;
  final int? year;
  final List<String> searchTitles;

  bool get isMain => kind == 'episode' || (kind == null && episode != null);
  bool get isSpecial => kind == 'sp' || kind == 'ova' || kind == 'oad';

  /// 文件名里解析不出集号、也没标成 SP、PV、菜单、特典的正片（剧场版、单集 OVA 常见这样）。
  bool get isUnnumberedFeature =>
      episode == null && (kind == null || kind == 'episode' || kind == 'movie' || kind == 'ova' || kind == 'oad');
}

/// 条目只有一集正片（剧场版、单集 OVA）时的那一集，不是时 null。条目总集数写着不止一集时
/// 不算（刚开播的 TV 剧集列表里可能暂时只有一集）。
MoBgmEpisode? moSingleMainEpisode(MoBgmSubject subject, List<MoBgmEpisode> episodes) {
  if (subject.eps > 1) return null;
  final main = episodes.where((e) => e.isMain).toList();
  return main.length == 1 ? main.single : null;
}

/// 一个作品组：同一来源、同一文件夹（特典、季这类子文件夹并回上一层）。
class MoRecGroup {
  const MoRecGroup({required this.groupDir, required this.files});
  final String groupDir;
  final List<MoRecFile> files;
}

/// 人工指定的集数规则：怎么把文件里的集数对到章节。
enum MoEpisodeMode {
  /// 自动：集数都在条目内集数里就按它，否则按连续集数，找不到再沿续集找。
  auto,

  /// 按条目内集数（`ep`，从 1 开始）。
  ep,

  /// 按连续集数（`sort`）。
  sort;

  static MoEpisodeMode parse(String? value) => values.firstWhere((m) => m.name == value, orElse: () => MoEpisodeMode.auto);
}

enum MoRecState {
  /// 自动认出来了。
  auto,

  /// 拿不准：分数不够高，或者前两名太接近。存着候选，等人工确认。
  pending,

  /// 认不出（没有像样的候选）：当普通视频。
  unmatched,

  /// 人工指定的（自动识别不覆盖）。
  manual,

  /// 人工标成「不是番剧」。
  ignored,

  /// 这次没能识别（离线、冷却中、联网识别关着），下次再试。
  error,
}

/// 各项分数：名字、季、年份、类型、集数吻合。
class MoMatchParts {
  MoMatchParts({required this.name, required this.season, required this.year, required this.type, this.episodes = 0.5});
  final double name;
  final double season;
  final double year;
  final double type;
  double episodes;

  double get withoutEpisodes => 0.4 * name + 0.2 * season + 0.15 * year + 0.05 * type;
  double get total => withoutEpisodes + 0.2 * episodes;

  String describe() =>
      'name ${name.toStringAsFixed(2)} season ${season.toStringAsFixed(2)} eps ${episodes.toStringAsFixed(2)} '
      'year ${year.toStringAsFixed(2)} type ${type.toStringAsFixed(2)}';

  static double _r(double v) => double.parse(v.toStringAsFixed(3));

  Map<String, Object?> toJson() =>
      {'name': _r(name), 'season': _r(season), 'year': _r(year), 'kind': _r(type), 'episodes': _r(episodes)};

  static MoMatchParts fromJson(Map j) {
    double v(String k) => (j[k] as num?)?.toDouble() ?? 0;
    return MoMatchParts(name: v('name'), season: v('season'), year: v('year'), type: v('kind'), episodes: v('episodes'));
  }
}

/// 一个候选条目和它的分数。
class MoRecCandidate {
  const MoRecCandidate({
    required this.subject,
    required this.score,
    this.detail = '',
    this.nameScore = 0,
    this.yearConflict = false,
    this.parts,
  });
  final MoBgmSubject subject;
  final double score;

  /// 名字的分数（1 是规范化以后完全一样）。
  final double nameScore;

  /// 开播年份和文件夹给的年份差两年以上，或者类型对不上：不自动认定。
  final bool yearConflict;

  /// 各项分数（报告和调试用）。
  final String detail;
  final MoMatchParts? parts;

  Map<String, Object?> toJson() => {
        'id': subject.id,
        'name': subject.displayName,
        'score': double.parse(score.toStringAsFixed(3)),
        if (detail.isNotEmpty) 'detail': detail,
      };

  /// `/v1/match` 回复里的一个候选（条目用 `/v0` 的样子）。
  Map<String, Object?> toMatchJson() => {
        'subject': subject.toJson(),
        'score': double.parse(score.toStringAsFixed(3)),
        'name_score': double.parse(nameScore.toStringAsFixed(3)),
        'year_conflict': yearConflict,
        if (parts != null) 'parts': parts!.toJson(),
      };

  static MoRecCandidate fromMatchJson(Map j) {
    final parts = j['parts'] is Map ? MoMatchParts.fromJson(j['parts'] as Map) : null;
    return MoRecCandidate(
      subject: MoBgmSubject.fromJson((j['subject'] as Map).cast<String, Object?>()),
      score: (j['score'] as num?)?.toDouble() ?? 0,
      nameScore: (j['name_score'] as num?)?.toDouble() ?? 0,
      yearConflict: j['year_conflict'] == true,
      parts: parts,
      detail: parts?.describe() ?? '',
    );
  }
}

/// 一个文件对上的集。
class MoRecFileMatch {
  const MoRecFileMatch({
    required this.subjectId,
    required this.subjectTitle,
    this.episodeId,
    this.episodeNumber,
    this.episodeSort,
    this.episodeTitle = '',
  });

  final int subjectId;

  /// 这个文件所在条目的番名（跨条目连续编号时，和作品组的番名可能不同）。
  final String subjectTitle;
  final int? episodeId;

  /// 条目内的集数（`ep`）。
  final double? episodeNumber;

  /// 连续集数（`sort`）。
  final double? episodeSort;

  /// 集名（没有时空）。
  final String episodeTitle;
}

class MoRecResult {
  const MoRecResult({
    required this.state,
    this.subject,
    this.score = 0,
    this.candidates = const <MoRecCandidate>[],
    this.files = const <String, MoRecFileMatch>{},
    this.queries = const <String>[],
    this.error,
    this.connectivity = false,
    this.reason,
  });

  final MoRecState state;

  /// [error] 是「连不上」（网络问题或者需要代理），界面上带「网络设置」。
  final bool connectivity;
  final MoBgmSubject? subject;
  final double score;
  final List<MoRecCandidate> candidates;

  /// 相对路径 → 对上的集。
  final Map<String, MoRecFileMatch> files;

  /// 这次发出去的搜索词。
  final List<String> queries;
  final String? error;

  /// 待确认、认不出的原因（[MoMatchReason] 里的一个）；自动认出时 null。
  final String? reason;
}

/// 待确认、认不出的原因（`/v1/match` 的 `reason`）。
abstract final class MoMatchReason {
  static const none = 'no_candidate';
  static const lowScore = 'low_score';
  static const yearConflict = 'year_conflict';
  static const kindConflict = 'kind_conflict';
  static const lowName = 'low_name';
  static const close = 'close';

  /// 改正表说不是番剧（服务端只回待确认，由用户点）。
  static const notAnime = 'not_anime';

  /// 改正表要求人来确认（一个文件夹里放了几季、几部剧场版）。
  static const overridePending = 'override_pending';
}

/// 认番要的四样数据。服务端读本地库，客户端走 Bangumi / 摩多服务加缓存。
abstract class MoMatchCatalog {
  /// 搜番，最多 10 条。[yearFrom]、[yearTo] 给了时只搜这几年开播的。
  Future<List<MoBgmSubject>> search(String keyword, {int? yearFrom, int? yearTo});
  Future<MoBgmSubject?> subject(int id);
  Future<List<MoBgmEpisode>> episodes(int subjectId);
  Future<List<MoBgmRelation>> relations(int subjectId);
}

bool _hasCjk(String text) => RegExp(r'[぀-ヿ㐀-鿿豈-﫿가-힯]').hasMatch(text);

/// 一个作品组发给服务端的全部内容：候选名、季、年份、正片集号、像不像剧场版。不含文件名和路径。
class MoMatchQuery {
  MoMatchQuery({
    required this.titles,
    this.season,
    this.year,
    this.episodes = const <double>[],
    this.movieLike = false,
  });

  /// 候选名（多的在前，含中日文的排前面）。
  final List<String> titles;
  final int? season;
  final int? year;

  /// 正片的集号，排好。
  final List<double> episodes;

  /// 没有正片、只有三个以内的剧场版样文件。
  final bool movieLike;

  /// 从作品组算出来（规则同客户端识别器的 `_Summary`）。
  factory MoMatchQuery.ofGroup(MoRecGroup group) {
    final main = group.files.where((f) => f.isMain).toList();
    final source = main.isNotEmpty ? main : group.files;
    // 候选名：按出现次数排（同一个文件夹里两种写法时，多的在前），保持各自顺序。
    final counts = <String, int>{};
    final order = <String>[];
    for (final f in source) {
      for (final t in f.searchTitles) {
        if (!counts.containsKey(t)) order.add(t);
        counts[t] = (counts[t] ?? 0) + 1;
      }
    }
    order.sort((a, b) {
      final ca = _hasCjk(a) ? 1 : 0;
      final cb = _hasCjk(b) ? 1 : 0;
      if (ca != cb) return cb - ca;
      return (counts[b]! - counts[a]!);
    });
    int? mode(Iterable<int?> values) {
      final m = <int, int>{};
      for (final v in values) {
        if (v != null) m[v] = (m[v] ?? 0) + 1;
      }
      if (m.isEmpty) return null;
      return (m.entries.toList()..sort((a, b) => b.value - a.value)).first.key;
    }

    final episodes = [for (final f in main) if (f.episode != null) f.episode!]..sort();
    final movieLike = main.isEmpty &&
        group.files.length <= 3 &&
        group.files.every((f) => f.kind == null || f.kind == 'movie' || f.kind == 'extra' || f.kind == 'pv');
    return MoMatchQuery(
      titles: order,
      season: mode(source.map((f) => f.season)),
      year: mode(group.files.map((f) => f.year)),
      episodes: episodes,
      movieLike: movieLike,
    );
  }

  /// 发给服务端最多几个候选名、几个集号。候选名每个文件最多 3 个，一个作品组里几种写法加起来很少超过
  /// 这个数；打分时每个候选名都要比，所以不能只发前 3 个（搜索词才只用前 3 个）。
  static const int maxTitles = 8;
  static const int maxEpisodes = 500;
  static const int maxTitleChars = 100;

  /// 搜索词：有第二季以后的季数时，第一个是「中文名 第N季」；然后是各候选名。
  List<String> queries() {
    final out = <String>[];
    final s = season;
    if (s != null && s >= 2) {
      final cjk = titles.where(_hasCjk).toList();
      if (cjk.isNotEmpty) out.add('${cjk.first} 第${_cnNumber(s)}季');
    }
    for (final t in titles) {
      if (!out.contains(t)) out.add(t);
    }
    return out;
  }

  /// 发出去的样子。集号不去重：同一集有几个版本时，集数吻合度照现在的算法要按文件数算。
  Map<String, Object?> toJson() => {
        'titles': titles.take(maxTitles).toList(),
        if (season != null) 'season': season,
        if (year != null) 'year': year,
        'kind': movieLike ? 'movie' : 'tv',
        'episodes': [for (final e in episodes.take(maxEpisodes)) e == e.roundToDouble() ? e.toInt() : e],
      };

  /// 读请求；不合规矩时抛 [FormatException]（说明写给接口的 400 用）。
  static MoMatchQuery fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('每一组要是 JSON 对象');
    final t = raw['titles'];
    if (t is! List || t.isEmpty || t.length > maxTitles) throw const FormatException('titles 要有 1–$maxTitles 个');
    final titles = <String>[];
    for (final v in t) {
      if (v is! String || v.trim().isEmpty || v.runes.length > maxTitleChars) {
        throw const FormatException('titles 每个要是不超过 100 字的非空字符串');
      }
      titles.add(v.trim());
    }
    int? small(String key, int min, int max) {
      final v = raw[key];
      if (v == null) return null;
      if (v is! int || v < min || v > max) throw FormatException('$key 要是 $min–$max 的整数');
      return v;
    }

    final season = small('season', 1, 99);
    final year = small('year', 1900, 2100);
    final kind = raw['kind'];
    if (kind != null && kind != 'tv' && kind != 'movie') throw const FormatException('kind 是 tv 或 movie');
    final e = raw['episodes'] ?? const [];
    if (e is! List || e.length > maxEpisodes) throw const FormatException('episodes 最多 500 个');
    final eps = <double>[];
    for (final v in e) {
      if (v is! num || v < 0 || v > 100000) throw const FormatException('episodes 要是 0–100000 的数');
      eps.add(v.toDouble());
    }
    eps.sort();
    return MoMatchQuery(titles: titles, season: season, year: year, episodes: eps, movieLike: kind == 'movie');
  }

  double nameScore(MoBgmSubject s) {
    final names = <String>[s.nameCn, s.name, ...s.aliases].where((n) => n.trim().isNotEmpty);
    var best = 0.0;
    for (final t in titles) {
      final a = moNormalizeTitleForMatch(t);
      if (a.isEmpty) continue;
      for (final n in names) {
        final b = moNormalizeTitleForMatch(n);
        if (b.isEmpty) continue;
        best = math.max(best, moTitleSimilarity(a, b));
      }
    }
    return best;
  }

  double seasonScore(MoBgmSubject s) {
    final subjectSeason = moSubjectSeason(s) ?? 1;
    final want = season;
    if (want == null) return subjectSeason == 1 ? 1.0 : 0.3;
    return subjectSeason == want ? 1.0 : 0.0;
  }

  double yearScore(MoBgmSubject s) {
    final y = year;
    final sy = s.year;
    if (y == null || sy == null) return 0.5;
    final d = (y - sy).abs();
    if (d == 0) return 1.0;
    if (d == 1) return 0.6;
    return 0.0;
  }

  /// 开播年份差两年以上。
  bool yearOff(MoBgmSubject s) {
    final y = year;
    final sy = s.year;
    return y != null && sy != null && (y - sy).abs() >= 2;
  }

  /// 类型对不上：像剧场版的单个文件配了多集的 TV，或者一整季的文件配了剧场版（星际穿越配成了一部 TV 番）。
  bool kindOff(MoBgmSubject s) {
    if (movieLike && !s.isMovie && s.eps > 1) return true;
    if (!movieLike && episodes.length >= 3 && s.isMovie) return true;
    return false;
  }

  bool yearConflict(MoBgmSubject s) => yearOff(s) || kindOff(s);

  double typeScore(MoBgmSubject s) {
    if (movieLike) return s.isMovie || s.eps == 1 ? 1.0 : 0.3;
    if (s.isMovie) return 0.2;
    return 1.0;
  }

  /// 正片集数有多少能在条目的 `ep` 或 `sort` 里找到。
  double episodeFit(MoBgmSubject s, List<MoBgmEpisode> list) {
    final main = list.where((e) => e.isMain).toList();
    if (episodes.isEmpty) {
      if (movieLike) return (s.isMovie || main.length <= 1) ? 1.0 : 0.3;
      return 0.5;
    }
    if (main.isEmpty) return 0.4;
    final ep = {for (final e in main) if (e.ep != null) e.ep!};
    final sort = {for (final e in main) e.sort};
    final inEp = episodes.where(ep.contains).length / episodes.length;
    final inSort = episodes.where(sort.contains).length / episodes.length;
    return math.max(inEp, inSort);
  }
}

/// 搜索、打分、判定的结果（还没对集）。
class MoMatchOutcome {
  const MoMatchOutcome({required this.state, required this.candidates, required this.queries, this.reason});
  final MoRecState state;

  /// 排好的候选（全部）。
  final List<MoRecCandidate> candidates;
  final List<String> queries;
  final String? reason;
}

/// 认番。
class MoMatcher {
  MoMatcher(this.catalog);

  final MoMatchCatalog catalog;

  /// 自动认定的最低分、和第二名至少要差多少。
  static const double acceptScore = 0.72;
  static const double acceptMargin = 0.08;

  /// 自动认定时名字至少要这么像。
  static const double minAutoNameScore = 0.8;

  /// 低于这个分数算认不出。
  static const double pendingScore = 0.45;

  /// 最多发几个搜索词、取几个候选去拿章节、沿续集走几步。
  static const int maxQueries = 3;
  static const int maxEpisodeChecks = 4;
  static const int maxSequelHops = 6;

  /// 搜索、打分、判定。数据取不到时 [catalog] 抛的异常照样往外抛。
  Future<MoMatchOutcome> match(MoMatchQuery query) async {
    final queries = query.queries();
    if (queries.isEmpty) return const MoMatchOutcome(state: MoRecState.unmatched, candidates: [], queries: [], reason: MoMatchReason.none);
    final sent = <String>[];
    final found = <int, MoBgmSubject>{};
    List<MoRecCandidate> ranked = const [];
    // 文件夹给了年份（`2026年07月TV`）时先只搜那两年开播的：同名的老作品很多时，
    // 不限年份的前 10 条里可能根本没有它（攻壳机动队）。
    final y = query.year;
    final passes = <({String q, int? from, int? to})>[
      for (final q in queries.take(maxQueries)) ...[
        if (y != null) (q: q, from: y - 1, to: y),
        (q: q, from: null, to: null),
      ],
    ];
    for (final pass in passes) {
      sent.add(pass.from == null ? pass.q : '${pass.q}（${pass.from}～${pass.to} 年）');
      for (final s in await catalog.search(pass.q, yearFrom: pass.from, yearTo: pass.to)) {
        found.putIfAbsent(s.id, () => s);
      }
      ranked = await rank(query, found.values.toList());
      if (decide(ranked) == MoRecState.auto) break;
    }
    final state = decide(ranked);
    return MoMatchOutcome(state: state, candidates: ranked, queries: sent, reason: reasonOf(query, ranked, state));
  }

  static MoRecState decide(List<MoRecCandidate> ranked) {
    if (ranked.isEmpty || ranked.first.score < pendingScore) return MoRecState.unmatched;
    final first = ranked.first;
    if (first.yearConflict) return MoRecState.pending;
    // 名字本身不够像的不自动认定（别的几项凑出来的高分，星际穿越配成了一部番）。
    if (first.nameScore < minAutoNameScore) return MoRecState.pending;
    final best = first.score;
    final second = ranked.length > 1 ? ranked[1] : null;
    if (best < acceptScore) return MoRecState.pending;
    if (second == null || best - second.score >= acceptMargin) return MoRecState.auto;
    // 前两名接近，但只有第一名的名字完全一样（「尼古喵喵」和「尼古喵喵 迷你动画」）。
    if (first.nameScore >= 0.999 && second.nameScore < 0.999) return MoRecState.auto;
    return MoRecState.pending;
  }

  /// 待确认、认不出的原因（和 [decide] 同一个顺序）。
  static String? reasonOf(MoMatchQuery query, List<MoRecCandidate> ranked, MoRecState state) {
    if (state == MoRecState.auto) return null;
    if (ranked.isEmpty) return MoMatchReason.none;
    final first = ranked.first;
    if (first.score < pendingScore) return MoMatchReason.lowScore;
    if (first.yearConflict) return query.yearOff(first.subject) ? MoMatchReason.yearConflict : MoMatchReason.kindConflict;
    if (first.nameScore < minAutoNameScore) return MoMatchReason.lowName;
    if (first.score < acceptScore) return MoMatchReason.lowScore;
    return MoMatchReason.close;
  }

  /// 给候选打分：先按名字、季、年份、类型粗排，前几名再拿章节看集数对不对得上。
  Future<List<MoRecCandidate>> rank(MoMatchQuery g, List<MoBgmSubject> subjects) async {
    final pre = <(MoBgmSubject, MoMatchParts)>[];
    for (final s in subjects) {
      final name = g.nameScore(s);
      if (name < 0.35) continue;
      pre.add((s, MoMatchParts(name: name, season: g.seasonScore(s), year: g.yearScore(s), type: g.typeScore(s))));
    }
    pre.sort((a, b) => b.$2.withoutEpisodes.compareTo(a.$2.withoutEpisodes));
    final out = <MoRecCandidate>[];
    for (var i = 0; i < pre.length; i++) {
      final (s, parts) = pre[i];
      double fit;
      if (i < maxEpisodeChecks) {
        fit = g.episodeFit(s, await catalog.episodes(s.id));
      } else {
        fit = 0.5;
      }
      parts.episodes = fit;
      out.add(MoRecCandidate(
        subject: s,
        score: parts.total,
        detail: parts.describe(),
        nameScore: parts.name,
        yearConflict: g.yearConflict(s),
        parts: parts,
      ));
    }
    out.sort((a, b) => b.score.compareTo(a.score));
    return out;
  }

  /// 认一个作品组：判定，自动认出时再对集。数据取不到时的异常照样往外抛（客户端包一层换成「出错」）。
  Future<MoRecResult> recognize(MoRecGroup group) async {
    final query = MoMatchQuery.ofGroup(group);
    if (query.queries().isEmpty) {
      return const MoRecResult(state: MoRecState.unmatched, error: '没有可用于搜索的作品名', reason: MoMatchReason.none);
    }
    final o = await match(query);
    final top = o.candidates.take(3).toList();
    if (o.state != MoRecState.auto) {
      return MoRecResult(
        state: o.state,
        candidates: top,
        queries: o.queries,
        score: o.candidates.isEmpty ? 0 : o.candidates.first.score,
        reason: o.reason,
      );
    }
    final best = o.candidates.first;
    final files = await mapEpisodes(best.subject, group.files);
    return MoRecResult(
      state: MoRecState.auto,
      subject: best.subject,
      score: best.score,
      candidates: top,
      files: files,
      queries: o.queries,
    );
  }

  /// 把作品组里的文件对到章节。正片：集数在条目的 `ep` 里就按 `ep` 对，否则按
  /// 连续集数 `sort` 对；条目里找不到的沿「续集」往后找（银魂这种一个文件夹跨
  /// 好几个条目）。SP / OVA 对特别篇（type 1）的 `sort`。特典不对。
  ///
  /// 人工指定时可以给 [offset]（文件集数整体加多少，文件 49～54、条目 1～12 时是
  /// -48）和 [mode]（只按条目内集数 / 只按连续集数）。
  Future<Map<String, MoRecFileMatch>> mapEpisodes(
    MoBgmSubject subject,
    List<MoRecFile> files, {
    int offset = 0,
    MoEpisodeMode mode = MoEpisodeMode.auto,
  }) async {
    final result = <String, MoRecFileMatch>{};
    final episodes = await catalog.episodes(subject.id);
    final main = episodes.where((e) => e.isMain).toList();
    final mainFiles = files.where((f) => f.isMain && f.episode != null).toList();
    double numberOf(MoRecFile f) => f.episode! + offset;
    final numbers = mainFiles.map(numberOf).toList();
    final epSet = {for (final e in main) if (e.ep != null) e.ep!};
    final useEp = switch (mode) {
      MoEpisodeMode.ep => true,
      MoEpisodeMode.sort => false,
      MoEpisodeMode.auto => numbers.isNotEmpty && numbers.every(epSet.contains) && !(subject.eps > 0 && numbers.any((n) => n > subject.eps)),
    };

    MoBgmEpisode? findIn(List<MoBgmEpisode> list, double n, {bool byEp = false}) {
      for (final e in list) {
        if (byEp ? e.ep == n : e.sort == n) return e;
      }
      return null;
    }

    MoRecFileMatch matchOf(MoBgmSubject s, MoBgmEpisode e) => MoRecFileMatch(
          subjectId: s.id,
          subjectTitle: s.displayName,
          episodeId: e.id,
          episodeNumber: e.ep,
          episodeSort: e.sort,
          episodeTitle: e.displayName,
        );

    final missing = <MoRecFile>[];
    for (final f in mainFiles) {
      final n = numberOf(f);
      final e = useEp ? findIn(main, n, byEp: true) : findIn(main, n);
      if (e != null) {
        result[f.relPath] = matchOf(subject, e);
      } else {
        missing.add(f);
      }
    }
    // 条目里没有的连续集数：沿续集往后找（只按条目内集数时不找）。
    if (missing.isNotEmpty && mode != MoEpisodeMode.ep) {
      var current = subject;
      final seen = <int>{subject.id};
      for (var hop = 0; hop < maxSequelHops && missing.isNotEmpty; hop++) {
        final rels = await catalog.relations(current.id);
        MoBgmRelation? next;
        for (final r in rels) {
          if (r.isSequel && r.type == 2 && !seen.contains(r.id)) {
            next = r;
            break;
          }
        }
        if (next == null) break;
        seen.add(next.id);
        final nextSubject = await catalog.subject(next.id) ?? MoBgmSubject(id: next.id, name: next.name);
        final nextMain = (await catalog.episodes(next.id)).where((e) => e.isMain).toList();
        missing.removeWhere((f) {
          final e = findIn(nextMain, numberOf(f));
          if (e == null) return false;
          result[f.relPath] = matchOf(nextSubject, e);
          return true;
        });
        current = nextSubject;
      }
    }
    // 条目只有一集正片：解析不出集号的正片文件都算这一集（同一集多个文件是多个版本）。
    final single = moSingleMainEpisode(subject, episodes);
    if (single != null) {
      for (final f in files) {
        if (!result.containsKey(f.relPath) && f.isUnnumberedFeature) result[f.relPath] = matchOf(subject, single);
      }
    }
    // 对不上集的正片、特典：只记番名。
    final specials = episodes.where((e) => e.type == 1).toList();
    for (final f in files) {
      if (result.containsKey(f.relPath)) continue;
      if (f.isSpecial && f.episode != null) {
        final e = findIn(specials, f.episode!);
        if (e != null) {
          result[f.relPath] = matchOf(subject, e);
          continue;
        }
      }
      result[f.relPath] = MoRecFileMatch(subjectId: subject.id, subjectTitle: subject.displayName);
    }
    return result;
  }

  /// 认出来的条目加上对集时要用到的续集（服务端回给客户端，客户端拿它在本机对集，不用再取）。
  /// 照 [mapEpisodes] 原样走一遍，用的集号就是请求里的那些，所以走到的条目和客户端对集时一样。
  Future<MoMatchChain> chain(MoBgmSubject subject, MoMatchQuery query) async {
    final rec = MoRecordingCatalog(catalog);
    final files = [
      for (final (i, e) in query.episodes.indexed) MoRecFile(relPath: '#$i', episode: e, kind: 'episode'),
    ];
    await MoMatcher(rec).mapEpisodes(subject, files);
    return MoMatchChain(
      subjects: {subject.id: subject, for (final e in rec.seenSubjects.entries) if (e.value != null) e.key: e.value!},
      episodes: rec.seenEpisodes,
      relations: rec.seenRelations,
    );
  }
}

/// 对集要用到的条目、剧集和关联（`/v1/match` 回复里的 `chain`）。
class MoMatchChain {
  const MoMatchChain({required this.subjects, required this.episodes, required this.relations});
  final Map<int, MoBgmSubject> subjects;
  final Map<int, List<MoBgmEpisode>> episodes;
  final Map<int, List<MoBgmRelation>> relations;

  Map<String, Object?> toJson() => {
        'subjects': [for (final s in subjects.values) s.toJson()],
        'episodes': {for (final e in episodes.entries) '${e.key}': [for (final x in e.value) x.toJson()]},
        'relations': {for (final e in relations.entries) '${e.key}': [for (final x in e.value) x.toJson()]},
      };

  static MoMatchChain fromJson(Map j) {
    Map<int, List<T>> byId<T>(Object? raw, T Function(Map<String, Object?>) f) => {
          if (raw is Map)
            for (final e in raw.entries)
              if (int.tryParse('${e.key}') != null && e.value is List)
                int.parse('${e.key}'): [for (final x in e.value as List) if (x is Map) f(x.cast<String, Object?>())],
        };
    return MoMatchChain(
      subjects: {
        for (final s in (j['subjects'] as List? ?? const []))
          if (s is Map) (s['id'] as num).toInt(): MoBgmSubject.fromJson(s.cast<String, Object?>()),
      },
      episodes: byId(j['episodes'], MoBgmEpisode.fromJson),
      relations: byId(j['relations'], MoBgmRelation.fromJson),
    );
  }

  /// 拿这条链在本机对集用的只读目录：链里没有的条目当作没有，没有的剧集、关联当作空。
  MoMatchCatalog get catalog => _ChainCatalog(this);
}

class _ChainCatalog implements MoMatchCatalog {
  _ChainCatalog(this.chain);
  final MoMatchChain chain;
  @override
  Future<List<MoBgmSubject>> search(String keyword, {int? yearFrom, int? yearTo}) async => const [];
  @override
  Future<MoBgmSubject?> subject(int id) async => chain.subjects[id];
  @override
  Future<List<MoBgmEpisode>> episodes(int subjectId) async => chain.episodes[subjectId] ?? const [];
  @override
  Future<List<MoBgmRelation>> relations(int subjectId) async => chain.relations[subjectId] ?? const [];
}

/// 记下取过哪些条目、剧集和关联（[MoMatcher.chain] 用）。
class MoRecordingCatalog implements MoMatchCatalog {
  MoRecordingCatalog(this.inner);
  final MoMatchCatalog inner;
  final Map<int, MoBgmSubject?> seenSubjects = {};
  final Map<int, List<MoBgmEpisode>> seenEpisodes = {};
  final Map<int, List<MoBgmRelation>> seenRelations = {};

  @override
  Future<List<MoBgmSubject>> search(String keyword, {int? yearFrom, int? yearTo}) => inner.search(keyword, yearFrom: yearFrom, yearTo: yearTo);
  @override
  Future<MoBgmSubject?> subject(int id) async => seenSubjects[id] = await inner.subject(id);
  @override
  Future<List<MoBgmEpisode>> episodes(int subjectId) async => seenEpisodes[subjectId] = await inner.episodes(subjectId);
  @override
  Future<List<MoBgmRelation>> relations(int subjectId) async => seenRelations[subjectId] = await inner.relations(subjectId);
}

String _cnNumber(int n) {
  const digits = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九', '十'];
  if (n <= 10) return digits[n];
  if (n < 20) return '十${digits[n - 10]}';
  return '$n';
}

final List<(RegExp, int Function(Match))> _subjectSeasonPatterns = [
  (RegExp(r'第\s*([0-9一二三四五六七八九十]+)\s*[季期]'), (m) => _parseCn(m[1]!)),
  (RegExp(r'(\d+)(?:st|nd|rd|th)\s*season', caseSensitive: false), (m) => int.parse(m[1]!)),
  (RegExp(r'season\s*(\d+)', caseSensitive: false), (m) => int.parse(m[1]!)),
  (RegExp(r'(\d+)\s*期'), (m) => int.parse(m[1]!)),
  (RegExp(r'\s(II|III|IV|V|VI)(?:\s|$)'), (m) => const {'II': 2, 'III': 3, 'IV': 4, 'V': 5, 'VI': 6}[m[1]!]!),
  (RegExp(r'[Ⅱ]'), (m) => 2),
  (RegExp(r'[Ⅲ]'), (m) => 3),
  (RegExp(r'[Ⅳ]'), (m) => 4),
  // 没写季、只写了「第2部分」「Part 2」的：和文件夹名一样当季数比（解析器把
  // 「第2部分」也记成季）。
  (RegExp(r'第\s*([0-9一二三四五六七八九十]+)\s*(?:部分|クール)'), (m) => _parseCn(m[1]!)),
  (RegExp(r'part\s*(\d+)', caseSensitive: false), (m) => int.parse(m[1]!)),
  // 末尾单独一个数字（「赛博朋克：边缘行者 2」）。
  (RegExp(r'(?:^|[\s：:])([2-9])$'), (m) => int.parse(m[1]!)),
];

int _parseCn(String text) {
  final v = int.tryParse(text);
  if (v != null) return v;
  const digits = {'一': 1, '二': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
  if (text == '十') return 10;
  if (text.startsWith('十')) return 10 + (digits[text.substring(1)] ?? 0);
  if (text.length == 2 && text.endsWith('十')) return (digits[text[0]] ?? 0) * 10;
  return digits[text] ?? -1;
}

/// 条目名里写的季数（中文名、原名都看）；没写时 null。
int? moSubjectSeason(MoBgmSubject s) {
  for (final name in [s.nameCn, s.name]) {
    for (final (pattern, value) in _subjectSeasonPatterns) {
      final m = pattern.firstMatch(name);
      if (m != null) {
        final v = value(m);
        if (v > 0) return v;
      }
    }
  }
  return null;
}

final RegExp _seasonWordsForMatch = RegExp(
    r'第\s*[0-9一二三四五六七八九十两]+\s*(季|期|部分|部|クール)|(\d+)(st|nd|rd|th)\s*season|season\s*\d+|\d+\s*期|\s(ii|iii|iv|v|vi)(\s|$)|[ⅱⅲⅳ]',
    caseSensitive: false);

/// 比较名字前的规范化：繁转简、小写、去掉季数写法、空白和标点。
String moNormalizeTitleForMatch(String text) {
  var t = moToSimplifiedChinese(text).toLowerCase();
  t = t.replaceAll(_seasonWordsForMatch, ' ');
  t = t.replaceAll(RegExp(r'''[\s\-–—_.,，。:：;；!！?？~～〜'"“”‘’()（）\[\]【】「」『』・·/&+☆★♪]'''), '');
  return t;
}

/// 两个规范化后的名字有多像（0～1）：完全一样 1；一个包含另一个时按长度比算
/// 0.8 以上；否则两个字一组的 Dice 系数。
double moTitleSimilarity(String a, String b) {
  if (a.isEmpty || b.isEmpty) return 0;
  if (a == b) return 1.0;
  final shorter = a.length <= b.length ? a : b;
  final longer = a.length <= b.length ? b : a;
  // 包含关系只在短的那个占了长的一半以上时才算像（「尼古喵喵」和「尼古喵喵 迷你
  // 动画」）；只是长名字里的一小段（`Interstellar` 和一部名字更长的番）照常比字。
  final ratio = shorter.runes.length / longer.runes.length;
  if (shorter.runes.length >= 2 && ratio >= 0.5 && longer.contains(shorter)) {
    return 0.8 + 0.2 * ratio;
  }
  List<String> bigrams(String s) {
    final r = s.runes.toList();
    if (r.length < 2) return [s];
    return [for (var i = 0; i < r.length - 1; i++) String.fromCharCodes([r[i], r[i + 1]])];
  }

  final x = bigrams(a);
  final y = List<String>.of(bigrams(b));
  var hit = 0;
  for (final g in x) {
    final i = y.indexOf(g);
    if (i >= 0) {
      hit++;
      y.removeAt(i);
    }
  }
  return 2 * hit / (x.length + bigrams(b).length);
}
