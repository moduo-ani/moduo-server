/// `/v1/account/...`：注册、登录、找回密码、改密码、换邮箱、登录着的电脑、同步、导出、注销。
///
/// - 只有这些接口读 `Authorization: Bearer <凭证>`；番剧资料、找番、新集清单的接口不读。
/// - 401 `session_invalid`：这台的登录失效了（退出、改密码、重设、被退出）。410 `account_gone`：账号注销了。
///   客户端靠这两种决定要不要删本机的 Bangumi 令牌；别的错误（连不上、5xx、429）都不算掉线。
/// - 输错密码回 403，不回 401：401 只表示凭证不能用了。
/// - 邮箱注册过没有，从回答和快慢上都看不出来：注册、找回密码、换邮箱一律回 202，库里也写一样多的东西。
/// - 猜密码按「邮箱加 IP」算：知道别人的邮箱，也不能让他一直登不上。同一个邮箱所有来源合起来另有一道宽的，
///   到了只能重设密码登录；已经登录的电脑不受影响。
/// - 防猜密码和按 IP 的限次只记在内存里，重启清零，不落盘。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:sqlite3/sqlite3.dart';

import 'crypto.dart';
import 'mailer.dart';
import 'rules.dart';
import 'store.dart';

class MoAccountLimits {
  const MoAccountLimits({
    this.attemptsPerIpPerMinute = 10,
    this.failsPerIpPerHour = 30,
    this.failsBeforeWait = 5,
    this.firstWait = const Duration(minutes: 1),
    this.longestWait = const Duration(hours: 1),
    this.failsPerEmailPerDay = 100,
    this.checksPerUserPerMinute = 5,
    this.checksPerUserPerHour = 30,
    this.mailPerEmailPerMinute = 1,
    this.mailPerEmailPerHour = 5,
    this.mailPerEmailPerDay = 10,
    this.mailPerIpPerDay = 10,
    this.mailPerEmailAndIpPerDay = 5,
    this.mailPerDay = 200,
    this.resetsPerEmailPerDay = 20,
    this.resetsPerEmailAndIpPerDay = 3,
    this.resetMailPerDay = 100,
    this.codeLife = const Duration(minutes: 10),
    this.codeTries = 5,
    this.staleAfter = const Duration(days: 730),
    this.goneFor = const Duration(days: 730),
    this.deletedKept = const Duration(days: 31),
    this.maxSessions = 50,
    this.maxRecords = 200000,
    this.changesPerMinute = 120,
    this.pullsPerMinute = 240,
    this.exportsPerHour = 5,
    this.maxChangeItems = 500,
    this.maxChangeBodyBytes = 262144,
    this.maxBodyBytes = 4096,
    this.futureSlack = const Duration(days: 1),
  });

  /// 登录、注册、找回、填验证码：每个 IP 每分钟几次。
  final int attemptsPerIpPerMinute;

  /// 每个 IP 每小时最多错几次（密码、验证码）。
  final int failsPerIpPerHour;

  /// 同一个 IP 对同一个邮箱连错几次后要等；等多久从 [firstWait] 起翻倍，最长 [longestWait]。
  /// 照这样等，一个 IP 一天错不到 [failsPerEmailPerDay] 次。
  final int failsBeforeWait;
  final Duration firstWait;
  final Duration longestWait;

  /// 同一个邮箱一天最多错几次，所有来源合起来算。到了就不能用密码登录，要重设密码。
  final int failsPerEmailPerDay;

  /// 登录着的人改密码、换邮箱、注销时核对密码：每个账号每分钟、每小时最多几次，填对的也算。
  final int checksPerUserPerMinute;
  final int checksPerUserPerHour;

  final int mailPerEmailPerMinute;
  final int mailPerEmailPerHour;
  final int mailPerEmailPerDay;
  final int mailPerIpPerDay;

  /// 同一个 IP 一天最多让同一个邮箱收几封：比 [mailPerEmailPerDay] 少，一个 IP 用不光别人的。
  final int mailPerEmailAndIpPerDay;

  /// 全站每天最多发几封。
  final int mailPerDay;

  /// 重设密码的信单独算，别的信用不到它：密码锁住以后只剩这一条路，不能让人拿别的信把它占满。
  /// 要用光一个邮箱的，得 7 个以上的 IP。
  final int resetsPerEmailPerDay;
  final int resetsPerEmailAndIpPerDay;
  final int resetMailPerDay;

  final Duration codeLife;
  final int codeTries;

  /// 多久没用的登录凭证清掉。
  final Duration staleAfter;

  /// 注销后多久之内还能回答「已注销」。
  final Duration goneFor;

  /// 注销名单里的编号留多久：比最老的备份（30 天）多 1 天。
  final Duration deletedKept;

  /// 一个账号最多登录几台，多了去掉最久没用的。
  final int maxSessions;

  /// 一个账号最多存几条记录。收藏最多的 10000 部全看完大约 16 万条，平常的人几百到几千条。
  final int maxRecords;

  /// 上传、拉取各自每分钟几次：20 万条一分钟内拉得完。
  final int changesPerMinute;
  final int pullsPerMinute;
  final int exportsPerHour;
  final int maxChangeItems;
  final int maxChangeBodyBytes;
  final int maxBodyBytes;

