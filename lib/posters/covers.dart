/// Cover backfill: the export has no image field, so for every anime
/// subject we call `GET /v0/subjects/{id}` once, take `images`, and fetch the poster. State lives in
/// `auxiliary.db`, so a run can stop at any point and the next one carries on.
///
/// What is due, in this order:
/// 1. subjects never looked at — airing / recent ones first, then by collections;
/// 2. failed ones, after a back-off that doubles per attempt (1 h … 7 days);
/// 3. recent subjects (first aired in the last 180 days, or not yet) every 7 days, others every
///    30 days — a changed cover key means a new cover, which is fetched and gets a new address.
library;

import 'package:sqlite3/sqlite3.dart';

import '../state/auxiliary.dart';
import '../upstream/bangumi_api.dart';
import '../upstream/upstream.dart';
import 'posters.dart';

class MoCoverPolicy {
  const MoCoverPolicy({
    this.recent = const Duration(days: 180),
    this.recheckRecent = const Duration(days: 7),
    this.recheckOld = const Duration(days: 30),
    this.retryBase = const Duration(hours: 1),
    this.retryMax = const Duration(days: 7),
    this.maxConsecutiveFailures = 10,
  });
  final Duration recent;
  final Duration recheckRecent;
  final Duration recheckOld;
  final Duration retryBase;
  final Duration retryMax;

  /// This many upstream failures in a row means the upstream is down: the run stops.
  final int maxConsecutiveFailures;
}

class MoCoverReport {
  int looked = 0;
  int fetched = 0;
  int unchanged = 0;
  int none = 0;
  int errors = 0;
  int bytes = 0;
  bool aborted = false;
  String? stopReason;
  @override
  String toString() => '看了 $looked 部：新取 $fetched，没变 $unchanged，没有封面 $none，出错 $errors；'
      '下载 ${(bytes / 1024 / 1024).toStringAsFixed(1)} MB${aborted ? '；中止：$stopReason' : stopReason == null ? '' : '；停下：$stopReason'}';
}

enum MoCoverOutcome { fetched, unchanged, none, error }

class MoCoverJob {
  MoCoverJob({
    required this.catalog,
    required this.aux,
    required this.api,
    required this.store,
    this.policy = const MoCoverPolicy(),
    DateTime Function()? clock,
    this.log,
  }) : _clock = clock ?? DateTime.now;

  final Database catalog;
  final MoAuxiliary aux;
  final MoBangumiApi api;
  final MoPosterStore store;
  final MoCoverPolicy policy;
  final DateTime Function() _clock;
  final void Function(String line)? log;
  int _bytes = 0;

  /// Subject ids due now, in order.
  List<int> due() {
    final now = _clock().toUtc();
    final recentFrom = now.subtract(policy.recent).toIso8601String().substring(0, 10);
    final covers = aux.allCovers();
    final fresh = <(bool, int, int)>[]; // (recent, collects, id)
    final failed = <(DateTime, int)>[];
    final stale = <(DateTime, int)>[];
    for (final r in catalog.select('SELECT id, date, collects FROM subjects')) {
      final id = r['id'] as int;
      final date = r['date'] as String?;
      final recent = date == null || date.compareTo(recentFrom) >= 0;
      final c = covers[id];
      if (c == null) {
        fresh.add((recent, r['collects'] as int, id));
      } else if (c.state == 'error') {
        final wait = policy.retryBase * (1 << (c.attempts - 1).clamp(0, 16));
        if (!c.checkedAt.add(wait > policy.retryMax ? policy.retryMax : wait).isAfter(now)) failed.add((c.checkedAt, id));
      } else if (!c.checkedAt.add(recent ? policy.recheckRecent : policy.recheckOld).isAfter(now)) {
        stale.add((c.checkedAt, id));
      }
    }
    fresh.sort((a, b) => a.$1 != b.$1 ? (a.$1 ? -1 : 1) : (a.$2 != b.$2 ? b.$2 - a.$2 : a.$3 - b.$3));
    failed.sort((a, b) => a.$1.compareTo(b.$1));
    stale.sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final f in fresh) f.$3, for (final f in failed) f.$2, for (final s in stale) s.$2];
  }

  /// Looks at due subjects until done, [maxItems], [maxDuration], or [stop] returns true.
  Future<MoCoverReport> run({int? maxItems, Duration? maxDuration, bool Function()? stop}) async {
    final report = MoCoverReport();
    final started = _clock();
    var failures = 0;
    _bytes = 0;
    final ids = due();
    log?.call('封面：到期 ${ids.length} 部');
    for (final id in ids) {
      if (stop?.call() ?? false) {
        report.stopReason = '收到停止信号';
        break;
      }
      if (maxItems != null && report.looked >= maxItems) {
        report.stopReason = '到了本次上限 $maxItems 部';
        break;
      }
      if (maxDuration != null && _clock().difference(started) >= maxDuration) {
        report.stopReason = '到了本次时长上限';
        break;
      }
      report.looked++;
      MoCoverOutcome outcome;
      try {
        final s = await api.subject(id);
        if (s == null) {
          _none(id, '上游没有这个条目（或匿名看不到）');
          outcome = MoCoverOutcome.none;
        } else {
          outcome = await apply(id, s['images']);
        }
        failures = 0;
      } on MoUpstreamError catch (e) {
        aux.coverError(id, _clock(), e.message);
        outcome = MoCoverOutcome.error;
        if (++failures >= policy.maxConsecutiveFailures) {
          report.errors++;
          report
            ..aborted = true
            ..stopReason = '上游连续失败 $failures 次（${e.message}）';
          break;
        }
      }
      switch (outcome) {
        case MoCoverOutcome.fetched:
          report.fetched++;
        case MoCoverOutcome.unchanged:
          report.unchanged++;
        case MoCoverOutcome.none:
          report.none++;
        case MoCoverOutcome.error:
          report.errors++;
      }
      if (report.looked % 500 == 0) log?.call('  封面 ${report.looked} / ${ids.length}：$report');
    }
    report.bytes = _bytes;
    return report;
  }

  /// Applies a subject's `images` (from any API response): fetches the poster when the cover is
  /// new or changed. Upstream failures while fetching the image are recorded, not thrown, unless
  /// they are about the upstream itself (5xx / 429 after retries), which [run] counts.
  Future<MoCoverOutcome> apply(int id, Object? images) async {
    final src = moPosterSource(images);
    if (src == null) {
      _none(id, '上游没有封面');
      return MoCoverOutcome.none;
    }
    final old = aux.cover(id);
    if (old != null && old.state == 'ok' && old.coverKey == src.key && store.has(id, old.hash)) {
      aux.coverChecked(id, _clock());
      return MoCoverOutcome.unchanged;
    }
    try {
      final bytes = await api.image(src.url);
      _bytes += bytes.length;
      final hash = store.put(id, bytes);
      aux.coverOk(id, src.key, hash, _clock());
      if (old != null && old.hash.isNotEmpty && old.hash != hash) store.remove(id, old.hash);
      return MoCoverOutcome.fetched;
    } on MoPosterError catch (e) {
      aux.coverError(id, _clock(), e.message);
      log?.call('  封面 $id：${e.message}');
      return MoCoverOutcome.error;
    } on MoUpstreamNotFound {
      aux.coverError(id, _clock(), '图片地址 404');
      return MoCoverOutcome.error;
    }
  }

  void _none(int id, String why) {
    final old = aux.cover(id);
    aux.coverNone(id, _clock(), why);
    if (old != null && old.hash.isNotEmpty) store.remove(id, old.hash);
  }
}
