/// Where the API reads from: one fixed catalog (tests, `--db`), or the live catalog of a server
/// home (`--home`), reopened when the weekly job switches `current.json`.
library;

import 'package:moduo_protocol/normalize.dart';
import 'package:sqlite3/sqlite3.dart';

import '../catalog/catalog.dart';
import '../catalog/schema.dart';
import '../jobs/home.dart';
import '../search/search.dart';
import '../state/auxiliary.dart';
import '../state/changes.dart';

abstract class MoCatalogSource {
  MoCatalog get catalog;
  MoCatalogSearch get search;

  /// Which subjects changed since a version (`POST /v1/changes`); null when this source does not
  /// keep the record (a fixed `--db` catalog has no `auxiliary.db`).
  MoChangeLog? get changes;

  /// `auxiliary.db` of a server home (job records for `GET /v1/health`); null without one.
  MoAuxiliary? get auxiliary;
}

class MoFixedSource implements MoCatalogSource {
  MoFixedSource(this.catalog, this.search, {this.changes});
  @override
  final MoCatalog catalog;
  @override
  final MoCatalogSearch search;
  @override
  final MoChangeLog? changes;
  @override
  MoAuxiliary? get auxiliary => null;
}

class MoHomeSource implements MoCatalogSource {
  MoHomeSource._(this.home, this.normalizer, this.aux, this.allowNsfw, this._clock, this.log) : changes = MoChangeLog(aux.db);

  final MoHome home;
  final MoNormalizer normalizer;
  final MoAuxiliary aux;
  final bool allowNsfw;
  final DateTime Function() _clock;
  final void Function(String line)? log;
  @override
  final MoChangeLog changes;
  @override
  MoAuxiliary get auxiliary => aux;

  late String _name;
  late Database _db;
  late MoCatalog _catalog;
  late MoCatalogSearch _search;
  final _retired = <(DateTime, Database)>[];

  /// How long a replaced catalog stays open for requests that already hold it.
  static const grace = Duration(seconds: 30);

  /// A catalog that could not be used, and when to look at it again: reading its lists takes a while.
  ({String name, DateTime until})? _bad;
  static const retry = Duration(minutes: 5);

  @override
  MoCatalog get catalog => _catalog;
  @override
  MoCatalogSearch get search => _search;
  String get name => _name;

  /// Throws [StateError] when the home has no live catalog yet.
  static MoHomeSource open(MoHome home, MoNormalizer normalizer, {bool allowNsfw = true, DateTime Function()? clock, void Function(String)? log}) {
    final name = home.current ?? (throw StateError('${home.dir.path} 还没有在用的库（先跑一次每周重建，或用 --db）'));
    final s = MoHomeSource._(home, normalizer, MoAuxiliary.open(home.auxiliaryPath), allowNsfw, clock ?? DateTime.now, log);
    s._use(name, s._open(name));
    // 第一次带上变更记录的服务：先给在用的库记一版（之后由各个任务记）。
    if (s.changes.version == 0) {
      final r = s.changes.record(MoCatalog(s._db, allowNsfw: true, clock: s._clock, posterOf: s.aux.posterOf));
      log?.call('$r');
    }
    return s;
  }

  Database _open(String name) {
    final db = sqlite3.open(home.path(name), mode: OpenMode.readOnly);
    db.execute('PRAGMA busy_timeout = 2000');
    final v = db.select("SELECT value FROM meta WHERE key = 'schema_version'");
    if (v.isEmpty || v.first['value'] != '$moCatalogSchemaVersion') {
      db.dispose();
      throw StateError('$name 的结构版本不是 $moCatalogSchemaVersion');
    }
    return db;
  }

  /// Nothing changes when the catalog cannot be read ([MoCatalog.warm] throws).
  void _use(String name, Database db) {
    final catalog = MoCatalog(db, allowNsfw: allowNsfw, clock: _clock, posterOf: aux.posterOf)..warm();
    _name = name;
    _db = db;
    _catalog = catalog;
    _search = MoCatalogSearch(db, normalizer: normalizer);
  }

  /// Picks up a switch of `current.json`. Returns true when a new catalog is now in use. A catalog
  /// that cannot be opened or read is logged and the old one keeps serving; it is tried again after
  /// [retry].
  bool refresh() {
    final now = _clock();
    _retired.removeWhere((r) {
      if (now.difference(r.$1) < grace) return false;
      r.$2.dispose();
      return true;
    });
    final name = home.current;
    if (name == null || name == _name) return false;
    if (_bad case final b? when b.name == name && now.isBefore(b.until)) return false;
    final old = (name: _name, db: _db);
    Database? db;
    try {
      db = _open(name);
      _use(name, db);
    } on Object catch (e) {
      db?.dispose();
      _bad = (name: name, until: now.add(retry));
      log?.call('换库失败，继续用 ${old.name}：$e');
      return false;
    }
    _bad = null;
    _retired.add((now, old.db));
    log?.call('换上 $name（原来 ${old.name}）');
    return true;
  }

  void dispose() {
    for (final r in _retired) {
      r.$2.dispose();
    }
    _retired.clear();
    _db.dispose();
    aux.dispose();
  }
}