  /// 改的时间比服务器晚这么多以上的，按服务器时间算。
  final Duration futureSlack;
}

/// 再收就超过一个账号的条数了。
class _RecordsFull implements Exception {
  const _RecordsFull();
}

class MoAccountService {
  MoAccountService({
    required this.store,
    required this.keys,
    required MoMailer mailer,
    MoPasswordHasher? hasher,
    this.limits = const MoAccountLimits(),
    DateTime Function()? clock,
    this.log,
    Duration mailRetry = const Duration(seconds: 30),
  })  : hasher = hasher ?? MoPasswordHasher(),
        _clock = clock ?? DateTime.now,
        mail = MoMailQueue(mailer, log: log, retry: mailRetry);

  final MoAccountStore store;
  final MoAccountKeys keys;
  final MoPasswordHasher hasher;
  final MoAccountLimits limits;
  final MoMailQueue mail;
  final void Function(String line)? log;
  final DateTime Function() _clock;
  Timer? _sweeper;

  /// 访问日志里的路径模板：账号接口的路径里没有编号，原样就是模板。
  static const paths = {
    '/v1/account',
    '/v1/account/register',
    '/v1/account/register/confirm',
    '/v1/account/login',
    '/v1/account/logout',
    '/v1/account/password',
    '/v1/account/password/forgot',
    '/v1/account/password/reset',
    '/v1/account/email',
    '/v1/account/email/confirm',
    '/v1/account/bangumi',
    '/v1/account/sessions/revoke-others',
    '/v1/account/changes',
    '/v1/account/export',
    '/v1/account/delete',
  };

  void mount(Router r, String Function(Request) ipOf) {
    Handler h(Future<Response> Function(Request, String ip) f) => (Request req) => f(req, ipOf(req));
    r.post('/v1/account/register', h(_register));
    r.post('/v1/account/register/confirm', h(_registerConfirm));
    r.post('/v1/account/login', h(_login));
    r.post('/v1/account/password/forgot', h(_forgot));
    r.post('/v1/account/password/reset', h(_reset));
    r.get('/v1/account', _authed(_me));
    r.patch('/v1/account', _authed(_rename));
    r.post('/v1/account/logout', _authed(_logout));
    r.post('/v1/account/sessions/revoke-others', _authed(_revokeOthers));
    r.post('/v1/account/password', _authedIp(ipOf, _password));
    r.post('/v1/account/email', _authedIp(ipOf, _email));
    r.post('/v1/account/email/confirm', _authedIp(ipOf, _emailConfirm));
    r.put('/v1/account/bangumi', _authed(_linkBangumi));
    r.delete('/v1/account/bangumi', _authed(_unlinkBangumi));
    r.get('/v1/account/changes', _authed(_pull));
    r.post('/v1/account/changes', _authed(_push));
    r.get('/v1/account/export', _authed(_export));
    r.post('/v1/account/delete', _authedIp(ipOf, _delete));
  }

  /// 每小时清一次过期的东西（启动时先清一次）。
  void start() {
    sweep();
    _sweeper ??= Timer.periodic(const Duration(hours: 1), (_) => sweep());
  }

  void stop() => _sweeper?.cancel();

  void sweep() {
    final now = _clock();
    store.sweep(now: _sec(now), staleBefore: _day(now.subtract(limits.staleAfter)));
    store.deleted.prune(_sec(now.subtract(limits.deletedKept)));
    _forget(now);
  }

  // ------------------------------------------------------------------ 时间

  static int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
  static String _day(DateTime t) => t.toUtc().toIso8601String().substring(0, 10);
  int get _now => _sec(_clock());
  String get _today => _day(_clock());

  // ------------------------------------------------------------------ 内存里的限次

  final _attempts = <String, List<int>>{}; // IP → 最近一分钟的尝试
  final _fails = <String, List<int>>{}; // IP → 最近一小时的失败
  final _backoff = <String, ({int fails, int until})>{}; // [_pair] → 连错几次、等到几点
  final _checking = <String, int>{}; // [_pair] → 正在核对几个
  final _emailFails = <String, List<int>>{}; // 邮箱查找值 → 最近一天的失败，不分 IP
  final _ipMail = <String, List<int>>{}; // IP、用途加 [_pair] → 最近一天发的信
  final _perUser = <String, List<int>>{}; // 'changes:<id>' 这样的 → 时间

  static bool _window(Map<String, List<int>> m, String key, int now, int span, int max, {bool add = true}) {
    final l = m.putIfAbsent(key, () => [])..removeWhere((t) => t <= now - span);
    if (l.length >= max) return false;
    if (add) l.add(now);
    return true;
  }

  void _forget(DateTime now) {
    final s = _sec(now);
    _attempts.removeWhere((_, l) => l.every((t) => t <= s - 60));
    _fails.removeWhere((_, l) => l.every((t) => t <= s - 3600));
    _perUser.removeWhere((_, l) => l.every((t) => t <= s - 3600));
    _backoff.removeWhere((_, b) => b.until <= s - limits.longestWait.inSeconds * 2);
    _emailFails.removeWhere((_, l) => l.every((t) => t <= s - 86400));
    _ipMail.removeWhere((_, l) => l.every((t) => t <= s - 86400));
  }

