/// Per-IP token buckets. IPs live only in memory and are dropped after
/// [idle] without requests; nothing here is written anywhere.
library;

import 'dart:io';

class MoRateLimits {
  const MoRateLimits({
    this.searchPerMinute = 60,
    this.otherPerMinute = 300,
    this.matchPerMinute = 600,
    this.otherClientDivisor = 4,
    this.idle = const Duration(minutes: 10),
  });

  /// `POST /v1/search` per IP per minute.
  final int searchPerMinute;

  /// Every other endpoint per IP per minute.
  final int otherPerMinute;

  /// 认番（`/v1/match`、`/v1/match/batch`）每个 IP 每分钟最多几组。批量的一组算一次。一组在服务端里大约是
  /// 三次搜索加几次读章节，但都在进程里；客户端第一次认一个一百来组的库能在一分钟里认完。
  final int matchPerMinute;

  /// Requests whose User-Agent is not `Moduo/<version>` get the limits divided by this (a weak
  /// distinction only: the header is easy to fake).
  final int otherClientDivisor;
  final Duration idle;
}

enum MoLimitClass { search, other, match }

class _Bucket {
  _Bucket(this.tokens, this.at);
  double tokens;
  DateTime at;
}

/// The key one household is counted under: an IPv4 address as it is, an IPv6 address by its first 64
/// bits (one connection gets at least that many addresses to pick from).
String moIpKey(String ip) {
  final a = InternetAddress.tryParse(ip);
  if (a == null || a.type != InternetAddressType.IPv6) return ip;
  final b = a.rawAddress;
  if (b.take(10).every((x) => x == 0) && b[10] == 0xFF && b[11] == 0xFF) return b.skip(12).join('.');
  return [for (var i = 0; i < 8; i += 2) (b[i] << 8 | b[i + 1]).toRadixString(16)].join(':');
}

class MoRateLimiter {
  MoRateLimiter(this.limits, {DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final MoRateLimits limits;
  final DateTime Function() _clock;
  final Map<String, _Bucket> _buckets = {};
  DateTime? _lastSweep;

  /// Number of IPs currently remembered (for tests).
  int get trackedKeys => _buckets.length;

  /// Takes a token. Returns null when allowed, or how long to wait (for `Retry-After`).
  Duration? take(String ip, MoLimitClass kind, {required bool moduoClient}) {
    final now = _clock();
    _sweep(now);
    final capacity = _capacity(kind, moduoClient);
    final rate = capacity / 60; // tokens per second
    final key = '${kind.name}|${moduoClient ? 'm' : 'o'}|$ip';
    final b = _buckets.putIfAbsent(key, () => _Bucket(capacity, now));
    final elapsed = now.difference(b.at).inMicroseconds / 1e6;
    b.tokens = (b.tokens + elapsed * rate).clamp(-capacity, capacity).toDouble();
    b.at = now;
    if (b.tokens >= 1) {
      b.tokens -= 1;
      return null;
    }
    final seconds = ((1 - b.tokens) / rate).ceil();
    return Duration(seconds: seconds < 1 ? 1 : seconds);
  }

  /// Takes [n] more tokens after the fact, for a request that turned out to be expensive. The bucket
  /// may go below zero, down to one minute's worth: the next requests wait until it has filled up.
  void charge(String ip, MoLimitClass kind, int n, {required bool moduoClient}) {
    final b = _buckets['${kind.name}|${moduoClient ? 'm' : 'o'}|$ip'];
    if (b == null || n <= 0) return;
    final capacity = _capacity(kind, moduoClient);
    b.tokens = (b.tokens - n).clamp(-capacity, capacity).toDouble();
  }

  double _capacity(MoLimitClass kind, bool moduoClient) {
    final perMinute = switch (kind) {
      MoLimitClass.search => limits.searchPerMinute,
      MoLimitClass.match => limits.matchPerMinute,
      MoLimitClass.other => limits.otherPerMinute,
    };
    return (moduoClient ? perMinute : perMinute / limits.otherClientDivisor).clamp(1, double.infinity).toDouble();
  }

  void _sweep(DateTime now) {
    final last = _lastSweep;
    if (last != null && now.difference(last) < const Duration(minutes: 1)) return;
    _lastSweep = now;
    _buckets.removeWhere((_, b) => now.difference(b.at) > limits.idle);
  }
}
