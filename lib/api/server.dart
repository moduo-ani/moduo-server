/// The `/v1` HTTP API.
///
/// - JSON, Bangumi-style snake_case fields; errors are `{"error":{"code","message"}}`;
/// - 404 not in the catalog (or hidden NSFW), 400 bad input, 413 body too large, 429 rate limited
///   (with `Retry-After`), 503 maintenance or too busy;
/// - search is POST so the words never land in URLs or access logs;
/// - the access log has time, method, path template, status, duration, bytes and client version —
///   never the IP, search words, request body or concrete ids.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:moduo_match/matcher.dart' show MoMatchQuery;
import 'package:moduo_protocol/normalize.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../catalog/catalog.dart';
import '../catalog/people.dart';
import '../catalog/studios.dart';
import '../match/match_service.dart';
import '../posters/posters.dart';
import '../search/search.dart';
import '../state/changes.dart';
import 'health.dart';
import 'rate_limit.dart';
import 'source.dart';
import 'updates.dart';

class MoApiConfig {
  const MoApiConfig({
    this.allowNsfw = true,
    this.limits = const MoRateLimits(),
    this.maxConcurrent = 64,
    this.maxBodyBytes = 4096,
    this.maxQueryChars = 100,
    this.maxSearchLimit = 20,
    this.maxBatchIds = 50,
    this.maxMatchGroups = 20,
    this.maxMatchBodyBytes = 65536,
    this.trustProxy = false,
    this.maintenance = false,
    this.posters,
    this.endpoints,
    this.health = const MoHealthLimits(),
    this.updates,
  });

  /// NSFW subjects may be returned: lists when the request sends `nsfw: 1`, single subjects by id
  /// always. Off (a deployment switch): never returned. They stay in the database either way.
  final bool allowNsfw;
  final MoRateLimits limits;

  /// More requests in flight than this get 503.
  final int maxConcurrent;
  final int maxBodyBytes;
  final int maxQueryChars;
  final int maxSearchLimit;
  final int maxBatchIds;

  /// `/v1/match/batch` 一次最多几组、请求体最多多大（一组最多 500 个集号）。
  final int maxMatchGroups;
  final int maxMatchBodyBytes;

  /// Behind a reverse proxy (Caddy): take the client IP from `X-Forwarded-For`.
  final bool trustProxy;

  /// Answer every request with 503 (data switch, upgrades).
  final bool maintenance;

  /// Serve `/p/{id}/{hash}/{s|m|l}.jpg` from this poster directory (local runs; in production
  /// Caddy serves the files directly).
  final MoPosterStore? posters;

  /// The signed address list for `/v1/meta` (`{payload, signature, key_id}`, made offline by
  /// `tool/sign_endpoints.dart`); null until there is one.
  final Map<String, Object?>? endpoints;

  /// How old the data may get before `/v1/health` says it is stale.
  final MoHealthLimits health;

  /// The lists of `/v1/updates/mikan`; null: 404.
  final MoUpdates? updates;
}

/// One line of the access log.
class MoAccessRecord {
  const MoAccessRecord({
    required this.time,
    required this.method,
    required this.template,
    required this.status,
    required this.elapsed,
    required this.bytes,
    required this.client,
  });
  final DateTime time;
  final String method;

  /// `/v1/subjects/:id`, never the concrete path.
  final String template;
  final int status;
  final Duration elapsed;
  final int bytes;

  /// `Moduo/0.4.0`, or `other`.
  final String client;

  @override
  String toString() =>
      '${time.toUtc().toIso8601String()} $method $template $status ${elapsed.inMilliseconds}ms ${bytes}B $client';
}

class MoApiServer {
  MoApiServer({
    MoCatalog? catalog,
    MoCatalogSearch? search,
    MoCatalogSource? source,
    MoChangeLog? changes,
    this.match,
    this.config = const MoApiConfig(),
    void Function(MoAccessRecord record)? log,
    String Function(Request request)? ipOf,
    DateTime Function()? clock,
  })  : source = source ?? MoFixedSource(catalog!, search!, changes: changes),
        _log = log ?? ((r) => stdout.writeln(r)),
        _ipOf = ipOf,
        _clock = clock ?? DateTime.now,
        _limiter = MoRateLimiter(config.limits, clock: clock);

