/// 番剧页资料头和评分浮层用的几样资料：季度、原作类型、导演和制作公司、评分分布、各状态收藏人数。纯 Dart。
///
/// 摩多服务的条目换形状时带着算好的（`mo_season`、`mo_source_type`、`mo_directors`、`mo_studios`，见 `v1_shape.dart`）；
/// Bangumi 官方的条目没有这几项，在这里照服务端同样的规则从条目自己带的东西推：季度看首播日期，原作类型依次看官方标签、
/// 至少 3 人用过的用户标签、资料表「原作」一栏的写法；导演和制作公司先从资料表里取名字（没有人物 id），番剧页再用
/// `/v0/subjects/{id}/persons` 补上 id（[MoSubjectFacts.withPersons]）。
library;

/// 季度：首播日期所在的季（`年-01/04/07/10`），季度最后一个月 15 号以后开播的算下一季（9 月 29 日开播的是 10 月番）。
/// 只有年月的照季度；只有年份或没有日期时 null。和摩多服务的 `season` 同一个规则。
String? moSeasonOf(String? date) {
  final m = RegExp(r'^(\d{4})-(\d{2})(?:-(\d{2}))?').firstMatch(date ?? '');
  if (m == null) return null;
  var year = int.parse(m[1]!);
  final month = int.parse(m[2]!);
  if (month < 1 || month > 12) return null;
  final day = m[3] == null ? null : int.parse(m[3]!);
  var q = (month - 1) ~/ 3 * 3 + 1;
  if (day != null && month % 3 == 0 && day >= 15) {
    q += 3;
    if (q > 12) {
      q = 1;
      year++;
    }
  }
  return '$year-${q.toString().padLeft(2, '0')}';
}

/// 原作类型 → 显示的名字。
const moSourceTypeNames = {
  'original': '原创',
  'manga': '漫画改',
  'novel': '小说改',
  'light_novel': '轻小说改',
  'game': '游戏改',
  'other': '其他',
};

/// 原作类型 → Bangumi 官方标签（`meta_tags`）。官方标签里没有轻小说改，「其他」对应两个（动画改、影视改）。
const moSourceMetaTags = {'original': '原创', 'manga': '漫画改', 'novel': '小说改', 'game': '游戏改'};

const _metaSource = {'原创': 'original', '漫画改': 'manga', '小说改': 'novel', '游戏改': 'game', '动画改': 'other', '影视改': 'other'};
const _tagSource = {
  '原创': 'original',
  '漫画改': 'manga',
  '漫改': 'manga',
  '小说改': 'novel',
  '网文改': 'novel',
  '轻小说改': 'light_novel',
  '轻改': 'light_novel',
  '游戏改': 'game',
};

/// 用户标签至少几个人用过才算。
const moSourceTagMinCount = 3;
const _lightNovelTags = {'轻小说改', '轻改', '轻小说'};
const _originalWords = ['オリジナル', '原创', '原創', '矢立肇', '八手三郎', '東堂いづみ', '东堂泉'];
const _novelWords = ['小説', '小说', '文庫', '文库', 'ライトノベル', '轻小说', 'ノベル'];
const _mangaWords = ['漫画', '連載', '连载', 'コミック', 'マンガ', '週刊', '月刊', 'ジャンプ', 'マガジン', 'サンデー'];
const _gameWords = ['ゲーム', '游戏', '遊戲', 'Game', 'GAME'];

/// 原作类型（官方来源用）：依次看官方标签、至少 [moSourceTagMinCount] 人用过的用户标签、资料表「原作」一栏的写法；都说不出时
/// null。小说改的，用户标签里有轻小说改、轻改、轻小说时算轻小说改。和摩多服务的推法一样，少了最后一步（原作人物的职业）。
String? moSourceTypeOf({required List<String> metaTags, required Map<String, int> tags, String? original}) {
  String lightNovel(String t) => t == 'novel' && tags.keys.any(_lightNovelTags.contains) ? 'light_novel' : t;
  for (final m in metaTags) {
    final t = _metaSource[m];
    if (t != null) return lightNovel(t);
  }
  String? best;
  var bestCount = 0;
  for (final e in tags.entries) {
    final t = _tagSource[e.key];
    if (t != null && e.value >= moSourceTagMinCount && e.value > bestCount) {
      best = t;
      bestCount = e.value;
    }
  }
  if (best != null) return lightNovel(best);
  final text = original?.trim() ?? '';
  if (text.isNotEmpty) {
    final hits = {
      if (_originalWords.any(text.contains)) 'original',
      if (_novelWords.any(text.contains)) 'novel',
      if (_mangaWords.any(text.contains)) 'manga',
      if (_gameWords.any(text.contains)) 'game',
    };
    if (hits.length == 1) return lightNovel(hits.first);
  }
  return null;
}

