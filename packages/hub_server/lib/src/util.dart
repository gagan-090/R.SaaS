import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

final _rng = Random.secure();

int _lastMs = -1;
int _seq = 0;

/// RFC 9562 UUIDv7 — time-ordered ids for every hub row and outbox event. Monotonic within a process:
/// ids minted in the same millisecond use a 12-bit counter (method 1, §6.2), so creation order = sort order.
String uuidv7([DateTime? now]) {
  var ms = (now ?? DateTime.now()).millisecondsSinceEpoch;
  if (ms <= _lastMs) {
    ms = _lastMs;
    _seq++;
    if (_seq > 0xfff) {
      ms = ++_lastMs;
      _seq = 0;
    }
  } else {
    _seq = _rng.nextInt(0x400); // random start leaves room to count up
  }
  _lastMs = ms;
  final b = Uint8List(16);
  for (var i = 0; i < 6; i++) {
    b[i] = (ms >> (8 * (5 - i))) & 0xff;
  }
  for (var i = 8; i < 16; i++) {
    b[i] = _rng.nextInt(256);
  }
  b[6] = 0x70 | ((_seq >> 8) & 0x0f);
  b[7] = _seq & 0xff;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// Hybrid logical clock (multi-floor sync): `<UTC time to the ms>-<4-digit counter>-<node>`, e.g.
/// `2026-11-30T10:31:22.120Z-0003-9f2c41ab`. Never goes backwards on one main device, moves past every clock it has
/// seen from others, and sorting the strings sorts the events (ties broken by node).
class Hlc {
  Hlc(this.node, {DateTime Function()? clock}) : _clock = clock ?? DateTime.now;
  final String node;
  final DateTime Function() _clock;
  int _ms = 0;
  int _c = 0;

  static final _re = RegExp(r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z)-(\d{4})-');

  static ({int ms, int c})? parse(String s) {
    final m = _re.firstMatch(s);
    if (m == null) return null;
    return (ms: DateTime.parse(m[1]!).millisecondsSinceEpoch, c: int.parse(m[2]!));
  }

  String _format() {
    if (_c > 9999) {
      _ms++;
      _c = 0;
    }
    return '${DateTime.fromMillisecondsSinceEpoch(_ms, isUtc: true).toIso8601String()}-${_c.toString().padLeft(4, '0')}-$node';
  }

  /// The clock of a new local event.
  String now() {
    final p = _clock().millisecondsSinceEpoch;
    if (p > _ms) {
      _ms = p;
      _c = 0;
    } else {
      _c++;
    }
    return _format();
  }

  /// Another main device's event arrived: later local events sort after it.
  void receive(String remote) {
    final r = parse(remote);
    if (r == null) return;
    final p = _clock().millisecondsSinceEpoch;
    final m = [p, _ms, r.ms].reduce(max);
    if (m == _ms && m == r.ms) {
      _c = max(_c, r.c) + 1;
    } else if (m == _ms) {
      _c++;
    } else if (m == r.ms) {
      _c = r.c + 1;
    } else {
      _c = 0;
    }
    _ms = m;
  }
}

/// A pass signed by a main device with the branch key all the branch's main devices share (HMAC-SHA256):
/// `<base64url claims>.<base64url mac>`. Claims always carry `t` (type), `b` (branch) and `exp` (ISO time).
String signPass(String key, Map<String, Object?> claims) {
  final body = base64Url.encode(utf8.encode(jsonEncode(claims))).replaceAll('=', '');
  final mac = Hmac(sha256, utf8.encode(key)).convert(utf8.encode(body)).bytes;
  return '$body.${base64Url.encode(mac).replaceAll('=', '')}';
}

/// The claims of a valid, unexpired pass of [type] for [branchId], else null.
Map<String, Object?>? verifyPass(String key, String? pass, String type, String branchId, DateTime now) {
  final parts = (pass ?? '').split('.');
  if (parts.length != 2) return null;
  final want = base64Url.encode(Hmac(sha256, utf8.encode(key)).convert(utf8.encode(parts[0])).bytes).replaceAll('=', '');
  if (!constantTimeEquals(want, parts[1])) return null;
  try {
    final c = (jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[0])))) as Map).cast<String, Object?>();
    if (c['t'] != type || c['b'] != branchId || !DateTime.parse('${c['exp']}').isAfter(now)) return null;
    return c;
  } catch (_) {
    return null;
  }
}

bool constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return d == 0;
}

String sha256Hex(String s) => sha256.convert(utf8.encode(s)).toString();

String randomToken([int bytes = 32]) => base64Url.encode(List<int>.generate(bytes, (_) => _rng.nextInt(256))).replaceAll('=', '');

/// Six-digit one-time code (pairing).
String randomDigits(int n) => List.generate(n, (_) => _rng.nextInt(10)).join();

String nowIso([DateTime? t]) => (t ?? DateTime.now()).toUtc().toIso8601String();

class HubError implements Exception {
  HubError(this.status, this.code, this.message);
  final int status;
  final String code;
  final String message;
  Map<String, Object> toJson() => {'statusCode': status, 'code': code, 'message': message};
  @override
  String toString() => 'HubError($status $code): $message';
}

HubError badRequest(String code, String m) => HubError(400, code, m);
HubError unauthorized([String code = 'unauthorized', String m = 'Unauthorized']) => HubError(401, code, m);
HubError forbidden(String code, String m) => HubError(403, code, m);
HubError notFound(String what) => HubError(404, 'not_found', '$what not found');
HubError conflict(String code, String m) => HubError(409, code, m);
