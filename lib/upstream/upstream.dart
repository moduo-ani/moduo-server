/// HTTP client for the upstreams the server is allowed to use:
/// Bangumi's official API (`api.bgm.tv`), its image host (`lain.bgm.tv`), and the download hosts
/// of the weekly export and bangumi-data. Anything else is refused — we never scrape web pages.
///
/// - User-Agent names the developer, the app, the version and the project homepage, as Bangumi
///   asks; without a developer id and homepage the client refuses to start ([MoUpstreamConfig.problem]).
/// - One request at a time per host group, at most one per [MoUpstreamConfig.apiInterval] /
///   [MoUpstreamConfig.imageInterval]; with [MoUpstream.combined] on (the full cover backfill),
///   api.bgm.tv and lain.bgm.tv share one pace — at most one request per interval in total.
/// - 429 waits for `Retry-After` (or backs off), 5xx and network errors back off exponentially;
///   after [MoUpstreamConfig.maxAttempts] the request fails with [MoUpstreamError].
/// - Redirects are followed by hand so that every hop is checked against the allowed hosts.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Version string in the User-Agent; keep in step with `pubspec.yaml`.
const moServerVersion = '0.1.0';

/// Which limiter a host belongs to.
enum MoHostGroup { api, image, archive }

/// The hosts we may contact, by group.
const moUpstreamHosts = <String, MoHostGroup>{
  'api.bgm.tv': MoHostGroup.api,
  'lain.bgm.tv': MoHostGroup.image,
  // Weekly export (bangumi/Archive: aux/latest.json and the release asset it points to).
  'raw.githubusercontent.com': MoHostGroup.archive,
  'github.com': MoHostGroup.archive,
  'objects.githubusercontent.com': MoHostGroup.archive,
  'release-assets.githubusercontent.com': MoHostGroup.archive,
  // bangumi-data's dist/data.json comes from raw.githubusercontent.com too; jsDelivr's npm copy only when
  // given with --bangumi-data-url.
  'cdn.jsdelivr.net': MoHostGroup.archive,
};

class MoUpstreamConfig {
  const MoUpstreamConfig({
    this.developer = '',
    this.homepage = '',
    this.version = moServerVersion,
    this.apiInterval = const Duration(seconds: 1),
    this.imageInterval = const Duration(seconds: 1),
    this.maxAttempts = 5,
    this.backoffBase = const Duration(seconds: 2),
    this.backoffMax = const Duration(minutes: 5),
    this.timeout = const Duration(seconds: 60),
    this.overrides = const {},
  });

  /// Bangumi developer id (user name) — required by Bangumi's API rules.
  final String developer;

  /// Project homepage (the public repository).
  final String homepage;
  final String version;
  final Duration apiInterval;
  final Duration imageInterval;
  final int maxAttempts;
  final Duration backoffBase;
  final Duration backoffMax;
  final Duration timeout;

  /// Tests only: send requests for a host to another origin (`http://127.0.0.1:port`).
  final Map<String, Uri> overrides;

  String get userAgent => '$developer/moduo-server/$version ($homepage)';

  /// Why the client must not start, or null.
  String? get problem {
    if (developer.trim().isEmpty || developer.contains(RegExp(r'\s'))) return '没有设开发者 ID（--developer，Bangumi 用户名）';
    if (!RegExp(r'^https?://\S+$').hasMatch(homepage)) return '没有设项目主页（--homepage，要 http(s) 地址）';
    return null;
  }
}

class MoUpstreamError implements Exception {
  MoUpstreamError(this.message, {this.status, this.url});
  final String message;
  final int? status;
  final Uri? url;
  @override
  String toString() => 'MoUpstreamError($message${status == null ? '' : ', $status'})';
}

/// 404: the thing does not exist (or is hidden from anonymous clients). Not retried.
class MoUpstreamNotFound extends MoUpstreamError {
  MoUpstreamNotFound(Uri url) : super('上游没有这个地址', status: 404, url: url);
}

class MoUpstream {
  MoUpstream(this.config, {DateTime Function()? clock, Future<void> Function(Duration)? sleep, this.log})
      : _clock = clock ?? DateTime.now,
        _sleep = sleep ?? ((d) => Future<void>.delayed(d)) {
    final p = config.problem;
    if (p != null) throw MoUpstreamError(p);
    _client
      ..userAgent = config.userAgent
      ..connectionTimeout = config.timeout
      ..autoUncompress = true;
  }

  final MoUpstreamConfig config;
  final void Function(String line)? log;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleep;
  final _client = HttpClient();
  final _next = <MoHostGroup, DateTime>{};

  /// Requests actually sent, by group (retries and redirect hops count).
  final sent = <MoHostGroup, int>{for (final g in MoHostGroup.values) g: 0};

  /// Time spent waiting because of 429 / back-off.
  Duration waited = Duration.zero;

  void close() => _client.close(force: true);

  Future<Object?> getJson(Uri url) async => jsonDecode(utf8.decode(await getBytes(url, accept: 'application/json')));

