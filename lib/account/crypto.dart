/// 账号用到的密码学：邮箱加密和查找值、验证码和登录凭证的哈希、密码散列。
///
/// - 主钥匙 32 字节，放在库外面的文件里；加密邮箱、算查找值、算验证码各用一把子钥匙，用 HKDF 派生。
/// - 邮箱：AES-256-GCM，每条随机 nonce，开头一个字节是钥匙编号（以后换钥匙用）。
/// - 查找值：HMAC-SHA256(规范化的邮箱)，同一个邮箱总是同一个值，库里有唯一索引。
/// - 登录凭证：32 字节随机数，库里只存 SHA-256。
/// - 密码：Argon2id，写成 PHC 串，参数在串里；同时算的有上限，在单独的 isolate 里算。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;
import 'package:cryptography/cryptography.dart' show Argon2id, SecretBox, SecretKey, SecretKeyData, Mac;
import 'package:cryptography/dart.dart' show DartAesGcm;

import 'key_file.dart';

final _random = Random.secure();

Uint8List moRandomBytes(int n) => Uint8List.fromList([for (var i = 0; i < n; i++) _random.nextInt(256)]);

/// 规范化：去掉首尾空白，整个改小写。不去点、不去加号：那是个别邮箱服务商的规矩。
String moNormalizeEmail(String email) => email.trim().toLowerCase();

/// 粗查格式：一个 @，两边不空，域名里有点，没有空白，最长 254。
bool moEmailLooksValid(String email) => email.length <= 254 && RegExp(r'^[^@\s]+@[^@\s.]+(\.[^@\s.]+)+$').hasMatch(email);

class MoAccountKeys {
  MoAccountKeys._(this._enc, this._look, this._code);

  /// 现在用的钥匙编号，写在每条密文开头。
  static const keyId = 1;

  final SecretKeyData _enc;
  final List<int> _look;
  final List<int> _code;

  factory MoAccountKeys(List<int> master) {
    if (master.length != 32) throw ArgumentError('主钥匙要 32 字节');
    return MoAccountKeys._(SecretKeyData(_hkdf(master, 'moduo account email enc v1')), _hkdf(master, 'moduo account email lookup v1'),
        _hkdf(master, 'moduo account code v1'));
  }

  /// 从文件读主钥匙。文件不在、长度不对、别的用户也能读就报错，不自己生成：生成要由人来做，另存一份。
  static MoAccountKeys load(File file, {int? mode}) {
    final problem = moKeyFileProblem(file, mode: mode);
    if (problem != null) throw StateError(problem);
    final b = file.readAsBytesSync();
    if (b.length != 32) throw StateError('账号钥匙文件要正好 32 字节');
    return MoAccountKeys(b);
  }

  /// RFC 5869，盐为空（主钥匙本身是随机的），只取 32 字节。
  static List<int> _hkdf(List<int> master, String info) {
    final prk = c.Hmac(c.sha256, List<int>.filled(32, 0)).convert(master).bytes;
    return c.Hmac(c.sha256, prk).convert([...utf8.encode(info), 1]).bytes;
  }

  static final _aes = DartAesGcm.with256bits();

