/// Self-check after an import. Any problem keeps the old
/// database in place and makes the command exit non-zero.
library;

import 'package:sqlite3/sqlite3.dart';

class MoCheckOptions {
  const MoCheckOptions({this.minSubjects = 10000, this.samples = const [400602, 537738], this.previousSubjects, this.maxDrop = 0.05, this.extra});

  /// Fewer anime subjects than this means the export or the parser is broken.
  final int minSubjects;

  /// Subjects that must be in the catalog.
  final List<int> samples;

  /// Subject count of the live catalog; the new one may have at most [maxDrop] fewer.
  final int? previousSubjects;
  final double maxDrop;

  /// More checks on the finished database (the weekly job runs the search golden set here).
  final List<String> Function(Database db)? extra;
}

List<String> moCheckCatalog(Database db, MoCheckOptions o) {
  int count(String sql) => db.select(sql).first.columnAt(0) as int;
  final problems = <String>[];
  final subjects = count('SELECT COUNT(*) FROM subjects');
  final episodes = count('SELECT COUNT(*) FROM episodes');
  final aliases = count('SELECT COUNT(*) FROM aliases');
  if (subjects < o.minSubjects) problems.add('条目只有 $subjects 个，少于 ${o.minSubjects}');
  final prev = o.previousSubjects;
  if (prev != null && prev > 0 && subjects < prev * (1 - o.maxDrop)) {
    problems.add('条目从 $prev 个降到 $subjects 个，超过 ${(o.maxDrop * 100).toStringAsFixed(0)}%');
  }
  if (episodes == 0) problems.add('没有章节');
  if (aliases < subjects) problems.add('别名 $aliases 条，比条目还少');
  final named = count("SELECT COUNT(*) FROM subjects WHERE name <> '' OR name_cn <> ''");
  if (subjects > 0 && named < subjects * 0.99) problems.add('有名字的条目只有 $named / $subjects');
  for (final id in o.samples) {
    if (db.select('SELECT 1 FROM subjects WHERE id = ?', [id]).isEmpty) problems.add('样本条目 $id 不在库里');
  }
  // 人物和角色：导出里这几个文件要读进来了，第一个样本条目要有导演、制作公司和带声优的角色。
  final persons = count('SELECT COUNT(*) FROM persons');
  final characters = count('SELECT COUNT(*) FROM characters');
  final staff = count('SELECT COUNT(*) FROM subject_persons');
  if (persons == 0) problems.add('没有人物');
  if (characters == 0) problems.add('没有角色');
  if (staff < subjects) problems.add('条目和人物的关系 $staff 条，比条目还少');
  if (o.samples.isNotEmpty && db.select('SELECT 1 FROM subjects WHERE id = ?', [o.samples.first]).isNotEmpty) {
    final id = o.samples.first;
    for (final kind in ['director', 'studio']) {
      if (count("SELECT COUNT(*) FROM subject_credits WHERE subject_id = $id AND kind = '$kind'") == 0) problems.add('样本条目 $id 没有${kind == 'director' ? '导演' : '制作公司'}');
    }
    if (count('SELECT COUNT(*) FROM character_casts WHERE subject_id = $id') == 0) problems.add('样本条目 $id 的角色没有声优');
  }
  // 全文索引能查：随便拿一条三个字以上的别名查回来。
  final probe = db.select('SELECT norm FROM aliases WHERE length(norm) >= 3 LIMIT 1');
  if (probe.isNotEmpty) {
    final norm = probe.first['norm'] as String;
    final hit = db.select('SELECT COUNT(*) AS n FROM alias_fts WHERE alias_fts MATCH ?', ['"${norm.replaceAll('"', '""')}"']).first['n'] as int;
    if (hit == 0) problems.add('全文索引查不到已有的别名');
  }
  if (problems.isEmpty && o.extra != null) problems.addAll(o.extra!(db));
  return problems;
}
