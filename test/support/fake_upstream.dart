/// A local stand-in for every upstream (api.bgm.tv, lain.bgm.tv, GitHub, jsDelivr) on
/// 127.0.0.1: replays the recorded responses in `test/fixtures/upstream/`, draws plain JPEGs for
/// posters, serves the weekly export, and can be told to fail (429, 5xx, broken images, hidden
/// subjects). Nothing leaves the machine.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;
import 'package:moduo_server/upstream/upstream.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;

class FakeClock {
  FakeClock(this.now);
  DateTime now;
  final sleeps = <Duration>[];
  DateTime call() => now;
  Future<void> sleep(Duration d) async {
    sleeps.add(d);
    now = now.add(d);
  }
}

class FakeUpstream {
  FakeUpstream._(this._server);

  final HttpServer _server;
  Uri get origin => Uri.parse('http://127.0.0.1:${_server.port}');

  /// Overrides for [MoUpstreamConfig.overrides]: every allowed host → this server.
  Map<String, Uri> get overrides => {for (final h in moUpstreamHosts.keys) h: origin};

  // ---------------------------------------------------------------- data

  final Map<String, Object?> subjects = {};
  final Map<String, Object?> episodes = {};
  Object? calendar;
  final Map<String, Object?> months = {};

  /// Subjects of the small catalog answered with a synthetic subject (only `images` matters).
  final Set<int> catalogIds = {};

  /// Cover version per subject (changing it changes the cover key, i.e. a new cover upstream).
  final Map<int, String> coverVersion = {};
  final Set<int> noCover = {};
  final Set<int> hidden = {};

  /// Cover keys (`{id}_{version}`) whose image is garbage / cut short.
  final Set<String> garbage = {};
  final Set<String> truncated = {};

  /// Weekly export.
  Uint8List? dump;
  String dumpName = 'dump-2026-11-17.210405Z.zip';
  String? latestShaOverride;
  int? latestSizeOverride;
  Uint8List? bangumiData;

  /// Planned answers by path prefix, used before the normal one (one per request).
  final Map<String, List<Response Function()>> faults = {};

  // ---------------------------------------------------------------- what happened

  final List<String> paths = [];
  final List<String> userAgents = [];
  int count(String prefix) => paths.where((p) => p.startsWith(prefix)).length;

  static Future<FakeUpstream> start() async {
    late FakeUpstream f;
    final server = await io.serve((Request r) => f._handle(r), '127.0.0.1', 0);
    f = FakeUpstream._(server);
    return f;
  }

  /// Loads the recorded responses.
  void loadRecorded() {
    Object? j(String f) => jsonDecode(File('test/fixtures/upstream/$f').readAsStringSync());
    calendar = j('calendar.json');
    months['2026-10'] = j('month-2026-10.json');
    subjects.addAll((j('subjects.json') as Map).cast<String, Object?>());
    episodes.addAll((j('episodes.json') as Map).cast<String, Object?>());
  }

  Future<void> close() => _server.close(force: true);

  static Map<String, String> imagesOf(int id, String version, {String host = 'lain.bgm.tv'}) {
    final key = 'pic/cover/l/${(id % 256).toRadixString(16).padLeft(2, '0')}/00/${id}_$version.jpg';
    return {
      'large': 'https://$host/$key',
      'common': 'https://$host/r/400/$key',
      'medium': 'https://$host/r/800/$key',
      'small': 'https://$host/r/200/$key',
      'grid': 'https://$host/r/100/$key',
    };
  }

  static final _jpegs = <String, Uint8List>{};

  /// A plain 800×1130 JPEG whose colour depends on [seed].
  static Uint8List jpeg(String seed, {int width = 800, int height = 1130}) => _jpegs.putIfAbsent('$seed $width', () {
        final h = sha256.convert(utf8.encode(seed)).bytes;
        final im = img.Image(width: width, height: height)..clear(img.ColorRgb8(h[0], h[1], h[2]));
        return img.encodeJpg(im, quality: 80);
      });

  Response _json(Object? v) => Response.ok(jsonEncode(v), headers: {'content-type': 'application/json'});

  Future<Response> _handle(Request r) async {
    final path = '/${r.url.path}';
    paths.add(path);
    userAgents.add(r.headers['user-agent'] ?? '');
    for (final e in faults.entries) {
      if (path.startsWith(e.key) && e.value.isNotEmpty) return e.value.removeAt(0)();
    }
    final q = r.url.queryParameters;

    if (path == '/calendar') return _json(calendar ?? const []);
    if (path == '/v0/subjects' && q['type'] == '2') {
      final m = months['${q['year']}-${q['month']!.padLeft(2, '0')}'];
      return _json(m ?? {'data': const [], 'total': 0, 'limit': 50, 'offset': 0});
    }
    if (path.startsWith('/v0/subjects/')) {
      final id = int.tryParse(path.substring('/v0/subjects/'.length));
      if (id == null || hidden.contains(id)) return Response.notFound('{}');
      if (subjects['$id'] != null) return _json(subjects['$id']);
      if (!catalogIds.contains(id)) return Response.notFound('{}');
      final v = coverVersion[id] ?? 'v1';
      return _json({
        'id': id,
        'type': 2,
        'images': noCover.contains(id) ? {'large': '', 'common': '', 'medium': '', 'small': '', 'grid': ''} : imagesOf(id, v),
      });
    }
    if (path == '/v0/episodes') {
      final e = episodes[q['subject_id']] as Map?;
      final all = ((e?['data'] as List?) ?? const []).cast<Map>();
      final type = q['type'];
      final data = [for (final x in all) if (type == null || '${x['type']}' == type) x];
      return _json({'data': data, 'total': data.length, 'limit': 100, 'offset': 0});
    }
    if (path.startsWith('/r/800/pic/cover/')) {
      final file = path.split('/').last.replaceAll('.jpg', '');
      if (garbage.contains(file)) return Response.ok(Uint8List.fromList(List.filled(4000, 7)), headers: {'content-type': 'image/jpeg'});
      final bytes = jpeg(file);
      if (truncated.contains(file)) return Response.ok(bytes.sublist(0, bytes.length ~/ 2), headers: {'content-type': 'image/jpeg'});
      return Response.ok(bytes, headers: {'content-type': 'image/jpeg'});
    }
    if (path == '/bangumi/Archive/master/aux/latest.json') {
      final d = dump;
      if (d == null) return Response.notFound('');
      return _json({
        'name': dumpName,
        'size': latestSizeOverride ?? d.length,
        'browser_download_url': 'https://github.com/bangumi/Archive/releases/download/archive/$dumpName',
        'digest': 'sha256:${latestShaOverride ?? sha256.convert(d)}',
      });
    }
    if (path.startsWith('/bangumi/Archive/releases/download/')) {
      // Like GitHub: the release asset redirects to the object store.
      return Response.found('https://objects.githubusercontent.com/assets/${path.split('/').last}');
    }
    if (path.startsWith('/assets/')) return Response.ok(dump);
    if (path == '/bangumi-data/bangumi-data/master/dist/data.json' || path == '/npm/bangumi-data@0.3/dist/data.json') {
      return bangumiData == null ? Response.notFound('') : Response.ok(bangumiData, headers: {'content-type': 'application/json'});
    }
    return Response.notFound('');
  }
}

Response retryAfter(int seconds) => Response(429, body: '{}', headers: {'retry-after': '$seconds'});
Response serverError([int status = 503]) => Response(status, body: '{}');