  Uint8List encrypt(String text) {
    final box = _aes.encryptSync(utf8.encode(text), secretKeyData: _enc);
    return Uint8List.fromList([keyId, ...box.nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  String decrypt(Uint8List data) {
    if (data.isEmpty || data[0] != keyId) throw StateError('不认识的钥匙编号');
    final nonce = data.sublist(1, 13), mac = data.sublist(data.length - 16), ct = data.sublist(13, data.length - 16);
    return utf8.decode(_aes.decryptSync(SecretBox(ct, nonce: nonce, mac: Mac(mac)), secretKeyData: _enc));
  }

  /// 邮箱的查找值。传进来的要先规范化。
  Uint8List look(String normalizedEmail) =>
      Uint8List.fromList(c.Hmac(c.sha256, _look).convert(utf8.encode(normalizedEmail)).bytes);

  /// 验证码只存这个：和用途、邮箱绑在一起，换个用途或邮箱就对不上。
  Uint8List codeHash(String purpose, List<int> look, String code) =>
      Uint8List.fromList(c.Hmac(c.sha256, _code).convert([...utf8.encode('$purpose:'), ...look, ...utf8.encode(':$code')]).bytes);
}

/// 6 位数字，均匀。
String moNewCode() => (_random.nextInt(1000000)).toString().padLeft(6, '0');

/// 账号编号：16 字节随机数，base64url 不带等号（22 个字符）。注册时生成，之后不变；不从邮箱算。
String moNewAccountId() => base64Url.encode(moRandomBytes(16)).replaceAll('=', '');

/// 账号库的标记：16 字节随机数，base64url 不带等号（22 个字符）。只比相等，没有别的意思。
String moNewEpoch() => base64Url.encode(moRandomBytes(16)).replaceAll('=', '');

/// 登录凭证：32 字节随机数，base64url 不带等号（43 个字符）。
String moNewToken() => base64Url.encode(moRandomBytes(32)).replaceAll('=', '');

Uint8List moTokenHash(String token) => Uint8List.fromList(c.sha256.convert(utf8.encode(token)).bytes);

/// 两段字节等长逐个比，不提前退出。
bool moSameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

// ---------------------------------------------------------------------- 密码

class MoArgonParams {
  const MoArgonParams({this.memory = 19456, this.iterations = 2, this.parallelism = 1});

  /// 1 KiB 的块数。默认是 OWASP 给 Argon2id 的最低档：19 MiB、2 遍、1 路。
  final int memory;
  final int iterations;
  final int parallelism;

  @override
  bool operator ==(Object o) => o is MoArgonParams && o.memory == memory && o.iterations == iterations && o.parallelism == parallelism;
  @override
  int get hashCode => Object.hash(memory, iterations, parallelism);
}

/// 密码太多人同时算时说一声，接口回 503。
class MoHasherBusy implements Exception {
  const MoHasherBusy();
}

class MoPasswordHasher {
  MoPasswordHasher({this.params = const MoArgonParams(), this.running = 2, this.waiting = 8, this.inIsolate = true});

  final MoArgonParams params;

  /// 同时算几个；再多的排队，队也满了就 [MoHasherBusy]。
  final int running;
  final int waiting;

  /// 测试里可以关掉，省得每次起 isolate。
  final bool inIsolate;

  int _active = 0;
  final _queue = <Completer<void>>[];

  Future<T> _slot<T>(Future<T> Function() body) async {
    if (_active >= running) {
      if (_queue.length >= waiting) throw const MoHasherBusy();
      final w = Completer<void>();
      _queue.add(w);
      await w.future;
    } else {
      _active++;
    }
    try {
      return await body();
    } finally {
      if (_queue.isNotEmpty) {
        _queue.removeAt(0).complete();
      } else {
        _active--;
      }
    }
  }

  static Future<List<int>> _raw(List<int> password, List<int> salt, MoArgonParams p) async {
    final a = Argon2id(parallelism: p.parallelism, memory: p.memory, iterations: p.iterations, hashLength: 32);
    final k = await a.deriveKey(secretKey: SecretKey(password), nonce: salt);
    return k.extractBytes();
  }

  Future<List<int>> _compute(String password, List<int> salt, MoArgonParams p) => _slot(() {
        final pw = utf8.encode(password);
        return inIsolate ? Isolate.run(() => _raw(pw, salt, p)) : _raw(pw, salt, p);
      });

  static String _b64(List<int> b) => base64.encode(b).replaceAll('=', '');
  static List<int> _unb64(String s) => base64.decode(s.padRight((s.length + 3) ~/ 4 * 4, '='));

  /// `$argon2id$v=19$m=19456,t=2,p=1$<盐>$<散列>`
  Future<String> hash(String password) async {
    final salt = moRandomBytes(16);
    final h = await _compute(password, salt, params);
    return '\$argon2id\$v=19\$m=${params.memory},t=${params.iterations},p=${params.parallelism}\$${_b64(salt)}\$${_b64(h)}';
  }

  static final _phc = RegExp(r'^\$argon2id\$v=19\$m=(\d+),t=(\d+),p=(\d+)\$([A-Za-z0-9+/]+)\$([A-Za-z0-9+/]+)$');

  /// 对不对；[stored] 为 null（没有这个邮箱）时照样算一遍，耗时和有这个邮箱时一样。
  Future<bool> verify(String password, String? stored) async {
    final m = stored == null ? null : _phc.firstMatch(stored);
    if (m == null) {
      await _compute(password, List<int>.filled(16, 0), params);
      return false;
    }
    final p = MoArgonParams(memory: int.parse(m[1]!), iterations: int.parse(m[2]!), parallelism: int.parse(m[3]!));
    final h = await _compute(password, _unb64(m[4]!), p);
    return moSameBytes(h, _unb64(m[5]!));
  }

  /// 存的串参数比现在的旧：登录成功后换成新参数。
  bool outdated(String stored) {
    final m = _phc.firstMatch(stored);
    if (m == null) return true;
    return MoArgonParams(memory: int.parse(m[1]!), iterations: int.parse(m[2]!), parallelism: int.parse(m[3]!)) != params;
  }
}