  final MoCatalogSource source;

  /// 认番（`/v1/match`）；没有时这两个接口回 404。
  final MoMatchService? match;
  MoCatalog get catalog => source.catalog;
  MoCatalogSearch get search => source.search;
  final MoApiConfig config;
  final void Function(MoAccessRecord) _log;
  final String Function(Request)? _ipOf;
  final DateTime Function() _clock;
  final MoRateLimiter _limiter;
  int _inFlight = 0;

  static const _json = {'content-type': 'application/json; charset=utf-8'};

  /// Path templates for the log (concrete ids and site ids never appear there).
  static final _templates = <(RegExp, String)>[
    (RegExp(r'^/v1/search$'), '/v1/search'),
    (RegExp(r'^/v1/match$'), '/v1/match'),
    (RegExp(r'^/v1/match/batch$'), '/v1/match/batch'),
    (RegExp(r'^/v1/subjects/batch$'), '/v1/subjects/batch'),
    (RegExp(r'^/v1/subjects/[^/]+/episodes$'), '/v1/subjects/:id/episodes'),
    (RegExp(r'^/v1/subjects/[^/]+/characters$'), '/v1/subjects/:id/characters'),
    (RegExp(r'^/v1/persons/[^/]+$'), '/v1/persons/:id'),
    (RegExp(r'^/v1/characters/[^/]+$'), '/v1/characters/:id'),
    (RegExp(r'^/v1/studios$'), '/v1/studios'),
    (RegExp(r'^/v1/subjects/[^/]+$'), '/v1/subjects/:id'),
    (RegExp(r'^/v1/calendar$'), '/v1/calendar'),
    (RegExp(r'^/v1/seasons/[^/]+$'), '/v1/seasons/:season'),
    (RegExp(r'^/v1/browse$'), '/v1/browse'),
    (RegExp(r'^/v1/sites/[^/]+/[^/]+$'), '/v1/sites/:site/:site_id'),
    (RegExp(r'^/v1/meta$'), '/v1/meta'),
    (RegExp(r'^/v1/health$'), '/v1/health'),
    (RegExp(r'^/v1/health/updates$'), '/v1/health/updates'),
    (RegExp(r'^/v1/updates/mikan$'), '/v1/updates/mikan'),
    (RegExp(r'^/v1/updates/mikan/all$'), '/v1/updates/mikan/all'),
    (RegExp(r'^/v1/changes$'), '/v1/changes'),
    (RegExp(r'^/p/placeholder/[^/]+$'), '/p/placeholder/:size'),
    (RegExp(r'^/p/[^/]+/[^/]+/[^/]+$'), '/p/:id/:hash/:size'),
  ];

  static String templateOf(String path) {
    final p = path.startsWith('/') ? path : '/$path';
    for (final (re, t) in _templates) {
      if (re.hasMatch(p)) return t;
    }
    return '/*';
  }

  Handler get handler => const Pipeline().addMiddleware(_access).addMiddleware(_guard).addHandler(_router.call);

  // ------------------------------------------------------------------ middleware

  Middleware get _access => (inner) => (request) async {
        final sw = Stopwatch()..start();
        Response res;
        try {
          res = await inner(request);
        } catch (e) {
          res = _error(500, 'internal', '服务出错了');
        }
        // Count the bytes we send (JSON is small; posters are at most a few hundred KB).
        final body = BytesBuilder(copy: false);
        await for (final chunk in res.read()) {
          body.add(chunk);
        }
        final bytes = body.length;
        sw.stop();
        _log(MoAccessRecord(
          time: _clock(),
          method: request.method,
          template: templateOf(request.requestedUri.path),
          status: res.statusCode,
          elapsed: sw.elapsed,
          bytes: bytes,
          client: _clientOf(request),
        ));
        return res.change(body: body.takeBytes());
      };

  Middleware get _guard => (inner) => (request) async {
        if (config.maintenance) return _error(503, 'maintenance', '维护中，请稍后再试', retryAfter: const Duration(minutes: 5));
        if (_inFlight >= config.maxConcurrent) return _error(503, 'busy', '请求太多，请稍后再试', retryAfter: const Duration(seconds: 5));
        final template = templateOf(request.requestedUri.path);
        final kind = template == '/v1/search'
            ? MoLimitClass.search
            : _matchPaths.contains(template)
                ? MoLimitClass.match
                : MoLimitClass.other;
        final wait = _limiter.take(_ip(request), kind, moduoClient: _clientOf(request) != 'other');
        if (wait != null) return _error(429, 'rate_limited', '请求过于频繁', retryAfter: wait);
        _inFlight++;
        try {
          return await inner(request);
        } finally {
          _inFlight--;
        }
      };

