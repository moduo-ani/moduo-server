/// `accounts.db`：账号、登录着的电脑、同步记录、验证码、注销后留下的凭证哈希、发信次数。
///
/// 库里没有 IP、电脑名、文件、订阅、下载、Bangumi 令牌，也没有地方放它们。邮箱只有密文和查找值。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'crypto.dart';
import 'deleted.dart';

const _schema = [
  // 整个库的事。现在只有 epoch：建库时随机生成，从备份恢复后换掉。
  'CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
  '''
CREATE TABLE IF NOT EXISTS users(
  id INTEGER PRIMARY KEY,
  uid TEXT NOT NULL UNIQUE,
  email_enc BLOB NOT NULL,
  email_look BLOB NOT NULL UNIQUE,
  pass_hash TEXT NOT NULL,
  nickname TEXT NOT NULL,
  bangumi_uid INTEGER,
  version INTEGER NOT NULL DEFAULT 0,
  created_on TEXT NOT NULL
)''',
  // 一台电脑一行。日期只到天。
  '''
CREATE TABLE IF NOT EXISTS sessions(
  id INTEGER PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  token_hash BLOB NOT NULL UNIQUE,
  platform TEXT NOT NULL,
  created_on TEXT NOT NULL,
  last_used_on TEXT NOT NULL
)''',
  'CREATE INDEX IF NOT EXISTS sessions_user ON sessions(user_id)',
  'CREATE INDEX IF NOT EXISTS sessions_used ON sessions(last_used_on)',
  // value 是 JSON，'null' 表示清掉了。changed_at 是客户端给的毫秒。
  '''
CREATE TABLE IF NOT EXISTS records(
  user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  subject_id INTEGER NOT NULL,
  field TEXT NOT NULL,
  value TEXT NOT NULL,
  changed_at INTEGER NOT NULL,
  version INTEGER NOT NULL,
  PRIMARY KEY(user_id, subject_id, field)
)''',
  'CREATE INDEX IF NOT EXISTS records_since ON records(user_id, version)',
  // 验证码：purpose 是 register / reset / email。只存哈希；注册时还没建号的东西加密放在 payload_enc，
  // ticket_hash 是注册那次请求拿到的票。
  '''
CREATE TABLE IF NOT EXISTS codes(
  id INTEGER PRIMARY KEY,
  purpose TEXT NOT NULL,
  email_look BLOB NOT NULL,
  user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
  code_hash BLOB NOT NULL,
  payload_enc BLOB,
  ticket_hash BLOB,
  expires_at INTEGER NOT NULL,
  tries INTEGER NOT NULL DEFAULT 0
)''',
  'CREATE INDEX IF NOT EXISTS codes_look ON codes(purpose, email_look)',
  // 注销的账号各台电脑的凭证哈希，只为回答「账号已注销」。不连着任何账号。
  'CREATE TABLE IF NOT EXISTS gone(token_hash BLOB PRIMARY KEY, until INTEGER NOT NULL)',
  // 发信次数，限频用；一天后删。kind：mail 是注册和换邮箱，reset 是重设密码；real 是 0 的没有真的发（没注册过）。
  // email_look 是空的不算在哪个邮箱头上，只算进全站的。
  'CREATE TABLE IF NOT EXISTS mail_log(email_look BLOB NOT NULL, kind TEXT NOT NULL, real INTEGER NOT NULL, at INTEGER NOT NULL)',
  'CREATE INDEX IF NOT EXISTS mail_log_look ON mail_log(email_look, at)',
];

class MoAccountStore {
  MoAccountStore._(this.db, this.deleted);
  final Database db;

  /// 注销名单，在库外面。
  final MoDeletedList deleted;

  static MoAccountStore open(Directory dir) {
    dir.createSync(recursive: true);
    return MoAccountStore._(
      _init(sqlite3.open(p.join(dir.path, 'accounts.db'))),
      MoDeletedList(File(p.join(dir.path, MoDeletedList.fileName))),
    );
  }