  /// 这个 IP 还能试吗；能就记一次。
  Response? _attempt(String ip) {
    final now = _now;
    if (!_window(_attempts, ip, now, 60, limits.attemptsPerIpPerMinute)) return _tooMany(const Duration(minutes: 1));
    if (!_window(_fails, ip, now, 3600, limits.failsPerIpPerHour, add: false)) return _tooMany(const Duration(minutes: 10));
    return null;
  }

  void _failed(String ip) => _window(_fails, ip, _now, 3600, 1 << 30);

  static String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  static String _pair(List<int> look, String ip) => '${_hex(look)}|$ip';

  /// 这个邮箱今天错得太多：不分 IP，对的密码也不认。
  Response? _emailLocked(Uint8List look) {
    final now = _now, k = _hex(look);
    if (!_emailFails.containsKey(k) || _window(_emailFails, k, now, 86400, limits.failsPerEmailPerDay, add: false)) return null;
    return _error(429, 'too_many_tries', '这个邮箱今天输错太多次，请重设密码', retryAfter: Duration(seconds: _emailFails[k]!.first + 86400 - now));
  }

  /// 核对一次密码。这个 IP 对这个邮箱要等时不核对，回 429；密码不对时 `ok` 是 false，记一次。
  ///
  /// 正在核对、还不知道对不对的也算在连错的次数里：不然同时发来的每一个都会核对。
  Future<({bool ok, Response? wait})> _verify(Uint8List look, String ip, String password, String? stored) async {
    final k = _pair(look, ip);
    final b = _backoff[k], checking = _checking[k] ?? 0;
    final left = (b?.until ?? 0) - _now;
    if (left > 0) return (ok: false, wait: _tooMany(Duration(seconds: left)));
    final most = limits.failsBeforeWait - (b?.fails ?? 0);
    if (checking >= (most < 1 ? 1 : most)) return (ok: false, wait: _tooMany(const Duration(seconds: 1)));
    _checking[k] = checking + 1;
    try {
      final ok = await hasher.verify(password, stored);
      if (!ok) _wrongPassword(look, ip);
      return (ok: ok, wait: null);
    } finally {
      final n = _checking[k]! - 1;
      n == 0 ? _checking.remove(k) : _checking[k] = n;
    }
  }

  void _wrongPassword(Uint8List look, String ip) {
    _failed(ip);
    _window(_emailFails, _hex(look), _now, 86400, limits.failsPerEmailPerDay);
    final k = _pair(look, ip);
    final fails = (_backoff[k]?.fails ?? 0) + 1;
    var until = _now;
    if (fails >= limits.failsBeforeWait) {
      final wait = limits.firstWait * (1 << (fails - limits.failsBeforeWait).clamp(0, 20));
      until = _now + (wait > limits.longestWait ? limits.longestWait : wait).inSeconds;
    }
    _backoff[k] = (fails: fails, until: until);
  }

  void _rightPassword(Uint8List look, String ip) => _backoff.remove(_pair(look, ip));

  /// 重设了密码：这个邮箱以前错的都不算了，别的电脑好用新密码登录。以前发的重设信也不再算在这个邮箱头上（全站的照算）：
  /// 本人用掉的不能和别人乱点的一起把次数占满。
  void _newPassword(Uint8List look, String ip) {
    final k = _hex(look);
    _emailFails.remove(k);
    _backoff.removeWhere((p, _) => p.startsWith('$k|'));
    _ipMail.remove('reset|${_pair(look, ip)}');
    store.db.execute("UPDATE mail_log SET email_look = x'' WHERE email_look = ? AND kind = 'reset'", [look]);
  }

  /// 能不能给这个邮箱发信；能就记一次。超了照样回 202，只是不发。重设密码的和别的信分开数，只有每个 IP 那道合起来算。
  /// [real] 为假：没有注册过，不会真的发。限次和写库都一样，只是不占全站的次数。
  bool _mayMail(Uint8List look, String ip, {bool reset = false, bool real = true}) {
    final now = _now;
    int count(String where, List<Object?> args) => store.one('SELECT COUNT(*) AS n FROM mail_log WHERE $where', args)!['n'] as int;
    final kind = reset ? 'reset' : 'mail';
    for (final (span, most) in [
      (60, limits.mailPerEmailPerMinute),
      (3600, limits.mailPerEmailPerHour),
      (86400, reset ? limits.resetsPerEmailPerDay : limits.mailPerEmailPerDay),
    ]) {
      if (count('email_look = ? AND kind = ? AND at > ?', [look, kind, now - span]) >= most) return false;
    }
    if (count('kind = ? AND real = 1 AND at > ?', [kind, now - 86400]) >= (reset ? limits.resetMailPerDay : limits.mailPerDay)) return false;
    final pair = '$kind|${_pair(look, ip)}';
    if (!_window(_ipMail, ip, now, 86400, limits.mailPerIpPerDay, add: false)) return false;
    if (!_window(_ipMail, pair, now, 86400, reset ? limits.resetsPerEmailAndIpPerDay : limits.mailPerEmailAndIpPerDay)) return false;
    _ipMail[ip]!.add(now);
    store.db.execute('INSERT INTO mail_log(email_look, kind, real, at) VALUES(?,?,?,?)', [look, kind, real ? 1 : 0, now]);
    return true;
  }

