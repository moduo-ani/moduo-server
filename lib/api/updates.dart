/// `GET /v1/updates/mikan` (and `/all`): which Mikan feeds have something new, as numbers only.
///
/// Another program writes three files into one directory; this side only reads them:
///
/// | file | what |
/// |---|---|
/// | `mikan.json` | the list of the last days |
/// | `mikan-all.json` | the same, one year |
/// | `status.json` | when the site was last looked at, and how that is going |
///
/// Every row is rebuilt from known number fields, so a title, a link or a hash in a file can never
/// get out: such a file is refused as a whole and the previous one stays in use.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

class MoUpdatesLimits {
  const MoUpdatesLimits({
    this.stale = const Duration(minutes: 40),
    this.quiet = const Duration(hours: 24),
    this.unmatchedPercent = 30,
    this.unmatchedMin = 10,
  });

  /// Not looked at successfully for longer than this: the lists answer 503.
  final Duration stale;

  /// No new release at all for longer than this: most likely misread.
  final Duration quiet;

  /// More than this share of a day's releases not recognized (once there are [unmatchedMin]).
  final int unmatchedPercent;
  final int unmatchedMin;
}

/// One list, ready to send.
class MoUpdatesList {
  MoUpdatesList._(this.body, this.etag);
  final List<int> body;
  final String etag;

  static final _epoch = RegExp(r'^[0-9a-f]{2,16}$');

  /// Throws [FormatException] on anything that is not a known number field.
  static MoUpdatesList parse(String text) {
    final j = jsonDecode(text);
    if (j is! Map<String, Object?>) throw const FormatException('not an object');
    _only(j, const {'epoch', 'latest', 'since', 'spread', 'items'});
    final epoch = j['epoch'], items = j['items'];
    if (epoch is! String || !_epoch.hasMatch(epoch)) throw const FormatException('epoch');
    if (items is! List) throw const FormatException('items');
    final latest = _int(j, 'latest', 0), since = _int(j, 'since', 0);
    final rows = <Map<String, Object?>>[];
    for (final i in items) {
      if (i is! Map<String, Object?>) throw const FormatException('item');
      _only(i, const {'m', 'g', 'n', 'e', 't', 'p', 'maybe'});
      final e = i['e'], published = i['p'], maybe = i['maybe'];
      if (e != null && (e is! num || !e.isFinite || e < 0 || e > 100000)) throw const FormatException('e');
      if (published != null && published is! int) throw const FormatException('p');
      if (maybe != null && maybe is! bool) throw const FormatException('maybe');
      final n = _int(i, 'n', 1);
      if (n > latest) throw const FormatException('n > latest');
      rows.add({
        'm': _int(i, 'm', 1),
        'g': _int(i, 'g', 0),
        'n': n,
        'e': e,
        't': _int(i, 't', 1),
        'p': published,
        if (maybe == true) 'maybe': true,
      });
    }
    final body = utf8.encode(jsonEncode({'epoch': epoch, 'latest': latest, 'since': since, 'spread': _int(j, 'spread', 0), 'items': rows}));
    return MoUpdatesList._(body, '"${sha256.convert(body).toString().substring(0, 20)}"');
  }

  static void _only(Map<String, Object?> m, Set<String> keys) {
    // The key itself is not repeated in the message: it goes to the log.
    if (m.keys.any((k) => !keys.contains(k))) throw const FormatException('unknown field');
  }

  static int _int(Map<String, Object?> m, String key, int min) {
    final v = m[key];
    if (v is! int || v < min) throw FormatException(key);
    return v;
  }
}

/// `status.json`.
class MoUpdatesStatus {
  const MoUpdatesStatus({this.checked, this.lastRelease, this.seen = 0, this.unmatched = 0, this.stopped});

  /// Seconds: the last time the site was read successfully / the last time something new was on it.
  final int? checked, lastRelease;

  /// Releases of the last 24 hours, and how many of them were not recognized.
  final int seen, unmatched;

  /// Why it stopped by itself and waits for a person; one of [reasons].
  final String? stopped;
  static const reasons = {'blocked', 'challenge', 'robots'};

  static MoUpdatesStatus parse(String text) {
    final j = jsonDecode(text);
    if (j is! Map<String, Object?>) throw const FormatException('not an object');
    final stopped = j['stopped'];
    if (stopped != null && !reasons.contains(stopped)) throw const FormatException('stopped');
    return MoUpdatesStatus(
      checked: j['checked'] as int?,
      lastRelease: j['last_release'] as int?,
      seen: (j['seen'] as int?) ?? 0,
      unmatched: (j['unmatched'] as int?) ?? 0,
      stopped: stopped as String?,
    );
  }
}

