/// The catalog database (`catalog-<dump date>.db`). It is rebuilt from scratch on every weekly
/// import, so the schema has no migrations; the version is in `meta`.
library;

const moCatalogSchemaVersion = 5;

/// Bangumi platform ids seen on anime subjects (2026-11-10 export: 0, 1, 2, 3, 5 and 2006); others are 其他.
const moPlatformNames = {0: '其他', 1: 'TV', 2: 'OVA', 3: '剧场版', 5: 'WEB'};

const moCatalogSchema = [
  '''
CREATE TABLE meta(
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
)''',
  '''
CREATE TABLE subjects(
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  name_cn TEXT NOT NULL DEFAULT '',
  platform INTEGER,
  platform_name TEXT,
  date TEXT,
  eps INTEGER,
  air_weekday INTEGER,
  air_begin TEXT,
  air_end TEXT,
  broadcast TEXT,
  summary TEXT NOT NULL DEFAULT '',
  score REAL,
  -- 评分人数（导出的 score_details 之和）
  rating_total INTEGER NOT NULL DEFAULT 0,
  rank INTEGER,
  collects INTEGER NOT NULL DEFAULT 0,
  nsfw INTEGER NOT NULL DEFAULT 0,
  series INTEGER NOT NULL DEFAULT 0,
  tags TEXT NOT NULL DEFAULT '[]',
  meta_tags TEXT NOT NULL DEFAULT '[]',
  -- 评分分布：1–10 分各多少人（导出的 score_details），JSON 数组，下标 0 是 1 分
  rating_count TEXT NOT NULL DEFAULT '[0,0,0,0,0,0,0,0,0,0]',
  -- 各状态收藏人数（导出的 favorite）：想看、看过、在看、搁置、抛弃
  wish INTEGER NOT NULL DEFAULT 0,
  collect INTEGER NOT NULL DEFAULT 0,
  doing INTEGER NOT NULL DEFAULT 0,
  on_hold INTEGER NOT NULL DEFAULT 0,
  dropped INTEGER NOT NULL DEFAULT 0,
  -- 季度：年-01/04/07/10，首播日期所在的季，季度最后一个月 15 号以后开播的算下一季；只知道年份的是 NULL
  season TEXT,
  -- 原作类型（original / manga / novel / light_novel / game / other，见 people.dart）和依据
  source_type TEXT,
  source_basis TEXT
)''',
  '''
CREATE TABLE episodes(
  id INTEGER PRIMARY KEY,
  subject_id INTEGER NOT NULL,
  type INTEGER NOT NULL,
  sort REAL NOT NULL,
  ep REAL,
  disc INTEGER NOT NULL DEFAULT 0,
  name TEXT NOT NULL DEFAULT '',
  name_cn TEXT NOT NULL DEFAULT '',
  airdate TEXT,
  duration TEXT
)''',
  '''
CREATE TABLE relations(
  subject_id INTEGER NOT NULL,
  related_id INTEGER NOT NULL,
  relation_type INTEGER NOT NULL,
  ord INTEGER NOT NULL DEFAULT 0
)''',
  '''
CREATE TABLE aliases(
  id INTEGER PRIMARY KEY,
  subject_id INTEGER NOT NULL,
  alias TEXT NOT NULL,
  norm TEXT NOT NULL,
  kind TEXT NOT NULL,
  season INTEGER,
  -- bangumi（导出的名字和 infobox）、bangumi-data（title / titleTranslate）、manual（仓库里的手工表）
  source TEXT NOT NULL DEFAULT 'bangumi'
)''',
  // 同一条目同一写法只留一行（先来的为准：Bangumi、bangumi-data、手工），插入一律 OR IGNORE。
  'CREATE UNIQUE INDEX aliases_subject_norm ON aliases(subject_id, norm)',
  '''
CREATE TABLE sites(
  subject_id INTEGER NOT NULL,
  site TEXT NOT NULL,
  site_id TEXT NOT NULL,
  PRIMARY KEY(site, site_id, subject_id)
)''',
  // 人物：个人、公司、组合，只留和动画条目有关联的（参与制作或给动画里的角色配音）。
  '''
CREATE TABLE persons(
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  name_cn TEXT NOT NULL DEFAULT '',
  aliases TEXT NOT NULL DEFAULT '[]',
  type INTEGER,
  career TEXT NOT NULL DEFAULT '[]',
  gender TEXT,
  birthday TEXT,
  birth_year INTEGER,
  birth_month INTEGER,
  birth_day INTEGER,
  blood_type TEXT,
  height TEXT,
  summary TEXT NOT NULL DEFAULT '',
  collects INTEGER NOT NULL DEFAULT 0
)''',
  // 角色：只留出现在动画条目里的。
  '''
CREATE TABLE characters(
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  name_cn TEXT NOT NULL DEFAULT '',
  aliases TEXT NOT NULL DEFAULT '[]',
  role INTEGER,
  gender TEXT,
  birthday TEXT,
  birth_year INTEGER,
  birth_month INTEGER,
  birth_day INTEGER,
  blood_type TEXT,
  height TEXT,
  weight TEXT,
  bwh TEXT,
  summary TEXT NOT NULL DEFAULT '',
  collects INTEGER NOT NULL DEFAULT 0
)''',
  // 条目和人物：职位编号见 moStaffPositions；appear_eps 是导出里的参与集数（多数为空）。
  '''
CREATE TABLE subject_persons(
  subject_id INTEGER NOT NULL,
  person_id INTEGER NOT NULL,
  position INTEGER NOT NULL,
  appear_eps TEXT,
  PRIMARY KEY(subject_id, person_id, position)
) WITHOUT ROWID''',
  // 条目和角色：type 1 主角、2 配角、3 客串（另有 4 闲角、5 旁白、6 声库），ord 是导出里的先后。
  '''
CREATE TABLE subject_characters(
  subject_id INTEGER NOT NULL,
  character_id INTEGER NOT NULL,
  type INTEGER NOT NULL,
  ord INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(subject_id, character_id)
) WITHOUT ROWID''',
  // 角色在每部番里的声优（导出的 person-characters）；type 是配音的版本：0 原版（CV），1 配音，2 演员，3 中配，4 日配，5 英配，6 韩配。
  '''
CREATE TABLE character_casts(
  subject_id INTEGER NOT NULL,
  character_id INTEGER NOT NULL,
  person_id INTEGER NOT NULL,
  type INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(subject_id, character_id, person_id)
) WITHOUT ROWID''',
  // 条目上显示和筛选用的导演、制作公司：kind 是 director / studio；有人物条目的带 person_id，
  // 只在资料表里写了名字的 person_id 为 NULL。
  '''
CREATE TABLE subject_credits(
  subject_id INTEGER NOT NULL,
  kind TEXT NOT NULL,
  ord INTEGER NOT NULL,
  person_id INTEGER,
  name TEXT NOT NULL,
  name_cn TEXT NOT NULL DEFAULT '',
  PRIMARY KEY(subject_id, kind, ord)
) WITHOUT ROWID''',
];

/// Indexes are created after the bulk insert (faster than keeping them up to date row by row).
const moCatalogIndexes = [
  'CREATE INDEX episodes_subject ON episodes(subject_id, type, sort)',
  'CREATE INDEX relations_subject ON relations(subject_id)',
  'CREATE INDEX aliases_norm ON aliases(norm)',
  'CREATE INDEX sites_subject ON sites(subject_id)',
  'CREATE INDEX subjects_season ON subjects(season)',
  'CREATE INDEX subjects_source_type ON subjects(source_type)',
  'CREATE INDEX subject_persons_person ON subject_persons(person_id)',
  'CREATE INDEX subject_characters_character ON subject_characters(character_id)',
  'CREATE INDEX character_casts_person ON character_casts(person_id)',
  'CREATE INDEX character_casts_character ON character_casts(character_id)',
  'CREATE INDEX subject_credits_person ON subject_credits(kind, person_id)',
  'CREATE INDEX subject_credits_name ON subject_credits(kind, name)',
  "CREATE VIRTUAL TABLE alias_fts USING fts5(norm, content='aliases', content_rowid='id', tokenize='trigram')",
  "INSERT INTO alias_fts(alias_fts) VALUES('rebuild')",
];
