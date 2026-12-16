/// 摩多服务（`/v1`）的条目换成 Bangumi `/v0` 的样子，这样两边都能用 `MoBgmSubject.fromJson` 读。纯 Dart。
library;

/// 海报相对地址（`p/<id>/<哈希>`）→ 三档地址；没有海报或者没有图片地址时 null。
Map<String, String>? moModuoImages(Object? poster, Uri? imageBase) {
  if (poster is! String || poster.isEmpty || imageBase == null) return null;
  final base = imageBase.toString().endsWith('/') ? imageBase.toString().substring(0, imageBase.toString().length - 1) : imageBase.toString();
  String at(String size) => '$base/$poster/$size.jpg';
  return {'small': at('s'), 'grid': at('s'), 'common': at('m'), 'medium': at('l'), 'large': at('l')};
}

/// `/v1` 的条目（精简或完整）→ `/v0` 条目。
Map<String, Object?> moModuoSubject(Map j, Uri? imageBase) {
  final aliases = [for (final a in (j['aliases'] as List? ?? const [])) if (a is String) a];
  final images = moModuoImages(j['poster'], imageBase);
  return {
    'id': j['id'],
    'type': 2,
    'name': j['name'] ?? '',
    'name_cn': j['name_cn'] ?? '',
    if (j['date'] != null) 'date': j['date'],
    'platform': j['platform'] ?? '',
    if (j['eps'] != null) 'eps': j['eps'],
    if (aliases.isNotEmpty)
      'infobox': [
        {'key': '别名', 'value': [for (final a in aliases) {'v': a}]},
      ],
    if (images != null) 'images': images,
    'rating': {
      if (j['score'] != null) 'score': j['score'],
      if (j['rank'] != null) 'rank': j['rank'],
      'total': j['rating_total'] ?? 0,
      if (j['rating_count'] is Map) 'count': j['rating_count'],
    },
    // 资料头的几样（服务端的完整条目才有；列表里的精简条目没有，`MoSubjectFacts` 那时从日期算季度）。
    if (j['collection'] is Map) 'collection': j['collection'],
    if (j.containsKey('season') && j.containsKey('directors')) ...{
      'mo_season': j['season'],
      'mo_source_type': j['source_type'],
      'mo_directors': j['directors'] ?? const [],
      'mo_studios': j['studios'] ?? const [],
    },
    if (j['air_weekday'] != null) 'air_weekday': j['air_weekday'],
    // 摩多服务多给的两项（Bangumi `/v0` 没有）：放送时间（日本时间 `HH:MM`，深夜档写过 24 点）、收藏人数。
    if (j['air_time'] is String) 'air_time': j['air_time'],
    if (j['collects'] is num) 'collects': j['collects'],
    if (j['tags'] != null) 'tags': j['tags'],
    if (j['summary'] != null) 'summary': j['summary'],
    if (j['sites'] is Map) 'sites': j['sites'],
    if (j['nsfw'] != null) 'nsfw': j['nsfw'],
    if (moModuoRelated(j, imageBase) case final related?) 'mo_related': related,
  };
}

/// `/v1` 完整条目里番剧页「关联」要的部分（`relations` 每项的作品类型、日期、集数、海报，加上整条线 `series`），
/// 换成 [MoRelatedItem.fromJson] 读得懂的样子：`{relations: [...], series: [...]}`。旧版服务端（没有 `series`）
/// 和列表里的精简条目返回 null：番剧页不出「关联」。
///
/// 新版服务端另给排好的 `related`（每项带 `group`）和 `main_story`，这里原样带成 `layout`、`main_story`：
/// 界面照 `layout` 的顺序和 [MoRelatedItem.group] 摆，不用再归类。
Map<String, Object?>? moModuoRelated(Map j, Uri? imageBase) {
  final series = j['series'];
  if (series is! List) return null;
  Map<String, Object?> item(Map r) {
    final images = moModuoImages(r['poster'], imageBase);
    return {
      'id': r['id'],
      if (r['relation'] != null) 'relation': r['relation'],
      'type': 2,
      'name': r['name'] ?? '',
      'name_cn': r['name_cn'] ?? '',
      'platform': r['platform'] ?? '',
      if (r['date'] != null) 'date': r['date'],
      'eps': r['eps'] ?? 0,
      if (images != null) 'images': images,
      'nsfw': r['nsfw'] == true,
      if (r['group'] is String) 'group': r['group'],
    };
  }

  final related = j['related'];
  return {
    'relations': [for (final r in (j['relations'] as List? ?? const [])) if (r is Map && r['id'] is num) item(r)],
    'series': [for (final r in series) if (r is Map && r['id'] is num) item(r)],
    if (related is List) 'layout': [for (final r in related) if (r is Map && r['id'] is num) item(r)],
    if (j['main_story'] is bool) 'main_story': j['main_story'],
  };
}

/// `/v1` 条目里的 `relations` → `/v0` 关联（摩多服务只收动画条目，类型都是 2）。
List<Map<String, Object?>> moModuoRelations(Map j) => [
      for (final r in (j['relations'] as List? ?? const []))
        if (r is Map) {'id': r['id'], 'relation': r['relation'] ?? '', 'type': 2, 'name': r['name'] ?? '', 'name_cn': r['name_cn'] ?? ''},
    ];