  /// 认番单独一档，按组数算（批量的进来扣一次，剩下的在 [_matchBatch] 里按组数补扣）。
  static const _matchPaths = {'/v1/match', '/v1/match/batch'};

  String _ip(Request r) {
    final f = _ipOf;
    if (f != null) return f(r);
    if (config.trustProxy) {
      final xff = r.headers['x-forwarded-for'];
      // The last entry is the one our proxy appended; earlier ones come from the client and can be forged.
      if (xff != null && xff.trim().isNotEmpty) return xff.split(',').last.trim();
    }
    final info = r.context['shelf.io.connection_info'];
    return info is HttpConnectionInfo ? info.remoteAddress.address : 'unknown';
  }

  static final _ua = RegExp(r'^Moduo/([0-9A-Za-z.+\-]{1,32})');
  static String _clientOf(Request r) {
    final m = _ua.firstMatch(r.headers['user-agent'] ?? '');
    return m == null ? 'other' : 'Moduo/${m[1]}';
  }

  // ------------------------------------------------------------------ routes

  Router get _router {
    final r = Router(notFoundHandler: (_) => _error(404, 'not_found', '没有这个接口'));
    r.post('/v1/search', _search);
    r.post('/v1/subjects/batch', _batch);
    r.get('/v1/subjects/<id>/episodes', _episodes);
    r.get('/v1/subjects/<id>/characters', _characters);
    r.get('/v1/persons/<id>', _person);
    r.get('/v1/characters/<id>', _character);
    r.get('/v1/studios', _studios);
    r.get('/v1/subjects/<id>', _subject);
    r.get('/v1/calendar', _calendar);
    r.get('/v1/seasons/<season>', _season);
    r.get('/v1/browse', _browse);
    r.get('/v1/sites/<site>/<siteId>', _site);
    r.get('/v1/meta', _meta);
    r.get('/v1/health', _health);
    r.get('/v1/health/updates', (Request _) => config.updates?.health() ?? _noUpdates);
    r.get('/v1/updates/mikan', (Request req) => config.updates?.list(req, all: false) ?? _noUpdates);
    r.get('/v1/updates/mikan/all', (Request req) => config.updates?.list(req, all: true) ?? _noUpdates);
    r.post('/v1/changes', _changes);
    r.post('/v1/match', _match);
    r.post('/v1/match/batch', _matchBatch);
    if (config.posters != null) {
      r.get('/p/placeholder/<file>', (Request req, String file) => _poster(req, 'placeholder', '', file));
      r.get('/p/<id>/<hash>/<file>', _poster);
    }
    return r;
  }