class MoUpdates {
  MoUpdates(this.dir, {this.limits = const MoUpdatesLimits(), this.every = const Duration(seconds: 5), DateTime Function()? clock, void Function(String line)? log})
      : _clock = clock ?? DateTime.now,
        _log = log;

  final Directory dir;
  final MoUpdatesLimits limits;

  /// How often the files are looked at for a change.
  final Duration every;
  final DateTime Function() _clock;
  final void Function(String)? _log;

  static const recentFile = 'mikan.json', allFile = 'mikan-all.json', statusFile = 'status.json';

  /// The time of the last successful look, in seconds; on every 200, 304 and 503 that knows it.
  static const checkedHeader = 'X-Moduo-Checked';

  static const _json = {'content-type': 'application/json; charset=utf-8'};

  MoUpdatesList? _recent, _all;
  MoUpdatesStatus _status = const MoUpdatesStatus();
  final _stamps = <String, (DateTime, int)>{};
  DateTime? _looked;

  void _refresh() {
    final now = _clock(), last = _looked;
    if (last != null && now.difference(last).abs() < every) return;
    _looked = now;
    // A removed list is withdrawn at once; a broken file leaves the previous one in use.
    _read(recentFile, (t) => _recent = t == null ? null : MoUpdatesList.parse(t));
    _read(allFile, (t) => _all = t == null ? null : MoUpdatesList.parse(t));
    _read(statusFile, (t) => _status = t == null ? const MoUpdatesStatus() : MoUpdatesStatus.parse(t));
  }

  void _read(String name, void Function(String? text) use) {
    final f = File(p.join(dir.path, name));
    final s = f.statSync();
    if (s.type == FileSystemEntityType.notFound) {
      _stamps.remove(name);
      use(null);
      return;
    }
    final stamp = (s.modified, s.size);
    if (_stamps[name] == stamp) return;
    try {
      use(f.readAsStringSync());
      // File times can be whole seconds: one just written is read once more.
      if (DateTime.now().difference(s.modified).abs() > const Duration(seconds: 3)) _stamps[name] = stamp;
    } on FileSystemException {
      // Being replaced right now: next time.
    } on Object catch (e) {
      _stamps[name] = stamp;
      _log?.call('updates: refused $name (${e is FormatException ? e.message : e.runtimeType})');
    }
  }

  int get _now => _clock().millisecondsSinceEpoch ~/ 1000;

  bool get _stale {
    final c = _status.checked;
    return c == null || _now - c > limits.stale.inSeconds;
  }

  Response list(Request req, {required bool all}) {
    _refresh();
    final checked = _status.checked;
    final time = {if (checked != null) checkedHeader: '$checked'};
    final l = all ? _all : _recent;
    if (l == null || _stale) {
      return Response(503,
          body: jsonEncode({
            'error': {'code': 'stale', 'message': '没有在更新'},
            if (checked != null) 'checked_at': checked,
          }),
          headers: {..._json, ...time, 'cache-control': 'no-store', 'retry-after': '600'});
    }
    final headers = {...time, 'etag': l.etag, 'cache-control': 'no-cache'};
    if (_matches(req.headers['if-none-match'], l.etag)) return Response.notModified(headers: headers);
    return Response.ok(l.body, headers: {..._json, ...headers});
  }

  /// A proxy that compresses may mark the tag as weak or add `-gzip` / `-zstd`.
  static bool _matches(String? header, String etag) {
    if (header == null) return false;
    final plain = etag.replaceAll('"', '');
    return header.split(',').any((t) {
      final v = t.trim();
      return v == '*' || v.replaceFirst('W/', '').replaceAll('"', '').replaceFirst(RegExp(r'-(gzip|zstd|br)$'), '') == plain;
    });
  }

  /// `GET /v1/health/updates`.
  Response health() {
    _refresh();
    final s = _status;
    final problems = [
      if (_stale || _recent == null || _all == null) 'stale',
      if (s.lastRelease == null || _now - s.lastRelease! > limits.quiet.inSeconds) 'quiet',
      if (s.seen >= limits.unmatchedMin && s.unmatched * 100 > s.seen * limits.unmatchedPercent) 'unmatched',
      if (s.stopped != null) s.stopped!,
    ];
    return Response(problems.isEmpty ? 200 : 503,
        body: jsonEncode({
          'status': problems.isEmpty ? 'ok' : 'stale',
          'problems': problems,
          'checked_at': s.checked,
          'last_release_at': s.lastRelease,
        }),
        headers: {..._json, 'cache-control': 'no-store'});
  }
}
