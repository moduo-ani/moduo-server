/// 认番改正表 `data/match-overrides.tsv`：容易认错、要钉死的，不是番剧的，
/// 本来就该停下等人确认的。服务端启动时读，文件变了自动重读，不用重建库。
///
/// 一行一条，用 tab 隔开：
///
/// ```
/// 作品名	季	年份	类型	结论	说明
/// ```
///
/// - 作品名按 [MoNormalizer] 归一化后比（和搜索同一个归一化），请求里任何一个候选名对上就算；
/// - 季、年份、类型（`tv` / `movie`）可以空着，空着不限；
/// - 结论：条目 id（直接认成它）、`not_anime`（不是番剧：回待确认，由用户点）、`pending`（回待确认）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:moduo_match/moduo_match.dart';
import 'package:moduo_protocol/normalize.dart';

class MoMatchOverride {
  const MoMatchOverride({required this.title, required this.norm, this.season, this.year, this.kind, this.subjectId, this.verdict, this.note = '', required this.line});
  final String title;
  final String norm;
  final int? season;
  final int? year;
  final String? kind;

  /// 认成这个条目；为 null 时看 [verdict]。
  final int? subjectId;

  /// `not_anime` 或 `pending`。
  final String? verdict;
  final String note;
  final int line;

  bool matches(MoMatchQuery q, Set<String> norms) =>
      norms.contains(norm) &&
      (season == null || q.season == season) &&
      (year == null || q.year == year) &&
      (kind == null || (kind == 'movie') == q.movieLike);
}

/// 读好的一份表。
class MoMatchOverrides {
  const MoMatchOverrides(this.rows, {this.revision = 'none', this.problems = const []});
  static const empty = MoMatchOverrides([]);

  final List<MoMatchOverride> rows;

  /// 文件内容哈希的前 8 位（`matcher_version` 的后半截）；没有文件时 `none`。
  final String revision;

  /// 读的时候发现的问题（这些行不用，别的照常）。
  final List<String> problems;

  /// 读表。[exists] 给了时检查条目 id 在不在库里。
  static MoMatchOverrides parse(String text, MoNormalizer normalizer, {bool Function(int id)? exists}) {
    final rows = <MoMatchOverride>[];
    final problems = <String>[];
    final seen = <String, int>{};
    final lines = const LineSplitter().convert(text);
    for (var i = 0; i < lines.length; i++) {
      final raw = lines[i];
      final n = i + 1;
      if (raw.trim().isEmpty || raw.trimLeft().startsWith('#')) continue;
      final cols = raw.split('\t');
      if (cols.length < 5) {
        problems.add('第 $n 行：要有 5 列以上（作品名、季、年份、类型、结论）');
        continue;
      }
      final title = cols[0].trim();
      final norm = normalizer.normalize(title).text;
      if (norm.isEmpty) {
        problems.add('第 $n 行：作品名是空的');
        continue;
      }
      int? num(String s, int min, int max, String what) {
        final t = s.trim();
        if (t.isEmpty) return null;
        final v = int.tryParse(t);
        if (v == null || v < min || v > max) throw FormatException('$what 要是 $min–$max 的整数');
        return v;
      }

      try {
        final season = num(cols[1], 1, 99, '季');
        final year = num(cols[2], 1900, 2100, '年份');
        final kind = cols[3].trim().isEmpty ? null : cols[3].trim();
        if (kind != null && kind != 'tv' && kind != 'movie') throw const FormatException('类型是 tv、movie 或空着');
        final result = cols[4].trim();
        final id = int.tryParse(result);
        if (id == null && result != 'not_anime' && result != 'pending') throw const FormatException('结论是条目 id、not_anime 或 pending');
        if (id != null && exists != null && !exists(id)) throw FormatException('条目 $id 不在库里');
        final key = '$norm|${season ?? ''}|${year ?? ''}|${kind ?? ''}';
        if (seen.containsKey(key)) throw FormatException('和第 ${seen[key]} 行的条件一样');
        seen[key] = n;
        rows.add(MoMatchOverride(
          title: title,
          norm: norm,
          season: season,
          year: year,
          kind: kind,
          subjectId: id,
          verdict: id == null ? result : null,
          note: cols.length > 5 ? cols[5].trim() : '',
          line: n,
        ));
      } on FormatException catch (e) {
        problems.add('第 $n 行：${e.message}');
      }
    }
    return MoMatchOverrides(rows, revision: '${sha256.convert(utf8.encode(text))}'.substring(0, 8), problems: problems);
  }

  /// 第一条对上的（条件写得越细的越靠前：季、年份、类型都写了的先比）。
  MoMatchOverride? find(MoMatchQuery q, MoNormalizer normalizer) {
    if (rows.isEmpty) return null;
    final norms = {for (final t in q.titles) normalizer.normalize(t).text}..remove('');
    int detail(MoMatchOverride o) => (o.season == null ? 0 : 1) + (o.year == null ? 0 : 1) + (o.kind == null ? 0 : 1);
    final hits = [for (final o in rows) if (o.matches(q, norms)) o]..sort((a, b) => detail(b).compareTo(detail(a)));
    return hits.isEmpty ? null : hits.first;
  }
}

/// 文件里的表：每次用之前看一下修改时间（最多每 [check] 一次），变了就重读。文件不在时是空表。
class MoMatchOverridesFile {
  MoMatchOverridesFile(this.file, this.normalizer, {this.check = const Duration(minutes: 1), this.exists, this.log, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final File file;
  final MoNormalizer normalizer;
  final Duration check;
  final bool Function(int id)? exists;
  final void Function(String line)? log;
  final DateTime Function() _clock;

  MoMatchOverrides _current = MoMatchOverrides.empty;
  DateTime? _modified;
  DateTime? _checkedAt;
  bool _loaded = false;

  MoMatchOverrides get current {
    final now = _clock();
    if (_loaded && _checkedAt != null && now.difference(_checkedAt!) < check) return _current;
    _checkedAt = now;
    try {
      if (!file.existsSync()) {
        if (_modified != null || !_loaded) log?.call('认番改正表 ${file.path} 不在，按空表处理');
        _current = MoMatchOverrides.empty;
        _modified = null;
        _loaded = true;
        return _current;
      }
      final m = file.lastModifiedSync();
      if (_loaded && m == _modified) return _current;
      _current = MoMatchOverrides.parse(file.readAsStringSync(), normalizer, exists: exists);
      _modified = m;
      _loaded = true;
      log?.call('认番改正表：${_current.rows.length} 条，修订 ${_current.revision}');
      for (final p in _current.problems) {
        log?.call('认番改正表 $p（这一行不用）');
      }
    } catch (e) {
      log?.call('认番改正表读不了：$e（沿用上一次的）');
      _loaded = true;
    }
    return _current;
  }
}
