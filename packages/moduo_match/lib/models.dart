/// Bangumi 公开接口（`api.bgm.tv/v0`）返回的数据里摩多用到的部分。纯 Dart。
library;

import 'facts.dart';

export 'facts.dart';

/// 条目（番剧）。
class MoBgmSubject {
  const MoBgmSubject({
    required this.id,
    required this.name,
    this.nameCn = '',
    this.date,
    this.platform = '',
    this.eps = 0,
    this.aliases = const <String>[],
    this.imageUrl,
    this.nsfw = false,
  });

  final int id;

  /// 成人向条目（Bangumi 的 `nsfw`）。
  final bool nsfw;

  /// 原名（日文为主）。
  final String name;
  final String nameCn;

  /// `YYYY-MM-DD`，没有时为 null。
  final String? date;

  /// `TV`、`剧场版`、`OVA`、`WEB` 等。
  final String platform;

  /// 本篇集数（`eps` 或 `total_episodes`）。
  final int eps;

  /// `infobox` 里的「别名」「中文名」。
  final List<String> aliases;

  /// 海报（`images.common`，没有时 `images.medium` / `large`）。
  final String? imageUrl;

  /// 界面上的番名：有中文名用中文名。
  String get displayName => nameCn.trim().isNotEmpty ? nameCn.trim() : name.trim();

  int? get year {
    final d = date;
    if (d == null || d.length < 4) return null;
    return int.tryParse(d.substring(0, 4));
  }

  bool get isMovie => platform.contains('剧场版') || platform.toLowerCase() == 'movie';

  static MoBgmSubject fromJson(Map<String, Object?> j) {
    final images = j['images'];
    String? image;
    if (images is Map) {
      for (final key in const ['common', 'medium', 'large']) {
        final v = images[key];
        if (v is String && v.trim().isNotEmpty) {
          image = v.trim();
          break;
        }
      }
    }
    final aliases = <String>[];
    final infobox = j['infobox'];
    if (infobox is List) {
      for (final item in infobox) {
        if (item is! Map) continue;
        final key = item['key'];
        if (key != '别名' && key != '中文名') continue;
        final value = item['value'];
        if (value is String && value.trim().isNotEmpty) {
          aliases.add(value.trim());
        } else if (value is List) {
          for (final v in value) {
            final s = v is Map ? v['v'] : v;
            if (s is String && s.trim().isNotEmpty) aliases.add(s.trim());
          }
        }
      }
    }
    int eps = 0;
    for (final key in const ['eps', 'total_episodes']) {
      final v = j[key];
      if (v is num && v > 0) {
        eps = v.toInt();
        break;
      }
    }
    final date = j['date'];
    return MoBgmSubject(
      id: (j['id'] as num).toInt(),
      name: (j['name'] as String?) ?? '',
      nameCn: (j['name_cn'] as String?) ?? '',
      date: date is String && date.isNotEmpty ? date : null,
      platform: (j['platform'] as String?) ?? '',
      eps: eps,
      aliases: aliases,
      imageUrl: image,
      nsfw: j['nsfw'] == true,
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'name_cn': nameCn,
        if (date != null) 'date': date,
        'platform': platform,
        'eps': eps,
        if (aliases.isNotEmpty)
          'infobox': [
            {'key': '别名', 'value': [for (final a in aliases) {'v': a}]},
          ],
        if (imageUrl != null) 'images': {'common': imageUrl},
        if (nsfw) 'nsfw': true,
      };
}

/// 章节。
class MoBgmEpisode {
  const MoBgmEpisode({
    required this.id,
    required this.type,
    required this.sort,
    this.ep,
    this.name = '',
    this.nameCn = '',
    this.airdate = '',
  });

  final int id;

  /// 0 本篇、1 特别篇（SP）、2 OP、3 ED、4 预告、5 MAD、6 其他。
  final int type;

  /// 同类条目里的连续集数（药屋第三季是 49～60）。
  final double sort;

  /// 条目内的集数（从 1 开始，非本篇没有意义）。
  final double? ep;
  final String name;
  final String nameCn;
  final String airdate;

  bool get isMain => type == 0;

  /// 集名：有中文名用中文名。
  String get displayName => nameCn.trim().isNotEmpty ? nameCn.trim() : name.trim();

