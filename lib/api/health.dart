/// `GET /v1/health`: is the data still being refreshed? Something outside looks at it once a day and
/// only needs the status code — 200 when everything is fresh, 503 when a part is stale.
///
/// It reads the job records (`runs`) and state in `auxiliary.db`. Only states and times are given,
/// never error texts. A bangumi-data that simply has no new version is not stale: what counts is
/// when we last looked.
library;

import '../state/auxiliary.dart';
import '../state/site_ledger.dart';

class MoHealthLimits {
  const MoHealthLimits({this.job = const Duration(hours: 50), this.catalog = const Duration(days: 10)});

  /// The daily increment / the site ids not refreshed for longer than this: stale (two missed days).
  final Duration job;

  /// The export behind the catalog older than this: stale (one missed Wednesday).
  final Duration catalog;
}

({bool ok, Map<String, Object?> body}) moHealth(MoAuxiliary aux, {required String? dumpDate, required DateTime now, MoHealthLimits limits = const MoHealthLimits()}) {
  final dump = dumpDate == null ? null : DateTime.tryParse('${dumpDate}T00:00:00Z');
  final catalogOk = dump != null && now.difference(dump) <= limits.catalog;
  ({bool ok, Map<String, Object?> body}) job(String name, [Map<String, Object?> more = const {}]) {
    final last = aux.lastOk(name);
    final ok = last != null && now.difference(last) <= limits.job;
    return (ok: ok, body: {'ok': ok, 'last_success': last?.toUtc().toIso8601String(), 'last_run': aux.lastStatus(name), ...more});
  }

  final daily = job('daily');
  final changed = aux.get(MoSiteLedger.sourceChangedKey);
  final sites = job('sites', {'source_changed_at': changed, 'held': (aux.get(MoSiteLedger.holdKey) ?? '').isNotEmpty});
  final ok = catalogOk && daily.ok && sites.ok;
  return (
    ok: ok,
    body: {
      'status': ok ? 'ok' : 'stale',
      'catalog': {'ok': catalogOk, 'data_version': dumpDate},
      'daily': daily.body,
      'sites': sites.body,
    },
  );
}
