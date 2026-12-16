/// Parser for the Bangumi wiki infobox text that every subject carries:
///
/// ```
/// {{Infobox animanga/TVAnime
/// |中文名= 葬送的芙莉莲
/// |别名={
/// [葬送のフリーレン]
/// [英文名|Frieren: Beyond Journey's End]
/// }
/// |话数= 28
/// |放送开始= 2023年9月29日
/// |放送星期= 星期五
/// }}
/// ```
///
/// Fields can repeat and can hold a list (`{ [a] [key|b] }`); list items with a key keep only the value.
library;

class MoInfobox {
  MoInfobox(this.fields);

  /// Field name → values in order (a plain field has one value, a list field has one per item).
  final Map<String, List<String>> fields;

  List<String> all(String key) => fields[key] ?? const [];
  String? first(String key) {
    for (final v in all(key)) {
      if (v.trim().isNotEmpty) return v.trim();
    }
    return null;
  }

  static MoInfobox parse(String? text) {
    final fields = <String, List<String>>{};
    if (text == null || text.isEmpty) return MoInfobox(fields);
    final lines = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
    String? listKey;
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (listKey != null) {
        if (line == '}' || line.startsWith('}')) {
          listKey = null;
          continue;
        }
        if (line.startsWith('[') && line.endsWith(']')) {
          final inner = line.substring(1, line.length - 1);
          final bar = inner.indexOf('|');
          final value = (bar >= 0 ? inner.substring(bar + 1) : inner).trim();
          if (value.isNotEmpty) (fields[listKey] ??= []).add(value);
        }
        continue;
      }
      if (!line.startsWith('|')) continue;
      final eq = line.indexOf('=');
      if (eq < 0) continue;
      final key = line.substring(1, eq).trim();
      final value = line.substring(eq + 1).trim();
      if (key.isEmpty) continue;
      if (value == '{') {
        listKey = key;
        continue;
      }
      if (value.startsWith('{') && value.endsWith('}') && value.length > 1) {
        // a list written on one line: {[a][b]}
        for (final m in RegExp(r'\[([^\]]*)\]').allMatches(value)) {
          final inner = m[1]!;
          final bar = inner.indexOf('|');
          final v = (bar >= 0 ? inner.substring(bar + 1) : inner).trim();
          if (v.isNotEmpty) (fields[key] ??= []).add(v);
        }
        continue;
      }
      (fields[key] ??= []).add(value);
    }
    return MoInfobox(fields);
  }
}

/// `2023年9月29日`、`2023-09-29`、`2023/9/29`、`2023年9月`、`2023年` → `2023-09-29` / `2023-09` / `2023`. Null when unreadable.
String? moParseInfoboxDate(String? s) {
  if (s == null) return null;
  final t = s.trim();
  final m = RegExp(r'^(\d{4})\s*(?:[年\-/.]\s*(\d{1,2})\s*(?:[月\-/.]\s*(\d{1,2}))?)?').firstMatch(t);
  if (m == null) return null;
  final y = int.parse(m[1]!);
  if (y < 1900 || y > 2100) return null;
  final mo = m[2] == null ? null : int.parse(m[2]!);
  final d = m[3] == null ? null : int.parse(m[3]!);
  String two(int v) => v.toString().padLeft(2, '0');
  if (mo == null || mo < 1 || mo > 12) return '$y';
  if (d == null || d < 1 || d > 31) return '$y-${two(mo)}';
  return '$y-${two(mo)}-${two(d)}';
}

/// `星期五`、`周五`、`金曜日`、`Friday` → 5（周一 1 … 周日 7）. Null when unreadable.
int? moParseWeekday(String? s) {
  if (s == null) return null;
  final t = s.trim().toLowerCase();
  const cn = {'一': 1, '二': 2, '三': 3, '四': 4, '五': 5, '六': 6, '日': 7, '天': 7};
  final m = RegExp(r'(?:星期|周|礼拜)\s*([一二三四五六日天])').firstMatch(t);
  if (m != null) return cn[m[1]];
  const jp = {'月': 1, '火': 2, '水': 3, '木': 4, '金': 5, '土': 6, '日': 7};
  final j = RegExp(r'([月火水木金土日])曜').firstMatch(t);
  if (j != null) return jp[j[1]];
  const en = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];
  for (var i = 0; i < en.length; i++) {
    if (t.startsWith(en[i])) return i + 1;
  }
  return null;
}

/// `25`、`25话`、`全25话`、`未知` → 25 / null.
int? moParseEpisodeCount(String? s) {
  if (s == null) return null;
  final m = RegExp(r'(\d{1,4})').firstMatch(s);
  if (m == null) return null;
  final n = int.parse(m[1]!);
  return n > 0 && n < 10000 ? n : null;
}