  static MoBgmEpisode fromJson(Map<String, Object?> j) => MoBgmEpisode(
        id: (j['id'] as num).toInt(),
        type: (j['type'] as num?)?.toInt() ?? 0,
        sort: (j['sort'] as num?)?.toDouble() ?? 0,
        ep: (j['ep'] as num?)?.toDouble(),
        name: (j['name'] as String?) ?? '',
        nameCn: (j['name_cn'] as String?) ?? '',
        airdate: (j['airdate'] as String?) ?? '',
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'type': type,
        'sort': sort,
        if (ep != null) 'ep': ep,
        'name': name,
        'name_cn': nameCn,
        'airdate': airdate,
      };
}

/// 关联条目。
class MoBgmRelation {
  const MoBgmRelation({required this.id, required this.relation, this.type = 2, this.name = ''});

  final int id;

  /// 「前传」「续集」「番外篇」「书籍」…
  final String relation;

  /// 条目类型，2 是动画。
  final int type;
  final String name;

  bool get isSequel => relation == '续集';
  bool get isPrequel => relation == '前传';

  static MoBgmRelation fromJson(Map<String, Object?> j) => MoBgmRelation(
        id: (j['id'] as num).toInt(),
        relation: (j['relation'] as String?) ?? '',
        type: (j['type'] as num?)?.toInt() ?? 0,
        name: ((j['name_cn'] as String?)?.isNotEmpty ?? false)
            ? j['name_cn'] as String
            : (j['name'] as String?) ?? '',
      );

  Map<String, Object?> toJson() => {'id': id, 'relation': relation, 'type': type, 'name': name};
}

/// 找番目录里的一部番：每日放送、按年月浏览、搜索三种接口返回的条目都转成它。
/// 三种接口的字段写法不一样（评分在 `rating` 里或顶层、图片是 `images` 或 `image`），这里统一。
class MoBgmCatalogItem {
  const MoBgmCatalogItem({
    required this.id,
    required this.name,
    this.nameCn = '',
    this.date,
    this.airWeekday,
    this.imageUrl,
    this.largeImageUrl,
    this.score,
    this.rank,
    this.ratingTotal = 0,
    this.eps = 0,
    this.platform = '',
    this.tags = const <String>[],
    this.summary = '',
    this.mikanId,
    this.nsfw = false,
    this.airTime,
    this.collects,
    this.facts = MoSubjectFacts.empty,
  });

  /// 资料头和评分浮层的几样资料（季度、原作类型、导演和制作公司、评分分布、收藏人数）；列表里的条目多半只有季度。
  final MoSubjectFacts facts;

  /// 成人向条目（Bangumi 的 `nsfw`）。
  final bool nsfw;

  final int id;
  final String name;
  final String nameCn;

  /// 放送时间，日本时间 `HH:MM`，深夜档照电视表写过 24 点（`25:30` 是 [airWeekday] 那天深夜、次日 01:30）。
  /// 只有摩多服务的条目带（来自 bangumi-data），没有时 null。
  final String? airTime;

  /// 收藏人数（想看、看过、在看、搁置、抛弃之和）。只有摩多服务的每日放送和条目带，没有时 null。
  final int? collects;

  /// 蜜柑计划的番剧 id（只有摩多服务的条目带：`sites.mikan`，来自 bangumi-data）。
  final int? mikanId;

  /// `YYYY-MM-DD`。
  final String? date;

  /// 1 周一 … 7 周日（只有每日放送有）。
  final int? airWeekday;

  /// 格子里用的图（`common`，没有时 `medium` / `large`）。
  final String? imageUrl;

  /// 番剧页用的大图（`large`）。
  final String? largeImageUrl;
  final double? score;
  final int? rank;

  /// 评分人数。
  final int ratingTotal;
  final int eps;

  /// `TV`、`剧场版`、`OVA`、`WEB`…（每日放送没有）。
  final String platform;

  /// 标签名（按人数从多到少，最多 12 个）。
  final List<String> tags;
  final String summary;

  String get displayName => nameCn.trim().isNotEmpty ? nameCn.trim() : name.trim();

  int? get year {
    final d = date;
    if (d == null || d.length < 4) return null;
    return int.tryParse(d.substring(0, 4));
  }

  static String? _image(Object? images, List<String> keys) {
    if (images is Map) {
      for (final k in keys) {
        final v = images[k];
        if (v is String && v.trim().isNotEmpty) return v.trim();
      }
    }
    return null;
  }

