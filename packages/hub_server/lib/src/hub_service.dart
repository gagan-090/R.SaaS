import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:rsaas_core/rsaas_core.dart';

import 'db.dart';
import 'license.dart';
import 'permissions.dart';
import 'pin.dart';
import 'printing.dart';
import 'util.dart';

/// Who is acting: a paired device plus (for staff actions) a signed-in user.
class Actor {
  const Actor({required this.deviceId, this.userId, this.permissions = const {}});
  final String deviceId;
  final String? userId;
  final Set<String> permissions;

  String get id => userId ?? 'device:$deviceId';
  void require(String permission) {
    if (!permissions.contains(permission)) throw forbidden('missing_permission', 'Missing permission: $permission');
  }
}

class HubConfig {
  const HubConfig({
    required this.branchId,
    required this.branchCode,
    required this.licensePublicKey,
    this.discountReasonAboveBp = 1000,
    this.utcOffset = const Duration(hours: 5, minutes: 30),
  });
  final String branchId;
  final String branchCode;

  /// Cloud LICENSE_PUBLIC_KEY (SPKI DER base64) — verifies license tokens offline.
  final String licensePublicKey;

  /// Discounts above this percentage (basis points) need a reason (Chef's Defaults: 10%).
  final int discountReasonAboveBp;

  /// Local time printed on KOTs and bills (IST by default; the hub clock itself stays UTC).
  final Duration utcOffset;
}

/// Result of a print request: sent to the thermal printer, or a PDF to show/save (no printer, or it was unreachable).
class PrintOutcome {
  PrintOutcome({required this.status, required this.copyNo, this.target, this.error, this.pdf});
  final String status; // printed | pdf
  final int copyNo;
  final String? target;
  final String? error;
  final Uint8List? pdf;
  bool get reprint => copyNo > 1;
  Map<String, Object?> toJson() => {'status': status, 'copyNo': copyNo, 'reprint': reprint, 'target': target, if (error != null) 'error': error};
}

/// A change other terminals should see (sent over the WebSocket bus after the transaction commits).
class HubEvent {
  HubEvent(this.type, this.data) : eventId = uuidv7(), at = nowIso();
  final String eventId;
  final String type;
  final String at;
  final Map<String, Object?> data;
  Map<String, Object?> toJson(String branchId) => {'event_id': eventId, 'type': type, 'branch_id': branchId, 'at': at, 'data': data};
}

/// Single writer for live operations in a branch. Every write runs in one SQLite transaction together with
/// its outbox event(s) and audit event, so the cloud receives exactly what happened, once.
class HubService {
  HubService(this.db, this.config, {DateTime Function()? clock, PrinterSender Function(PrinterSettings)? printerFor})
      : clock = clock ?? DateTime.now,
        printerFor = printerFor ?? ((p) => TcpPrinterSender(p.host, port: p.port)),
        _verifier = LicenseVerifier(config.licensePublicKey);

  final HubDatabase db;
  final HubConfig config;
  final DateTime Function() clock;
  final PrinterSender Function(PrinterSettings) printerFor;
  final LicenseVerifier _verifier;
  final _events = StreamController<HubEvent>.broadcast();
  Stream<HubEvent> get events => _events.stream;

  // ------------------------------------------------------------------ outbox, audit, events

  List<HubEvent>? _pending;

  /// Runs [fn] in a transaction; events raised inside are published only after commit.
  Future<T> _tx<T>(Future<T> Function() fn) async {
    final outer = _pending == null;
    if (outer) _pending = [];
    try {
      final r = await db.transaction(fn);
      if (outer) {
        for (final e in _pending!) {
          _events.add(e);
        }
      }
      return r;
    } finally {
      if (outer) _pending = null;
    }
  }

  void _raise(String type, Map<String, Object?> data) => _pending?.add(HubEvent(type, data));

  Future<void> _outbox(String entity, String entityId, String op, Map<String, Object?> payload) async {
    final h = await hubInfo();
    final envelope = {if (h['floorId'] != null) 'floorId': h['floorId'], if (h['deviceId'] != null) 'hubId': h['deviceId']};
    await db.execute(
      'INSERT INTO sync_outbox(event_id, entity, entity_id, op, payload, created_at, hlc) VALUES (?,?,?,?,?,?,?)',
      [uuidv7(), entity, entityId, op, jsonEncode({...envelope, ...payload, 'branchId': config.branchId}), nowIso(clock()), (await _hlc()).now()],
    );
  }

  // ------------------------------------------------------------------ floors (plan feature multi_floor_hub)

  Map<String, Object?>? _hubCache;
  Hlc? _hlcClock;

  /// This main device as the cloud knows it: its cloud id, its floor (null = every floor), floor code (bill / KOT
  /// series), whether it is the primary, and the other floors that have a main device of their own.
  Future<Map<String, Object?>> hubInfo() async => _hubCache ??= (jsonDecode(await db.getMeta('hub') ?? '{}') as Map).cast<String, Object?>();

  Future<Hlc> _hlc() async {
    if (_hlcClock case final c?) return c;
    final id = '${(await hubInfo())['deviceId'] ?? await db.getMeta('self_device_id') ?? 'hub'}';
    final c = Hlc(id.length > 8 ? id.substring(id.length - 8) : id, clock: clock);
    final last = await db.selectOne('SELECT max(hlc) AS h FROM sync_outbox');
    if (last?['h'] case final String h) c.receive(h);
    return _hlcClock = c;
  }

  /// Whether this main device writes for [floorId]: a floor's main device for its own floor only; a main device for every
  /// floor for each floor without a main device of its own. Without floors (takeaway) always.
  Future<bool> ownsFloor(String? floorId) async {
    if (floorId == null) return true;
    final h = await hubInfo();
    if (h['floorId'] case final String mine) return floorId == mine;
    return !((h['floorHubs'] as List?) ?? const []).any((x) => x is Map && x['floorId'] == floorId);
  }

  /// The owner made another device the main device (for this floor, or for every floor): this one keeps its own
  /// orders and keeps uploading them, but no new device may join it.
  Future<bool> retired() async => (await hubInfo())['isHub'] == false;

  Future<void> _notRetired() async {
    if (await retired()) {
      throw conflict('not_main_device', 'This device is no longer the main device. Open BhojMitra on the new main device and join that one.');
    }
  }

  Future<HubError> _otherFloor(String? floorId, [String doing = 'Orders here']) async {
    final f = floorId == null ? null : await db.selectOne('SELECT name FROM floors WHERE id = ?', [floorId]);
    return conflict('other_floor', '$doing belong to ${f?['name'] ?? 'another floor'}. Use a device joined to that floor\'s main device.');
  }

  Future<String?> _floorOfOrder(Map<String, Object?> o) async =>
      o['floor_id'] as String? ?? (o['table_id'] == null ? null : (await db.selectOne('SELECT floor_id FROM tables WHERE id = ?', [o['table_id']]))?['floor_id'] as String?);

  /// The order, if this main device may change it (its single writer is the main device of the order's floor).
  Future<Map<String, Object?>> _ownOrder(String id) async {
    final o = await _order(id);
    final floor = await _floorOfOrder(o);
    if (!await ownsFloor(floor)) throw await _otherFloor(floor);
    return o;
  }

  String kotLabel(Map<String, Object?> k) => k['series'] == null ? '${k['kot_no']}' : '${k['series']}-${k['kot_no']}';

  Future<void> _audit(Actor a, String action, {String? objectType, String? objectId, Object? before, Object? after, String? reason}) async {
    final id = uuidv7();
    final row = {
      'id': id, 'actor': a.id, 'action': action, 'objectType': objectType, 'objectId': objectId,
      'before': before, 'after': after, 'reason': reason, 'deviceId': a.deviceId, 'at': nowIso(clock()),
    };
    await db.execute(
      'INSERT INTO audit_events(id, actor, action, object_type, object_id, before_json, after_json, reason, device_id, at) VALUES (?,?,?,?,?,?,?,?,?,?)',
      [id, a.id, action, objectType, objectId, before == null ? null : jsonEncode(before), after == null ? null : jsonEncode(after), reason, a.deviceId, row['at']],
    );
    await _outbox('audit_event', id, 'create', row);
  }

  // ------------------------------------------------------------------ license (verified offline)

  Map<String, Object?>? _licenseCache;
  String? _licenseCacheToken;

  /// Saves a license token only if its signature verifies against the cloud key.
  Future<void> setLicenseToken(String token) async {
    final p = await _verifier.verify(token);
    if (p == null) throw forbidden('license_invalid', 'License token signature is invalid');
    await db.setMeta('license_token', token);
  }

  Future<({LicenseState state, List<String> features, Map<String, Object?>? payload})> license() async {
    final token = await db.getMeta('license_token');
    if (token == null) return (state: LicenseState.invalid, features: const <String>[], payload: null);
    if (token != _licenseCacheToken) {
      _licenseCache = await _verifier.verify(token);
      _licenseCacheToken = token;
    }
    final p = _licenseCache;
    return (state: licenseState(p, clock()), features: ((p?['features'] as List?) ?? const []).cast<String>(), payload: p);
  }

  /// Refuses gated actions when the signed token is invalid, lacks the flag, or is past expiry + grace (AC-02).
  Future<void> requireFeature(String flag) async {
    final l = await license();
    if (l.state == LicenseState.invalid) throw forbidden('license_invalid', 'No valid license on this hub');
    if (!l.features.contains(flag)) throw forbidden('feature_not_in_plan', 'Your plan does not include "$flag"');
    if (l.state == LicenseState.readOnly || l.state == LicenseState.notStarted) {
      throw forbidden('license_read_only', 'License expired: this hub is read-only until it is renewed');
    }
  }

  // ------------------------------------------------------------------ pairing & sessions

  /// One-time pairing code shown (with IP, port and cert fingerprint) as a QR code on the hub screen. Valid 10 minutes.
  Future<String> createPairingCode() async {
    final code = randomDigits(6);
    await db.execute('INSERT INTO pairing_codes(code_hash, expires_at) VALUES (?, ?)', [sha256Hex(code), nowIso(clock().add(const Duration(minutes: 10)))]);
    return code;
  }

  Future<Map<String, Object?>> claimPairing(String code, String name, String platform) => _tx(() async {
        final row = await db.selectOne('SELECT * FROM pairing_codes WHERE code_hash = ?', [sha256Hex(code)]);
        if (row == null || row['used_at'] != null || DateTime.parse(row['expires_at']! as String).isBefore(clock())) {
          throw unauthorized('invalid_pairing_code', 'Pairing code is invalid, used or expired');
        }
        await _notRetired();
        await _checkNewDevice(platform);
        await db.execute('UPDATE pairing_codes SET used_at = ? WHERE code_hash = ?', [nowIso(clock()), sha256Hex(code)]);
        return _addDevice(name, platform);
      });

  /// Plan rules for one more device: lan_hub (Professional+) and the devices-per-branch limit (the hub counts as one).
  Future<void> _checkNewDevice(String platform) async {
    if (!['windows', 'android', 'ios'].contains(platform)) throw badRequest('bad_platform', 'platform must be windows, android or ios');
    final l = await license();
    final paired = (await db.selectOne('SELECT count(*) AS n FROM devices WHERE revoked_at IS NULL'))!['n']! as int;
    final limit = (l.payload?['limits'] as Map?)?['devicesPerBranch'];
    if (!l.features.contains('lan_hub')) {
      throw forbidden('feature_not_in_plan', 'Your plan allows only the main device. Ask BhojMitra to upgrade to Professional to add more devices.');
    }
    if (limit is int && paired + 1 >= limit) throw forbidden('plan_limit', 'Device limit reached for this plan. Remove an old device in Hub & devices, or upgrade the plan.');
  }