  /// 测试用：内存里的库。
  static MoAccountStore memory() => MoAccountStore._(_init(sqlite3.openInMemory()), MoDeletedList(null));

  static Database _init(Database db) {
    db
      ..execute('PRAGMA journal_mode = WAL')
      ..execute('PRAGMA synchronous = FULL')
      ..execute('PRAGMA foreign_keys = ON')
      ..execute('PRAGMA secure_delete = ON')
      ..execute('PRAGMA busy_timeout = 5000');
    // 只管十分钟、一天的表：以前建的缺列，就丢掉重建。
    for (final (table, column) in const [('mail_log', 'kind'), ('codes', 'ticket_hash')]) {
      if (db.select('SELECT 1 FROM pragma_table_info(?) WHERE name = ?', [table, column]).isEmpty) db.execute('DROP TABLE IF EXISTS $table');
    }
    for (final q in _schema) {
      db.execute(q);
    }
    // 已经有就不动；没有（新库，或以前建的库）就补上。
    db.execute("INSERT OR IGNORE INTO meta(key, value) VALUES('epoch', ?)", [moNewEpoch()]);
    return db;
  }

  void dispose() => db.dispose();

  T transaction<T>(T Function() body) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final r = body();
      db.execute('COMMIT');
      return r;
    } on Object {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  Row? one(String sql, [List<Object?> args = const []]) {
    final r = db.select(sql, args);
    return r.isEmpty ? null : r.first;
  }

  /// 库的标记，跟着同步的回答给客户端。每次现读：换标记的命令是另一个进程。
  String get epoch => one("SELECT value FROM meta WHERE key = 'epoch'")!['value'] as String;

  /// 换一个新标记，回新的。版本号退回去以后，客户端靠它知道要整个比一遍。
  String renewEpoch() {
    db.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('epoch', ?)", [moNewEpoch()]);
    return epoch;
  }

  // ------------------------------------------------------------------ 账号

  Row? userByLook(Uint8List look) => one('SELECT * FROM users WHERE email_look = ?', [look]);
  Row? user(int id) => one('SELECT * FROM users WHERE id = ?', [id]);

  int addUser({required String uid, required Uint8List emailEnc, required Uint8List look, required String passHash, required String nickname, required String today}) {
    db.execute('INSERT INTO users(uid, email_enc, email_look, pass_hash, nickname, created_on) VALUES(?,?,?,?,?,?)',
        [uid, emailEnc, look, passHash, nickname, today]);
    return db.lastInsertRowId;
  }

  /// 注销：删账号，记进注销名单。先记名单再提交；没删成就从名单里拿掉，免得以后恢复备份时误删。
  void closeAccount(Row user, {required int now, required int until}) {
    final uid = user['uid'] as String;
    try {
      transaction(() {
        deleteUser(user['id'] as int, until);
        deleted.add(uid, now);
      });
    } on Object {
      deleted.remove(uid);
      rethrow;
    }
  }

  /// 从备份恢复以后：照注销名单再删一遍，换掉标记。回删了几个。要么全做，要么都没做。
  int afterRestore({required Duration goneFor}) {
    final list = deleted.read();
    return transaction(() {
      var n = 0;
      for (final d in list) {
        final u = one('SELECT id FROM users WHERE uid = ?', [d.uid]);
        if (u == null) continue;
        deleteUser(u['id'] as int, d.at + goneFor.inSeconds);
        n++;
      }
      renewEpoch();
      return n;
    });
  }

  /// 删账号：凭证哈希挪进 gone（[until] 之前回答「已注销」）；按邮箱挂着的验证码、发信记录一起删，其余跟着外键删。
  void deleteUser(int id, int until) {
    db.execute('DELETE FROM codes WHERE email_look = (SELECT email_look FROM users WHERE id = ?)', [id]);
    db.execute('DELETE FROM mail_log WHERE email_look = (SELECT email_look FROM users WHERE id = ?)', [id]);
    db.execute('INSERT OR REPLACE INTO gone(token_hash, until) SELECT token_hash, ? FROM sessions WHERE user_id = ?', [until, id]);
    db.execute('DELETE FROM users WHERE id = ?', [id]);
  }

  // ------------------------------------------------------------------ 凭证

  /// 新登录一台。一个账号最多留 [most] 台，多了去掉最久没用的。
  int addSession(int userId, Uint8List tokenHash, String platform, String today, {required int most}) {
    db.execute('INSERT INTO sessions(user_id, token_hash, platform, created_on, last_used_on) VALUES(?,?,?,?,?)',
        [userId, tokenHash, platform, today, today]);
    final id = db.lastInsertRowId;
    db.execute('DELETE FROM sessions WHERE user_id = ? AND id NOT IN (SELECT id FROM sessions WHERE user_id = ? ORDER BY last_used_on DESC, id DESC LIMIT ?)',
        [userId, userId, most]);
    return id;
  }

  Row? session(Uint8List tokenHash) => one('SELECT * FROM sessions WHERE token_hash = ?', [tokenHash]);
  bool gone(Uint8List tokenHash) => one('SELECT 1 FROM gone WHERE token_hash = ?', [tokenHash]) != null;

  void touch(int sessionId, String today) =>
      db.execute('UPDATE sessions SET last_used_on = ? WHERE id = ? AND last_used_on <> ?', [today, sessionId, today]);

  /// 除了 [keep] 以外都作废；[keep] 为 null 时全部作废。
  void dropSessions(int userId, {int? keep}) =>
      db.execute('DELETE FROM sessions WHERE user_id = ? AND id IS NOT ?', [userId, keep]);

  // ------------------------------------------------------------------ 同步记录

  /// 写一条：比 [changedAt]，新的才写，相等时留先到的。写了回 null；没写回服务器上那一条。
  ({String value, int changedAt})? putRecord(int userId, int subjectId, String field, Object? value, int changedAt) {
    final old = one('SELECT value, changed_at FROM records WHERE user_id = ? AND subject_id = ? AND field = ?', [userId, subjectId, field]);
    final v = jsonEncode(value);
    if (old != null) {
      final at = old['changed_at'] as int;
      if (at > changedAt || at == changedAt) {
        return at == changedAt && old['value'] == v ? null : (value: old['value'] as String, changedAt: at);
      }
    }
    final version = (one('UPDATE users SET version = version + 1 WHERE id = ? RETURNING version', [userId])!)['version'] as int;
    db.execute('INSERT OR REPLACE INTO records(user_id, subject_id, field, value, changed_at, version) VALUES(?,?,?,?,?,?)',
        [userId, subjectId, field, v, changedAt, version]);
    return null;
  }

  /// 一个账号有几条记录（清掉的也算：要留着告诉别的电脑）。
  int recordCount(int userId) => one('SELECT COUNT(*) AS n FROM records WHERE user_id = ?', [userId])!['n'] as int;

  /// 一个账号的全部记录，按番和字段排，一次读 [page] 条：导出时边读边发，不整个放在内存里。
  Iterable<List<Row>> recordPages(int userId, {int page = 1000}) sync* {
    var subject = 0, field = '';
    while (true) {
      final rows = db.select(
          'SELECT subject_id, field, value, changed_at FROM records WHERE user_id = ? AND (subject_id, field) > (?, ?) ORDER BY subject_id, field LIMIT ?',
          [userId, subject, field, page]);
      if (rows.isNotEmpty) yield rows;
      if (rows.length < page) return;
      subject = rows.last['subject_id'] as int;
      field = rows.last['field'] as String;
    }
  }

  // ------------------------------------------------------------------ 清理

  /// 每天一次：两年没用的凭证、过期的验证码、到期的 gone、一天前的发信记录。
  void sweep({required int now, required String staleBefore}) => transaction(() {
        db.execute('DELETE FROM sessions WHERE last_used_on < ?', [staleBefore]);
        db.execute('DELETE FROM codes WHERE expires_at <= ?', [now]);
        db.execute('DELETE FROM gone WHERE until <= ?', [now]);
        db.execute('DELETE FROM mail_log WHERE at <= ?', [now - 86400]);
      });
}
