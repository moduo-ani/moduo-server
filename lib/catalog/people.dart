/// People and credits in the catalog: persons (individuals, companies, groups), characters, how they
/// relate to anime subjects, and the subject fields derived from them or from the export
/// (director, animation studio, source type, season).
///
/// The labels are Bangumi's own wording: staff positions are the names Bangumi's anime infobox uses
/// for the same jobs (`导演`, `动画制作` …), character relations and roles as on the site.
library;

import 'infobox.dart';

/// Staff positions on anime subjects (`subject_persons.position`) → Bangumi's name for the job.
/// Positions not listed here (a few rows carry numbers of other subject types) show as `其他`.
const moStaffPositions = {
  1: '原作',
  2: '导演',
  3: '脚本',
  4: '分镜',
  5: '演出',
  6: '音乐',
  7: '人物原案',
  8: '人物设定',
  9: '构图',
  10: '系列构成',
  11: '美术监督',
  13: '色彩设计',
  14: '总作画监督',
  15: '作画监督',
  16: '机械设定',
  17: '摄影监督',
  18: '监修',
  19: '道具设计',
  20: '原画',
  21: '第二原画',
  22: '动画检查',
  23: '助理制片人',
  24: '制作助理',
  25: '背景美术',
  26: '色彩指定',
  27: '数码绘图',
  28: '剪辑',
  29: '原案',
  30: '主题歌编曲',
  31: '主题歌作曲',
  32: '主题歌作词',
  33: '主题歌演出',
  34: '插入歌演出',
  35: '企画',
  36: '企划制作人',
  37: '制作管理',
  38: '宣传',
  39: '录音',
  40: '录音助理',
  41: '系列监督',
  42: '製作',
  43: '设定',
  44: '音响监督',
  45: '音响',
  46: '音效',
  47: '特效',
  48: '配音监督',
  49: '联合导演',
  50: '背景设定',
  51: '补间动画',
  52: '执行制片人',
  53: '助理制片人',
  54: '制片人',
  55: '音乐助理',
  56: '制作进行',
  57: '演员监督',
  58: '总制片人',
  59: '联合制片人',
  60: '台词编辑',
  61: '后期制片协调',
  62: '制作助理',
  63: '制作',
  64: '制作协调',
  65: '音乐制作',
  66: '特别鸣谢',
  67: '动画制作',
  69: 'CG 导演',
  70: '机械作画监督',
  71: '美术设计',
  72: '副导演',
  73: 'OP・ED 分镜',
  74: '总导演',
  75: '3DCG',
  76: '制作协力',
  77: '动作作画监督',
  80: '监制',
  81: '协力',
  82: '摄影',
  83: '制作进行协力',
  84: '设定制作',
  85: '音乐制作人',
  86: '3DCG 导演',
  87: '动画制片人',
  88: '特效作画监督',
  89: '主演出',
  90: '作画监督助理',
  91: '演出助理',
  92: '主动画师',
  93: '上色',
  94: '上色检查',
  95: '色彩检查',
  96: '美术板',
  97: '美术',
  98: '印象板',
  99: '2D 设计',
  100: '3D 设计',
  101: '技术导演',
  102: '特技导演',
  103: '色彩脚本',
  104: '分镜协力',
  105: '分镜抄写',
  106: '副人物设定',
  107: '客座人物设定',
  108: '构图监修',
  109: '构图作画监督',
  110: '总作画监督助理',
  111: '道具作画监督',
  112: '概念设计',
  113: '服装设计',
  114: '标题设计',
  115: '设定协力',
  116: '音乐监督',
  117: '选曲',
  118: '插入歌作词',
  119: '插入歌作曲',
  120: '插入歌编曲',
  121: '创意制片人',
  122: '副制片人',
  123: '制作统括',
  124: '现场制片人',
  125: '文艺制作',
  127: '企画协力',
  128: 'OP・ED 演出',
  129: 'Bank 分镜演出',
  130: 'Live 分镜演出',
  131: '剧中剧分镜演出',
  132: '剧中剧人设',
  133: '视觉导演',
  134: '创意总监',
  135: '特摄效果',
  136: '视觉效果',
  137: '动作导演',
  138: '转场绘',
  139: '插画',
  140: '角色作画监督',
  141: '作画监修',
  142: '机设原案',
  143: '概念艺术',
  144: '视觉概念',
  145: '画面设计',
  146: '怪物设计',
  147: '故事概念',
  148: '剧本协调',
  149: '脚本协力',
  150: '副系列构成',
  151: '构成协力',
  152: '录音工作室',
  153: '整音',
  154: '音响制作担当',
  155: '在线剪辑',
  156: '离线剪辑',
  157: '3D 动画师',
  158: 'CG 制作人',
  159: '宣传制片人',
  160: '美术制作人',
  161: '音响制作人',
  162: 'CG 制作进行',
  163: '美术制作进行',
  164: '美术监督助理',
  165: '色彩设计助理',
  166: '摄影监督助理',
  167: '制作管理助理',
  168: '设定制作助理',
  169: '剪辑助理',
  170: '宣传协力',
  171: '建模/模型',
  172: '视觉开发/外观开发',
  173: '动画导演',
  174: '发行',
  175: '原作协力',
  176: '製作协力',
  177: '製作统括',
  178: '制作事务',
  179: 'OP・ED 动画制作',
  180: '3DCG 导演助理',
  181: 'CG 导演助理',
  182: '制作制片人',
};

