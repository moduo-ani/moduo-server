/// The few official Bangumi API calls the server makes (for what the weekly export does not have):
/// one subject (for its `images`), its episodes, the calendar, and the subjects of a month.
/// Nothing else — the weekly export covers the rest.
library;

import 'dart:typed_data';

import 'upstream.dart';

class MoBangumiApi {
  MoBangumiApi(this.up, {Uri? base}) : base = base ?? Uri.parse('https://api.bgm.tv');

  final MoUpstream up;
  final Uri base;

  Uri _u(String path, [Map<String, String>? q]) => base.replace(path: path, queryParameters: q);

  /// `GET /v0/subjects/{id}`; null on 404 (unknown, or hidden from anonymous clients — NSFW).
  Future<Map<String, Object?>?> subject(int id) async {
    try {
      return (await up.getJson(_u('/v0/subjects/$id'))) as Map<String, Object?>;
    } on MoUpstreamNotFound {
      return null;
    }
  }

  /// `GET /v0/episodes?subject_id=&type=`, all pages (100 per page, at most [maxPages]).
  Future<List<Map<String, Object?>>> episodes(int subjectId, {int? type = 0, int maxPages = 20}) async {
    final out = <Map<String, Object?>>[];
    for (var page = 0; page < maxPages; page++) {
      final j = (await up.getJson(_u('/v0/episodes', {
        'subject_id': '$subjectId',
        if (type != null) 'type': '$type',
        'limit': '100',
        'offset': '${page * 100}',
      }))) as Map<String, Object?>;
      final data = (j['data'] as List? ?? const []).cast<Map<String, Object?>>();
      out.addAll(data);
      final total = (j['total'] as num?)?.toInt() ?? 0;
      if (data.isEmpty || out.length >= total) break;
    }
    return out;
  }

  /// `GET /calendar`: weekday (1 Mon … 7 Sun) → items (the legacy small subject objects).
  Future<Map<int, List<Map<String, Object?>>>> calendar() async {
    final j = (await up.getJson(_u('/calendar'))) as List;
    return {
      for (final d in j.cast<Map<String, Object?>>())
        ((d['weekday'] as Map)['id'] as num).toInt(): (d['items'] as List? ?? const []).cast<Map<String, Object?>>(),
    };
  }

  /// `GET /v0/subjects?type=2&year=&month=&sort=date`, all pages (50 per page, at most [maxPages]).
  Future<List<Map<String, Object?>>> month(int year, int month, {int maxPages = 10}) async {
    final out = <Map<String, Object?>>[];
    for (var page = 0; page < maxPages; page++) {
      final j = (await up.getJson(_u('/v0/subjects', {
        'type': '2',
        'year': '$year',
        'month': '$month',
        'sort': 'date',
        'limit': '50',
        'offset': '${page * 50}',
      }))) as Map<String, Object?>;
      final data = (j['data'] as List? ?? const []).cast<Map<String, Object?>>();
      out.addAll(data);
      final total = (j['total'] as num?)?.toInt() ?? 0;
      if (data.isEmpty || out.length >= total) break;
    }
    return out;
  }

  Future<Uint8List> image(Uri url) => up.getBytes(url, accept: 'image/*', maxBytes: 16 << 20);
}

/// Where to fetch a subject's poster from its `images`: the 800-wide rendition of the cover
/// (`https://lain.bgm.tv/r/800/pic/cover/l/…`), or null when the subject has no cover.
/// Also returns the cover key (`pic/cover/l/…/{id}_{hash}.jpg`) that tells whether the cover changed.
({Uri url, String key})? moPosterSource(Object? images) {
  if (images is! Map) return null;
  final large = images['large'];
  if (large is! String || large.trim().isEmpty) return null;
  final u = Uri.tryParse(large.trim());
  if (u == null || u.host.isEmpty) return null;
  final i = u.path.indexOf('pic/cover/');
  if (i < 0) return null;
  final key = u.path.substring(i);
  // The legacy calendar gives http:// and /pic/cover/l/…; always fetch over https.
  return (url: Uri(scheme: 'https', host: u.host, path: '/r/800/$key'), key: key);
}
