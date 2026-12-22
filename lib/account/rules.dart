/// 昵称、密码、平台、同步记录的检查。
library;

/// 全角的 ASCII 和全角空格转成半角。
String moHalfWidth(String s) => String.fromCharCodes(s.runes.map((r) => r == 0x3000
    ? 0x20
    : r >= 0xFF01 && r <= 0xFF5E
        ? r - 0xFEE0
        : r));

/// 冒充官方的字样（转半角、小写，去掉空格、`_`、`-` 以后比）。
const moReservedNicknameWords = [
  '摩多', 'moduo', '官方', 'official', '管理员', '管理員', 'admin', '客服', '系统', '系統', 'system', 'staff',
];

/// 兼容汉字那一段（U+F900–U+FAFF）里只有这 12 个是单独的字；别的都有一个长得一样的常用字，能拿来冒充官方，不收。
const _ideographs = {
  0xFA0E, 0xFA0F, 0xFA11, 0xFA13, 0xFA14, 0xFA1F, 0xFA21, 0xFA23, 0xFA24, 0xFA27, 0xFA28, 0xFA29, //
};

/// 合格时回存进库的写法（转半角、去首尾空白），不合格回 null。
/// 1～16 个字；只能有中文、字母、数字、空格、`_`、`-`。
String? moCheckNickname(Object? raw) {
  if (raw is! String) return null;
  final s = moHalfWidth(raw).trim();
  final n = s.runes.length;
  if (n < 1 || n > 16) return null;
  for (final r in s.runes) {
    final ok = (r >= 0x30 && r <= 0x39) ||
        (r >= 0x41 && r <= 0x5A) ||
        (r >= 0x61 && r <= 0x7A) ||
        r == 0x20 ||
        r == 0x5F ||
        r == 0x2D ||
        (r >= 0x4E00 && r <= 0x9FFF) ||
        (r >= 0x3400 && r <= 0x4DBF) ||
        _ideographs.contains(r);
    if (!ok) return null;
  }
  if (s.contains('  ')) return null;
  final flat = s.toLowerCase().replaceAll(RegExp(r'[ _\-]'), '');
  for (final w in moReservedNicknameWords) {
    if (flat.contains(w)) return null;
  }
  return s;
}

/// 8～128 个字，不要求大小写和符号。
bool moPasswordOk(Object? raw) => raw is String && raw.runes.length >= 8 && raw.runes.length <= 128;

const moPlatforms = {'windows', 'android', 'macos', 'linux', 'ios'};

/// 不认识的、没给的都记成 other：这里不收电脑名和系统版本。
String moPlatformOf(Object? raw) => raw is String && moPlatforms.contains(raw) ? raw : 'other';

/// 同步记录：只有四种。番、集只用 Bangumi 编号。
///
/// - `status`：追番状态 1～5（想看、看过、在看、搁置、抛弃），null 是没有；
/// - `rating`：评分 1～10，null 是没评；
/// - `ep:<集编号>`：这一集 0 没看、2 看过、3 抛弃；
/// - `progress`：最近看的那一集和秒数 `{episode_id, position_sec, duration_sec?}`，null 是清掉。
///
/// 合格回规范化后的值（可能是 null），不合格抛 [FormatException]。
Object? moCheckRecordValue(String field, Object? v) {
  if (v == null) return null;
  bool intIn(Object? x, int lo, int hi) => x is int && x >= lo && x <= hi;
  switch (field) {
    case 'status':
      if (intIn(v, 1, 5)) return v;
    case 'rating':
      if (intIn(v, 1, 10)) return v;
    case 'progress':
      if (v is Map) {
        final e = v['episode_id'], pos = v['position_sec'], dur = v['duration_sec'];
        if (v.keys.every((k) => k == 'episode_id' || k == 'position_sec' || k == 'duration_sec') &&
            intIn(e, 1, moMaxBangumiId) &&
            intIn(pos, 0, 86400) &&
            (dur == null || intIn(dur, 1, 86400))) {
          return {'episode_id': e, 'position_sec': pos, if (dur != null) 'duration_sec': dur};
        }
      }
    default:
      if (moEpisodeField(field) != null && (v == 0 || v == 2 || v == 3)) return v;
  }
  throw const FormatException('值不对');
}

/// Bangumi 编号的上限，挡住明显乱填的。
const moMaxBangumiId = 100000000;

/// `ep:<集编号>` 里的编号；别的写法回 null。
int? moEpisodeField(String field) {
  final m = RegExp(r'^ep:([1-9][0-9]{0,8})$').firstMatch(field);
  if (m == null) return null;
  final n = int.parse(m[1]!);
  return n <= moMaxBangumiId ? n : null;
}

bool moFieldOk(String field) => field == 'status' || field == 'rating' || field == 'progress' || moEpisodeField(field) != null;