/// Positions used for the subject's `directors` and `studios`.
const moPositionDirector = 2;
const moPositionChiefDirector = 74;
const moPositionStudio = 67;
const moPositionProduction = 63;
const moPositionOriginal = 1;

/// `subject_characters.type` → Bangumi's label.
const moCharacterRelations = {1: '主角', 2: '配角', 3: '客串', 4: '闲角', 5: '旁白', 6: '声库'};

/// `characters.role` → Bangumi's label.
const moCharacterRoles = {1: '角色', 2: '机体', 3: '舰船', 4: '组织机构', 5: '标志', 6: '地点'};

/// `persons.type` → label.
const moPersonTypes = {1: '个人', 2: '公司', 3: '组合'};

/// `persons.career` codes (as in the export) → label.
const moCareerNames = {
  'producer': '制作人员',
  'mangaka': '漫画家',
  'artist': '音乐人',
  'seiyu': '声优',
  'writer': '作家',
  'illustrator': '绘师',
  'actor': '演员',
};

/// Source types (`subjects.source_type`) → label.
const moSourceTypeNames = {
  'original': '原创',
  'manga': '漫画改',
  'novel': '小说改',
  'light_novel': '轻小说改',
  'game': '游戏改',
  'other': '其他',
};

/// Bangumi's official tags (`meta_tags`) that say where an anime comes from.
const _metaSource = {'原创': 'original', '漫画改': 'manga', '小说改': 'novel', '游戏改': 'game', '动画改': 'other', '影视改': 'other'};

/// User tags that say the same (counted when at least [moSourceTagMinCount] people used them).
const _tagSource = {
  '原创': 'original',
  '漫画改': 'manga',
  '漫改': 'manga',
  '小说改': 'novel',
  '网文改': 'novel',
  '轻小说改': 'light_novel',
  '轻改': 'light_novel',
  '游戏改': 'game',
};
const moSourceTagMinCount = 3;

/// User tags that mark a novel source as a light novel.
const _lightNovelTags = {'轻小说改', '轻改', '轻小说'};

/// Words in the infobox `原作` field (who or what the original is).
const _originalWords = ['オリジナル', '原创', '原創', '矢立肇', '八手三郎', '東堂いづみ', '东堂泉'];
const _novelWords = ['小説', '小说', '文庫', '文库', 'ライトノベル', '轻小说', 'ノベル'];
const _mangaWords = ['漫画', '連載', '连载', 'コミック', 'マンガ', '週刊', '月刊', 'ジャンプ', 'マガジン', 'サンデー'];
const _gameWords = ['ゲーム', '游戏', '遊戲', 'Game', 'GAME'];

/// Where a source type came from (`subjects.source_basis`).
enum MoSourceBasis { metaTags, tags, infobox, staff }

String moSourceBasisName(MoSourceBasis b) => switch (b) {
      MoSourceBasis.metaTags => 'meta_tags',
      MoSourceBasis.tags => 'tags',
      MoSourceBasis.infobox => 'infobox',
      MoSourceBasis.staff => 'staff',
    };

/// The source type from what the subject itself carries, in this order: Bangumi's official tags,
/// user tags used by at least [moSourceTagMinCount] people, then the words in the infobox `原作`
/// field. Null when none of them says. (The importer has one more step: the careers of the persons
/// credited as `原作`, see [moSourceTypeOfCareers].) A novel becomes `light_novel` when the user tags
/// say so; the importer also checks the novels the subject is adapted from.
({String type, MoSourceBasis basis})? moSourceTypeOf({required List<String> metaTags, required Map<String, int> tags, String? original}) {
  String? lightNovel(String t) => t == 'novel' && tags.keys.any(_lightNovelTags.contains) ? 'light_novel' : t;
  for (final m in metaTags) {
    final t = _metaSource[m];
    if (t != null) return (type: lightNovel(t)!, basis: MoSourceBasis.metaTags);
  }
  String? best;
  var bestCount = 0;
  for (final e in tags.entries) {
    final t = _tagSource[e.key];
    if (t != null && e.value >= moSourceTagMinCount && e.value > bestCount) {
      best = t;
      bestCount = e.value;
    }
  }
  if (best != null) return (type: lightNovel(best)!, basis: MoSourceBasis.tags);
  final text = original?.trim() ?? '';
  if (text.isNotEmpty) {
    final hits = {
      if (_originalWords.any(text.contains)) 'original',
      if (_novelWords.any(text.contains)) 'novel',
      if (_mangaWords.any(text.contains)) 'manga',
      if (_gameWords.any(text.contains)) 'game',
    };
    if (hits.length == 1) return (type: lightNovel(hits.first)!, basis: MoSourceBasis.infobox);
  }
  return null;
}