  Future<Map<String, Object?>> _addDevice(String name, String platform, {String? userId}) async {
    final id = uuidv7();
    final token = randomToken();
    await db.execute('INSERT INTO devices(id, name, platform, token_hash, paired_at) VALUES (?,?,?,?,?)', [id, name, platform, sha256Hex(token), nowIso(clock())]);
    await _audit(Actor(deviceId: id, userId: userId), 'device.paired', objectType: 'device', objectId: id, after: {'name': name, 'platform': platform, if (userId != null) 'by': userId});
    final pass = await devicePass(id);
    return {'deviceId': id, 'deviceToken': token, 'branchId': config.branchId, if (pass != null) 'devicePass': pass};
  }

  /// Wrong PINs per email: 5 in a row lock that email out of device joining for 5 minutes (a 4-digit PIN must not
  /// be guessable from the Wi-Fi). In memory: a hub restart clears it, which is acceptable for a LAN-only door.
  final Map<String, (int, DateTime)> _joinFailures = {};

  /// A new device joins the main device with an employee's (or the owner's) email + POS PIN — no pairing code, works
  /// offline. The PIN is checked against the staff list last synced from the cloud.
  /// [preview]: only check the email + PIN and say who it is and their usual floor (the device picks which floor's
  /// main device to join when several answer); no device is added.
  Future<Map<String, Object?>> claimWithStaff(String email, String pin, String name, String platform, {bool preview = false}) => _tx(() async {
        final user = await _verifyStaff(email, pin);
        await _notRetired();
        if (preview) return {'user': user};
        await _checkNewDevice(platform);
        final d = await _addDevice(name, platform, userId: user['id']! as String);
        return {...d, 'user': user};
      });

  /// Checks an employee's email + PIN against the staff list last synced from the cloud (5 wrong PINs lock the email).
  /// [relayed] keeps its own counter: wrong PINs from the internet never lock the restaurant's own Wi-Fi join out.
  Future<Map<String, Object?>> _verifyStaff(String email, String pin, {bool relayed = false}) async {
    final key = email.trim().toLowerCase();
    final counter = '${relayed ? 'relay' : 'lan'}:$key';
    final f = _joinFailures[counter];
    if (f != null && f.$1 >= 5 && clock().isBefore(f.$2)) {
      throw HubError(429, 'too_many_attempts', 'Too many wrong PINs. Wait 5 minutes and try again.');
    }
    final u = key.isEmpty ? null : await db.selectOne('SELECT * FROM users WHERE email = ?', [key]);
    if (u == null || u['status'] != 'active' || u['pin_hash'] == null || !verifyArgon2(u['pin_hash']! as String, pin)) {
      final n = (f == null || clock().isAfter(f.$2) ? 0 : f.$1) + 1;
      _joinFailures[counter] = (n, clock().add(const Duration(minutes: 5)));
      throw unauthorized('invalid_credentials', 'Wrong email or PIN, or this person is not on this restaurant\'s staff list.');
    }
    _joinFailures.remove(counter);
    return {'id': u['id'], 'name': u['name'], 'assignedFloorId': u['assigned_floor_id']};
  }

  /// A phone with no Wi-Fi route to this main device asks to join through the cloud relay. Email + PIN are checked here
  /// first; the owner then approves or denies it on this main device, and the phone gets its token only after approval.
  /// In memory: a restart drops the pending requests and the phone asks again.
  final Map<String, _JoinRequest> _joinRequests = {};

  void _pruneJoinRequests() => _joinRequests.removeWhere((_, r) => clock().isAfter(r.expiresAt));

  Future<Map<String, Object?>> requestStaffJoin(String email, String pin, String name, String platform) => _tx(() async {
        _pruneJoinRequests();
        final user = await _verifyStaff(email, pin, relayed: true);
        await _notRetired();
        final uid = user['id']! as String;
        _joinRequests.removeWhere((_, r) => r.userId == uid && r.status == _JoinStatus.pending);
        if (_joinRequests.values.where((r) => r.status == _JoinStatus.pending).length >= 10) {
          throw HubError(429, 'too_many_requests', 'Too many devices are waiting for approval on the main device. Try again shortly.');
        }
        final r = _JoinRequest(uuidv7(), randomToken(), uid, user['name'] as String?, name, platform, clock().add(const Duration(minutes: 5)));
        _joinRequests[r.id] = r;
        // no secret in the event: events reach every connected device; the owner's list is staff.manage-only
        _events.add(HubEvent('pairing.request', const {}));
        return {'requestId': r.pollSecret, 'user': {'name': user['name']}, 'expiresAt': r.expiresAt.toIso8601String()};
      });

  /// The owner's approval list on this main device: who is asking and from which device.
  List<Map<String, Object?>> pendingJoinRequests() {
    _pruneJoinRequests();
    return [
      for (final r in _joinRequests.values)
        if (r.status == _JoinStatus.pending)
          {'requestId': r.id, 'deviceName': r.deviceName, 'platform': r.platform, 'userName': r.userName, 'expiresAt': r.expiresAt.toIso8601String()},
    ];
  }

  /// The owner approves (the device is added; the phone receives its token on its next poll) or denies a request.
  Future<Map<String, Object?>> decideJoinRequest(String id, {required bool approve}) => _tx(() async {
        _pruneJoinRequests();
        final r = _joinRequests[id];
        if (r == null || r.status != _JoinStatus.pending) throw HubError(404, 'not_found', 'This request is no longer waiting for approval');
        if (!approve) {
          r.status = _JoinStatus.denied;
          return {'status': 'denied'};
        }
        await _checkNewDevice(r.platform);
        final d = await _addDevice(r.deviceName, r.platform, userId: r.userId);
        r.status = _JoinStatus.approved;
        r.result = {...d, 'user': {'id': r.userId, 'name': r.userName}};
        return {'status': 'approved'};
      });

  /// The phone's poll, by its secret [pollSecret] (returned only to that phone): pending, denied, or approved. The token
  /// of an approved request is handed over once.
  Map<String, Object?>? joinRequestStatus(String pollSecret) {
    _pruneJoinRequests();
    final r = _joinRequests.values.where((x) => x.pollSecret == pollSecret).firstOrNull;
    if (r == null) return null;
    if (r.status == _JoinStatus.pending) return {'status': 'pending'};
    _joinRequests.remove(r.id);
    return r.status == _JoinStatus.approved ? {'status': 'approved', ...r.result!} : {'status': 'denied'};
  }

  /// Registers the hub's own device (no code needed — it is the hub). Returns its device token.
  Future<String> registerSelf(String name, String platform) async {
    final token = randomToken();
    final id = uuidv7();
    await db.execute('INSERT INTO devices(id, name, platform, token_hash, paired_at) VALUES (?,?,?,?,?)', [id, name, platform, sha256Hex(token), nowIso(clock())]);
    await db.setMeta('self_device_id', id);
    return token;
  }

  /// The hub's own POS keeps the token it got at setup; this marks which local device that is (for the device report).
  Future<void> markSelf(String token) async {
    final d = await db.selectOne('SELECT id FROM devices WHERE token_hash = ? AND revoked_at IS NULL', [sha256Hex(token)]);
    if (d != null) await db.setMeta('self_device_id', d['id']! as String);
  }

  /// The owner chose terminal [deviceId] in the console as the new main device: keep the one-time code for it (only
  /// that terminal can read it, see [promotionFor]) and tell the terminals, so it picks it up at once.
  Future<void> offerPromotion({required String requestId, required String deviceId, required String code, required String cloudUrl, required String expiresAt}) async {
    await db.setMeta('promotion', jsonEncode({'requestId': requestId, 'deviceId': deviceId, 'code': code, 'cloudUrl': cloudUrl, 'expiresAt': expiresAt}));
    _events.add(HubEvent('device.promote', {'deviceId': deviceId}));
  }

  /// The pending main-device offer for this terminal, or null.
  Future<Map<String, Object?>?> promotionFor(String deviceId) async {
    final raw = await db.getMeta('promotion');
    if (raw == null) return null;
    final p = jsonDecode(raw) as Map<String, Object?>;
    if (p['deviceId'] != deviceId || DateTime.parse('${p['expiresAt']}').isBefore(clock())) return null;
    return {'code': p['code'], 'cloudUrl': p['cloudUrl'], 'expiresAt': p['expiresAt']};
  }

  /// Every terminal on this hub with the person signed in on it (or last signed in) and their roles — sent to the
  /// cloud so the owner sees all their devices in the console. Spare "This hub" entries from earlier starts are left out.
  Future<List<Map<String, Object?>>> deviceReport() async {
    final self = await db.getMeta('self_device_id');
    final now = nowIso(clock());
    final out = <Map<String, Object?>>[];
    for (final d in await db.query('SELECT id, name, platform, paired_at FROM devices WHERE revoked_at IS NULL ORDER BY paired_at')) {
      final isSelf = d['id'] == self;
      final s = await db.selectOne(
          'SELECT s.created_at, s.expires_at, u.id AS user_id, u.name, u.roles_json FROM sessions s JOIN users u ON u.id = s.user_id '
          'WHERE s.device_id = ? ORDER BY s.created_at DESC, s.rowid DESC LIMIT 1',
          [d['id']]);
      if (!isSelf && '${d['name']}'.startsWith('This hub (')) continue; // spare self entries from older versions
      out.add({
        'id': d['id'], 'name': d['name'], 'platform': d['platform'], 'pairedAt': d['paired_at'], 'self': isSelf,
        'user': s == null
            ? null
            : {
                'id': s['user_id'], 'name': s['name'],
                'roles': [for (final r in (jsonDecode('${s['roles_json'] ?? '[]'}') as List)) '${r is Map ? r['role'] : r}'],
              },
        'signedInAt': s?['created_at'], 'signedIn': s != null && '${s['expires_at']}'.compareTo(now) > 0,
      });
    }
    return out;
  }

  Future<String> authenticateDevice(String? token) async {
    if (token == null || token.isEmpty) throw unauthorized('missing_device_token', 'Device token required');
    final d = await db.selectOne('SELECT id FROM devices WHERE token_hash = ? AND revoked_at IS NULL', [sha256Hex(token)]);
    if (d == null) throw unauthorized('invalid_device_token', 'Unknown or revoked device');
    return d['id']! as String;
  }

  Future<Map<String, Object?>> staffLogin(String deviceId, String userId, String pin) async {
    final u = await db.selectOne('SELECT * FROM users WHERE id = ?', [userId]);
    if (u == null || u['status'] != 'active' || u['pin_hash'] == null || !verifyArgon2(u['pin_hash']! as String, pin)) {
      throw unauthorized('invalid_pin', 'Wrong user or PIN');
    }
    return _newSession(u, deviceId);
  }

  Future<Map<String, Object?>> _newSession(Map<String, Object?> u, String deviceId) async {
    final token = randomToken();
    final expires = clock().add(const Duration(hours: 12));
    await db.execute('INSERT INTO sessions(token_hash, user_id, device_id, created_at, expires_at) VALUES (?,?,?,?,?)',
        [sha256Hex(token), u['id'], deviceId, nowIso(clock()), nowIso(expires)]);
    final roles = (jsonDecode(u['roles_json']! as String) as List).cast<Map<String, Object?>>();
    final key = (await hubInfo())['branchKey'] as String?;
    return {
      'sessionToken': token,
      'user': {'id': u['id'], 'name': u['name'], 'roles': [for (final r in roles) r['role']]},
      'permissions': permissionsFor(roles).toList()..sort(),
      // lets this person stay signed in when the device moves to another floor's main device
      if (key != null) 'sessionPass': signPass(key, {'t': 'session', 'b': config.branchId, 'u': u['id'], 'd': deviceId, 'exp': nowIso(expires)}),
    };
  }

  // ------------------------------------------------------------------ moving between floors / main devices syncing

  /// A pass for one of this main device's devices: another floor's main device of the branch accepts it (offline too),
  /// so the device moves there without joining again. Null with a single main device.
  Future<String?> devicePass(String deviceId) async {
    final key = (await hubInfo())['branchKey'] as String?;
    final d = await db.selectOne('SELECT name, platform, revoked_at FROM devices WHERE id = ?', [deviceId]);
    if (key == null || d == null || d['revoked_at'] != null) return null;
    return signPass(key, {'t': 'device', 'b': config.branchId, 'd': deviceId, 'n': d['name'], 'p': d['platform'], 'exp': nowIso(clock().add(const Duration(days: 30)))});
  }

