/// 番剧页「关联」的归类（番剧页-关联方案 R2）：服务端和客户端用同一份。纯 Dart。
///
/// 输入当前条目的关联（`relations`）和沿前传 / 续集走到头的整条线（`series`，只有摩多服务给），输出四组：
/// 前传、后续、剧场版、其他。规则六条：
///
/// 1. 去掉不显示的关系（角色出演、不同世界观、联动、改编、其他）和不是动画的条目。
/// 2. 剧场版：对方是剧场版的，不管关系是什么（第 1 步去掉的除外）。整条线上的剧场版也归这里。
/// 3. 前传 / 后续：有整条线时，按开播先后排在当前这部前面的是前传、后面的是后续；没有整条线时（官方来源）
///    只看关系名「前传」「续集」。
/// 4. 其他：番外篇、总集篇、全集、主线故事、相同世界观、不同演绎、衍生。
/// 5. 同一部只出现一次：剧场版 > 前传 / 后续 > 其他。当前这部不列。
/// 6. 每组按开播日期排（没有日期的排最后，同一天按编号）。封顶和展开是界面的事（[moRelatedPageSize]）。
///
/// 第二版：关系照 Bangumi，
/// 只加显示用的分组和先后：正篇 → 前传 → 后续 → 剧场版 → 番外 → 其他（[moRelatedLayout]，每项带
/// [MoRelatedItem.group]）。旧的 [moRelatedGroups] 留着给旧数据用。
library;

/// 一部关联的番。摩多服务的 `relations`、`series` 每项和官方 `/v0/subjects/{id}/subjects` 每项都换成它。
class MoRelatedItem {
  const MoRelatedItem({
    required this.id,
    this.relation = '',
    this.type = 2,
    this.name = '',
    this.nameCn = '',
    this.platform = '',
    this.date,
    this.eps = 0,
    this.imageUrl,
    this.nsfw = false,
    this.group = '',
  });

  final int id;

  /// 番剧页上排在哪一组（[moRelatedGroupOrder] 里的一个）；还没归过时是空的。
  final String group;

  /// 「前传」「续集」「番外篇」…（官方接口的写法）。整条线上的条目没有关系名时是空的。
  final String relation;

  /// 条目类型，2 是动画（官方来源会回书、游戏、音乐）。
  final int type;
  final String name;
  final String nameCn;

  /// `TV`、`剧场版`、`OVA`、`WEB`；不知道时是空的（官方来源本机又没有这部的资料）。
  final String platform;

  /// `YYYY-MM-DD`；不知道时 null。
  final String? date;

  /// 本篇集数；不知道时 0。
  final int eps;

  /// 海报（`images.common`，没有时 `medium` / `large` / `small` / `grid`）。
  final String? imageUrl;

  /// 成人向条目。
  final bool nsfw;

  bool get isAnime => type == 2;
  bool get isMovie => platform.contains('剧场版') || platform.toLowerCase() == 'movie';
  String get displayName => nameCn.trim().isNotEmpty ? nameCn.trim() : name.trim();

  int? get year {
    final d = date;
    if (d == null || d.length < 4) return null;
    return int.tryParse(d.substring(0, 4));
  }

  /// 本机资料补上不知道的字段（官方来源：作品类型、日期、集数、成人向都靠本机的）。
  MoRelatedItem withLocal({String? platform, String? date, int? eps, bool? nsfw, String? imageUrl}) => MoRelatedItem(
        id: id,
        relation: relation,
        type: type,
        name: name,
        nameCn: nameCn,
        platform: this.platform.isNotEmpty ? this.platform : (platform ?? ''),
        date: this.date ?? date,
        eps: this.eps > 0 ? this.eps : (eps ?? 0),
        imageUrl: this.imageUrl ?? imageUrl,
        nsfw: this.nsfw || (nsfw ?? false),
        group: group,
      );

  /// 同一部，换一个组。
  MoRelatedItem withGroup(String group) => MoRelatedItem(
        id: id,
        relation: relation,
        type: type,
        name: name,
        nameCn: nameCn,
        platform: platform,
        date: date,
        eps: eps,
        imageUrl: imageUrl,
        nsfw: nsfw,
        group: group,
      );