  // ------------------------------------------------------------------ 回答

  static const _jsonHeaders = {'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store'};

  static Response _ok(Object body, {int status = 200, Map<String, String> headers = const {}}) =>
      Response(status, body: jsonEncode(body), headers: {..._jsonHeaders, ...headers});
  static Response _accepted() => _ok(const {'ok': true}, status: 202);
  static Response _noContent() => Response(204, headers: const {'cache-control': 'no-store'});

  static Response _error(int status, String code, String message, {Duration? retryAfter}) => Response(status,
      body: jsonEncode({
        'error': {'code': code, 'message': message}
      }),
      headers: {
        ..._jsonHeaders,
        if (retryAfter != null) 'retry-after': '${retryAfter.inSeconds < 1 ? 1 : retryAfter.inSeconds}',
      });

  static Response _tooMany(Duration wait) => _error(429, 'rate_limited', '请求过于频繁，请稍后再试', retryAfter: wait);
  static Response _busy() => _error(503, 'busy', '请求太多，请稍后再试', retryAfter: const Duration(seconds: 5));
  static Response _bad(String message) => _error(400, 'bad_request', message);
  static Response _badCredentials() => _error(403, 'bad_credentials', '邮箱或密码不对');
  static Response _wrongPasswordReply() => _error(403, 'wrong_password', '密码不对');
  static Response _badCode() => _error(400, 'code_invalid', '验证码不对或已过期');
  static Response _badNickname() => _error(400, 'bad_nickname', '昵称要 1～16 个字，只能有中文、字母、数字、空格、_、-，不能冒充官方');
  static Response _badPassword() => _error(400, 'bad_password', '密码至少 8 位');
  static Response _badEmail() => _error(400, 'bad_email', '邮箱格式不对');

  Future<Object> _body(Request req, {int? maxBytes}) async {
    final max = maxBytes ?? limits.maxBodyBytes;
    final declared = req.contentLength;
    if (declared != null && declared > max) return _error(413, 'too_large', '请求体不能超过 $max 字节');
    final bytes = <int>[];
    await for (final chunk in req.read()) {
      bytes.addAll(chunk);
      if (bytes.length > max) return _error(413, 'too_large', '请求体不能超过 $max 字节');
    }
    try {
      final v = jsonDecode(utf8.decode(bytes));
      if (v is! Map) return _bad('请求体要是 JSON 对象');
      return v.cast<String, Object?>();
    } on FormatException {
      return _bad('请求体不是 JSON');
    }
  }

  /// 密码太多人同时算时回 503。
  Future<Response> _hashing(Future<Response> Function() f) async {
    try {
      return await f();
    } on MoHasherBusy {
      return _busy();
    }
  }

  // ------------------------------------------------------------------ 登录凭证

  /// 核对登录。正文在 `MoApiServer` 里已经收完了，所以核对完到处理完之间，除了算散列的几处（见 [_changed]），不会再等。
  Handler _authed(Future<Response> Function(Request, Row user, Row session) f) => (Request req) async {
        final a = _auth(req);
        if (a is Response) return a;
        final (user, session) = a as (Row, Row);
        return f(req, user, session);
      };

  Handler _authedIp(String Function(Request) ipOf, Future<Response> Function(Request, Row user, Row session, String ip) f) =>
      _authed((req, u, s) => f(req, u, s, ipOf(req)));

  /// 算散列要等一阵，等完、写之前再看一次：这台还登录着，密码也还是刚才核对过的那个。
  /// 变了就回该回的，什么都不写。看完到写完中间不能再有 await。
  Response? _changed(Request req, Row user) {
    final a = _auth(req);
    if (a is Response) return a;
    return (a as (Row, Row)).$1['pass_hash'] == user['pass_hash'] ? null : _wrongPasswordReply();
  }

  static final _bearer = RegExp(r'^Bearer ([A-Za-z0-9_\-]{43})$');

  Object _auth(Request req) {
    final m = _bearer.firstMatch(req.headers['authorization'] ?? '');
    if (m == null) return _error(401, 'session_invalid', '没有登录');
    final hash = moTokenHash(m[1]!);
    final s = store.session(hash);
    if (s == null) {
      return store.gone(hash) ? _error(410, 'account_gone', '账号已注销') : _error(401, 'session_invalid', '登录已失效，请重新登录');
    }
    store.touch(s['id'] as int, _today);
    return (store.user(s['user_id'] as int)!, s);
  }

  /// 新登录一台：回凭证（只这一次给原文）。
  String _newSession(int userId, Object? platform) {
    final token = moNewToken();
    store.addSession(userId, moTokenHash(token), moPlatformOf(platform), _today, most: limits.maxSessions);
    return token;
  }

  Map<String, Object?> _account(Row user, {int? current}) => {
        'id': user['uid'],
        'nickname': user['nickname'],
        'email': keys.decrypt(user['email_enc'] as Uint8List),
        'created_on': user['created_on'],
        'bangumi_user_id': user['bangumi_uid'],
        'sessions': [
          for (final s in store.db.select('SELECT id, platform, created_on, last_used_on FROM sessions WHERE user_id = ? ORDER BY id', [user['id']]))
            {
              'id': s['id'],
              'platform': s['platform'],
              'created_on': s['created_on'],
              'last_used_on': s['last_used_on'],
              'current': s['id'] == current,
            }
        ],
      };