  Future<Uint8List> getBytes(Uri url, {String accept = '*/*', int maxBytes = 64 << 20}) => _send(url, accept, retryBody: true, (res) async {
        final b = BytesBuilder(copy: false);
        await for (final chunk in res) {
          b.add(chunk);
          if (b.length > maxBytes) throw MoUpstreamError('返回超过 ${maxBytes >> 20} MB', url: url);
        }
        return b.takeBytes();
      });

  /// Streams the body into [sink] (download of the weekly export); [onChunk] sees every chunk.
  /// A connection lost half-way is not retried (the caller starts the file over).
  Future<void> download(Uri url, IOSink sink, {void Function(List<int> chunk)? onChunk}) => _send(url, '*/*', retryBody: false, (res) async {
        await for (final chunk in res) {
          onChunk?.call(chunk);
          sink.add(chunk);
        }
      });

  Future<T> _send<T>(Uri url, String accept, Future<T> Function(HttpClientResponse res) body, {required bool retryBody}) async {
    var target = url;
    var hops = 0;
    for (var attempt = 1;; attempt++) {
      final group = moUpstreamHosts[target.host];
      if (group == null || (target.scheme != 'https' && !config.overrides.containsKey(target.host))) {
        throw MoUpstreamError('不在允许的上游里：${target.scheme}://${target.host}', url: target);
      }
      await _pace(group);
      sent[group] = sent[group]! + 1;
      final wire = _resolve(target);
      Duration? wait;
      String why;
      try {
        final req = await _client.getUrl(wire).timeout(config.timeout);
        req
          ..followRedirects = false
          ..headers.set(HttpHeaders.acceptHeader, accept);
        final res = await req.close().timeout(config.timeout);
        final s = res.statusCode;
        if (s >= 200 && s < 300) {
          if (retryBody) return await body(res).timeout(config.timeout * 10);
          try {
            return await body(res);
          } on Object catch (e) {
            throw MoUpstreamError('传到一半断了：$e', url: target);
          }
        }
        await res.drain<void>().catchError((_) {});
        if (s >= 300 && s < 400 && res.headers.value(HttpHeaders.locationHeader) != null) {
          if (++hops > 5) throw MoUpstreamError('跳转太多次', url: target);
          target = target.resolve(res.headers.value(HttpHeaders.locationHeader)!);
          attempt--; // a redirect is not a failure
          continue;
        }
        if (s == 404) throw MoUpstreamNotFound(target);
        if (s == 429) {
          wait = _retryAfter(res.headers.value(HttpHeaders.retryAfterHeader));
          why = '429';
        } else if (s >= 500) {
          why = '$s';
        } else {
          throw MoUpstreamError('上游回 $s', status: s, url: target);
        }
      } on MoUpstreamError {
        rethrow;
      } on Object catch (e) {
        if (e is! IOException && e is! TimeoutException && e is! HttpException) rethrow;
        why = e.runtimeType.toString();
      }
      if (attempt >= config.maxAttempts) {
        throw MoUpstreamError('重试 $attempt 次仍失败（$why）', url: target, status: int.tryParse(why));
      }
      wait ??= _backoff(attempt);
      log?.call('上游 ${target.host} $why，${wait.inSeconds} 秒后重试（第 $attempt 次）');
      waited += wait;
      // 429 also holds back the next request to that host group.
      _next[combined && group == MoHostGroup.image ? MoHostGroup.api : group] = _clock().add(wait);
      await _sleep(wait);
    }
  }

  /// api.bgm.tv and lain.bgm.tv share one pace (the cover backfill: one request per second in
  /// total). Off for the daily job, where each host has its own.
  bool combined = false;

  Future<void> _pace(MoHostGroup group) async {
    final g = combined && group == MoHostGroup.image ? MoHostGroup.api : group;
    final now = _clock();
    final at = _next[g];
    if (at != null && at.isAfter(now)) await _sleep(at.difference(now));
    final interval = switch (g) {
      MoHostGroup.api when combined => config.apiInterval > config.imageInterval ? config.apiInterval : config.imageInterval,
      MoHostGroup.api => config.apiInterval,
      MoHostGroup.image => config.imageInterval,
      MoHostGroup.archive => Duration.zero,
    };
    _next[g] = _clock().add(interval);
  }

  Uri _resolve(Uri u) {
    final o = config.overrides[u.host];
    return o == null ? u : u.replace(scheme: o.scheme, host: o.host, port: o.port);
  }

  Duration _backoff(int attempt) {
    final ms = config.backoffBase.inMilliseconds * (1 << (attempt - 1).clamp(0, 20));
    return Duration(milliseconds: ms.clamp(0, config.backoffMax.inMilliseconds));
  }

  Duration? _retryAfter(String? v) {
    if (v == null) return null;
    final secs = int.tryParse(v.trim());
    Duration? d;
    if (secs != null) {
      d = Duration(seconds: secs);
    } else {
      try {
        d = HttpDate.parse(v).difference(_clock().toUtc());
      } on FormatException {
        return null;
      }
    }
    if (d.isNegative) return Duration.zero;
    return d > config.backoffMax ? config.backoffMax : d;
  }
}