  static MoRelatedItem fromJson(Map<String, Object?> j) {
    String? image;
    final images = j['images'];
    if (images is Map) {
      for (final key in const ['common', 'medium', 'large', 'small', 'grid']) {
        final v = images[key];
        if (v is String && v.trim().isNotEmpty) {
          image = v.trim();
          break;
        }
      }
    }
    final date = j['date'];
    final eps = j['eps'];
    final type = j['type'];
    final group = j['group'];
    return MoRelatedItem(
      id: (j['id'] as num).toInt(),
      relation: (j['relation'] as String?) ?? '',
      type: type is num ? type.toInt() : 2,
      name: (j['name'] as String?) ?? '',
      nameCn: (j['name_cn'] as String?) ?? '',
      platform: (j['platform'] as String?) ?? '',
      date: date is String && date.isNotEmpty ? date : null,
      eps: eps is num && eps > 0 ? eps.toInt() : 0,
      imageUrl: image,
      nsfw: j['nsfw'] == true,
      group: group is String && moRelatedGroupOrder.contains(group) ? group : '',
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        if (relation.isNotEmpty) 'relation': relation,
        'type': type,
        'name': name,
        'name_cn': nameCn,
        'platform': platform,
        if (date != null) 'date': date,
        'eps': eps,
        if (imageUrl != null) 'images': {'common': imageUrl},
        'nsfw': nsfw,
        if (group.isNotEmpty) 'group': group,
      };

  @override
  String toString() => 'MoRelatedItem($id $relation $platform $date${group.isEmpty ? '' : ' $group'})';
}

/// 归好的四组。都是空的时番剧页不出「关联」卡片。
class MoRelatedGroups {
  const MoRelatedGroups({this.prequels = const [], this.sequels = const [], this.movies = const [], this.others = const []});

  final List<MoRelatedItem> prequels;
  final List<MoRelatedItem> sequels;
  final List<MoRelatedItem> movies;
  final List<MoRelatedItem> others;

  bool get isEmpty => prequels.isEmpty && sequels.isEmpty && movies.isEmpty && others.isEmpty;
  int get total => prequels.length + sequels.length + movies.length + others.length;

