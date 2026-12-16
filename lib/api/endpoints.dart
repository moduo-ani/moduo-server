/// The signed address list in `/v1/meta`: which addresses clients
/// may use for the API and the images, signed offline with an Ed25519 key that never lives on the
/// server. The server only hands out the signed blob; clients verify it with the public key built
/// into them and fall back from one address to the next.
///
/// ```json
/// "endpoints": {
///   "key_id": "moduo-2026",
///   "payload": "<base64 of the UTF-8 JSON below>",
///   "signature": "<base64 Ed25519 signature over those payload bytes>"
/// }
/// payload: {"version": 3, "issued_at": "…Z", "expires_at": "…Z",
///           "api": ["https://api.example.com", …], "images": ["https://img.example.com", …]}
/// ```
///
/// Signing the exact bytes (instead of a re-serialized object) keeps both sides free of JSON
/// canonicalization rules.
library;

import 'dart:convert';

import 'package:cryptography/cryptography.dart';

final _ed25519 = Ed25519();

/// Checks the payload fields; returns problems (empty when fine).
List<String> moEndpointsProblems(Map<String, Object?> payload) {
  final p = <String>[];
  if (payload['version'] is! int || (payload['version'] as int) < 1) p.add('version 要是正整数');
  for (final k in ['issued_at', 'expires_at']) {
    if (payload[k] is! String || DateTime.tryParse(payload[k] as String) == null) p.add('$k 要是 ISO 时间');
  }
  for (final k in ['api', 'images']) {
    final list = payload[k];
    if (list is! List || (k == 'api' && list.isEmpty)) {
      p.add('$k 要是地址列表${k == 'api' ? '（至少一个）' : ''}');
      continue;
    }
    for (final u in list) {
      final uri = u is String ? Uri.tryParse(u) : null;
      if (uri == null || uri.scheme != 'https' || uri.host.isEmpty || uri.hasQuery || uri.hasFragment) p.add('$k 里的 $u 不是 https 地址');
    }
  }
  return p;
}

/// Signs [payload] with the 32-byte Ed25519 [seed].
Future<Map<String, Object?>> moSignEndpoints(Map<String, Object?> payload, List<int> seed, String keyId) async {
  final problems = moEndpointsProblems(payload);
  if (problems.isNotEmpty) throw FormatException(problems.join('；'));
  final bytes = utf8.encode(jsonEncode(payload));
  final key = await _ed25519.newKeyPairFromSeed(seed);
  final sig = await _ed25519.sign(bytes, keyPair: key);
  return {'key_id': keyId, 'payload': base64.encode(bytes), 'signature': base64.encode(sig.bytes)};
}

/// The public key of [seed] (base64), for building into clients.
Future<String> moPublicKeyOf(List<int> seed) async {
  final key = await _ed25519.newKeyPairFromSeed(seed);
  return base64.encode((await key.extractPublicKey()).bytes);
}

/// Verifies a signed list against [publicKeys] (key id → base64 public key). Returns the payload,
/// or null when the shape, key or signature is wrong.
Future<Map<String, Object?>?> moVerifyEndpoints(Object? signed, Map<String, String> publicKeys) async {
  if (signed is! Map) return null;
  final keyId = signed['key_id'], payload = signed['payload'], signature = signed['signature'];
  if (keyId is! String || payload is! String || signature is! String) return null;
  final pub = publicKeys[keyId];
  if (pub == null) return null;
  try {
    final bytes = base64.decode(payload);
    final ok = await _ed25519.verify(bytes,
        signature: Signature(base64.decode(signature), publicKey: SimplePublicKey(base64.decode(pub), type: KeyPairType.ed25519)));
    if (!ok) return null;
    final j = jsonDecode(utf8.decode(bytes));
    return j is Map<String, Object?> && moEndpointsProblems(j).isEmpty ? j : null;
  } on FormatException {
    return null;
  }
}

/// Reads a signed list file for `--endpoints` (shape only; the server cannot verify — it has no
/// reason to hold the public key, and must never hold the private one).
Map<String, Object?> moReadSignedEndpoints(String text) {
  final j = jsonDecode(text);
  if (j is! Map<String, Object?> || j['key_id'] is! String || j['payload'] is! String || j['signature'] is! String) {
    throw const FormatException('地址表文件要有 key_id、payload、signature');
  }
  return {'key_id': j['key_id'], 'payload': j['payload'], 'signature': j['signature']};
}