  Response _loggedIn(int userId, Object? platform, {int status = 200}) {
    final token = _newSession(userId, platform);
    final s = store.session(moTokenHash(token))!;
    return _ok({'token': token, 'account': _account(store.user(userId)!, current: s['id'] as int)}, status: status);
  }

  // ------------------------------------------------------------------ 验证码

  /// 记一个新验证码，回原文去发信。同一用途、同一邮箱或同一账号的旧码作废；带票的（注册）只作废同一张票的。
  String _newCode(String purpose, Uint8List look, {int? userId, String? ticket, Uint8List? payload}) {
    final code = moNewCode();
    if (userId != null) {
      store.db.execute('DELETE FROM codes WHERE purpose = ? AND user_id = ?', [purpose, userId]);
    } else if (ticket != null) {
      store.db.execute('DELETE FROM codes WHERE purpose = ? AND email_look = ? AND ticket_hash = ?', [purpose, look, moTokenHash(ticket)]);
    } else {
      store.db.execute('DELETE FROM codes WHERE purpose = ? AND email_look = ?', [purpose, look]);
    }
    store.db.execute('INSERT INTO codes(purpose, email_look, user_id, code_hash, payload_enc, ticket_hash, expires_at) VALUES(?,?,?,?,?,?,?)', [
      purpose, look, userId, keys.codeHash(purpose, look, code), payload, ticket == null ? null : moTokenHash(ticket), //
      _now + limits.codeLife.inSeconds,
    ]);
    return code;
  }

  /// 核对验证码。对了回那一行（调用方删掉它），错了记一次、到次数作废。
  Row? _checkCode(String purpose, String ip, Object? code, {Uint8List? look, int? userId, String? ticket}) {
    final row = userId != null
        ? store.one('SELECT * FROM codes WHERE purpose = ? AND user_id = ? AND expires_at > ?', [purpose, userId, _now])
        : store.one('SELECT * FROM codes WHERE purpose = ? AND email_look = ? AND ticket_hash IS ? AND expires_at > ?',
            [purpose, look, ticket == null ? null : moTokenHash(ticket), _now]);
    final ok = row != null &&
        code is String &&
        RegExp(r'^[0-9]{6}$').hasMatch(code) &&
        moSameBytes(keys.codeHash(purpose, row['email_look'] as Uint8List, code), row['code_hash'] as Uint8List);
    if (ok) return row;
    _failed(ip);
    if (row != null) {
      final tries = (row['tries'] as int) + 1;
      if (tries >= limits.codeTries) {
        store.db.execute('DELETE FROM codes WHERE id = ?', [row['id']]);
      } else {
        store.db.execute('UPDATE codes SET tries = ? WHERE id = ?', [tries, row['id']]);
      }
    }
    return null;
  }

  ({String email, Uint8List look})? _emailOf(Object? raw) {
    if (raw is! String) return null;
    final e = moNormalizeEmail(raw);
    if (!moEmailLooksValid(e)) return null;
    return (email: e, look: keys.look(e));
  }

  // ------------------------------------------------------------------ 注册

  /// 一律 202：没注册过的发验证码，注册过的发「直接登录就行」。密码照样算一遍散列、照样记一个验证码，快慢一样。
  ///
  /// 回一张票，填验证码时要带上：建号用的是同一张票的密码和昵称。别人拿这个邮箱也点了注册，动不了我这张。
  /// 重发时带着原来的票，回的还是那张：发出去了就换成新码，超了限次没发的，上一封信里的码照样能用。
  Future<Response> _register(Request req, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final e = _emailOf(b['email']);
    if (e == null) return _badEmail();
    if (!moPasswordOk(b['password'])) return _badPassword();
    final nickname = moCheckNickname(b['nickname']);
    if (nickname == null) return _badNickname();
    final limited = _attempt(ip);
    if (limited != null) return limited;
    return _hashing(() async {
      final hash = await hasher.hash(b['password'] as String);
      final given = b['ticket'];
      final ticket = given is String && _ticket.hasMatch(given) ? given : moNewToken();
      store.transaction(() {
        final payload = keys.encrypt(jsonEncode({'email': e.email, 'nickname': nickname, 'pass': hash}));
        if (!_mayMail(e.look, ip)) {
          // 重发之前改过密码、昵称的，照新的算。
          store.db.execute("UPDATE codes SET payload_enc = ? WHERE purpose = 'register' AND email_look = ? AND ticket_hash = ?",
              [payload, e.look, moTokenHash(ticket)]);
          return;
        }
        final code = _newCode('register', e.look, ticket: ticket, payload: payload);
        mail.add(store.userByLook(e.look) == null
            ? MoMail(e.email, MoMailKind.registerCode, code: code)
            : MoMail(e.email, MoMailKind.alreadyRegistered));
      });
      return _ok({'ok': true, 'ticket': ticket}, status: 202);
    });
  }

  static final _ticket = RegExp(r'^[A-Za-z0-9_\-]{43}$');