  @override
  String toString() =>
      'MoRelatedGroups(前传 ${prequels.map((e) => e.id).toList()}, 后续 ${sequels.map((e) => e.id).toList()}, '
      '剧场版 ${movies.map((e) => e.id).toList()}, 其他 ${others.map((e) => e.id).toList()})';
}

/// 不显示的关系。
const moRelatedHidden = {'角色出演', '不同世界观', '联动', '改编', '其他'};

/// 归进「其他」的关系。不在这里、也不是前传 / 续集 / 不显示的（将来 Bangumi 加了新的）也不显示。
const moRelatedOther = {'番外篇', '总集篇', '全集', '主线故事', '相同世界观', '不同演绎', '衍生'};

/// 一组先显示多少条，多的「展开」（界面用）。
const moRelatedPageSize = 12;

/// 整条线最多多少部（含当前这部；服务端广度优先走到这么多就停）。
const moSeriesMax = 30;

/// 按开播日期排：没有日期的最后，同一天按编号。整条线和每一组都这么排。
int moRelatedCompare(MoRelatedItem a, MoRelatedItem b) {
  final da = a.date, db = b.date;
  if (da != db) {
    if (da == null) return 1;
    if (db == null) return -1;
    final c = da.compareTo(db);
    if (c != 0) return c;
  }
  return a.id.compareTo(b.id);
}

/// 归类。[series] 是整条线（含当前这部；null 表示来源不给，前传 / 后续退回看关系名）。[includeNsfw] 关着时
/// 成人向的不列（跟着「显示成人向条目」设置）。
MoRelatedGroups moRelatedGroups({
  required int subjectId,
  required List<MoRelatedItem> relations,
  List<MoRelatedItem>? series,
  bool includeNsfw = true,
}) {
  bool ok(MoRelatedItem i) => i.id != subjectId && i.isAnime && (includeNsfw || !i.nsfw);

  final movies = <int, MoRelatedItem>{};
  final prequels = <int, MoRelatedItem>{};
  final sequels = <int, MoRelatedItem>{};
  final others = <int, MoRelatedItem>{};
  bool placed(int id) => movies.containsKey(id) || prequels.containsKey(id) || sequels.containsKey(id);

  // 关系项里的作品类型、海报比整条线里的不会更差；同一部两边都有时用关系项补整条线的空字段。
  final byId = {for (final r in relations) r.id: r};
  final shown = [for (final r in relations) if (ok(r) && !moRelatedHidden.contains(r.relation)) r];

  // 1. 剧场版：关系项里的，加上整条线上的。
  for (final r in shown) {
    if (r.isMovie) movies.putIfAbsent(r.id, () => r);
  }
  final line = series == null ? null : ([...series]..sort(moRelatedCompare));
  final at = line?.indexWhere((s) => s.id == subjectId) ?? -1;
  if (line != null && at >= 0) {
    for (var i = 0; i < line.length; i++) {
      final s = line[i];
      if (!ok(s)) continue;
      final r = byId[s.id];
      final item = r == null ? s : r.withLocal(platform: s.platform, date: s.date, eps: s.eps, nsfw: s.nsfw, imageUrl: s.imageUrl);
      if (item.isMovie) {
        movies.putIfAbsent(s.id, () => item);
      } else if (!movies.containsKey(s.id)) {
        (i < at ? prequels : sequels).putIfAbsent(s.id, () => item);
      }
    }
  }

  // 2. 整条线没收到（没给、当前这部不在线上、超过封顶）的前传 / 续集按关系名放。
  for (final r in shown) {
    if (placed(r.id)) continue;
    if (r.relation == '前传') prequels[r.id] = r;
    if (r.relation == '续集') sequels[r.id] = r;
  }

  // 3. 其他。
  for (final r in shown) {
    if (placed(r.id) || !moRelatedOther.contains(r.relation)) continue;
    others.putIfAbsent(r.id, () => r);
  }

  List<MoRelatedItem> sorted(Map<int, MoRelatedItem> m) => m.values.toList()..sort(moRelatedCompare);
  return MoRelatedGroups(prequels: sorted(prequels), sequels: sorted(sequels), movies: sorted(movies), others: sorted(others));
}

// ---------------------------------------------------------------------------------------------
// 第二版：显示用的分组和先后。
//
// 以 Bangumi 为准：列哪些条目、彼此是什么关系都照
// Bangumi 的数据，关系名原样带着；这里只决定每一部排进哪个显示组（[MoRelatedItem.group]）和组的先后，不改写、不补出
// 关系。

/// 正篇：当前这部不是正篇时，它所属系列的正篇，几季都列（不再分前传、后续）。
const moGroupMain = 'main';

/// 前传：当前这部是正篇时，线上排在它前面的正篇。
const moGroupPrequel = 'prequel';

/// 后续：当前这部是正篇时，线上排在它后面的正篇。
const moGroupSequel = 'sequel';

/// 剧场版。
const moGroupMovie = 'movie';

/// 番外：OVA、OAD、SP、番外篇、网络短篇这一类（[moSideGroup]）。
const moGroupExtra = 'extra';

/// 其他（界面上默认收起）：总集篇、衍生、相同世界观这些（[moSideGroup]）。
const moGroupOther = 'other';

/// 番剧页上从上到下的顺序。
const moRelatedGroupOrder = [moGroupMain, moGroupPrequel, moGroupSequel, moGroupMovie, moGroupExtra, moGroupOther];

/// 名字里的总集篇写法：总集篇、特别编集版、新编集版。
final moRecapNamePattern = RegExp(r'总集篇|總集篇|总集编|特别编集|特別编集|特別編集|编集版|編集版');

/// 名字里的番外写法：特别篇、番外、小剧场，和独立成词的 OVA、OAD、ONA、SP（SPY×FAMILY、迷你裙这类不算）。
final moExtraNamePattern =
    RegExp(r'特别篇|特別篇|番外|小剧场|小劇場|(?<![A-Za-z])(?:OVA|OAD|ONA|SP)(?![A-Za-z])', caseSensitive: false);

/// 单集时长短于这么多分钟的算短篇。
const moShortMinutes = 15;

/// 挂在别的番下面（记了主线故事）、集数少于这么多的，算番外，不是正篇。
const moSideStoryMinEps = 6;

/// 判断要的东西。都来自这部番自己的资料和它自己在 Bangumi 上记的关系（Bangumi 的关系几乎都是成对记的：A 把 B 记成
/// 总集篇，B 就把 A 记成全集；A 把 B 记成番外篇或衍生，B 就把 A 记成主线故事）。
class MoStoryFacts {
  const MoStoryFacts({
    required this.platform,
    this.name = '',
    this.nameCn = '',
    this.eps = 0,
    this.minutes,
    this.listsFullVersion = false,
    this.listsMainStory = false,
    this.fullLengthWebNeighbor = false,
  });