/// The source type from the careers of the individuals credited as `原作`: all mangaka → manga, all
/// writers → novel. Companies and anything mixed say nothing.
String? moSourceTypeOfCareers(Iterable<({int? type, List<String> career})> originals) {
  final kinds = <String>{};
  for (final p in originals) {
    if (p.type != 1) continue;
    if (p.career.contains('mangaka')) {
      kinds.add('manga');
    } else if (p.career.contains('writer')) {
      kinds.add('novel');
    }
  }
  return kinds.length == 1 ? kinds.first : null;
}

/// The season of a first-air date (`年-01/04/07/10`): the quarter it falls in, except that a start on or
/// after the 15th of a quarter's last month counts for the next season (late-September premieres are
/// October anime): `2023-09-29` → `2023-10`, `2023-09-10` → `2023-07`, `2023-12-20` → `2024-01`.
/// A date with only year and month uses the quarter; null without a month.
String? moSeasonOf(String? date) {
  final m = RegExp(r'^(\d{4})-(\d{2})(?:-(\d{2}))?').firstMatch(date ?? '');
  if (m == null) return null;
  var year = int.parse(m[1]!);
  final month = int.parse(m[2]!);
  if (month < 1 || month > 12) return null;
  final day = m[3] == null ? null : int.parse(m[3]!);
  var q = (month - 1) ~/ 3 * 3 + 1;
  if (day != null && month % 3 == 0 && day >= 15) {
    q += 3;
    if (q > 12) {
      q = 1;
      year++;
    }
  }
  return '$year-${q.toString().padLeft(2, '0')}';
}

/// Names written in an infobox credit field (`导演= A、B`, `动画制作= X / Y`): split on the usual
/// separators, notes in brackets dropped, at most [max].
List<String> moSplitCredit(String? text, {int max = 5}) {
  if (text == null) return const [];
  final out = <String>[];
  for (var part in text.split(RegExp(r'[、/／,，;；]|\s+×\s+'))) {
    part = part.replaceAll(RegExp(r'[（(][^）)]*[）)]'), '').replaceAll(RegExp(r'【[^】]*】'), '').trim();
    if (part.isEmpty || out.contains(part)) continue;
    out.add(part);
    if (out.length >= max) break;
  }
  return out;
}

/// The fields of a person's or a character's infobox that the catalog keeps.
class MoPeopleFields {
  MoPeopleFields._(this.box);
  final MoInfobox box;

  factory MoPeopleFields.parse(String? infobox) => MoPeopleFields._(MoInfobox.parse(infobox));

  String get nameCn => box.first('简体中文名') ?? '';

  /// Other names (the `别名` list: second Chinese name, English, Japanese, kana, romaji, nicknames).
  List<String> aliases({int max = 12}) => box.all('别名').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet().take(max).toList();

  String? get gender => box.first('性别');
  String? get birthday => box.first('生日');
  String? get height => box.first('身高');
  String? get weight => box.first('体重');
  String? get bwh => box.first('BWH');

  /// `O型`、`AB` → `O`、`AB`; anything else null.
  String? get bloodType {
    final m = RegExp(r'^(AB|A|B|O)\s*型?$', caseSensitive: false).firstMatch(box.first('血型') ?? '');
    return m?[1]!.toUpperCase();
  }

  /// Year, month and day from [birthday]: `1980年1月21日`、`1980-01-21`、`1959年`、`12月5日`. The year only
  /// when the text starts with it (characters often have made-up calendars in front).
  ({int? year, int? month, int? day}) get birth => moParseBirthday(birthday);
}

({int? year, int? month, int? day}) moParseBirthday(String? text) {
  final t = text?.trim() ?? '';
  if (t.isEmpty) return (year: null, month: null, day: null);
  final iso = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})').firstMatch(t);
  if (iso != null) return _birth(int.parse(iso[1]!), int.parse(iso[2]!), int.parse(iso[3]!));
  final y = RegExp(r'^(\d{4})\s*年').firstMatch(t);
  final md = RegExp(r'(\d{1,2})\s*月\s*(?:(\d{1,2})\s*日)?').firstMatch(y == null ? t : t.substring(y.end));
  return _birth(y == null ? null : int.parse(y[1]!), md == null ? null : int.parse(md[1]!), md?[2] == null ? null : int.parse(md![2]!));
}

({int? year, int? month, int? day}) _birth(int? y, int? m, int? d) {
  final year = y != null && y >= 1000 && y <= 2100 ? y : null;
  final month = m != null && m >= 1 && m <= 12 ? m : null;
  final day = month != null && d != null && d >= 1 && d <= 31 ? d : null;
  return (year: year, month: month, day: day);
}