  Future<Response> _registerConfirm(Request req, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final e = _emailOf(b['email']);
    if (e == null) return _badEmail();
    final limited = _attempt(ip);
    if (limited != null) return limited;
    final ticket = b['ticket'];
    return store.transaction(() {
      final row = _checkCode('register', ip, b['code'], look: e.look, ticket: ticket is String ? ticket : '');
      if (row == null) return _badCode();
      store.db.execute("DELETE FROM codes WHERE purpose = 'register' AND email_look = ?", [e.look]);
      if (store.userByLook(e.look) != null) return _badCode();
      final p = jsonDecode(keys.decrypt(row['payload_enc'] as Uint8List)) as Map<String, Object?>;
      final id = store.addUser(
          uid: moNewAccountId(),
          emailEnc: keys.encrypt(e.email), look: e.look, passHash: p['pass'] as String, nickname: p['nickname'] as String, today: _today);
      return _loggedIn(id, b['platform'], status: 201);
    });
  }

  // ------------------------------------------------------------------ 登录

  Future<Response> _login(Request req, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final e = _emailOf(b['email']);
    final password = b['password'];
    if (e == null || password is! String || password.isEmpty || password.length > 1024) return _badCredentials();
    final limited = _attempt(ip) ?? _emailLocked(e.look);
    if (limited != null) return limited;
    return _hashing(() async {
      // 算散列的时候密码可能在别处改了：那就拿新的再核对一遍，旧密码登不上。
      for (var i = 0; i < 3; i++) {
        final user = store.userByLook(e.look);
        final stored = user?['pass_hash'] as String?;
        final r = await _verify(e.look, ip, password, stored);
        if (r.wait != null) return r.wait!;
        if (!r.ok || user == null) return _badCredentials();
        final renewed = hasher.outdated(stored!) ? await hasher.hash(password) : null;
        final id = user['id'] as int;
        final done = store.transaction(() {
          if (store.user(id)?['pass_hash'] != stored) return null;
          if (renewed != null) store.db.execute('UPDATE users SET pass_hash = ? WHERE id = ?', [renewed, id]);
          return _loggedIn(id, b['platform']);
        });
        if (done == null) continue;
        _rightPassword(e.look, ip);
        return done;
      }
      return _busy();
    });
  }

  Future<Response> _logout(Request req, Row user, Row session) async {
    store.db.execute('DELETE FROM sessions WHERE id = ?', [session['id']]);
    return _noContent();
  }

  Future<Response> _revokeOthers(Request req, Row user, Row session) async {
    store.dropSessions(user['id'] as int, keep: session['id'] as int);
    return _noContent();
  }

  // ------------------------------------------------------------------ 密码

  /// 一律 202；注册过的才发验证码。没注册过的也照样记一个，免得从快慢看出来。
  Future<Response> _forgot(Request req, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final e = _emailOf((body as Map<String, Object?>)['email']);
    if (e == null) return _badEmail();
    final limited = _attempt(ip);
    if (limited != null) return limited;
    store.transaction(() {
      final known = store.userByLook(e.look) != null;
      if (!_mayMail(e.look, ip, reset: true, real: known)) return;
      final code = _newCode('reset', e.look);
      if (known) mail.add(MoMail(e.email, MoMailKind.resetCode, code: code));
    });
    return _accepted();
  }

  /// 重设密码：全部电脑登出，这台用新凭证登录。
  Future<Response> _reset(Request req, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final e = _emailOf(b['email']);
    if (e == null) return _badEmail();
    if (!moPasswordOk(b['new_password'])) return _badPassword();
    final limited = _attempt(ip);
    if (limited != null) return limited;
    final row = store.transaction(() => _checkCode('reset', ip, b['code'], look: e.look));
    if (row == null) return _badCode();
    return _hashing(() async {
      final hash = await hasher.hash(b['new_password'] as String);
      return store.transaction(() {
        // 散列算完才用掉验证码：太忙回了 503 的，同一个码还能再填。同时填了两次的只有先到的算数。
        final used = store.one('DELETE FROM codes WHERE id = ? RETURNING id', [row['id']]) != null;
        final user = store.userByLook(e.look);
        if (!used || user == null) return _badCode();
        final id = user['id'] as int;
        store.db.execute('UPDATE users SET pass_hash = ? WHERE id = ?', [hash, id]);
        store.dropSessions(id);
        _newPassword(e.look, ip);
        return _loggedIn(id, b['platform']);
      });
    });
  }

  /// 改、换、删之前再填一次密码。错了算进这个邮箱的连错次数；填对的也限次：算散列费时间，别人登录也要排队。
  Future<Response?> _recheck(Row user, Object? password, String ip) async {
    final look = user['email_look'] as Uint8List, k = 'check:${user['id']}';
    final limited = _attempt(ip);
    if (limited != null) return limited;
    if (!_window(_perUser, k, _now, 3600, limits.checksPerUserPerHour, add: false)) return _tooMany(const Duration(minutes: 10));
    if (_perUser[k]!.where((t) => t > _now - 60).length >= limits.checksPerUserPerMinute) return _tooMany(const Duration(minutes: 1));
    _perUser[k]!.add(_now);
    // 没填、长得离谱的不用核对，也就不算猜了一次。
    if (password is! String || password.isEmpty || password.length > 1024) return _wrongPasswordReply();
    final r = await _verify(look, ip, password, user['pass_hash'] as String);
    if (r.wait != null) return r.wait;
    if (!r.ok) return _wrongPasswordReply();
    _rightPassword(look, ip);
    return null;
  }