  Future<Response> _search(Request req) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final q = b['q'];
    if (q is! String || q.trim().isEmpty) return _error(400, 'bad_request', '缺少 q');
    if (q.runes.length > config.maxQueryChars) return _error(400, 'bad_request', 'q 不能超过 ${config.maxQueryChars} 字');
    final limit = _int(b['limit'], 20);
    final offset = _int(b['offset'], 0);
    if (limit == null || limit < 1 || limit > config.maxSearchLimit) return _error(400, 'bad_request', 'limit 要在 1–${config.maxSearchLimit} 之间');
    if (offset == null || offset < 0 || offset > 1000) return _error(400, 'bad_request', 'offset 要在 0–1000 之间');
    final platform = b['platform'];
    if (platform != null && platform is! String) return _error(400, 'bad_request', 'platform 要是字符串');
    final nsfw = _flag(b['nsfw']);
    if (nsfw == null) return _nsfwError;
    final yearFrom = b['year_from'], yearTo = b['year_to'];
    for (final y in [yearFrom, yearTo]) {
      if (y != null && (y is! int || y < 1900 || y > 2100)) return _error(400, 'bad_request', 'year_from / year_to 要是 1900–2100 的整数');
    }
    final r = search.query(q,
        limit: limit,
        offset: offset,
        platforms: platform == null ? null : {platform as String},
        includeNsfw: config.allowNsfw && nsfw,
        yearFrom: yearFrom as int?,
        yearTo: yearTo as int?);
    final ids = [for (final h in r.hits) h.id];
    final full = {for (final i in catalog.batch(ids, nsfw: nsfw)) i['id']: i};
    final items = [
      for (final h in r.hits)
        if (full[h.id] != null)
          {
            ...full[h.id]!,
            'aliases': _aliases(h.id),
            'match': {'name': h.alias, 'tier': h.tier.name, 'score': double.parse(h.similarity.toStringAsFixed(3)), 'season_match': h.seasonMatch},
          },
    ];
    return _ok({'items': items, 'total': r.total}, cache: 'no-store');
  }

  List<String> _aliases(int id) {
    final rows = catalog.db.select('SELECT name, name_cn FROM subjects WHERE id = ?', [id]);
    return rows.isEmpty ? const [] : catalog.aliasesOf(id, rows.first);
  }

  Future<Response> _batch(Request req) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final raw = b['ids'];
    final nsfw = _flag(b['nsfw']);
    if (nsfw == null) return _nsfwError;
    if (raw is! List || raw.isEmpty) return _error(400, 'bad_request', '缺少 ids');
    if (raw.length > config.maxBatchIds) return _error(400, 'bad_request', 'ids 最多 ${config.maxBatchIds} 个');
    final ids = <int>[];
    for (final v in raw) {
      if (v is! int || v <= 0) return _error(400, 'bad_request', 'ids 要是正整数');
      ids.add(v);
    }
    return _ok({'items': catalog.batch(ids, nsfw: nsfw)}, cache: 'public, max-age=3600');
  }

  Response _subject(Request req, String id) {
    final n = _id(id);
    if (n == null) return _error(400, 'bad_request', '条目 id 要是正整数');
    final s = catalog.subject(n);
    if (s == null) return _error(404, 'not_found', '没有收录这个条目');
    return _ok(s.body, cache: 'public, max-age=${s.airing ? 3600 : 86400}');
  }

  Response _episodes(Request req, String id) {
    final n = _id(id);
    if (n == null) return _error(400, 'bad_request', '条目 id 要是正整数');
    final typeRaw = req.url.queryParameters['type'];
    final all = typeRaw == 'all';
    final type = typeRaw == null ? 0 : int.tryParse(typeRaw);
    if (!all && (type == null || type < 0 || type > 6)) return _error(400, 'bad_request', 'type 要在 0–6 之间，或者 all');
    final e = catalog.episodes(n, type: all ? null : type);
    if (e == null) return _error(404, 'not_found', '没有收录这个条目');
    return _ok({'items': e.items}, cache: 'public, max-age=${e.airing ? 3600 : 86400}');
  }

  Response _characters(Request req, String id) {
    final n = _id(id);
    if (n == null) return _error(400, 'bad_request', '条目 id 要是正整数');
    final items = catalog.characters(n);
    if (items == null) return _error(404, 'not_found', '没有收录这个条目');
    return _ok({'items': items}, cache: 'public, max-age=86400');
  }

  Response _person(Request req, String id) {
    final n = _id(id);
    if (n == null) return _error(400, 'bad_request', '人物 id 要是正整数');
    final nsfw = _flag(req.url.queryParameters['nsfw']);
    if (nsfw == null) return _nsfwError;
    final p = catalog.person(n, nsfw: config.allowNsfw && nsfw);
    if (p == null) return _error(404, 'not_found', '没有收录这个人物');
    return _ok(p, cache: 'public, max-age=86400');
  }

  Response _character(Request req, String id) {
    final n = _id(id);
    if (n == null) return _error(400, 'bad_request', '角色 id 要是正整数');
    final nsfw = _flag(req.url.queryParameters['nsfw']);
    if (nsfw == null) return _nsfwError;
    final c = catalog.character(n, nsfw: config.allowNsfw && nsfw);
    if (c == null) return _error(404, 'not_found', '没有收录这个角色');
    return _ok(c, cache: 'public, max-age=86400');
  }

  Response _studios(Request req) {
    final meta = catalog.meta();
    final date = meta['dump_date'];
    return _ok({
      'items': catalog.topStudios(),
      if (date != null) 'since': moTopStudiosSince(date),
      if (date != null) 'until': date,
    }, cache: 'public, max-age=86400');
  }

  Response _calendar(Request req) {
    final nsfw = _flag(req.url.queryParameters['nsfw']);
    if (nsfw == null) return _nsfwError;
    return _ok({'items': catalog.calendar(nsfw: nsfw)}, cache: 'public, max-age=3600');
  }

  static final _seasonRe = RegExp(r'^(\d{4})-(\d{2})$');
  Response _season(Request req, String season) {
    final m = _seasonRe.firstMatch(season);
    final year = m == null ? null : int.parse(m[1]!);
    final month = m == null ? null : int.parse(m[2]!);
    if (year == null || month == null || ![1, 4, 7, 10].contains(month) || year < 1950 || year > 2100) {
      return _error(400, 'bad_request', '季度写成 年-月，月份是 01、04、07、10');
    }
    final qp = req.url.queryParameters;
    final sort = qp['sort'] ?? 'popular';
    if (sort != 'popular' && sort != 'date') return _error(400, 'bad_request', 'sort 是 popular 或 date');
    final limit = qp['limit'] == null ? 100 : int.tryParse(qp['limit']!);
    final offset = qp['offset'] == null ? 0 : int.tryParse(qp['offset']!);
    if (limit == null || limit < 1 || limit > 200 || offset == null || offset < 0) return _error(400, 'bad_request', 'limit 1–200，offset 不小于 0');
    final nsfw = _flag(qp['nsfw']);
    if (nsfw == null) return _nsfwError;
    return _ok({'items': catalog.season(year, month, platform: qp['platform'], sort: sort, limit: limit, offset: offset, nsfw: nsfw)},
        cache: 'public, max-age=3600');
  }

  static final _dateRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');
  Response _browse(Request req) {
    final qp = req.url.queryParametersAll;
    String? one(String k) => qp[k]?.first;
    final from = one('from'), before = one('before');
    for (final d in [from, before]) {
      if (d != null && !_dateRe.hasMatch(d)) return _error(400, 'bad_request', 'from / before 写成 YYYY-MM-DD');
    }
    final tags = qp['tag'] ?? const <String>[];
    if (tags.length > 3 || tags.any((t) => t.trim().isEmpty || t.runes.length > 30)) return _error(400, 'bad_request', 'tag 最多 3 个，每个不超过 30 字');
    final studio = one('studio')?.trim();
    if (studio != null && (studio.isEmpty || studio.runes.length > 64)) return _error(400, 'bad_request', 'studio 是制作公司的人物 id 或名字，不超过 64 字');
    final sourceType = one('source_type');
    if (sourceType != null && !moSourceTypeNames.containsKey(sourceType)) {
      return _error(400, 'bad_request', 'source_type 是 ${moSourceTypeNames.keys.join('、')} 之一');
    }
    final season = one('season');
    if (season != null) {
      final m = _seasonRe.firstMatch(season);
      if (m == null || !const {'01', '04', '07', '10'}.contains(m[2])) return _error(400, 'bad_request', 'season 写成 年-月，月份是 01、04、07、10');
    }
    final sort = one('sort') ?? 'rank';
    if (!const {'rank', 'date', 'popular'}.contains(sort)) return _error(400, 'bad_request', 'sort 是 rank、date 或 popular');
    final limit = one('limit') == null ? 50 : int.tryParse(one('limit')!);
    final offset = one('offset') == null ? 0 : int.tryParse(one('offset')!);
    if (limit == null || limit < 1 || limit > 50 || offset == null || offset < 0 || offset > 10000) {
      return _error(400, 'bad_request', 'limit 1–50，offset 0–10000');
    }
    final nsfw = _flag(one('nsfw'));
    if (nsfw == null) return _nsfwError;
    final r = catalog.browse(
        from: from,
        before: before,
        platform: one('platform'),
        tags: tags,
        studio: studio,
        sourceType: sourceType,
        season: season,
        sort: sort,
        limit: limit,
        offset: offset,
        nsfw: nsfw);
    return _ok({'items': r.items, 'total': r.total}, cache: 'public, max-age=3600');
  }

  Response _site(Request req, String site, String siteId) {
    if (site.length > 32 || siteId.length > 64) return _error(400, 'bad_request', '站点或 id 太长');
    final id = catalog.siteToSubject(site, siteId);
    if (id == null) return _error(404, 'not_found', '没有对上的条目');
    return _ok({'bgm_id': id}, cache: 'public, max-age=86400');
  }

  Response _meta(Request req) {
    final m = catalog.meta();
    return _ok({
      'data_version': m['dump_date'],
      // 「哪些条目变了」的版本号（整数，只增不减）；这个服务不记的时候是 null。
      'change_version': source.changes?.version,
      // 认番规则和改正表的版本（`/v1/match` 回复里也有）；不提供认番时是 null。
      'matcher_version': match?.version,
      'updated_at': m['imported_at'],
      'attribution': m['attribution'],
      'endpoints': config.endpoints,
      'min_client': null,
      'images': {
        'path': 'p/{id}/{hash}/{size}.jpg',
        'sizes': moPosterSizes,
        'placeholder': 'p/placeholder/{size}.jpg',
      },
    }, cache: 'public, max-age=3600');
  }

  /// `GET /v1/health`: 200 while the data is being refreshed, 503 when a part is stale.
  Response _health(Request req) {
    final aux = source.auxiliary;
    if (aux == null) return _error(404, 'unsupported', '这个服务不记任务情况');
    final h = moHealth(aux, dumpDate: catalog.meta()['dump_date'], now: _clock(), limits: config.health);
    return Response(h.ok ? 200 : 503, body: jsonEncode(h.body), headers: {..._json, 'cache-control': 'no-store'});
  }

  /// `POST /v1/match`：一组 → 结论、候选、续集链。
  Future<Response> _match(Request req) async {
    final m = match;
    if (m == null) return _error(404, 'unsupported', '这个服务不提供认番');
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final nsfw = _flag(b['nsfw']);
    if (nsfw == null) return _nsfwError;
    final MoMatchQuery q;
    try {
      q = MoMatchQuery.fromJson(b);
    } on FormatException catch (e) {
      return _error(400, 'bad_request', e.message);
    }
    final r = await m.match(catalog, search, q, nsfw: config.allowNsfw && nsfw);
    return _ok({'matcher_version': m.version, ...r}, cache: 'no-store');
  }

  /// `POST /v1/match/batch`：`{groups: [...], nsfw}` → `{matcher_version, results: [...]}`，顺序对应。按组数扣搜索的额度。
  Future<Response> _matchBatch(Request req) async {
    final m = match;
    if (m == null) return _error(404, 'unsupported', '这个服务不提供认番');
    final body = await _body(req, maxBytes: config.maxMatchBodyBytes);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final nsfw = _flag(b['nsfw']);
    if (nsfw == null) return _nsfwError;
    final raw = b['groups'];
    if (raw is! List || raw.isEmpty) return _error(400, 'bad_request', '缺少 groups');
    if (raw.length > config.maxMatchGroups) return _error(400, 'bad_request', 'groups 最多 ${config.maxMatchGroups} 组');
    final queries = <MoMatchQuery>[];
    for (final (i, g) in raw.indexed) {
      try {
        queries.add(MoMatchQuery.fromJson(g));
      } on FormatException catch (e) {
        return _error(400, 'bad_request', '第 ${i + 1} 组：${e.message}');
      }
    }
    // 进来时已经扣了一次，剩下的按组数补扣。
    for (var i = 1; i < queries.length; i++) {
      final wait = _limiter.take(_ip(req), MoLimitClass.match, moduoClient: _clientOf(req) != 'other');
      if (wait != null) return _error(429, 'rate_limited', '请求过于频繁', retryAfter: wait);
    }
    final results = [for (final q in queries) await m.match(catalog, search, q, nsfw: config.allowNsfw && nsfw)];
    return _ok({'matcher_version': m.version, 'results': results}, cache: 'no-store');
  }

  /// Most ids one `changes` request may ask about.
  static const maxChangesIds = 500;

  /// `POST /v1/changes`: `{since, subjects: [id…]}` → `{version, changed: [id…] | "all"}`.
  Future<Response> _changes(Request req) async {
    final log = source.changes;
    if (log == null) return _error(404, 'unsupported', '这个服务不提供变更查询');
    // 500 个 id 写成 JSON 大约 5 KB，比别的接口的上限大。
    final body = await _body(req, maxBytes: 16384);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final since = b['since'];
    if (since is! int || since < 0) return _error(400, 'bad_request', 'since 要是不小于 0 的整数');
    final raw = b['subjects'];
    if (raw is! List) return _error(400, 'bad_request', '缺少 subjects');
    if (raw.length > maxChangesIds) return _error(400, 'bad_request', 'subjects 最多 $maxChangesIds 个');
    final ids = <int>[];
    for (final v in raw) {
      if (v is! int || v <= 0) return _error(400, 'bad_request', 'subjects 要是正整数');
      ids.add(v);
    }
    final r = log.changes(since, ids);
    return _ok({'version': r.version, 'changed': r.changed ?? 'all'}, cache: 'no-store');
  }

  static final _hashRe = RegExp(r'^[0-9a-f]{12}$');
  static final _fileRe = RegExp(r'^([sml])\.jpg$');
  Response _poster(Request req, String id, String hash, String file) {
    final store = config.posters!;
    final size = _fileRe.firstMatch(file)?[1];
    if (size == null) return _error(404, 'not_found', '没有这张图');
    final String path;
    final String cache;
    if (id == 'placeholder' && hash.isEmpty) {
      path = store.placeholderOf(size);
      cache = 'public, max-age=86400';
    } else {
      final n = _id(id);
      if (n == null || !_hashRe.hasMatch(hash)) return _error(404, 'not_found', '没有这张图');
      path = store.fileOf(n, hash, size);
      cache = 'public, max-age=31536000, immutable';
    }
    final f = File(path);
    if (!f.existsSync()) return _error(404, 'not_found', '没有这张图');
    return Response.ok(f.readAsBytesSync(), headers: {'content-type': 'image/jpeg', 'cache-control': cache});
  }

  // ------------------------------------------------------------------ helpers

  /// The JSON body as a map, or an error response (too large, not JSON, not an object).
  Future<Object> _body(Request req, {int? maxBytes}) async {
    final max = maxBytes ?? config.maxBodyBytes;
    final declared = req.contentLength;
    if (declared != null && declared > max) return _error(413, 'too_large', '请求体不能超过 $max 字节');
    final bytes = <int>[];
    await for (final chunk in req.read()) {
      bytes.addAll(chunk);
      if (bytes.length > max) return _error(413, 'too_large', '请求体不能超过 $max 字节');
    }
    try {
      final v = jsonDecode(utf8.decode(bytes));
      if (v is! Map) return _error(400, 'bad_request', '请求体要是 JSON 对象');
      return v.cast<String, Object?>();
    } on FormatException {
      return _error(400, 'bad_request', '请求体不是 JSON');
    }
  }

  static int? _id(String s) {
    final n = int.tryParse(s);
    return n == null || n <= 0 || s.length > 10 ? null : n;
  }

  static int? _int(Object? v, int fallback) => v == null ? fallback : (v is int ? v : null);

  /// The `nsfw` parameter of list endpoints: 0 (default) or 1, as a JSON number or query string;
  /// null when it is anything else.
  static bool? _flag(Object? v) => switch (v) { null || 0 || '0' => false, 1 || '1' => true, _ => null };

  static Response get _noUpdates => _error(404, 'unsupported', '这个服务不提供新集清单');

  static Response get _nsfwError => _error(400, 'bad_request', 'nsfw 是 0 或 1');

  static Response _ok(Object body, {required String cache}) =>
      Response.ok(jsonEncode(body), headers: {..._json, 'cache-control': cache});

  static Response _error(int status, String code, String message, {Duration? retryAfter}) => Response(
        status,
        body: jsonEncode({
          'error': {'code': code, 'message': message},
        }),
        headers: {
          ..._json,
          'cache-control': 'no-store',
          if (retryAfter != null) 'retry-after': '${retryAfter.inSeconds < 1 ? 1 : retryAfter.inSeconds}',
        },
      );
}

/// The normalizer used by search must be the same one the catalog was built with.
MoCatalogSearch moSearchFor(MoCatalog catalog, MoNormalizer normalizer) => MoCatalogSearch(catalog.db, normalizer: normalizer);