  /// A device that joined another floor's main device arrives here (the waiter walked to this floor): it is let in with
  /// its pass, keeps its id, and the person signed in on it stays signed in. The owner can turn this off.
  Future<Map<String, Object?>> roam(String? devicePassIn, String? sessionPassIn) => _tx(() async {
        final h = await hubInfo();
        await _notRetired();
        final key = h['branchKey'] as String?;
        if (key == null) throw forbidden('roaming_off', 'Join this main device with your email and PIN.');
        if (h['staffAnyFloor'] == false) {
          throw forbidden('floor_locked', 'Staff stay on their own floor in this restaurant. Join this floor\'s main device with your email and PIN, or ask the owner.');
        }
        final p = verifyPass(key, devicePassIn, 'device', config.branchId, clock());
        if (p == null) throw unauthorized('invalid_pass', 'Join this main device with your email and PIN.');
        final id = '${p['d']}';
        final row = await db.selectOne('SELECT revoked_at FROM devices WHERE id = ?', [id]);
        if (row?['revoked_at'] != null) throw unauthorized('device_revoked', 'This device was removed. Join again with your email and PIN.');
        final token = randomToken();
        if (row == null) {
          await db.execute('INSERT INTO devices(id, name, platform, token_hash, paired_at) VALUES (?,?,?,?,?)', [id, '${p['n'] ?? 'Device'}', '${p['p'] ?? ''}', sha256Hex(token), nowIso(clock())]);
          await _audit(Actor(deviceId: id), 'device.roamed', objectType: 'device', objectId: id, after: {'name': p['n']});
        } else {
          await db.execute('UPDATE devices SET token_hash = ? WHERE id = ?', [sha256Hex(token), id]);
        }
        Map<String, Object?>? session;
        final s = verifyPass(key, sessionPassIn, 'session', config.branchId, clock());
        if (s != null && s['d'] == id) {
          final u = await db.selectOne('SELECT * FROM users WHERE id = ?', [s['u']]);
          if (u != null && u['status'] == 'active') session = await _newSession(u, id);
        }
        return {'deviceId': id, 'deviceToken': token, 'devicePass': await devicePass(id), ...?session};
      });

  /// Another main device of the branch on this network (shared Wi-Fi): it reads this one's orders, KOTs and bills.
  Future<void> checkPeerKey(String? given) async {
    final key = (await hubInfo())['branchKey'] as String?;
    if (key == null || given == null || !constantTimeEquals(peerKey(key), given)) throw unauthorized('invalid_peer', 'Not a main device of this restaurant');
  }

  static String peerKey(String branchKey) => sha256Hex('peer|$branchKey');

  /// A request another main device of the branch passed on for one of its waiters (that waiter's phone joined it, the
  /// table is this floor's): the person it names, with their own roles here. Only main devices hold the peer key.
  Future<Actor> peerActor(String? key, String? actorJson) async {
    await checkPeerKey(key);
    final j = (jsonDecode(actorJson ?? '{}') as Map).cast<String, Object?>();
    final deviceId = '${j['deviceId'] ?? 'peer'}';
    if (j['userId'] == null) return Actor(deviceId: deviceId);
    final u = await db.selectOne('SELECT * FROM users WHERE id = ?', [j['userId']]);
    if (u == null || u['status'] != 'active') throw unauthorized('inactive_user', 'User is not active');
    final roles = (jsonDecode(u['roles_json']! as String) as List).cast<Map<String, Object?>>();
    return Actor(deviceId: deviceId, userId: u['id']! as String, permissions: permissionsFor(roles));
  }

  /// The floor a table / order / bill / kitchen-ticket request is about, when another main device writes for it:
  /// that main device (its addresses and certificate, as the cloud listed them) and the floor; else null.
  Future<({Map<String, Object?> peer, String? floorId})?> ownerOfRequest(String method, List<String> seg, Map<String, Object?> body) async {
    Future<String?> floorOfOrderId(Object? id) async {
      final o = await db.selectOne('SELECT * FROM orders WHERE id = ?', [id]);
      return o == null ? null : _floorOfOrder(o);
    }

    Future<String?> floorOfTicket(String id) async => floorOfOrderId((await db.selectOne('SELECT order_id FROM kitchen_tickets WHERE id = ?', [id]))?['order_id']);
    final String? floor;
    if (seg.length == 1 && seg[0] == 'orders' && method == 'POST') {
      floor = body['tableId'] == null ? null : (await db.selectOne('SELECT floor_id FROM tables WHERE id = ?', [body['tableId']]))?['floor_id'] as String?;
    } else if (seg.length >= 2 && seg[0] == 'orders') {
      floor = await floorOfOrderId(seg[1]);
    } else if (seg.length >= 3 && seg[0] == 'bills') {
      floor = await floorOfOrderId((await db.selectOne('SELECT order_id FROM bills WHERE id = ?', [seg[1]]))?['order_id']);
    } else if (seg.length >= 4 && seg[0] == 'kds' && seg[1] == 'tickets') {
      floor = await floorOfTicket(seg[2]);
    } else if (seg.length >= 3 && seg[0] == 'kot') {
      floor = await floorOfTicket(seg[1]);
    } else {
      return null;
    }
    if (floor == null || await ownsFloor(floor)) return null;
    final peers = ((await hubInfo())['peers'] as List?)?.whereType<Map<String, Object?>>().toList() ?? const [];
    final owner = peers.where((p) => p['floorId'] == floor).firstOrNull ?? peers.where((p) => p['floorId'] == null).firstOrNull;
    return owner == null ? null : (peer: owner, floorId: floor);
  }

  /// This main device's own events after [after] (outbox order) for another floor's main device.
  Future<Map<String, Object?>> peerEvents(int after, {int limit = 500}) async {
    final rows = await db.query('SELECT * FROM sync_outbox WHERE seq > ? ORDER BY seq LIMIT ?', [after, limit]);
    final max = (await db.selectOne('SELECT coalesce(max(seq), 0) AS m FROM sync_outbox'))!['m']! as int;
    return {
      'events': [
        for (final r in rows)
          if (_historyTables.containsKey(r['entity']) || r['entity'] == 'payment' || r['entity'] == 'tip_allocation')
            {'eventId': r['event_id'], 'entity': r['entity'], 'entityId': r['entity_id'], 'op': r['op'], 'payload': jsonDecode(r['payload']! as String), 'createdAt': r['created_at'], 'hlc': r['hlc']},
      ],
      'last': rows.isEmpty ? after : rows.last['seq'],
      'maxSeq': max,
      'more': rows.length == limit,
    };
  }

  Future<Actor> authenticate(String? deviceToken, String? sessionToken) async {
    final deviceId = await authenticateDevice(deviceToken);
    if (sessionToken == null) return Actor(deviceId: deviceId);
    final s = await db.selectOne('SELECT * FROM sessions WHERE token_hash = ? AND device_id = ?', [sha256Hex(sessionToken), deviceId]);
    if (s == null || DateTime.parse(s['expires_at']! as String).isBefore(clock())) throw unauthorized('invalid_session', 'Session expired; sign in again');
    final u = await db.selectOne('SELECT * FROM users WHERE id = ?', [s['user_id']]);
    if (u == null || u['status'] != 'active') throw unauthorized('inactive_user', 'User is not active');
    final roles = (jsonDecode(u['roles_json']! as String) as List).cast<Map<String, Object?>>();
    return Actor(deviceId: deviceId, userId: u['id']! as String, permissions: permissionsFor(roles));
  }

  /// Owner/manager PIN approval: the approver must hold [permission] and enter their PIN.
  Future<String> _approve(String? approverUserId, String? pin, String permission) async {
    if (approverUserId == null || pin == null) throw forbidden('approval_required', 'Owner/manager PIN approval required');
    final u = await db.selectOne('SELECT * FROM users WHERE id = ? AND status = ?', [approverUserId, 'active']);
    final roles = u == null ? <Map<String, Object?>>[] : (jsonDecode(u['roles_json']! as String) as List).cast<Map<String, Object?>>();
    if (u == null || !permissionsFor(roles).contains(permission) || u['pin_hash'] == null || !verifyArgon2(u['pin_hash']! as String, pin)) {
      throw forbidden('approval_denied', 'Approval PIN is wrong or the approver lacks $permission');
    }
    return approverUserId;
  }

  // ------------------------------------------------------------------ config from the cloud