  /// 改密码：除这台外全部登出。
  Future<Response> _password(Request req, Row user, Row session, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    if (!moPasswordOk(b['new_password'])) return _badPassword();
    return _hashing(() async {
      final wrong = await _recheck(user, b['password'], ip);
      if (wrong != null) return wrong;
      final hash = await hasher.hash(b['new_password'] as String);
      return store.transaction(() {
        final changed = _changed(req, user);
        if (changed != null) return changed;
        store.db.execute('UPDATE users SET pass_hash = ? WHERE id = ?', [hash, user['id']]);
        store.dropSessions(user['id'] as int, keep: session['id'] as int);
        return _noContent();
      });
    });
  }

  // ------------------------------------------------------------------ 换邮箱

  Future<Response> _email(Request req, Row user, Row session, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final e = _emailOf(b['new_email']);
    if (e == null) return _badEmail();
    return _hashing(() async {
      final wrong = await _recheck(user, b['password'], ip);
      if (wrong != null) return wrong;
      if (moSameBytes(e.look, user['email_look'] as Uint8List)) return _error(400, 'same_email', '和现在的邮箱一样');
      return store.transaction(() {
        final changed = _changed(req, user);
        if (changed != null) return changed;
        if (!_mayMail(e.look, ip)) return _accepted();
        if (store.userByLook(e.look) != null) {
          mail.add(MoMail(e.email, MoMailKind.emailTaken));
          return _accepted();
        }
        final code = _newCode('email', e.look, userId: user['id'] as int, payload: keys.encrypt(e.email));
        mail.add(MoMail(e.email, MoMailKind.emailCode, code: code));
        return _accepted();
      });
    });
  }

  Future<Response> _emailConfirm(Request req, Row user, Row session, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    final limited = _attempt(ip);
    if (limited != null) return limited;
    return store.transaction(() {
      final row = _checkCode('email', ip, (body as Map<String, Object?>)['code'], userId: user['id'] as int);
      if (row == null) return _badCode();
      store.db.execute('DELETE FROM codes WHERE id = ?', [row['id']]);
      final look = row['email_look'] as Uint8List;
      if (store.userByLook(look) != null) return _badCode();
      final oldEmail = keys.decrypt(user['email_enc'] as Uint8List);
      final newEmail = keys.decrypt(row['payload_enc'] as Uint8List);
      store.db.execute('UPDATE users SET email_enc = ?, email_look = ? WHERE id = ?', [keys.encrypt(newEmail), look, user['id']]);
      mail.add(MoMail(oldEmail, MoMailKind.emailChanged));
      return _noContent();
    });
  }

  // ------------------------------------------------------------------ 账号信息

  Future<Response> _me(Request req, Row user, Row session) async => _ok(_account(user, current: session['id'] as int));

  Future<Response> _rename(Request req, Row user, Row session) async {
    final body = await _body(req);
    if (body is Response) return body;
    final nickname = moCheckNickname((body as Map<String, Object?>)['nickname']);
    if (nickname == null) return _badNickname();
    store.db.execute('UPDATE users SET nickname = ? WHERE id = ?', [nickname, user['id']]);
    return _noContent();
  }

  /// 只记关联的是哪个 Bangumi 用户（编号）。令牌只在每台电脑上，这里不收。
  Future<Response> _linkBangumi(Request req, Row user, Row session) async {
    final body = await _body(req);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final id = b['user_id'];
    if (b.length != 1 || id is! int || id < 1 || id > moMaxBangumiId) return _bad('user_id 要是 Bangumi 的用户编号，别的不收');
    store.db.execute('UPDATE users SET bangumi_uid = ? WHERE id = ?', [id, user['id']]);
    return _noContent();
  }

  Future<Response> _unlinkBangumi(Request req, Row user, Row session) async {
    store.db.execute('UPDATE users SET bangumi_uid = NULL WHERE id = ?', [user['id']]);
    return _noContent();
  }

  // ------------------------------------------------------------------ 同步

  Map<String, Object?> _item(Row r) => {
        'subject_id': r['subject_id'],
        'field': r['field'],
        'value': jsonDecode(r['value'] as String),
        'changed_at': r['changed_at'],
      };

  /// 版本号大于 since 的记录，按版本号排。`more` 为真时拿回来的 version 当下一次的 since。
  Future<Response> _pull(Request req, Row user, Row session) async {
    if (!_window(_perUser, 'pull:${user['id']}', _now, 60, limits.pullsPerMinute)) return _tooMany(const Duration(minutes: 1));
    final q = req.url.queryParameters;
    final since = int.tryParse(q['since'] ?? '0');
    final limit = int.tryParse(q['limit'] ?? '500');
    if (since == null || since < 0) return _bad('since 要是不小于 0 的整数');
    if (limit == null || limit < 1 || limit > 1000) return _bad('limit 要在 1–1000 之间');
    final rows = store.db.select(
        'SELECT subject_id, field, value, changed_at, version FROM records WHERE user_id = ? AND version > ? ORDER BY version LIMIT ?',
        [user['id'], since, limit + 1]);
    final more = rows.length > limit;
    final page = more ? rows.take(limit).toList() : rows.toList();
    final version = more ? page.last['version'] as int : user['version'] as int;
    return _ok({
      'epoch': store.epoch,
      'version': version,
      'more': more,
      'items': [for (final r in page) _item(r)],
    });
  }

