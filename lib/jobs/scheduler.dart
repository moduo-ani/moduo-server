/// When the jobs run (Beijing time, UTC+8, no daylight saving):
///
/// - daily increment at 05:30, followed by cover work for at most [MoDaemonConfig.coversBudget];
/// - weekly rebuild on Wednesday at 12:00 (the export appears around 05:00 that day), followed by
///   the daily increment and covers. A weekly run that fails, or finds no new export yet, is tried
///   again after [MoDaemonConfig.weeklyRetry].
///
/// Times come from an injected clock and waits from an injected sleep, so tests can run a week in
/// milliseconds.
library;

/// Next [hour]:[minute] at UTC+[offsetHours] strictly after [now].
DateTime moNextDaily(DateTime now, {int hour = 5, int minute = 30, int offsetHours = 8}) {
  final local = now.toUtc().add(Duration(hours: offsetHours));
  var t = DateTime.utc(local.year, local.month, local.day, hour, minute);
  if (!t.isAfter(local)) t = t.add(const Duration(days: 1));
  return t.subtract(Duration(hours: offsetHours));
}

/// Next [weekday] [hour]:[minute] at UTC+[offsetHours] strictly after [now].
DateTime moNextWeekly(DateTime now, {int weekday = DateTime.wednesday, int hour = 12, int minute = 0, int offsetHours = 8}) {
  final local = now.toUtc().add(Duration(hours: offsetHours));
  var t = DateTime.utc(local.year, local.month, local.day, hour, minute);
  t = t.add(Duration(days: (weekday - t.weekday) % 7));
  if (!t.isAfter(local)) t = t.add(const Duration(days: 7));
  return t.subtract(Duration(hours: offsetHours));
}

class MoDaemonConfig {
  const MoDaemonConfig({
    this.coversBudget = const Duration(hours: 6),
    this.weeklyRetry = const Duration(hours: 6),
    this.tick = const Duration(minutes: 1),
  });
  final Duration coversBudget;
  final Duration weeklyRetry;

  /// Longest single sleep, so a stop request is noticed soon.
  final Duration tick;
}

/// What a job reports back to the loop.
enum MoJobStatus { ok, skipped, failed }

class MoDaemon {
  MoDaemon({
    required this.daily,
    required this.weekly,
    required this.covers,
    required DateTime Function() clock,
    required Future<void> Function(Duration) sleep,
    this.config = const MoDaemonConfig(),
    this.log,
  })  : _clock = clock,
        _sleep = sleep;

  final Future<MoJobStatus> Function() daily;
  final Future<MoJobStatus> Function() weekly;

  /// Runs cover work for at most the given time.
  final Future<MoJobStatus> Function(Duration budget) covers;
  final MoDaemonConfig config;
  final void Function(String line)? log;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleep;

  /// Runs until [stop] returns true. [weeklyNow] / [dailyNow]: catch up at start (no live catalog
  /// yet, or the last daily is more than a day old).
  Future<void> run({required bool Function() stop, bool weeklyNow = false, bool dailyNow = false}) async {
    var nextWeekly = weeklyNow ? _clock() : moNextWeekly(_clock());
    var nextDaily = dailyNow ? _clock() : moNextDaily(_clock());
    while (!stop()) {
      final now = _clock();
      final due = nextWeekly.isBefore(nextDaily) ? nextWeekly : nextDaily;
      if (due.isAfter(now)) {
        final wait = due.difference(now);
        await _sleep(wait > config.tick ? config.tick : wait);
        continue;
      }
      if (!nextWeekly.isAfter(now)) {
        final s = await _guard('每周重建', weekly);
        nextWeekly = s == MoJobStatus.ok ? moNextWeekly(_clock()) : _earlier(_clock().add(config.weeklyRetry), moNextWeekly(_clock()));
        if (s != MoJobStatus.ok) log?.call('每周重建${s == MoJobStatus.skipped ? '没有新导出' : '失败'}，${nextWeekly.toUtc().toIso8601String()} 再试');
        if (s == MoJobStatus.ok) nextDaily = _clock(); // a new catalog wants today's increment right away
        continue;
      }
      await _guard('每日增量', daily);
      await _guard('封面', () => covers(config.coversBudget));
      nextDaily = moNextDaily(_clock());
    }
  }

  static DateTime _earlier(DateTime a, DateTime b) => a.isBefore(b) ? a : b;

  Future<MoJobStatus> _guard(String name, Future<MoJobStatus> Function() job) async {
    log?.call('$name 开始');
    try {
      final s = await job();
      log?.call('$name ${s.name}');
      return s;
    } on Object catch (e) {
      log?.call('$name 出错：$e');
      return MoJobStatus.failed;
    }
  }
}
