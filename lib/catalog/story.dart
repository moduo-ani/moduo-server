/// 番剧页「关联」第二版：判断一部番是不是正篇、找它所属的正篇。规则本身在共用包（[moNotMainStory]），这里只从
/// 库里取它要的东西。一个 [MoStoryJudge] 只用在一次请求里（结果记在内存里，不跨请求）。
library;

import 'package:moduo_match/moduo_match.dart';
import 'package:sqlite3/sqlite3.dart';

class _Facts {
  _Facts(this.story, this.neighbors, this.mainStories, this.fullVersions);

  final MoStoryFacts story;

  /// 自己记的前传、续集。
  final List<int> neighbors;

  /// 自己记的主线故事（按 Bangumi 上的顺序）。
  final List<int> mainStories;

  /// 自己记的全集。
  final List<int> fullVersions;
}

class MoStoryJudge {
  MoStoryJudge(this.db);

  final Database db;
  final _facts = <int, _Facts?>{};
  final _reasons = <int, String?>{};

  _Facts? _of(int id) => _facts.putIfAbsent(id, () {
        final rows = db.select('SELECT platform_name, name, name_cn, eps FROM subjects WHERE id = ?', [id]);
        if (rows.isEmpty) return null;
        final s = rows.first;
        final neighbors = <int>[], mainStories = <int>[], fullVersions = <int>[];
        for (final r in db.select(
            'SELECT related_id, relation_type FROM relations WHERE subject_id = ? AND relation_type IN (2, 3, 5, 12) ORDER BY ord, related_id',
            [id])) {
          final to = r['related_id'] as int;
          switch (r['relation_type'] as int) {
            case 2 || 3:
              neighbors.add(to);
            case 5:
              fullVersions.add(to);
            case 12:
              mainStories.add(to);
          }
        }
        final minutes = moMedianMinutes([
          for (final e in db.select('SELECT duration FROM episodes WHERE subject_id = ? AND type = 0', [id])) e['duration'] as String?,
        ]);
        return _Facts(
          MoStoryFacts(
            platform: (s['platform_name'] as String?) ?? '',
            name: s['name'] as String,
            nameCn: s['name_cn'] as String,
            eps: (s['eps'] as int?) ?? 0,
            minutes: minutes,
            listsFullVersion: fullVersions.isNotEmpty,
            listsMainStory: mainStories.isNotEmpty,
          ),
          neighbors,
          mainStories,
          fullVersions,
        );
      });

  /// 不是正篇的原因；是正篇时 null。库里没有的条目算 `unknown`。
  String? reason(int id) {
    if (_reasons.containsKey(id)) return _reasons[id];
    final f = _of(id);
    String? r;
    if (f == null) {
      r = 'unknown';
    } else {
      var story = f.story;
      if (story.platform == 'WEB' && story.minutes == null) {
        final full = f.neighbors.any((n) {
          final o = _of(n)?.story;
          return o != null && o.platform == 'WEB' && o.minutes != null && o.minutes! >= moShortMinutes;
        });
        story = MoStoryFacts(
          platform: story.platform,
          name: story.name,
          nameCn: story.nameCn,
          eps: story.eps,
          minutes: story.minutes,
          listsFullVersion: story.listsFullVersion,
          listsMainStory: story.listsMainStory,
          fullLengthWebNeighbor: full,
        );
      }
      r = moNotMainStory(story);
    }
    _reasons[id] = r;
    return r;
  }

  bool isMain(int id) => reason(id) == null;

  /// 这部自己的资料（单集时长、是不是总集篇…）；库里没有时 null。
  MoStoryFacts? facts(int id) => _of(id)?.story;

  bool isMovie(int id) => _of(id)?.story.platform == '剧场版';

  /// 不是正篇的 [id] 所属的正篇，只用 Bangumi 上这一部自己记着的关系：先看它记的主线故事、全集里第一部是正篇的
  /// （番外篇、衍生、总集篇的反方向，Bangumi 成对记）；都没有时沿它记的前传续集（[walk]，由近到远，先是直接记着的）
  /// 找最近的一部正篇。不看名字、年份。找不到时 null，不乱挂。
  int? parentOf(int id, List<int> Function(int start) walk) {
    final f = _of(id);
    if (f == null) return null;
    for (final c in [...f.mainStories, ...f.fullVersions]) {
      if (isMain(c)) return c;
    }
    for (final w in walk(id).skip(1)) {
      if (isMain(w)) return w;
    }
    return null;
  }
}
