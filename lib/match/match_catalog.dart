/// 认番要的四样数据（`MoMatchCatalog`），直接读本地库，不走 HTTP。返回的条目和客户端走 `/v1/search`、
/// `/v1/subjects/<id>`、`/v1/subjects/<id>/episodes?type=all` 拿到的一样（同样换成 `/v0` 的样子），所以服务端
/// 认番的结果和客户端在本机认的一样。
library;

import 'package:moduo_match/moduo_match.dart';

import '../catalog/catalog.dart';
import '../search/search.dart';

class MoServerMatchCatalog implements MoMatchCatalog {
  MoServerMatchCatalog(this.catalog, this.index, {required this.nsfw, this.searchLimit = 10, this.pause});

  final MoCatalog catalog;
  final MoCatalogSearch index;

  /// 搜索里含不含成人向条目（请求的 `nsfw` 加部署开关）。
  final bool nsfw;

  /// 客户端识别时每次搜索取 10 条（`MoBgmSearchCall.limit`）。
  final int searchLimit;

  /// 每次搜索（认番里最费时间的一步）之前等它一下，让别的请求先过。
  final Future<void> Function()? pause;

  @override
  Future<List<MoBgmSubject>> search(String keyword, {int? yearFrom, int? yearTo}) async {
    // 和 `/v1/search` 一样：原样交给搜索（归一化在搜索里做）。
    if (keyword.trim().isEmpty) return const [];
    await pause?.call();
    final r = index.query(keyword, limit: searchLimit, offset: 0, includeNsfw: catalog.allowNsfw && nsfw, yearFrom: yearFrom, yearTo: yearTo);
    final ids = [for (final h in r.hits) h.id];
    final full = {for (final i in catalog.batch(ids, nsfw: nsfw)) i['id']: i};
    return [
      for (final h in r.hits)
        if (full[h.id] != null) MoBgmSubject.fromJson(moModuoSubject({...full[h.id]!, 'aliases': _aliases(h.id)}, null)),
    ];
  }

  List<String> _aliases(int id) {
    final rows = catalog.db.select('SELECT name, name_cn FROM subjects WHERE id = ?', [id]);
    return rows.isEmpty ? const [] : catalog.aliasesOf(id, rows.first);
  }

  @override
  Future<MoBgmSubject?> subject(int id) async {
    final s = catalog.subject(id, withSeries: false);
    return s == null ? null : MoBgmSubject.fromJson(moModuoSubject(s.body, null));
  }

  @override
  Future<List<MoBgmEpisode>> episodes(int subjectId) async {
    final e = catalog.episodes(subjectId, type: null);
    return e == null ? const [] : [for (final i in e.items) MoBgmEpisode.fromJson(i)];
  }

  @override
  Future<List<MoBgmRelation>> relations(int subjectId) async {
    final s = catalog.subject(subjectId, withSeries: false);
    return s == null ? const [] : [for (final r in moModuoRelations(s.body)) MoBgmRelation.fromJson(r)];
  }
}