  /// Applies a /sync/pull response. The license token is verified before anything is saved.
  Future<void> applyConfig(Map<String, Object?> pull) async {
    final token = pull['licenseToken'] as String?;
    if (token != null && await _verifier.verify(token) == null) {
      throw forbidden('license_invalid', 'Cloud sent a license token that does not verify; config not applied');
    }
    List<Map<String, Object?>> rows(String k) => ((pull[k] as List?) ?? const []).cast<Map<String, Object?>>();
    int b(Object? v) => v == true ? 1 : 0;
    await db.transaction(() async {
      if (token != null) await db.setMeta('license_token', token);
      // invoice numbers already used by this branch (on an earlier main device): never issue one of them again
      for (final r in rows('invoiceCounters').where((r) => r['branchCode'] == config.branchCode)) {
        await db.execute(
          'INSERT INTO invoice_counters(branch_code, fy, last_number) VALUES (?,?,?) '
          'ON CONFLICT(branch_code, fy) DO UPDATE SET last_number = MAX(last_number, excluded.last_number)',
          [config.branchCode, r['fy'], r['lastNumber']],
        );
      }
      for (final r in rows('floors')) {
        await db.execute('INSERT OR REPLACE INTO floors(id, name, sort_order, deleted, width, height) VALUES (?,?,?,?,?,?)',
            [r['id'], r['name'], r['sortOrder'], b(r['deleted']), r['width'] ?? 1200, r['height'] ?? 800]);
      }
      for (final r in rows('tables')) {
        await db.execute(
            'INSERT OR REPLACE INTO tables(id, floor_id, name, seats, layout_x, layout_y, deleted, shape, pos_x, pos_y, width, height, rotation, chairs, manual_status) '
            'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
            [r['id'], r['floorId'], r['name'], r['seats'], r['layoutX'], r['layoutY'], b(r['deleted']), r['shape'] ?? 'square',
              r['posX'] ?? 120 + ((r['layoutX'] as int?) ?? 0) * 75, r['posY'] ?? 120 + ((r['layoutY'] as int?) ?? 0) * 75,
              r['width'] ?? 80, r['height'] ?? 80, r['rotation'] ?? 0, r['chairs'] == null ? null : jsonEncode(r['chairs']), r['status'] ?? 'available']);
      }
      for (final r in rows('taxRules')) {
        await db.execute('INSERT OR REPLACE INTO tax_rules(id, name, rate_bp, deleted) VALUES (?,?,?,?)', [r['id'], r['name'], r['rateBp'], b(r['deleted'])]);
      }
      for (final r in rows('categories')) {
        await db.execute('INSERT OR REPLACE INTO categories(id, name, sort_order, deleted, active) VALUES (?,?,?,?,?)',
            [r['id'], r['name'], r['sortOrder'], b(r['deleted']), r['active'] == false ? 0 : 1]);
      }
      for (final r in rows('items')) {
        await db.execute(
          'INSERT OR REPLACE INTO items(id, category_id, name, price_paise, tax_rule_id, available, is_veg, plate_colors, deleted, image_id, active, code) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
          [r['id'], r['categoryId'], r['name'], r['pricePaise'], r['taxRuleId'], b(r['available']), b(r['isVeg']), r['plateColors'] == null ? null : jsonEncode(r['plateColors']), b(r['deleted']), r['imageId'],
            r['active'] == false ? 0 : 1, r['code']],
        );
      }
      for (final r in rows('variants')) {
        await db.execute(
          'INSERT OR REPLACE INTO variants(id, item_id, code, name, portion_label, serving_quantity, serving_unit, price_paise, tax_rule_id, available, is_default, sort_order, deleted) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [r['id'], r['itemId'], r['code'], r['name'], r['portionLabel'], (r['servingQuantity'] as num?)?.toDouble(), r['servingUnit'], r['pricePaise'], r['taxRuleId'],
            b(r['available']), b(r['isDefault']), r['sortOrder'] ?? 0, b(r['deleted'])],
        );
      }
      for (final r in rows('users')) {
        await db.execute('INSERT OR REPLACE INTO users(id, name, email, status, pin_hash, roles_json, assigned_floor_id) VALUES (?,?,?,?,?,?,?)',
            [r['id'], r['name'], (r['email'] as String?)?.trim().toLowerCase(), r['status'], r['pinHash'], jsonEncode(r['roles'] ?? const []), r['assignedFloorId']]);
      }
      final tenant = pull['tenant'] as Map<String, Object?>?;
      if (tenant != null) await db.setMeta('tenant', jsonEncode(tenant));
      final branch = rows('branches').where((x) => x['id'] == config.branchId).firstOrNull;
      if (branch != null) await db.setMeta('branch', jsonEncode(branch));
      if (pull['hub'] is Map) await db.setMeta('hub', jsonEncode(pull['hub']));
      if (pull['cursor'] != null) await db.setMeta('config_cursor', pull['cursor'].toString());
      if (pull['menuVersion'] != null) await db.setMeta('menu_version', pull['menuVersion'].toString());
    });
    if (pull['hub'] is Map) {
      _hubCache = null;
      _hlcClock = null;
    }
    _events.add(HubEvent('menu.version_changed', {'menuVersion': pull['menuVersion']}));
  }

  // ------------------------------------------------------------------ bill history from the cloud

  static const _historyTables = {
    'order': 'orders', 'order_line': 'order_lines', 'kitchen_ticket': 'kitchen_tickets', 'bill': 'bills', 'bill_adjustment': 'bill_adjustments',
  };
  final _columns = <String, Set<String>>{};

  /// Applies the branch's orders, KOTs, bills and payments the cloud has (GET /sync/history): what an earlier main device
  /// took shows here too — after a take-over or a reinstall — and stays on this device for offline use. Skipped: this
  /// hub's own events, anything this hub changed later and has not uploaded yet, and rows that clash with this hub's
  /// own (a table already busy here, a bill already paid here). Returns how many rows were written.
  Future<int> applyHistory(List<Map<String, Object?>> events) async {
    var applied = 0;
    await db.transaction(() async {
      for (final e in events) {
        if (await db.selectOne('SELECT 1 FROM sync_outbox WHERE event_id = ?', [e['eventId']]) != null) continue;
        if (e['hlc'] case final String h) (await _hlc()).receive(h);
        final newer = await db.selectOne("SELECT 1 FROM sync_outbox WHERE status = 'pending' AND entity = ? AND entity_id = ? AND created_at > ?",
            [e['entity'], e['entityId'], e['createdAt']]);
        if (newer != null) continue;
        final r = _historyRow('${e['entity']}', ((e['payload'] as Map?) ?? const {}).cast<String, Object?>());
        if (r == null) continue;
        try {
          if (await _upsert(r.table, r.row)) applied++;
          // an invoice number the earlier device used is never issued again here
          if (RegExp(r'^([^/]+)/([^/]+)/(\d{1,9})$').firstMatch('${r.row['invoice_no'] ?? ''}') case final m? when r.table == 'bills' && m[1] == config.branchCode) {
            await db.execute(
              'INSERT INTO invoice_counters(branch_code, fy, last_number) VALUES (?,?,?) '
              'ON CONFLICT(branch_code, fy) DO UPDATE SET last_number = MAX(last_number, excluded.last_number)',
              [m[1], m[2], int.parse(m[3]!)],
            );
          }
        } catch (_) {
          // clashes with this hub's own data: keep ours
        }
      }
    });
    if (applied > 0) _events.add(HubEvent('sync.history', {'applied': applied}));
    return applied;
  }

  ({String table, Map<String, Object?> row})? _historyRow(String entity, Map<String, Object?> p) {
    if (_historyTables[entity] case final t?) return (table: t, row: p);
    return switch (entity) {
      'payment' => (table: 'payments', row: {
          'id': p['paymentId'], 'bill_id': p['billId'], 'mode': p['mode'], 'amount_paise': p['amountPaise'], 'tendered_paise': p['tenderedPaise'],
          'change_paise': p['changePaise'] ?? 0, 'reference': p['reference'], 'idempotency_key': p['idempotencyKey'], 'actor': p['actor'] ?? '', 'at': p['at'],
          'response_json': jsonEncode({for (final k in const ['paymentId', 'billId', 'mode', 'amountPaise', 'tenderedPaise', 'changePaise', 'remainingPaise', 'billStatus', 'at']) k: p[k]}),
        }),
      'tip_allocation' => (table: 'tip_allocations', row: {
          'id': p['id'], 'bill_id': p['billId'], 'waiter_id': p['waiterId'], 'amount_paise': p['amountPaise'], 'actor': p['actor'] ?? '', 'at': p['at'],
        }),
      _ => null,
    };
  }

  /// Insert-or-update by id, with only the columns this table has.
  Future<bool> _upsert(String table, Map<String, Object?> row) async {
    final cols = _columns[table] ??= {for (final c in await db.query('PRAGMA table_info($table)')) c['name']! as String};
    final keys = [for (final k in row.keys) if (cols.contains(k)) k];
    if (row['id'] == null || !keys.contains('id')) return false;
    final values = [for (final k in keys) row[k] is Map || row[k] is List ? jsonEncode(row[k]) : row[k]];
    final set = [for (final k in keys) if (k != 'id') '$k = excluded.$k'].join(', ');
    await db.execute('INSERT INTO $table (${keys.join(', ')}) VALUES (${List.filled(keys.length, '?').join(', ')}) ON CONFLICT(id) DO UPDATE SET $set', values);
    return true;
  }

  // ------------------------------------------------------------------ reads

  Future<Map<String, Object?>> _order(String id) async {
    final o = await db.selectOne('SELECT * FROM orders WHERE id = ?', [id]);
    if (o == null) throw notFound('Order');
    return o;
  }

  Future<List<Map<String, Object?>>> _lines(String orderId) =>
      db.query('SELECT * FROM order_lines WHERE order_id = ? ORDER BY created_at, id', [orderId]);

  List<LineInput> _inputs(List<Map<String, Object?>> lines) => lines
      .map((l) => LineInput(
            pricePaise: l['price_snapshot_paise']! as int,
            qty: l['qty']! as int,
            taxRateBp: l['tax_rate_snapshot_bp']! as int,
            reversed: l['status'] == 'reversed',
          ))
      .toList();

  Future<Map<String, Object?>> getOrder(String id) async {
    final o = await _order(id);
    final lines = await _lines(id);
    final bill = await db.selectOne('SELECT * FROM bills WHERE order_id = ?', [id]);
    final table = o['table_id'] == null ? null : await db.selectOne('SELECT name FROM tables WHERE id = ?', [o['table_id']]);
    return {
      ...o,
      'table_name': table?['name'],
      'lines': lines,
      'totals': computeBill(_inputs(lines)).toJson(),
      'bill': bill,
      'tickets': await ticketsForOrder(id),
    };
  }

  /// Menu for order screens: categories + available items with their current tax rate.
  /// Menu for the POS: active categories and items, each item with its sizes / portions (variants) and their prices.
  Future<Map<String, Object?>> menu() async {
    final variants = <String, List<Map<String, Object?>>>{};
    for (final v in await db.query(
        'SELECT v.id, v.item_id, v.code, v.name, v.portion_label, v.serving_quantity, v.serving_unit, v.price_paise, v.available, v.is_default, '
        'coalesce(vt.rate_bp, t.rate_bp) AS rate_bp FROM variants v JOIN items i ON i.id = v.item_id JOIN tax_rules t ON t.id = i.tax_rule_id '
        'LEFT JOIN tax_rules vt ON vt.id = v.tax_rule_id WHERE v.deleted = 0 ORDER BY v.sort_order, v.price_paise')) {
      variants.putIfAbsent(v['item_id']! as String, () => []).add(v);
    }
    return {
      'menuVersion': await db.getMeta('menu_version'),
      'categories': await db.query('SELECT id, name, sort_order FROM categories WHERE deleted = 0 AND active = 1 ORDER BY sort_order, name'),
      'items': [
        for (final i in await db.query(
            'SELECT i.id, i.category_id, i.code, i.name, i.price_paise, i.available, i.is_veg, i.plate_colors, i.image_id, t.rate_bp FROM items i '
            'JOIN tax_rules t ON t.id = i.tax_rule_id JOIN categories c ON c.id = i.category_id '
            'WHERE i.deleted = 0 AND i.active = 1 AND c.active = 1 ORDER BY i.name'))
          {
            ...i,
            'plate_colors': i['plate_colors'] == null ? null : jsonDecode(i['plate_colors']! as String),
            'variants': variants[i['id']] ?? const [],
          },
      ],
    };
  }

  Future<Map<String, Object?>> toggleItemAvailability(Actor a, String itemId) async {
    a.require('menu.publish');
    final item = await db.selectOne('SELECT id, available, name FROM items WHERE id = ?', [itemId]);
    if (item == null) throw notFound('Item');
    final cur = item['available'] == 1 || item['available'] == true;
    final next = cur ? 0 : 1;
    await db.execute('UPDATE items SET available = ? WHERE id = ?', [next, itemId]);
    _raise('menu.item_availability', {'id': itemId, 'available': next == 1});
    return {'id': itemId, 'available': next == 1, 'name': item['name']};
  }

  /// Staff tiles for the PIN login screen — names, roles and whether a PIN is set; never PIN hashes.
  Future<List<Map<String, Object?>>> staff() async => [
        for (final u in await db.query("SELECT id, name, roles_json, pin_hash IS NOT NULL AS has_pin FROM users WHERE status = 'active' ORDER BY name"))
          {
            'id': u['id'], 'name': u['name'], 'hasPin': u['has_pin'] == 1 || u['has_pin'] == true,
            'roles': (jsonDecode(u['roles_json']! as String) as List).map((r) => (r as Map)['role']).toList(),
          },
      ];

  /// Branch header for receipts and the hub screen.
  Future<Map<String, Object?>> branchInfo() async {
    final l = await license();
    final p = l.payload;
    final exp = p?['exp'];
    return {
      'tenant': jsonDecode(await db.getMeta('tenant') ?? '{}'),
      'branch': jsonDecode(await db.getMeta('branch') ?? '{}'),
      // the plan as the signed license says it (what the console shows too), never a fixed label
      'license': {
        'plan': p?['plan'],
        'state': l.state.name,
        'features': l.features,
        'limits': p?['limits'],
        if (exp is int) 'endsAt': DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true).toIso8601String(),
      },
    };
  }

  // ------------------------------------------------------------------ menu photos (cached for offline use)

  /// Fetches a photo from the cloud by id; set by the sync worker. Null = offline / not available.
  Future<({String contentType, Uint8List bytes})?> Function(String id)? mediaFetcher;

  /// The restaurant's logo id (plan feature "branding"), from the last config pull.
  Future<String?> _logoId() async {
    final t = jsonDecode(await db.getMeta('tenant') ?? '{}') as Map<String, Object?>;
    return (t['branding'] as Map?)?['logoImageId'] as String?;
  }

  /// A menu photo or the restaurant logo: from the local cache, else fetched once from the cloud and cached.
  Future<({String contentType, Uint8List bytes})?> media(String id) async {
    final row = await db.selectOne('SELECT content_type, bytes FROM media_cache WHERE id = ?', [id]);
    if (row != null) return (contentType: row['content_type']! as String, bytes: row['bytes']! as Uint8List);
    final known = await db.selectOne('SELECT 1 AS x FROM items WHERE image_id = ?', [id]) ?? (await _logoId() == id ? const {'x': 1} : null);
    if (known == null || mediaFetcher == null) return null; // only this restaurant's menu photos and logo are proxied
    final m = await mediaFetcher!(id);
    if (m == null) return null;
    await db.execute('INSERT OR REPLACE INTO media_cache(id, content_type, bytes, fetched_at) VALUES (?,?,?,?)', [id, m.contentType, m.bytes, nowIso(clock())]);
    return m;
  }

  /// Photo ids on the live menu that are not cached yet (the sync worker prefetches them).
  Future<List<String>> missingMedia() async {
    final logo = await _logoId();
    return [
      for (final r in await db.query('SELECT DISTINCT i.image_id AS id FROM items i LEFT JOIN media_cache m ON m.id = i.image_id WHERE i.deleted = 0 AND i.image_id IS NOT NULL AND m.id IS NULL'))
        r['id']! as String,
      if (logo != null && await db.selectOne('SELECT 1 AS x FROM media_cache WHERE id = ?', [logo]) == null) logo,
    ];
  }

  Future<Map<String, Object?>> state() async {
    final rawLive = await db.query("SELECT * FROM orders WHERE status IN ('open','billed') ORDER BY opened_at");
    final tables = await db.query('SELECT * FROM tables WHERE deleted = 0 ORDER BY floor_id, name');
    final names = {for (final u in await db.query('SELECT id, name FROM users')) u['id']: u['name']};
    // running total + item count per live order, so the table map shows money and progress at a glance
    final live = <Map<String, Object?>>[];
    for (final o in rawLive) {
      final lines = await _lines(o['id']! as String);
      // a takeaway started but never given an item is not a real order yet: keep it out of the queue
      if (o['type'] == 'takeaway' && lines.isEmpty) continue;
      final bill = o['status'] == 'billed' ? await db.selectOne('SELECT total_paise FROM bills WHERE order_id = ?', [o['id']]) : null;
      live.add({
        ...o,
        'total_paise': bill?['total_paise'] ?? computeBill(_inputs(lines)).totalPaise,
        'item_count': lines.where((l) => l['status'] != 'reversed').fold<int>(0, (n, l) => n + (l['qty']! as int)),
        'waiter_name': names[o['waiter_id']],
      });
    }
    final byTable = {for (final o in live) if (o['table_id'] != null) o['table_id']: o};
    return {
      'floors': [for (final f in await db.query('SELECT * FROM floors WHERE deleted = 0 ORDER BY sort_order')) {...f, 'own': await ownsFloor(f['id'] as String?)}],
      'tables': [
        for (final t in tables)
          {
            ...t,
            'chairs': t['chairs'] == null ? null : jsonDecode(t['chairs']! as String),
            // orders decide occupied / bill printed; otherwise the staff-set reserved / unavailable, else free
            'status': byTable[t['id']] != null
                ? (byTable[t['id']]!['status'] == 'billed' ? 'bill_printed' : 'occupied')
                : (t['manual_status'] == 'reserved' || t['manual_status'] == 'unavailable' ? t['manual_status'] : 'free'),
            'orderId': byTable[t['id']]?['id'],
            'totalPaise': byTable[t['id']]?['total_paise'],
            'openedAt': byTable[t['id']]?['opened_at'],
            'waiterName': byTable[t['id']]?['waiter_name'],
          },
      ],
      'openOrders': live,
      'kds': [
        for (final k in await db.query("SELECT * FROM kitchen_tickets WHERE status <> 'served' ORDER BY created_at"))
          if (await _ownsTicket(k)) {...k, 'kot_label': kotLabel(k)},
      ],
    };
  }

  Future<List<Map<String, Object?>>> billsOn(DateTime day) {
    final from = DateTime.utc(day.year, day.month, day.day).subtract(const Duration(hours: 5, minutes: 30)); // IST day
    return db.query('SELECT * FROM bills WHERE created_at >= ? AND created_at < ? ORDER BY invoice_no',
        [nowIso(from), nowIso(from.add(const Duration(days: 1)))]);
  }

  Future<Map<String, Object?>> syncStatus() async {
    final rows = await db.query('SELECT status, count(*) AS n FROM sync_outbox GROUP BY status');
    final m = {for (final r in rows) r['status']: r['n']};
    final peers = await db.getMeta('peer_status');
    return {'pending': m['pending'] ?? 0, 'pushed': m['pushed'] ?? 0, 'failed': m['failed'] ?? 0, 'lastPullAt': await db.getMeta('last_pull_at'),
      if (peers != null) 'peers': jsonDecode(peers)};
  }

  // ------------------------------------------------------------------ orders

  Future<void> _history(Actor a, String orderId, String? from, String to) async {
    final id = uuidv7();
    final at = nowIso(clock());
    await db.execute('INSERT INTO order_status_history(id, order_id, from_status, to_status, actor, at) VALUES (?,?,?,?,?,?)', [id, orderId, from, to, a.id, at]);
    await _outbox('order_status', id, 'create', {'orderId': orderId, 'from': from, 'to': to, 'actor': a.id, 'at': at});
  }

  void _checkVersion(Map<String, Object?> o, int? expected) {
    if (expected != null && o['version'] != expected) {
      throw conflict('stale_version', 'Order changed on another terminal (version ${o['version']}); reload and retry');
    }
  }

  Future<Map<String, Object?>> _bump(String orderId) async {
    await db.execute('UPDATE orders SET version = version + 1, updated_at = ? WHERE id = ?', [nowIso(clock()), orderId]);
    final o = await _order(orderId);
    await _outbox('order', orderId, 'update', o);
    return o;
  }

  Future<Map<String, Object?>> openOrder(Actor a, {required String type, String? tableId, String? waiterId}) async {
    a.require('order.write');
    await requireFeature(type == 'dine_in' ? 'orders.dinein' : 'orders.takeaway');
    if (type != 'dine_in' && type != 'takeaway') throw badRequest('bad_type', 'type must be dine_in or takeaway');
    if (type == 'dine_in' && tableId == null) throw badRequest('table_required', 'Dine-in orders need a table');
    if (type == 'takeaway' && tableId != null) throw badRequest('no_table_for_takeaway', 'Takeaway orders have no table');
    return _tx(() async {
      if (tableId != null) {
        final table = await db.selectOne('SELECT id, name, manual_status, floor_id FROM tables WHERE id = ? AND deleted = 0', [tableId]);
        if (table == null) throw notFound('Table');
        if (!await ownsFloor(table['floor_id'] as String?)) throw await _otherFloor(table['floor_id'] as String?, 'Table ${table['name']} and its orders');
        if (table['manual_status'] == 'unavailable') throw conflict('table_unavailable', 'Table ${table['name']} is marked out of use');
      }
      if (type == 'takeaway') {
        // tapping Takeaway again must not pile up empty orders: continue this person's takeaway that has no items yet
        final empty = await db.selectOne(
            "SELECT o.id FROM orders o WHERE o.type = 'takeaway' AND o.status = 'open' AND o.opened_by = ? "
            'AND NOT EXISTS (SELECT 1 FROM order_lines l WHERE l.order_id = o.id) ORDER BY o.opened_at DESC LIMIT 1',
            [a.id]);
        if (empty != null) return _order(empty['id']! as String);
      }
      final id = uuidv7();
      final at = nowIso(clock());
      try {
        final floor = tableId == null
            ? (await hubInfo())['floorId']
            : (await db.selectOne('SELECT floor_id FROM tables WHERE id = ?', [tableId]))?['floor_id'];
        await db.execute('INSERT INTO orders(id, type, table_id, waiter_id, status, opened_by, opened_at, version, updated_at, floor_id) VALUES (?,?,?,?,?,?,?,1,?,?)',
            [id, type, tableId, waiterId, 'open', a.id, at, at, floor]);
      } catch (e) {
        if ('$e'.contains('UNIQUE')) throw conflict('table_occupied', 'Table already has an open order');
        rethrow;
      }
      final o = await _order(id);
      await _outbox('order', id, 'create', o);
      await _history(a, id, null, 'open');
      _raise('table.status_changed', {'tableId': tableId, 'status': 'occupied', 'orderId': id});
      return o;
    });
  }

  Future<Map<String, Object?>> addLines(Actor a, String orderId, List<Map<String, Object?>> lines, {int? version}) async {
    a.require('order.write');
    if (lines.isEmpty) throw badRequest('no_lines', 'Add at least one line');
    return _tx(() async {
      final o = await _ownOrder(orderId);
      if (o['status'] != 'open') throw conflict('order_not_open', 'Order is ${o['status']}; lines can no longer be added');
      _checkVersion(o, version);
      for (final l in lines) {
        final qty = l['qty'];
        if (qty is! int || qty <= 0) throw badRequest('bad_qty', 'qty must be a positive integer');
        final item = await db.selectOne(
            'SELECT i.*, t.rate_bp FROM items i JOIN tax_rules t ON t.id = i.tax_rule_id WHERE i.id = ? AND i.deleted = 0', [l['menuItemId']]);
        if (item == null) throw notFound('Menu item');
        if (item['available'] != 1 || item['active'] == 0) throw conflict('item_unavailable', '${item['name']} is not available');
        // the size / portion ordered: the one chosen, else the item's default (older POS builds send no variant)
        final variants = await db.query(
            'SELECT v.*, vt.rate_bp AS v_rate FROM variants v LEFT JOIN tax_rules vt ON vt.id = v.tax_rule_id WHERE v.item_id = ? AND v.deleted = 0 ORDER BY v.is_default DESC, v.sort_order',
            [item['id']]);
        final variantId = l['variantId'] as String?;
        final variant = variantId != null ? variants.where((v) => v['id'] == variantId).firstOrNull : variants.firstOrNull;
        if (variantId != null && variant == null) throw notFound('Size or portion');
        if (variant != null && variant['available'] != 1) throw conflict('item_unavailable', '${item['name']} (${variant['name']}) is not available');
        // a dish with one "Regular" size keeps its plain name; otherwise the size is part of the name on KOTs and bills
        final label = variant == null || (variants.length == 1 && variant['name'] == 'Regular') ? item['name']! as String : '${item['name']} · ${variant['name']}';
        final id = uuidv7();
        // price + tax + variant snapshots: later menu changes never alter this line
        await db.execute(
          'INSERT INTO order_lines(id, order_id, menu_item_id, name_snapshot, price_snapshot_paise, tax_rate_snapshot_bp, qty, notes, status, created_at, '
          'variant_id, variant_code_snapshot, variant_name_snapshot) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [id, orderId, item['id'], label, variant?['price_paise'] ?? item['price_paise'], variant?['v_rate'] ?? item['rate_bp'], qty, l['notes'], 'pending', nowIso(clock()),
            variant?['id'], variant?['code'], variant?['name']],
        );
        await _outbox('order_line', id, 'create', (await db.selectOne('SELECT * FROM order_lines WHERE id = ?', [id]))!);
      }
      await _bump(orderId);
      _raise('order.updated', {'orderId': orderId});
      return getOrder(orderId);
    });
  }

  Future<Map<String, Object?>> updateLine(Actor a, String orderId, String lineId, {int? qty, String? notes, int? version}) async {
    a.require('order.write');
    return _tx(() async {
      final o = await _ownOrder(orderId);
      _checkVersion(o, version);
      final l = await db.selectOne('SELECT * FROM order_lines WHERE id = ? AND order_id = ?', [lineId, orderId]);
      if (l == null) throw notFound('Line');
      if (l['status'] != 'pending') throw conflict('line_sent', 'Sent lines cannot be edited, only reversed');
      if (qty != null && qty <= 0) throw badRequest('bad_qty', 'qty must be positive; reverse the line to remove it');
      await db.execute('UPDATE order_lines SET qty = coalesce(?, qty), notes = coalesce(?, notes) WHERE id = ?', [qty, notes, lineId]);
      await _outbox('order_line', lineId, 'update', (await db.selectOne('SELECT * FROM order_lines WHERE id = ?', [lineId]))!);
      await _bump(orderId);
      _raise('order.updated', {'orderId': orderId});
      return getOrder(orderId);
    });
  }

  /// KOT: sends pending lines to the kitchen as one ticket. Sent lines can only be reversed afterwards.
  Future<Map<String, Object?>> sendKot(Actor a, String orderId) async {
    a.require('order.write');
    return _tx(() async {
      final o = await _ownOrder(orderId);
      if (o['status'] != 'open') throw conflict('order_not_open', 'Order is ${o['status']}');
      final pending = await db.query("SELECT id FROM order_lines WHERE order_id = ? AND status = 'pending'", [orderId]);
      if (pending.isEmpty) throw conflict('nothing_to_send', 'No new lines to send');
      final at = nowIso(clock());
      await db.execute("UPDATE order_lines SET status = 'sent', sent_at = ? WHERE order_id = ? AND status = 'pending'", [at, orderId]);
      // each floor's main device counts its own KOTs (G-12, F1-12): two floors never print the same number
      final series = (await hubInfo())['floorCode'] as String?;
      final kotNo = ((await db.selectOne('SELECT coalesce(max(kot_no), 0) + 1 AS n FROM kitchen_tickets WHERE series IS ?', [series]))!['n']! as int);
      final id = uuidv7();
      final ids = pending.map((r) => r['id']).toList();
      await db.execute('INSERT INTO kitchen_tickets(id, order_id, kot_no, line_ids_json, status, created_at, series) VALUES (?,?,?,?,?,?,?)', [id, orderId, kotNo, jsonEncode(ids), 'new', at, series]);
      await _outbox('kitchen_ticket', id, 'create', (await db.selectOne('SELECT * FROM kitchen_tickets WHERE id = ?', [id]))!);
      await _bump(orderId);
      _raise('kds.ticket_created', {'ticketId': id, 'orderId': orderId, 'kotNo': kotNo});
      _raise('order.updated', {'orderId': orderId});
      return {'ticketId': id, 'kotNo': kotNo, 'kotLabel': kotLabel({'kot_no': kotNo, 'series': series}), 'lineIds': ids};
    });
  }

  /// AC-05: a reason is mandatory; sent lines need order.reverse.sent or an owner/manager PIN.
  /// Before billing, totals simply drop the line. On a billed (unpaid) order the bill is recomputed and a
  /// BillAdjustment(type=reversal) records the difference. A paid bill is never edited — use an adjustment.
  Future<Map<String, Object?>> reverseLine(Actor a, String orderId, String lineId,
      {String? reason, String? approverUserId, String? approverPin}) async {
    a.require('order.reverse');
    if (!isValidReason(reason)) throw badRequest('reason_required', 'A reason is required to reverse an item');
    return _tx(() async {
      final o = await _ownOrder(orderId);
      final l = await db.selectOne('SELECT * FROM order_lines WHERE id = ? AND order_id = ?', [lineId, orderId]);
      if (l == null) throw notFound('Line');
      if (l['status'] == 'reversed') throw conflict('already_reversed', 'Line is already reversed');
      if (o['status'] == 'paid') throw conflict('bill_paid', 'Bill is paid; post a bill adjustment instead');
      if (o['status'] == 'cancelled') throw conflict('order_cancelled', 'Order is cancelled');
      String? approvedBy;
      if (l['status'] == 'sent' && !a.permissions.contains('order.reverse.sent')) {
        approvedBy = await _approve(approverUserId, approverPin, 'order.reverse.sent');
      }
      final before = await getOrder(orderId);
      final at = nowIso(clock());
      await db.execute("UPDATE order_lines SET status = 'reversed', reversed_at = ?, reversed_by = ?, reversal_reason = ?, reversal_approved_by = ? WHERE id = ?",
          [at, a.id, reason!.trim(), approvedBy, lineId]);
      final amount = (l['price_snapshot_paise']! as int) * (l['qty']! as int);
      await _outbox('order_line', lineId, 'reverse', {
        ...(await db.selectOne('SELECT * FROM order_lines WHERE id = ?', [lineId]))!,
        'amountPaise': amount,
      });
      Map<String, Object?>? adjustment;
      if (o['status'] == 'billed') {
        final bill = (await db.selectOne('SELECT * FROM bills WHERE order_id = ?', [orderId]))!;
        final newTotals = await _recomputeBill(bill);
        adjustment = await _insertAdjustment(a, bill['id']! as String, 'reversal', (newTotals['totalPaise']! as int) - (bill['total_paise']! as int), reason.trim(), approvedBy);
      }
      final remaining = await db.selectOne("SELECT count(*) AS n FROM order_lines WHERE order_id = ? AND status <> 'reversed'", [orderId]);
      if (remaining!['n'] == 0 && o['status'] == 'open') {
        await db.execute("UPDATE orders SET status = 'cancelled' WHERE id = ?", [orderId]);
        await _history(a, orderId, 'open', 'cancelled');
        _raise('table.status_changed', {'tableId': o['table_id'], 'status': 'free'});
      }
      await _bump(orderId);
      final after = await getOrder(orderId);
      await _audit(a, 'order.line_reversed', objectType: 'order_line', objectId: lineId, reason: reason.trim(),
          before: {'status': l['status'], 'orderTotalPaise': (before['totals']! as Map)['totalPaise']},
          after: {'status': 'reversed', 'amountPaise': amount, 'orderTotalPaise': (after['totals']! as Map)['totalPaise'], 'approvedBy': approvedBy});
      _raise('order.updated', {'orderId': orderId});
      return {...after, if (adjustment != null) 'adjustment': adjustment};
    });
  }

  /// AC-04: moves the whole order in one transaction. The partial unique index makes "target occupied"
  /// a hard conflict, and the version check stops two terminals racing on the same order.
  Future<Map<String, Object?>> transfer(Actor a, String orderId, String toTableId, {int? version}) async {
    a.require('order.transfer');
    await requireFeature('tables');
    return _tx(() async {
      final o = await _ownOrder(orderId);
      if (o['type'] != 'dine_in' || o['table_id'] == null) throw conflict('not_dine_in', 'Only dine-in orders sit at a table');
      if (!['open', 'billed'].contains(o['status'])) throw conflict('order_closed', 'Order is ${o['status']}');
      _checkVersion(o, version);
      if (o['table_id'] == toTableId) throw conflict('same_table', 'Order is already at that table');
      final target = await db.selectOne('SELECT * FROM tables WHERE id = ? AND deleted = 0', [toTableId]);
      if (target == null) throw notFound('Table');
      if (target['manual_status'] == 'unavailable') throw conflict('table_unavailable', 'Table ${target['name']} is marked out of use');
      if (!await ownsFloor(target['floor_id'] as String?)) {
        throw await _otherFloor(target['floor_id'] as String?, 'Moving an order there is not possible yet: table ${target['name']} and its orders');
      }
      final from = o['table_id']! as String;
      try {
        final n = await db.execute('UPDATE orders SET table_id = ?, version = version + 1, updated_at = ? WHERE id = ? AND version = ?',
            [toTableId, nowIso(clock()), orderId, o['version']]);
        if (n != 1) throw conflict('stale_version', 'Order changed on another terminal; reload and retry');
      } catch (e) {
        if (e is HubError) rethrow;
        if ('$e'.contains('UNIQUE')) throw conflict('table_occupied', 'Table ${target['name']} already has an open order');
        rethrow;
      }
      final id = uuidv7();
      final at = nowIso(clock());
      await db.execute('INSERT INTO table_transfers(id, order_id, from_table_id, to_table_id, actor, at) VALUES (?,?,?,?,?,?)', [id, orderId, from, toTableId, a.id, at]);
      await _outbox('table_transfer', id, 'create', {'id': id, 'orderId': orderId, 'fromTableId': from, 'toTableId': toTableId, 'actor': a.id, 'at': at});
      await _outbox('order', orderId, 'update', await _order(orderId));
      await _audit(a, 'order.transferred', objectType: 'order', objectId: orderId, before: {'tableId': from}, after: {'tableId': toTableId});
      _raise('order.transferred', {'orderId': orderId, 'fromTableId': from, 'toTableId': toTableId});
      _raise('table.status_changed', {'tableId': from, 'status': 'free'});
      _raise('table.status_changed', {'tableId': toTableId, 'status': 'occupied', 'orderId': orderId});
      return getOrder(orderId);
    });
  }

  // ------------------------------------------------------------------ bills

  Discount _discountOf(Map<String, Object?> bill) =>
      Discount.fromJson(bill['discount_json'] == null ? null : jsonDecode(bill['discount_json']! as String) as Map<String, Object?>);

  Future<Map<String, Object?>> _recomputeBill(Map<String, Object?> bill) async {
    final lines = await _lines(bill['order_id']! as String);
    final t = computeBill(_inputs(lines), discount: _discountOf(bill), tipPaise: bill['tip_paise']! as int);
    await db.execute(
      'UPDATE bills SET subtotal_paise = ?, discount_paise = ?, cgst_paise = ?, sgst_paise = ?, round_off_paise = ?, total_paise = ? WHERE id = ?',
      [t.subtotalPaise, t.discountPaise, t.cgstPaise, t.sgstPaise, t.roundOffPaise, t.totalPaise, bill['id']],
    );
    final updated = (await db.selectOne('SELECT * FROM bills WHERE id = ?', [bill['id']]))!;
    await _outbox('bill', bill['id']! as String, 'update', updated);
    return t.toJson()..remove('lines');
  }

  /// Restaurant number in hex (from the cloud code) / date / time of billing to the millisecond in IST:
  /// 007B/20261120/173045123. A clash (same millisecond) gets -2, -3 … so a number is never issued twice.
  Future<String> _nextInvoiceNo() async {
    final tenant = jsonDecode(await db.getMeta('tenant') ?? '{}') as Map<String, Object?>;
    // a floor's own main device puts its floor code in (007B-F1/…): two floors never issue the same number
    final code = (await hubInfo())['floorCode'];
    final base = invoiceNoAt('${restaurantHexId(tenant['code'] as String?)}${code == null ? '' : '-$code'}', clock());
    var no = base;
    for (var n = 2; await db.selectOne('SELECT 1 FROM bills WHERE invoice_no = ?', [no]) != null; n++) {
      no = '$base-$n';
    }
    return no;
  }

  /// Generates the bill (totals + unique invoice number) and locks the order against new lines.
  Future<Map<String, Object?>> generateBill(Actor a, String orderId, {Map<String, Object?>? discount, String? discountReason}) async {
    a.require('payment.take');
    await requireFeature('billing');
    final d = Discount.fromJson(discount);
    if (d is! NoDiscount) {
      a.require('discount.apply');
      final heavy = switch (d) {
        PercentDiscount(:final bp) => bp > config.discountReasonAboveBp,
        FlatDiscount() => true, // judged against the subtotal below
        NoDiscount() => false,
      };
      if (heavy && d is PercentDiscount && !isValidReason(discountReason)) {
        throw badRequest('reason_required', 'A reason is required for discounts above ${config.discountReasonAboveBp / 100}%');
      }
    }
    return _tx(() async {
      final o = await _ownOrder(orderId);
      if (o['status'] != 'open') throw conflict('order_not_open', 'Order is ${o['status']}');
      final lines = await _lines(orderId);
      if (lines.where((l) => l['status'] != 'reversed').isEmpty) throw conflict('empty_order', 'Nothing to bill');
      final BillTotals t;
      try {
        t = computeBill(_inputs(lines), discount: d);
      } on BillingError catch (e) {
        throw badRequest(e.code, e.message);
      }
      if (d is FlatDiscount && d.paise * 10000 > t.subtotalPaise * config.discountReasonAboveBp && !isValidReason(discountReason)) {
        throw badRequest('reason_required', 'A reason is required for discounts above ${config.discountReasonAboveBp / 100}%');
      }
      final id = uuidv7();
      final invoiceNo = await _nextInvoiceNo();
      final at = nowIso(clock());
      await db.execute(
        '''INSERT INTO bills(id, order_id, invoice_no, subtotal_paise, discount_paise, cgst_paise, sgst_paise, tip_paise, round_off_paise,
           total_paise, discount_json, discount_reason, status, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)''',
        [id, orderId, invoiceNo, t.subtotalPaise, t.discountPaise, t.cgstPaise, t.sgstPaise, 0, t.roundOffPaise, t.totalPaise,
         discount == null ? null : jsonEncode(discount), discountReason, 'open', at],
      );
      await db.execute("UPDATE orders SET status = 'billed' WHERE id = ?", [orderId]);
      await _history(a, orderId, 'open', 'billed');
      await _bump(orderId);
      final bill = (await db.selectOne('SELECT * FROM bills WHERE id = ?', [id]))!;
      await _outbox('bill', id, 'create', bill);
      if (d is! NoDiscount) {
        await _audit(a, 'bill.discount_applied', objectType: 'bill', objectId: id, after: {'discount': discount, 'discountPaise': t.discountPaise}, reason: discountReason);
      }
      _raise('bill.created', {'billId': id, 'orderId': orderId, 'invoiceNo': invoiceNo});
      _raise('table.status_changed', {'tableId': o['table_id'], 'status': 'bill_printed', 'orderId': orderId});
      return {...bill, 'lines': t.lines.map((x) => x.toJson()).toList()};
    });
  }

  Future<Map<String, Object?>> _bill(String id) async {
    final b = await db.selectOne('SELECT * FROM bills WHERE id = ?', [id]);
    if (b == null) throw notFound('Bill');
    return b;
  }

  /// AC-06: the tip goes to exactly one waiter; dine-in defaults to the order's waiter, and a dine-in tip with
  /// no waiter at all is refused so the cashier is prompted to pick one.
  Future<Map<String, Object?>> assignTip(Actor a, String billId, {required int amountPaise, String? waiterId}) async {
    a.require('payment.take');
    if (amountPaise < 0) throw badRequest('bad_tip', 'Tip cannot be negative');
    return _tx(() async {
      final bill = await _bill(billId);
      await _ownOrder(bill['order_id']! as String);
      if (bill['status'] != 'open') throw conflict('bill_paid', 'Bill is already paid');
      final o = await _order(bill['order_id']! as String);
      final waiter = waiterId ?? o['waiter_id'] as String?;
      if (waiter == null) throw badRequest('waiter_required', 'Choose the waiter who receives this tip');
      final u = await db.selectOne('SELECT * FROM users WHERE id = ?', [waiter]);
      final isWaiter = u != null && (jsonDecode(u['roles_json']! as String) as List).any((r) => (r as Map)['role'] == 'waiter');
      if (!isWaiter) throw badRequest('not_a_waiter', 'Tips can only be assigned to a waiter');
      await db.execute('UPDATE bills SET tip_paise = ? WHERE id = ?', [amountPaise, billId]);
      final totals = await _recomputeBill((await _bill(billId)));
      final id = uuidv7();
      final at = nowIso(clock());
      await db.execute('DELETE FROM tip_allocations WHERE bill_id = ?', [billId]);
      await db.execute('INSERT INTO tip_allocations(id, bill_id, waiter_id, amount_paise, actor, at) VALUES (?,?,?,?,?,?)', [id, billId, waiter, amountPaise, a.id, at]);
      await _outbox('tip_allocation', id, 'create', {'id': id, 'billId': billId, 'waiterId': waiter, 'amountPaise': amountPaise, 'actor': a.id, 'at': at});
      return {'billId': billId, 'waiterId': waiter, 'tipPaise': amountPaise, 'totals': totals};
    });
  }

  Future<List<Map<String, Object?>>> tipsByWaiter({String? waiterId}) => db.query(
      'SELECT t.waiter_id, u.name AS waiter_name, sum(t.amount_paise) AS tip_paise, count(*) AS bills FROM tip_allocations t '
      'LEFT JOIN users u ON u.id = t.waiter_id ${waiterId == null ? '' : 'WHERE t.waiter_id = ? '}GROUP BY t.waiter_id ORDER BY tip_paise DESC',
      [if (waiterId != null) waiterId]);

  /// AC-07: every payment carries an idempotency key; a repeated key returns the first result and never charges twice.
  Future<Map<String, Object?>> addPayment(Actor a, String billId, String? idempotencyKey,
      {required String mode, int? amountPaise, int? tenderedPaise, String? reference}) async {
    a.require('payment.take');
    if (idempotencyKey == null || idempotencyKey.length < 8 || idempotencyKey.length > 128) {
      throw badRequest('idempotency_key_required', 'Idempotency-Key header (8–128 chars) is required');
    }
    final existing = await db.selectOne('SELECT response_json FROM payments WHERE idempotency_key = ?', [idempotencyKey]);
    if (existing != null) return {...jsonDecode(existing['response_json']! as String) as Map<String, Object?>, 'replayed': true};
    await requireFeature('billing');
    return _tx(() async {
      final again = await db.selectOne('SELECT response_json FROM payments WHERE idempotency_key = ?', [idempotencyKey]);
      if (again != null) return {...jsonDecode(again['response_json']! as String) as Map<String, Object?>, 'replayed': true};
      final bill = await _bill(billId);
      await _ownOrder(bill['order_id']! as String);
      if (bill['status'] == 'paid') throw conflict('bill_paid', 'Bill is already fully paid');
      final paidSoFar = ((await db.selectOne('SELECT coalesce(sum(amount_paise),0) AS s FROM payments WHERE bill_id = ?', [billId]))!['s']! as int);
      final total = bill['total_paise']! as int;
      final PaymentInput input = switch (mode) {
        'cash' => PaymentInput.cash(tenderedPaise ?? (throw badRequest('tendered_required', 'Cash needs tenderedPaise'))),
        'upi' => PaymentInput.upi(amountPaise ?? (throw badRequest('amount_required', 'UPI needs amountPaise'))),
        'card' => PaymentInput.card(amountPaise ?? (throw badRequest('amount_required', 'Card needs amountPaise'))),
        _ => throw badRequest('bad_mode', 'mode must be cash, upi or card'),
      };
      final PaymentSummary s;
      try {
        s = applyPayments(total - paidSoFar, [input]);
      } on BillingError catch (e) {
        throw badRequest(e.code, e.message);
      }
      final applied = s.applied.single;
      final id = uuidv7();
      final at = nowIso(clock());
      final remaining = s.remainingPaise;
      final response = {
        'paymentId': id, 'billId': billId, 'mode': mode, 'amountPaise': applied.appliedPaise, 'tenderedPaise': tenderedPaise,
        'changePaise': applied.changePaise, 'remainingPaise': remaining, 'billStatus': remaining == 0 ? 'paid' : 'open', 'at': at,
      };
      await db.execute(
        'INSERT INTO payments(id, bill_id, mode, amount_paise, tendered_paise, change_paise, reference, idempotency_key, response_json, actor, at) VALUES (?,?,?,?,?,?,?,?,?,?,?)',
        [id, billId, mode, applied.appliedPaise, tenderedPaise, applied.changePaise, reference, idempotencyKey, jsonEncode(response), a.id, at],
      );
      await _outbox('payment', id, 'create', {...response, 'idempotencyKey': idempotencyKey, 'reference': reference});
      await _audit(a, 'payment.taken', objectType: 'bill', objectId: billId, after: {'mode': mode, 'amountPaise': applied.appliedPaise});
      if (remaining == 0) {
        await db.execute("UPDATE bills SET status = 'paid', closed_at = ? WHERE id = ?", [at, billId]);
        await _outbox('bill', billId, 'update', await _bill(billId));
        final orderId = bill['order_id']! as String;
        final o = await _order(orderId);
        await db.execute("UPDATE orders SET status = 'paid' WHERE id = ?", [orderId]);
        await _history(a, orderId, 'billed', 'paid');
        await _bump(orderId);
        _raise('bill.paid', {'billId': billId, 'orderId': orderId});
        _raise('table.status_changed', {'tableId': o['table_id'], 'status': 'free'});
      }
      return response;
    });
  }

  // ------------------------------------------------------------------ kitchen display (K1)

  static const _kdsFlow = {'new': ['preparing', 'ready'], 'preparing': ['ready'], 'ready': ['served']};

  /// Live kitchen queue: every ticket not yet served, oldest first, with its lines (reversed lines flagged
  /// so the kitchen stops cooking them), table / takeaway, waiter and age.
  Future<List<Map<String, Object?>>> kdsTickets() async {
    final tickets = await db.query("SELECT * FROM kitchen_tickets WHERE status <> 'served' ORDER BY created_at, kot_no");
    final out = <Map<String, Object?>>[];
    for (final k in tickets) {
      if (!await _ownsTicket(k)) continue; // another floor's kitchen tickets are shown on that floor
      final o = await _order(k['order_id']! as String);
      final ids = (jsonDecode(k['line_ids_json']! as String) as List).cast<String>().toSet();
      final lines = (await _lines(o['id']! as String)).where((l) => ids.contains(l['id']));
      out.add({
        'id': k['id'], 'kotNo': k['kot_no'], 'kotLabel': kotLabel(k), 'status': k['status'], 'createdAt': k['created_at'], 'readyAt': k['ready_at'],
        'orderId': o['id'], 'where': await _where(o), 'waiter': await _userName(o['waiter_id']),
        'lines': [
          for (final l in lines) {'id': l['id'], 'name': l['name_snapshot'], 'qty': l['qty'], 'notes': l['notes'], 'reversed': l['status'] == 'reversed'},
        ],
      });
    }
    return out;
  }

  /// Chef moves a ticket new → preparing → ready → served (new → ready allowed for quick items).
  Future<Map<String, Object?>> setTicketStatus(Actor a, String ticketId, String status) async {
    // with the kitchen display (Premium) the kitchen moves tickets; without it (Standard, Professional) there is no
    // kitchen screen staff, so whoever takes orders (owner, cashier, waiter) moves the KOT: cooking → ready → served
    if ((await license()).features.contains('kds')) {
      a.require('kds.update');
      await requireFeature('kds');
    } else {
      if (!a.permissions.contains('order.write')) a.require('kds.update');
      await requireFeature('billing');
    }
    return _tx(() async {
      final k = await db.selectOne('SELECT * FROM kitchen_tickets WHERE id = ?', [ticketId]);
      if (k == null) throw notFound('Kitchen ticket');
      await _ownOrder(k['order_id']! as String);
      final allowed = _kdsFlow[k['status']] ?? const <String>[];
      if (!allowed.contains(status)) throw conflict('bad_transition', 'Ticket is ${k['status']}; it cannot become $status');
      final at = nowIso(clock());
      final col = '${status}_at'; // preparing_at / ready_at / served_at — fixed set above, never user text
      await db.execute('UPDATE kitchen_tickets SET status = ?, $col = ? WHERE id = ?', [status, at, ticketId]);
      final row = (await db.selectOne('SELECT * FROM kitchen_tickets WHERE id = ?', [ticketId]))!;
      await _outbox('kitchen_ticket', ticketId, 'update', row);
      _raise('kds.ticket_status', {'ticketId': ticketId, 'orderId': k['order_id'], 'kotNo': k['kot_no'], 'status': status});
      return row;
    });
  }

  Future<bool> _ownsTicket(Map<String, Object?> k) async {
    final o = await db.selectOne('SELECT * FROM orders WHERE id = ?', [k['order_id']]);
    return o == null || await ownsFloor(await _floorOfOrder(o));
  }

  /// Kitchen status per KOT for an order (the waiter sees "ready" on the order screen).
  Future<List<Map<String, Object?>>> ticketsForOrder(String orderId) =>
      db.query("SELECT id, kot_no, status, created_at, ready_at, CASE WHEN series IS NULL THEN CAST(kot_no AS TEXT) ELSE series || '-' || kot_no END AS kot_label "
          'FROM kitchen_tickets WHERE order_id = ? ORDER BY kot_no', [orderId]);

  Future<Map<String, Object?>> _insertAdjustment(Actor a, String billId, String type, int amountPaise, String reason, String? approvedBy) async {
    final id = uuidv7();
    final at = nowIso(clock());
    await db.execute('INSERT INTO bill_adjustments(id, bill_id, type, amount_paise, reason, approved_by, actor, at) VALUES (?,?,?,?,?,?,?,?)',
        [id, billId, type, amountPaise, reason, approvedBy, a.id, at]);
    final row = (await db.selectOne('SELECT * FROM bill_adjustments WHERE id = ?', [id]))!;
    await _outbox('bill_adjustment', id, 'create', row);
    _raise('bill.adjusted', {'billId': billId, 'adjustmentId': id});
    return row;
  }

  /// Post-payment correction. The paid bill row stays untouched; the adjustment carries reason + approver.
  Future<Map<String, Object?>> addAdjustment(Actor a, String billId,
      {required int amountPaise, String? reason, String type = 'correction', String? approverUserId, String? approverPin}) async {
    if (!isValidReason(reason)) throw badRequest('reason_required', 'A reason is required');
    if (amountPaise == 0) throw badRequest('bad_amount', 'Adjustment amount cannot be zero');
    return _tx(() async {
      final bill = await _bill(billId);
      await _ownOrder(bill['order_id']! as String);
      if (bill['status'] != 'paid') throw conflict('bill_not_paid', 'Only paid bills take adjustments; edit the open bill instead');
      String? approvedBy;
      if (!a.permissions.contains('bill.adjust')) approvedBy = await _approve(approverUserId, approverPin, 'bill.adjust');
      final row = await _insertAdjustment(a, billId, type, amountPaise, reason!.trim(), approvedBy ?? a.userId);
      await _audit(a, 'bill.adjusted', objectType: 'bill', objectId: billId, after: row, reason: reason.trim());
      return row;
    });
  }

  // ------------------------------------------------------------------ printing (Build Spec §13)

  String _local(String iso, {bool date = true}) {
    final t = DateTime.parse(iso).toUtc().add(config.utcOffset);
    String two(int n) => n.toString().padLeft(2, '0');
    final hm = '${two(t.hour)}:${two(t.minute)}';
    return date ? '${two(t.day)}-${two(t.month)}-${t.year} $hm' : hm;
  }

  /// Printer settings per target (`bill`, `kot`), stored on the hub (T3).
  Future<Map<String, PrinterSettings>> printerSettings() async {
    final raw = jsonDecode(await db.getMeta('printers') ?? '{}') as Map<String, Object?>;
    return {
      for (final e in raw.entries)
        if (PrinterSettings.fromJson(e.value) case final p?) e.key: p,
    };
  }

  Future<Map<String, Object?>> setPrinterSettings(Actor a, Map<String, Object?> body) async {
    a.require('device.manage');
    return _tx(() async {
      final before = await printerSettings();
      final next = {...before};
      for (final target in const ['bill', 'kot']) {
        if (!body.containsKey(target)) continue;
        final v = body[target];
        if (v == null) {
          next.remove(target);
          continue;
        }
        next[target] = PrinterSettings.fromJson(v) ??
            (throw badRequest('bad_printer', '$target: host is required, port 1–65535, widthChars 48 (80 mm) or 32 (58 mm)'));
      }
      final json = {for (final e in next.entries) e.key: e.value.toJson()};
      await db.setMeta('printers', jsonEncode(json));
      await _audit(a, 'printers.updated', objectType: 'branch', objectId: config.branchId,
          before: {for (final e in before.entries) e.key: e.value.toJson()}, after: json);
      return json;
    });
  }

  /// KOTs go to the kitchen printer; a branch with a single printer uses the bill printer for both.
  Future<PrinterSettings?> _printerFor(String docType) async {
    final p = await printerSettings();
    return docType == 'kot' ? (p['kot'] ?? p['bill']) : p['bill'];
  }

  Future<bool> hasPrinter(String docType) async => await _printerFor(docType) != null;

  Future<String> _where(Map<String, Object?> order) async {
    if (order['type'] != 'dine_in') return 'TAKEAWAY';
    final t = await db.selectOne('SELECT name FROM tables WHERE id = ?', [order['table_id']]);
    return 'Table ${t?['name'] ?? '?'}';
  }

  Future<String?> _userName(Object? id) async =>
      id == null ? null : (await db.selectOne('SELECT name FROM users WHERE id = ?', [id]))?['name'] as String?;

  Future<Receipt> kotReceiptFor(String ticketId, {bool reprint = false, int width = 48}) async {
    final k = await db.selectOne('SELECT * FROM kitchen_tickets WHERE id = ?', [ticketId]);
    if (k == null) throw notFound('Kitchen ticket');
    final o = await _order(k['order_id']! as String);
    final ids = (jsonDecode(k['line_ids_json']! as String) as List).cast<String>().toSet();
    final lines = (await _lines(o['id']! as String)).where((l) => ids.contains(l['id']));
    return kotReceipt(
      width: width,
      kotNo: k['kot_no']! as int,
      series: k['series'] as String?,
      where: await _where(o),
      waiter: await _userName(o['waiter_id']),
      time: _local(k['created_at']! as String),
      lines: [for (final l in lines) KotPrintLine(name: l['name_snapshot']! as String, qty: l['qty']! as int, notes: l['notes'] as String?)],
      reprint: reprint,
    );
  }

  Future<Receipt> billReceiptFor(String billId, {bool duplicate = false, int width = 48}) async {
    final bill = await _bill(billId);
    final o = await _order(bill['order_id']! as String);
    final lines = (await _lines(o['id']! as String)).where((l) => l['status'] != 'reversed').toList();
    final t = computeBill(_inputs(lines), discount: _discountOf(bill), tipPaise: bill['tip_paise']! as int);
    final tenant = jsonDecode(await db.getMeta('tenant') ?? '{}') as Map<String, Object?>;
    final branch = jsonDecode(await db.getMeta('branch') ?? '{}') as Map<String, Object?>;
    final payments = await db.query('SELECT * FROM payments WHERE bill_id = ? ORDER BY at, id', [billId]);
    return billReceipt(
      width: width,
      restaurantName: (tenant['name'] ?? branch['name'] ?? 'Restaurant') as String,
      address: (branch['address'] ?? tenant['address']) as String?,
      gstin: (branch['gstin'] ?? tenant['gstin']) as String?,
      invoiceNo: bill['invoice_no']! as String,
      dateTime: _local(bill['created_at']! as String),
      where: await _where(o),
      waiter: await _userName(o['waiter_id']),
      lines: [
        for (var i = 0; i < lines.length; i++)
          BillPrintLine(
            name: lines[i]['name_snapshot']! as String,
            qty: lines[i]['qty']! as int,
            ratePaise: lines[i]['price_snapshot_paise']! as int,
            amountPaise: t.lines[i].amountPaise,
            taxRateBp: lines[i]['tax_rate_snapshot_bp']! as int,
            cgstPaise: t.lines[i].cgstPaise,
            sgstPaise: t.lines[i].sgstPaise,
          ),
      ],
      subtotalPaise: t.subtotalPaise,
      discountPaise: t.discountPaise,
      tipPaise: t.tipPaise,
      roundOffPaise: t.roundOffPaise,
      totalPaise: t.totalPaise,
      payments: [
        for (final p in payments)
          PaymentPrintLine(mode: p['mode']! as String, amountPaise: p['amount_paise']! as int,
              tenderedPaise: p['tendered_paise'] as int?, changePaise: (p['change_paise'] as int?) ?? 0),
      ],
      duplicate: duplicate,
    );
  }

  /// Prints a KOT or bill. The copy number is reserved in a transaction, so the first copy is the original and every
  /// later one carries REPRINT / DUPLICATE (and is audited). With no printer, or an unreachable one, the result is a PDF.
  Future<PrintOutcome> printDocument(Actor a, String docType, String objectId, {bool pdfOnly = false}) async {
    switch (docType) {
      case 'bill':
        a.require('payment.take');
        await _bill(objectId);
      case 'kot':
        a.require('order.write');
        if (await db.selectOne('SELECT id FROM kitchen_tickets WHERE id = ?', [objectId]) == null) throw notFound('Kitchen ticket');
      default:
        throw badRequest('bad_document', 'docType must be bill or kot');
    }
    final printer = pdfOnly ? null : await _printerFor(docType);
    final jobId = uuidv7();
    final copyNo = await _tx(() async {
      final n = ((await db.selectOne('SELECT count(*) AS n FROM print_jobs WHERE doc_type = ? AND object_id = ?', [docType, objectId]))!['n']! as int) + 1;
      await db.execute('INSERT INTO print_jobs(id, doc_type, object_id, copy_no, target, status, actor, at) VALUES (?,?,?,?,?,?,?,?)',
          [jobId, docType, objectId, n, printer == null ? null : '${printer.host}:${printer.port}', 'pdf', a.id, nowIso(clock())]);
      if (n > 1) await _audit(a, '$docType.reprinted', objectType: docType, objectId: objectId, after: {'copyNo': n});
      return n;
    });
    final width = printer?.widthChars ?? 48;
    final receipt = docType == 'bill'
        ? await billReceiptFor(objectId, duplicate: copyNo > 1, width: width)
        : await kotReceiptFor(objectId, reprint: copyNo > 1, width: width);
    String? error;
    if (printer != null) {
      try {
        await printerFor(printer).send(encodeEscPos(receipt));
        await db.execute("UPDATE print_jobs SET status = 'printed' WHERE id = ?", [jobId]);
        return PrintOutcome(status: 'printed', copyNo: copyNo, target: docType == 'kot' ? 'kot' : 'bill');
      } catch (e) {
        error = 'printer_unreachable';
        await db.execute('UPDATE print_jobs SET error = ? WHERE id = ?', ['$e'.length > 200 ? '$e'.substring(0, 200) : '$e', jobId]);
      }
    }
    return PrintOutcome(status: 'pdf', copyNo: copyNo, error: error ?? (pdfOnly ? null : 'no_printer'), pdf: await receiptPdf(receipt, title: '$docType $objectId'));
  }

  /// T3 test print: a sample layout to the chosen printer. Errors are reported, never swallowed.
  Future<Map<String, Object?>> testPrint(Actor a, String target) async {
    a.require('device.manage');
    final p = (await printerSettings())[target] ?? (throw badRequest('printer_not_configured', 'No $target printer is set up'));
    final r = testReceipt(width: p.widthChars, printerLabel: '${target.toUpperCase()} printer ${p.host}:${p.port}', time: _local(nowIso(clock())));
    try {
      await printerFor(p).send(encodeEscPos(r));
    } catch (e) {
      throw HubError(502, 'printer_unreachable', 'Could not reach the $target printer at ${p.host}:${p.port}');
    }
    await db.execute('INSERT INTO print_jobs(id, doc_type, object_id, copy_no, target, status, actor, at) VALUES (?,?,?,?,?,?,?,?)',
        [uuidv7(), 'test', target, 1, '${p.host}:${p.port}', 'printed', a.id, nowIso(clock())]);
    return {'status': 'printed', 'target': target};
  }

  Future<void> close() async {
    await _events.close();
  }
}

enum _JoinStatus { pending, approved, denied }

/// One phone waiting for the owner's approval on the main device (see [HubService.requestStaffJoin]).
class _JoinRequest {
  _JoinRequest(this.id, this.pollSecret, this.userId, this.userName, this.deviceName, this.platform, this.expiresAt);
  /// Public id for the owner's approval list and decide calls.
  final String id;
  /// Secret the phone polls with; never sent to devices other than the one that asked.
  final String pollSecret;
  final String userId;
  final String? userName;
  final String deviceName;
  final String platform;
  final DateTime expiresAt;
  _JoinStatus status = _JoinStatus.pending;
  Map<String, Object?>? result;
}