/// 导演、制作公司那一行的一个名字。[id] 是 Bangumi 的人物 id；只在资料表里写了名字的是 null（不能点）。
class MoCredit {
  const MoCredit({this.id, required this.name, this.nameCn = ''});
  final int? id;
  final String name;
  final String nameCn;

  /// 有中文名用中文名，没有用原名。中文名里包含原名时用原名（公司的中文名常是全称：「若鸿文化」的中文名写成
  /// 「杭州若鸿文化股份有限公司」）。
  String get displayName {
    final cn = nameCn.trim(), n = name.trim();
    if (cn.isEmpty) return n;
    if (n.isNotEmpty && cn != n && cn.contains(n)) return n;
    return cn;
  }

  static MoCredit? fromJson(Object? j) {
    if (j is! Map) return null;
    final name = j['name'];
    if (name is! String || name.trim().isEmpty) return null;
    final id = j['id'];
    return MoCredit(id: id is num && id > 0 ? id.toInt() : null, name: name.trim(), nameCn: (j['name_cn'] as String?)?.trim() ?? '');
  }

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'name_cn': nameCn};

  @override
  bool operator ==(Object other) => other is MoCredit && other.id == id && other.name == name && other.nameCn == nameCn;
  @override
  int get hashCode => Object.hash(id, name, nameCn);
  @override
  String toString() => 'MoCredit($id, $name)';
}

/// 五种收藏人数（Bangumi 的 `collection`）。
class MoCollectionCounts {
  const MoCollectionCounts({this.wish = 0, this.collect = 0, this.doing = 0, this.onHold = 0, this.dropped = 0});
  final int wish, collect, doing, onHold, dropped;

  int get total => wish + collect + doing + onHold + dropped;

  static MoCollectionCounts? fromJson(Object? j) {
    if (j is! Map) return null;
    int v(String k) => j[k] is num ? (j[k] as num).toInt() : 0;
    final c = MoCollectionCounts(wish: v('wish'), collect: v('collect'), doing: v('doing'), onHold: v('on_hold'), dropped: v('dropped'));
    return c.total > 0 ? c : null;
  }

  Map<String, Object?> toJson() => {'wish': wish, 'collect': collect, 'doing': doing, 'on_hold': onHold, 'dropped': dropped};
}

/// 资料头和评分浮层的资料（见库的说明）。都可能缺：缺的项界面上不写。
class MoSubjectFacts {
  const MoSubjectFacts({
    this.season,
    this.sourceType,
    this.directors = const [],
    this.studios = const [],
    this.ratingCount,
    this.collection,
    this.fromService = false,
  });

  /// `年-01/04/07/10`；只知道年份时 null（资料头写「2009 年」）。
  final String? season;

  /// [moSourceTypeNames] 的键；推不出时 null。
  final String? sourceType;
  final List<MoCredit> directors;
  final List<MoCredit> studios;

  /// 1 到 10 分各多少人（下标 0 是 1 分）；没有时 null。
  final List<int>? ratingCount;
  final MoCollectionCounts? collection;

  /// 摩多服务算好的（导演和制作公司带人物 id，不用再取 `/persons`）。
  final bool fromService;

  static const empty = MoSubjectFacts();