  static MoBgmCatalogItem fromJson(Map<String, Object?> j) {
    final images = j['images'];
    final single = j['image'];
    final rating = j['rating'];
    double? score;
    int? rank;
    var total = 0;
    if (rating is Map) {
      final s = rating['score'];
      if (s is num && s > 0) score = s.toDouble();
      final r = rating['rank'];
      if (r is num && r > 0) rank = r.toInt();
      final t = rating['total'];
      if (t is num) total = t.toInt();
    }
    final topScore = j['score'];
    if (score == null && topScore is num && topScore > 0) score = topScore.toDouble();
    final topRank = j['rank'];
    if (rank == null && topRank is num && topRank > 0) rank = topRank.toInt();
    var eps = 0;
    for (final key in const ['eps', 'total_episodes', 'eps_count']) {
      final v = j[key];
      if (v is num && v > 0) {
        eps = v.toInt();
        break;
      }
    }
    final tags = <String>[];
    final rawTags = j['tags'];
    if (rawTags is List) {
      for (final t in rawTags) {
        final n = t is Map ? t['name'] : t;
        if (n is String && n.trim().isNotEmpty && tags.length < 12) tags.add(n.trim());
      }
    }
    final date = j['date'] ?? j['air_date'];
    final weekday = j['air_weekday'];
    final airTime = j['air_time'];
    final collects = j['collects'];
    final sites = j['sites'];
    final mikan = sites is Map ? int.tryParse('${sites['mikan'] ?? ''}') : null;
    return MoBgmCatalogItem(
      mikanId: mikan,
      nsfw: j['nsfw'] == true,
      id: (j['id'] as num).toInt(),
      name: (j['name'] as String?) ?? '',
      nameCn: (j['name_cn'] as String?) ?? '',
      date: date is String && date.isNotEmpty ? date : null,
      airWeekday: weekday is num && weekday >= 1 && weekday <= 7 ? weekday.toInt() : null,
      imageUrl: _image(images, const ['common', 'medium', 'large']) ?? (single is String && single.isNotEmpty ? single : null),
      largeImageUrl: _image(images, const ['large', 'common', 'medium']) ?? (single is String && single.isNotEmpty ? single : null),
      score: score,
      rank: rank,
      ratingTotal: total,
      eps: eps,
      platform: (j['platform'] as String?) ?? '',
      tags: tags,
      summary: (j['summary'] as String?) ?? '',
      airTime: airTime is String && RegExp(r'^\d{2}:\d{2}$').hasMatch(airTime) ? airTime : null,
      collects: collects is num && collects >= 0 ? collects.toInt() : null,
      facts: MoSubjectFacts.fromJson(j),
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'name_cn': nameCn,
        if (date != null) 'date': date,
        if (airWeekday != null) 'air_weekday': airWeekday,
        if (airTime != null) 'air_time': airTime,
        if (collects != null) 'collects': collects,
        'images': {if (imageUrl != null) 'common': imageUrl, if (largeImageUrl != null) 'large': largeImageUrl},
        'rating': {
          if (score != null) 'score': score,
          if (rank != null) 'rank': rank,
          'total': ratingTotal,
          if (facts.ratingCount case final c?) 'count': {for (var s = 1; s <= 10; s++) '$s': c[s - 1]},
        },
        'eps': eps,
        'platform': platform,
        'tags': [for (final t in tags) {'name': t}],
        'summary': summary,
        if (mikanId != null) 'sites': {'mikan': '$mikanId'},
        if (nsfw) 'nsfw': true,
        ...facts.toJson(),
      };
}

/// 一页目录（浏览、搜索）：这一页的条目和总数。
class MoBgmCatalogPage {
  const MoBgmCatalogPage({this.items = const [], this.total = 0});
  final List<MoBgmCatalogItem> items;
  final int total;

  static MoBgmCatalogPage fromJson(Object? j) {
    if (j is! Map) return const MoBgmCatalogPage();
    final data = j['data'];
    final total = j['total'];
    return MoBgmCatalogPage(
      items: [
        if (data is List)
          for (final item in data)
            if (item is Map && item['id'] is num) MoBgmCatalogItem.fromJson(item.cast<String, Object?>()),
      ],
      total: total is num ? total.toInt() : 0,
    );
  }

  Map<String, Object?> toJson() => {'total': total, 'data': [for (final i in items) i.toJson()]};
}
