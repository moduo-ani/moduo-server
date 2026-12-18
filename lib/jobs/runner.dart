/// Glue between the command line / daemon and the jobs: opens what each job needs in a server
/// home and turns the outcome into an exit code.
library;

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

import '../catalog/catalog.dart';
import '../posters/covers.dart';
import '../posters/posters.dart';
import '../state/auxiliary.dart';
import '../state/changes.dart';
import '../state/site_ledger.dart';
import '../upstream/bangumi_api.dart';
import '../upstream/upstream.dart';
import 'daily.dart';
import 'home.dart';
import 'sites.dart';
import 'weekly.dart';

class MoJobContext {
  MoJobContext({
    required this.home,
    required this.normalizer,
    required this.upstream,
    required this.aux,
    this.apiBase,
    this.coverPolicy = const MoCoverPolicy(),
    this.bangumiDataUrl,
    this.siteLimits = const MoSiteLimits(),
    DateTime Function()? clock,
    this.log,
  }) : clock = clock ?? DateTime.now;

  final MoHome home;
  final MoNormalizer normalizer;
  final MoUpstream upstream;
  final MoAuxiliary aux;
  final Uri? apiBase;
  final MoCoverPolicy coverPolicy;

  /// Where the daily job reads bangumi-data for the site ids (default [moBangumiDataUrl]).
  final Uri? bangumiDataUrl;
  final MoSiteLimits siteLimits;
  final DateTime Function() clock;
  final void Function(String line)? log;

  MoBangumiApi get api => MoBangumiApi(upstream, base: apiBase);
  MoPosterStore get posters => MoPosterStore(home.posters);

  /// The live catalog; null (with a log line) before the first weekly switch.
  Database? openLive({bool write = false}) {
    final name = home.current;
    if (name == null) {
      log?.call('还没有在用的库，先跑一次每周重建');
      return null;
    }
    final db = sqlite3.open(home.path(name), mode: write ? OpenMode.readWrite : OpenMode.readOnly);
    db.execute('PRAGMA busy_timeout = 5000');
    return db;
  }

  /// After a job changed the live catalog: bump the change version of the subjects that changed
  /// (`POST /v1/changes`). A failure here is logged and does not fail the job.
  MoChangeRecord? recordChanges(Database catalog) => moRecordChanges(aux, catalog, clock: clock, log: log);

  MoCoverJob covers(Database catalog) =>
      MoCoverJob(catalog: catalog, aux: aux, api: api, store: posters, policy: coverPolicy, clock: clock, log: log);
}

/// See [MoJobContext.recordChanges].
MoChangeRecord? moRecordChanges(MoAuxiliary aux, Database catalog, {required DateTime Function() clock, void Function(String line)? log}) {
  try {
    final r = MoChangeLog(aux.db).record(MoCatalog(catalog, allowNsfw: true, clock: clock, posterOf: aux.posterOf));
    log?.call('$r');
    return r;
  } on Object catch (e) {
    log?.call('记录变更失败：$e');
    return null;
  }
}

Future<(int, String)> _recorded(MoJobContext c, String job, Future<(int, String)> Function() body) async {
  final run = c.aux.runStarted(job, c.clock());
  try {
    final (code, note) = await body();
    c.aux.runFinished(run, c.clock(), code == MoExit.ok ? 'ok' : 'failed', note);
    return (code, note);
  } on Object catch (e) {
    c.aux.runFinished(run, c.clock(), 'failed', '$e');
    rethrow;
  }
}

Future<(int, String)> moRunCovers(MoJobContext c, {int? maxItems, Duration? maxDuration, bool Function()? stop}) =>
    _recorded(c, 'covers', () async {
      final db = c.openLive();
      if (db == null) return (MoExit.importFailed, '没有在用的库');
      try {
        c.posters.ensurePlaceholder();
        // 补封面是一次性的大活：接口和图床合起来每秒一次（每日增量里两边各自每秒一次）。
        c.upstream.combined = true;
        final r = await c.covers(db).run(maxItems: maxItems, maxDuration: maxDuration, stop: stop);
        c.recordChanges(db);
        return (r.aborted ? MoExit.upstreamDown : MoExit.ok, '$r');
      } finally {
        c.upstream.combined = false;
        db.dispose();
      }
    });