  /// 从条目的 JSON 读（`/v0` 的形状；摩多服务的已经换过形状，多带 `mo_*` 几项）。
  static MoSubjectFacts fromJson(Map<String, Object?> j) {
    final rating = j['rating'];
    List<int>? counts;
    final rc = rating is Map ? rating['count'] : null;
    if (rc is Map) {
      final list = [for (var s = 1; s <= 10; s++) rc['$s'] is num ? (rc['$s'] as num).toInt() : 0];
      if (list.any((n) => n > 0)) counts = list;
    }
    final collection = MoCollectionCounts.fromJson(j['collection']);
    List<MoCredit> credits(Object? list) => [for (final c in (list is List ? list : const [])) if (MoCredit.fromJson(c) case final c?) c];
    if (j.containsKey('mo_season') || j.containsKey('mo_source_type') || j.containsKey('mo_directors')) {
      final season = j['mo_season'];
      final source = j['mo_source_type'];
      return MoSubjectFacts(
        season: season is String && season.isNotEmpty ? season : null,
        sourceType: source is String && moSourceTypeNames.containsKey(source) ? source : null,
        directors: credits(j['mo_directors']),
        studios: credits(j['mo_studios']),
        ratingCount: counts,
        collection: collection,
        fromService: true,
      );
    }
    final date = j['date'] ?? j['air_date'];
    final metaTags = [for (final t in (j['meta_tags'] is List ? j['meta_tags'] as List : const [])) if (t is String) t];
    final tags = <String, int>{
      for (final t in (j['tags'] is List ? j['tags'] as List : const []))
        if (t is Map && t['name'] is String) t['name'] as String: t['count'] is num ? (t['count'] as num).toInt() : 0,
    };
    final info = moInfoboxValues(j['infobox']);
    final directors = moSplitCredits(info['导演']);
    return MoSubjectFacts(
      season: moSeasonOf(date is String ? date : null),
      sourceType: moSourceTypeOf(metaTags: metaTags, tags: tags, original: info['原作']),
      directors: [for (final n in (directors.isNotEmpty ? directors : moSplitCredits(info['总导演']))) MoCredit(name: n)],
      studios: [for (final n in moSplitCredits(info['动画制作'])) MoCredit(name: n)],
      ratingCount: counts,
      collection: collection,
    );
  }

  /// 换成从 `/v0/subjects/{id}/persons` 取到的（带人物 id）：导演看「导演」，没有看「总导演」；制作公司看「动画制作」，没有看
  /// 列为「制作」的公司。那边一个也没有的项留着资料表里的名字。
  MoSubjectFacts withPersons(List<({int id, String name, int? type, String relation})> persons) {
    List<MoCredit> pick(bool Function(({int id, String name, int? type, String relation}) p) test) {
      final seen = <int>{};
      return [for (final p in persons) if (test(p) && seen.add(p.id)) MoCredit(id: p.id, name: p.name)];
    }

    var d = pick((p) => p.relation == '导演');
    if (d.isEmpty) d = pick((p) => p.relation == '总导演');
    var s = pick((p) => p.relation == '动画制作');
    if (s.isEmpty) s = pick((p) => p.relation == '制作' && p.type == 2);
    return MoSubjectFacts(
      season: season,
      sourceType: sourceType,
      directors: d.isNotEmpty ? d : directors,
      studios: s.isNotEmpty ? s : studios,
      ratingCount: ratingCount,
      collection: collection,
      fromService: fromService,
    );
  }

  bool get isEmpty => season == null && sourceType == null && directors.isEmpty && studios.isEmpty && ratingCount == null && collection == null;

  /// 存缓存用：写回摩多服务换过形状的那几项（读回来时照 [fromJson] 的摩多服务分支）。
  Map<String, Object?> toJson() => {
        'mo_season': season,
        'mo_source_type': sourceType,
        'mo_directors': [for (final c in directors) c.toJson()],
        'mo_studios': [for (final c in studios) c.toJson()],
        if (collection != null) 'collection': collection!.toJson(),
      };
}

/// 资料表（`infobox`）里的键 → 值（数组的值用「、」连起来）。
Map<String, String> moInfoboxValues(Object? infobox) {
  final out = <String, String>{};
  if (infobox is! List) return out;
  for (final e in infobox) {
    if (e is! Map || e['key'] is! String) continue;
    final v = e['value'];
    final text = v is String
        ? v
        : v is List
            ? [for (final x in v) if (x is Map && x['v'] is String) x['v'] as String else if (x is String) x].join('、')
            : '';
    if (text.trim().isNotEmpty) out.putIfAbsent((e['key'] as String).trim(), () => text.trim());
  }
  return out;
}

/// 资料表里的一串名字拆开：按「、／/,，;；」和「 × 」分，去掉括号里的注，最多 5 个。
List<String> moSplitCredits(String? text) {
  if (text == null || text.trim().isEmpty) return const [];
  final cleaned = text.replaceAll(RegExp(r'[（(][^）)]*[）)]'), '');
  final out = <String>[];
  for (final part in cleaned.split(RegExp(r'[、／/,，;；]| × '))) {
    final n = part.trim();
    if (n.isNotEmpty && !out.contains(n)) out.add(n);
    if (out.length >= 5) break;
  }
  return out;
}