  /// 关联项本身带的那些（官方来源只有这些）。
  factory MoStoryFacts.ofItem(MoRelatedItem r) =>
      MoStoryFacts(platform: r.platform, name: r.name, nameCn: r.nameCn, eps: r.eps, fullLengthWebNeighbor: true);

  /// `TV`、`WEB`、`OVA`、`剧场版`、`其他`…
  final String platform;
  final String name;
  final String nameCn;

  /// 本篇集数；不知道时 0。
  final int eps;

  /// 本篇单集时长的中位数（分钟）；一集都没写时长、或者不知道时 null。
  final double? minutes;

  /// 自己把别的番记成「全集」：自己是那部的总集篇 / 编集版。
  final bool listsFullVersion;

  /// 自己把别的番记成「主线故事」：自己是那部的番外、衍生。
  final bool listsMainStory;

  /// 网络番没写时长时用：它的前传或续集里有写了时长、单集不短于 [moShortMinutes] 的网络番（还没播的下一季沿用前作）。
  final bool fullLengthWebNeighbor;

  bool get isRecap => listsFullVersion || moRecapNamePattern.hasMatch(name) || moRecapNamePattern.hasMatch(nameCn);
}

/// 是正篇时返回 null，否则返回不是的原因（写日志、测试用，不给界面看）。只决定排进哪一组，不改关系。规则（宁可算
/// 正篇以外）：
///
/// 1. 作品类型只有 TV 和 WEB 可能是正篇；OVA、剧场版、其他都不是。
/// 2. 总集篇（名字带总集篇、编集版，或自己记了「全集」）不是；名字带特别篇、番外、OVA、SP 这类写法的不是。
/// 3. 记了「主线故事」的（番外、衍生），集数少于 [moSideStoryMinEps] 或不知道、或者单集短于 [moShortMinutes] 分钟的
///    不是；集数够、时长够的是外传系列，算它自己那条线的正篇。
/// 4. 网络番一集时长都没写，又没有 [MoStoryFacts.fullLengthWebNeighbor] 的不是。
/// 5. 其余的是。电视动画没写时长、集数不论多少都算（单集的完结篇照算）；整个系列都是短篇的（泡面番）也算。
String? moNotMainStory(MoStoryFacts f) {
  final platform = f.platform.trim();
  if (platform != 'TV' && platform != 'WEB') return 'platform';
  if (f.isRecap) return 'recap';
  if (moExtraNamePattern.hasMatch(f.name) || moExtraNamePattern.hasMatch(f.nameCn)) return 'name';
  if (f.listsMainStory && f.eps < moSideStoryMinEps) return 'side';
  if (f.listsMainStory && f.minutes != null && f.minutes! < moShortMinutes) return 'side-short';
  if (platform == 'WEB' && f.minutes == null && !f.fullLengthWebNeighbor) return 'web-unknown';
  return null;
}

/// 不进正篇线、也不是剧场版的一部排「番外」还是「其他」。[r] 的关系名是 Bangumi 上当前这部记它的（不是直接关联的
/// 为空），[f] 是它自己的资料（没有时只看 [r] 带的）：
///
/// 1. 总集篇（关系是总集篇，或它自己是总集篇）→ 其他。
/// 2. 相同世界观、不同演绎、衍生 → 其他；但对方是 OVA、名字带番外写法、或单集短于 [moShortMinutes] 分钟的网络短篇时 → 番外
///    （猫猫的呢喃：Bangumi 记的是衍生，每集 1.6 分钟）。
/// 3. 番外篇、前传、续集、主线故事，和线上走到的 → 番外。
/// 4. 其余（全集…）→ 其他。
String moSideGroup(MoRelatedItem r, [MoStoryFacts? f]) {
  final facts = f ?? MoStoryFacts.ofItem(r);
  if (r.relation == '总集篇' || facts.isRecap) return moGroupOther;
  final extraLike = r.platform.trim() == 'OVA' ||
      moExtraNamePattern.hasMatch(r.name) ||
      moExtraNamePattern.hasMatch(r.nameCn) ||
      (facts.minutes != null && facts.minutes! < moShortMinutes);
  if (const {'相同世界观', '不同演绎', '衍生'}.contains(r.relation)) return extraLike ? moGroupExtra : moGroupOther;
  if (extraLike || r.relation.isEmpty || const {'番外篇', '前传', '续集', '主线故事'}.contains(r.relation)) return moGroupExtra;
  return moGroupOther;
}

/// Bangumi 章节的时长（`24:00`、`00:24:00`、`1:30:00`、`24m`、`24分`）→ 分钟；读不出时 null。
double? moDurationMinutes(String? d) {
  if (d == null) return null;
  final t = d.trim();
  var m = RegExp(r'^(\d+):(\d{1,2}):(\d{1,2})$').firstMatch(t);
  if (m != null) return int.parse(m[1]!) * 60 + int.parse(m[2]!) + int.parse(m[3]!) / 60;
  m = RegExp(r'^(\d+):(\d{1,2})$').firstMatch(t);
  if (m != null) return int.parse(m[1]!) + int.parse(m[2]!) / 60;
  m = RegExp(r'(\d+)\s*(?:m|分)', caseSensitive: false).firstMatch(t);
  if (m != null) return int.parse(m[1]!).toDouble();
  return null;
}

/// 本篇各集时长的中位数（分钟）；一集都读不出时 null。
double? moMedianMinutes(Iterable<String?> durations) {
  final ds = [for (final d in durations) if (moDurationMinutes(d) case final v?) v]..sort();
  return ds.isEmpty ? null : ds[ds.length ~/ 2];
}

/// 显示用的分组和先后。输出按 [moRelatedGroupOrder] 排好、每项带 [MoRelatedItem.group] 的一串，界面照着摆；每项的
/// 关系名照旧是 Bangumi 的。
///
/// - [currentIsMain]：当前这部是不是正篇（[moNotMainStory]）。
/// - [line]：线上的正篇。当前是正篇时含它自己，前后分成前传、后续；不是正篇时是它所属的那条线上的正篇，整串归「正篇」；
///   找不到所属的线时是空的。
/// - [lineRest]：同一条前传续集线上不是正篇的（剧场版、OVA、总集篇…）。不丢，剧场版进剧场版，其余按 [moSideGroup]。
/// - [relations]：当前这部在 Bangumi 上自己记的关联（带关系名）。不在线上的照关系和作品类型排：剧场版进剧场版，正篇的
///   主线故事、衍生（外传系列）进其他，其余按 [moSideGroup]。
/// - [mainIds]：[relations] 里是正篇的。
/// - [facts]：各部自己的资料（单集时长、是不是总集篇）；没有的只看关联项带的。
///
/// 同一部只出现一次（正篇线 > 剧场版 > 番外 / 其他）；当前这部不列；不显示的关系（角色出演、不同世界观、联动、改编、
/// 其他）、不是动画的、[includeNsfw] 关着时的成人向不列。线上的条目是直接关联时用直接关联里的关系名，不是时为空。
List<MoRelatedItem> moRelatedLayout({
  required int subjectId,
  required bool currentIsMain,
  required List<MoRelatedItem> line,
  List<MoRelatedItem> lineRest = const [],
  required List<MoRelatedItem> relations,
  Set<int> mainIds = const {},
  Map<int, MoStoryFacts> facts = const {},
  bool includeNsfw = true,
}) {
  bool ok(MoRelatedItem i) => i.id != subjectId && i.isAnime && (includeNsfw || !i.nsfw);
  final byId = {for (final r in relations) r.id: r};
  final hiddenIds = {for (final r in relations) if (moRelatedHidden.contains(r.relation)) r.id};
  MoRelatedItem merged(MoRelatedItem s) {
    final r = byId[s.id];
    return r == null ? s : r.withLocal(platform: s.platform, date: s.date, eps: s.eps, nsfw: s.nsfw, imageUrl: s.imageUrl);
  }

  final groups = {for (final g in moRelatedGroupOrder) g: <MoRelatedItem>[]};
  final placed = <int>{subjectId};
  void put(String g, MoRelatedItem i) {
    if (placed.add(i.id)) groups[g]!.add(i.withGroup(g));
  }

  final sorted = [...line]..sort(moRelatedCompare);
  final at = sorted.indexWhere((s) => s.id == subjectId);
  for (var i = 0; i < sorted.length; i++) {
    final s = sorted[i];
    if (!ok(s)) continue;
    final item = merged(s);
    if (!currentIsMain) {
      put(moGroupMain, item);
    } else if (at >= 0) {
      put(i < at ? moGroupPrequel : moGroupSequel, item);
    } else {
      put(item.relation == '前传' ? moGroupPrequel : moGroupSequel, item);
    }
  }

  final shown = [for (final r in relations) if (ok(r) && !moRelatedHidden.contains(r.relation)) r];
  final rest = [for (final s in lineRest) if (ok(s) && !hiddenIds.contains(s.id)) merged(s)];
  for (final r in [...rest, ...shown]) {
    if (r.isMovie) put(moGroupMovie, r);
  }
  for (final r in shown) {
    if (mainIds.contains(r.id) && (r.relation == '主线故事' || r.relation == '衍生')) put(moGroupOther, r);
  }
  // 线没收到的正篇前传 / 续集（超过封顶）按关系名放。
  if (currentIsMain) {
    for (final r in shown) {
      if (mainIds.contains(r.id) && r.relation == '前传') put(moGroupPrequel, r);
      if (mainIds.contains(r.id) && r.relation == '续集') put(moGroupSequel, r);
    }
  }
  for (final r in [...rest, ...shown]) {
    // 不认得的关系（Bangumi 将来加的）不显示。
    final known = r.relation.isEmpty || r.relation == '前传' || r.relation == '续集' || moRelatedOther.contains(r.relation);
    if (known) put(moSideGroup(r, facts[r.id]), r);
  }

  return [
    for (final g in moRelatedGroupOrder) ...(groups[g]!..sort(moRelatedCompare)),
  ];
}

/// 来源不给整条线时（Bangumi 官方）的退路：只凭当前这部的直接关联排，排法和 [moRelatedLayout] 一样。
///
/// 对方是不是正篇只能看作品类型、名字、集数，加上当前这部怎么记它（记成番外篇、总集篇、衍生的不是正篇）；作品类型不知道
/// 时只看关系名（前传、续集照关系名分进前传、后续）。当前这部记了
/// 「主线故事」或「全集」的，它自己不是正篇，那几部里是正篇的就是它所属的正篇。
List<MoRelatedItem> moRelatedLayoutFromRelations({
  required int subjectId,
  required List<MoRelatedItem> relations,
  bool includeNsfw = true,
}) {
  // 作品类型不知道时（本机也没有这部的资料）不猜：按 Bangumi 的关系名，前传、续集、主线故事、全集当正篇（分进前传、
  // 后续、正篇），不往番外里放。
  bool itemMain(MoRelatedItem r) {
    if (const {'番外篇', '总集篇', '衍生'}.contains(r.relation)) return false;
    if (r.platform.trim().isEmpty) return const {'前传', '续集', '主线故事', '全集'}.contains(r.relation);
    return moNotMainStory(MoStoryFacts.ofItem(r)) == null;
  }

  final currentIsMain = !relations.any((r) => r.relation == '主线故事' || r.relation == '全集');
  final line = [
    for (final r in relations)
      if ((currentIsMain ? (r.relation == '前传' || r.relation == '续集') : (r.relation == '主线故事' || r.relation == '全集')) && itemMain(r)) r,
  ];
  return moRelatedLayout(
    subjectId: subjectId,
    currentIsMain: currentIsMain,
    line: line,
    relations: relations,
    mainIds: {for (final r in relations) if (itemMain(r)) r.id},
    includeNsfw: includeNsfw,
  );
}