/// The daily increment, then the site ids (each its own line in `runs`, so one failing does not hold
/// back the other), then the change versions for both.
Future<(int, String)> moRunDaily(MoJobContext c) async {
  final (int, String) daily;
  try {
    daily = await _runIncrement(c);
  } on Object {
    await moRunSites(c);
    _recordLive(c);
    rethrow;
  }
  final sites = await moRunSites(c);
  _recordLive(c);
  return (daily.$1 != MoExit.ok ? daily.$1 : sites.$1, '${daily.$2}；${sites.$2}');
}

void _recordLive(MoJobContext c) {
  final db = c.openLive();
  if (db == null) return;
  try {
    c.recordChanges(db);
  } finally {
    db.dispose();
  }
}

/// Site ids: fetches bangumi-data, takes the differences into the ledger, and brings the live catalog
/// in line with it (also when nothing new came, so a catalog that fell behind catches up). Never
/// throws. While the ledger is on hold the run is recorded as `held`, not ok.
Future<(int, String)> moRunSites(MoJobContext c) async {
  final run = c.aux.runStarted('sites', c.clock());
  (int, String) done(String status, int code, String note) {
    c.aux.runFinished(run, c.clock(), status, note);
    return (code, note);
  }

  try {
    final ledger = MoSiteLedger(c.aux);
    MoSiteUpdate? update;
    String? problem;
    try {
      final bytes = await c.upstream.getBytes(c.bangumiDataUrl ?? moBangumiDataUrl, accept: 'application/json');
      update = moTakeBangumiData(c.home, ledger, bytes, now: c.clock(), limits: c.siteLimits);
    } on MoUpstreamError catch (e) {
      problem = 'bangumi-data 没取到：${e.message}';
    } on FormatException catch (e) {
      problem = '这一版 bangumi-data 不能用：${e.message}';
    }
    var moved = '';
    final db = c.openLive(write: true);
    if (db != null) {
      try {
        final p = moProjectSites(db, ledger);
        if (p.added > 0 || p.removed > 0) moved = '；在用的库加 ${p.added} 条，删 ${p.removed} 条';
      } finally {
        db.dispose();
      }
    }
    if (problem != null) return done('failed', MoExit.upstreamDown, '$problem$moved');
    return switch (update!.outcome) {
      MoSiteOutcome.refused => done('failed', MoExit.importFailed, '$update$moved'),
      MoSiteOutcome.held => done('held', MoExit.ok, '$update$moved'),
      _ => done('ok', MoExit.ok, '$update$moved'),
    };
  } on Object catch (e) {
    return done('failed', MoExit.importFailed, '站点编号出错：$e');
  }
}

Future<(int, String)> _runIncrement(MoJobContext c) => _recorded(c, 'daily', () async {
      final db = c.openLive(write: true);
      if (db == null) return (MoExit.importFailed, '没有在用的库');
      try {
        final date = db.select("SELECT value FROM meta WHERE key = 'dump_date'").first['value'] as String;
        final r = await MoDailyJob(
          catalog: db,
          dumpDate: date,
          aux: c.aux,
          api: c.api,
          covers: c.covers(db),
          normalizer: c.normalizer,
          clock: c.clock,
          log: c.log,
        ).run();
        return (r.aborted ? MoExit.upstreamDown : MoExit.ok, '$r');
      } on MoUpstreamError catch (e) {
        return (MoExit.upstreamDown, '每日增量失败：${e.message}');
      } finally {
        db.dispose();
      }
    });

Future<MoWeeklyResult> moRunWeekly(MoJobContext c, MoWeeklyOptions o) async {
  MoWeeklyResult? result;
  await _recorded(c, 'weekly', () async {
    final r = result = await moWeekly(o, c.upstream, c.aux, clock: c.clock, log: c.log);
    if (r.switchedTo != null) {
      final db = c.openLive();
      if (db != null) {
        try {
          c.recordChanges(db);
        } finally {
          db.dispose();
        }
      }
    }
    return (r.exitCode, r.message);
  });
  return result!;
}
