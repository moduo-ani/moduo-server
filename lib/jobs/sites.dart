/// One version of bangumi-data on its way into the server home: the site ids go into the ledger, the
/// file itself is kept as the last good copy for the weekly import.
library;

import 'dart:io';

import '../state/site_ledger.dart';
import 'home.dart';

/// Takes [bytes] (a bangumi-data file) into [ledger]. The first time, the copy already in the home
/// becomes the baseline, so that this version shows up as a batch of its own. A refused version goes
/// to `bangumi-data.refused.json` and the last good copy stays. Throws [FormatException] when the
/// file is not usable.
MoSiteUpdate moTakeBangumiData(MoHome home, MoSiteLedger ledger, List<int> bytes,
    {required DateTime now, MoSiteLimits limits = const MoSiteLimits(), bool force = false}) {
  moReadSiteLinks(bytes, minItems: limits.minItems);
  final good = home.bangumiData;
  if (ledger.isEmpty && good.existsSync()) {
    try {
      ledger.update(good.readAsBytesSync(), now: good.lastModifiedSync(), limits: limits);
    } on FormatException {
      // The old copy is unusable: this version is the baseline.
    }
  }
  final r = ledger.update(bytes, now: now, limits: limits, force: force);
  final target = r.outcome == MoSiteOutcome.refused ? home.refusedBangumiData : good;
  final tmp = File('${target.path}.tmp')..writeAsBytesSync(bytes, flush: true);
  tmp.renameSync(target.path);
  return r;
}