  /// 收客户端发来的改动。同一条比改的时间，新的留；没写进去的（服务器上的更新）回给客户端。
  /// 会超过 [MoAccountLimits.maxRecords] 的一批整个不收；只改已经有的照收。
  Future<Response> _push(Request req, Row user, Row session) async {
    if (!_window(_perUser, 'changes:${user['id']}', _now, 60, limits.changesPerMinute)) return _tooMany(const Duration(minutes: 1));
    final body = await _body(req, maxBytes: limits.maxChangeBodyBytes);
    if (body is Response) return body;
    final b = body as Map<String, Object?>;
    final raw = b['items'];
    if (raw is! List || raw.isEmpty) return _bad('缺少 items');
    if (raw.length > limits.maxChangeItems) return _bad('items 一次最多 ${limits.maxChangeItems} 条');
    final latest = _clock().add(limits.futureSlack).millisecondsSinceEpoch;
    final items = <({int subject, String field, Object? value, int at})>[];
    for (var i = 0; i < raw.length; i++) {
      final it = raw[i];
      if (it is! Map) return _bad('items[$i] 要是对象');
      final subject = it['subject_id'], field = it['field'], at = it['changed_at'];
      if (it.keys.any((k) => !const {'subject_id', 'field', 'value', 'changed_at'}.contains(k))) return _bad('items[$i] 有多余的字段');
      if (subject is! int || subject < 1 || subject > moMaxBangumiId) return _bad('items[$i].subject_id 要是 Bangumi 的条目编号');
      if (field is! String || !moFieldOk(field)) return _bad('items[$i].field 只能是 status、rating、progress、ep:<集编号>');
      if (at is! int || at < 0) return _bad('items[$i].changed_at 要是毫秒时间');
      if (!it.containsKey('value')) return _bad('items[$i] 缺少 value');
      final Object? value;
      try {
        value = moCheckRecordValue(field, it['value']);
      } on FormatException {
        return _bad('items[$i].value 不对');
      }
      items.add((subject: subject, field: field, value: value, at: at > latest ? _clock().millisecondsSinceEpoch : at));
    }
    final rejected = <Map<String, Object?>>[];
    final id = user['id'] as int;
    final int version;
    try {
      version = store.transaction(() {
        final before = store.recordCount(id);
        for (final it in items) {
          final kept = store.putRecord(id, it.subject, it.field, it.value, it.at);
          if (kept != null) {
            rejected.add({'subject_id': it.subject, 'field': it.field, 'value': jsonDecode(kept.value), 'changed_at': kept.changedAt});
          }
        }
        final after = store.recordCount(id);
        if (after > before && after > limits.maxRecords) throw const _RecordsFull();
        return store.user(id)!['version'] as int;
      });
    } on _RecordsFull {
      return _error(409, 'records_full', '账号里的记录满了，最多 ${limits.maxRecords} 条');
    }
    return _ok({'epoch': store.epoch, 'version': version, 'rejected': rejected});
  }

  // ------------------------------------------------------------------ 导出、注销

  Future<Response> _export(Request req, Row user, Row session) async {
    if (!_window(_perUser, 'export:${user['id']}', _now, 3600, limits.exportsPerHour)) return _tooMany(const Duration(minutes: 10));
    final head = '{"exported_on":${jsonEncode(_today)},"account":${jsonEncode(_account(user, current: session['id'] as int))},"records":[';
    Stream<List<int>> body() async* {
      yield utf8.encode(head);
      var first = true;
      for (final rows in store.recordPages(user['id'] as int)) {
        yield utf8.encode('${first ? '' : ','}${[for (final r in rows) jsonEncode(_item(r))].join(',')}');
        first = false;
        // 一页一页之间让别的请求先过
        await Future<void>.delayed(Duration.zero);
      }
      yield utf8.encode(']}');
    }

    return Response.ok(body(), headers: {..._jsonHeaders, 'content-disposition': 'attachment; filename="moduo-account-$_today.json"'});
  }

  /// 注销：再填一次密码，当场删光。各台的凭证哈希留 [MoAccountLimits.goneFor]，只为回答「已注销」；
  /// 账号编号在注销名单里留 [MoAccountLimits.deletedKept]，只为恢复备份时再删一遍。
  Future<Response> _delete(Request req, Row user, Row session, String ip) async {
    final body = await _body(req);
    if (body is Response) return body;
    return _hashing(() async {
      final wrong = await _recheck(user, (body as Map<String, Object?>)['password'], ip) ?? _changed(req, user);
      if (wrong != null) return wrong;
      store.closeAccount(user, now: _now, until: _now + limits.goneFor.inSeconds);
      return _noContent();
    });
  }
}
