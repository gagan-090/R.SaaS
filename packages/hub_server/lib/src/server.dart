import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'hub_service.dart';
import 'relay.dart';
import 'tls.dart';
import 'util.dart';

/// HTTP + WebSocket API of the branch hub (Build Spec §09), served at /hub/v1.
/// Devices send `X-Device-Token`; staff actions also send `Authorization: Bearer <session token>`.
class HubServer {
  HubServer(this.hub, {required this.hubName, this.certFingerprint, this.refreshStaff, this.addStaff, this.consoleSession, this.cloudUrl, this.addresses,
      this.afterPeerWrite, http.Client Function(String fingerprint)? peerClientFor, this.peerPort = 8443})
      : _peerClientFor = peerClientFor ?? ((fp) => IOClient(HubTls.pinnedClient(fp)..connectionTimeout = const Duration(seconds: 4)));

  /// One main device per floor on a shared Wi-Fi: after passing a change on to another floor's main device, read it
  /// back from there at once (PeerSync), so this device's waiters see it.
  final Future<void> Function()? afterPeerWrite;
  final http.Client Function(String fingerprint) _peerClientFor;
  final int peerPort;

  final HubService hub;
  final Future<void> Function()? refreshStaff;

  /// Forwards "add a person" to the cloud (null when the hub runs without a cloud link, e.g. in tests).
  final Future<Map<String, Object?>> Function(Map<String, Object?> body)? addStaff;

  /// Asks the cloud for an owner-console session for a user (null without a cloud link).
  final Future<Map<String, Object?>> Function(String actorUserId)? consoleSession;
  final String hubName;

  /// SHA-256 fingerprint of the hub's TLS certificate; clients pin it at pairing.
  final String? certFingerprint;

  /// The cloud API (`…/api/v1`): devices on another network reach this hub through its relay.
  final String? cloudUrl;

  /// Every address this device answers on (Wi-Fi, Ethernet, VPN such as Tailscale), best first.
  final Future<List<String>> Function()? addresses;
  HttpServer? _server;
  final _sockets = <WebSocketChannel>{};
  StreamSubscription<HubEvent>? _sub;

  Response _json(Object? body, [int status = 200]) =>
      Response(status, body: body == null ? null : jsonEncode(body), headers: {'content-type': 'application/json'});

  Future<Map<String, Object?>> _body(Request r) async {
    final s = await r.readAsString();
    if (s.isEmpty) return {};
    try {
      final v = jsonDecode(s);
      if (v is Map<String, Object?>) return v;
    } catch (_) {}
    throw badRequest('bad_json', 'Body must be a JSON object');
  }

  Future<Actor> _actor(Request r) {
    // passed on by another main device of the branch for its waiter (see [_floorRouting])
    if (r.headers['x-peer-actor'] != null) return hub.peerActor(r.headers['x-peer-key'], r.headers['x-peer-actor']);
    final auth = r.headers['authorization'];
    return hub.authenticate(r.headers['x-device-token'], auth != null && auth.startsWith('Bearer ') ? auth.substring(7) : null);
  }

  Future<Actor> _staff(Request r) async {
    final a = await _actor(r);
    if (a.userId == null) throw unauthorized('staff_login_required', 'Sign in with your PIN first');
    return a;
  }

  /// A print request answers JSON when the printer took the job, otherwise the PDF itself (Build Spec §09).
  Response _printed(PrintOutcome o) => o.pdf == null
      ? _json(o.toJson())
      : Response.ok(o.pdf, headers: {
          'content-type': 'application/pdf',
          'x-print-status': o.status,
          'x-print-copy': '${o.copyNo}',
          if (o.error != null) 'x-print-error': o.error!,
        });

  int? _int(Object? v) => v is int ? v : null;

  Router get router {
    final r = Router();

    r.get('/health', (Request q) => _json({'status': 'ok', 'hub': hubName, 'time': nowIso()}));

    // a terminal the owner chose in the console as the new main device fetches its one-time code here
    r.get('/promotion', (Request q) async {
      final deviceId = await hub.authenticateDevice(q.headers['x-device-token']);
      final p = await hub.promotionFor(deviceId);
      return p == null ? _json({'pending': false}) : _json({'pending': true, ...p});
    });

    // ---- pairing
    // also the discovery probe: a new device on the Wi-Fi scans for this and shows which restaurant it found
    r.get('/pairing/info', (Request q) async {
      final tenant = jsonDecode(await hub.db.getMeta('tenant') ?? '{}') as Map;
      final h = await hub.hubInfo();
      // the name the owner gave it (Android calls every phone "localhost"); retired = another device took over
      return _json({'app': 'bhojmitra-hub', 'hubName': h['name'] ?? hubName, 'retired': h['isHub'] == false, 'restaurant': tenant['name'], 'restaurantId': tenant['id'], 'branchId': hub.config.branchId,
        'branchCode': hub.config.branchCode, 'certFingerprint': certFingerprint, 'addresses': await addresses?.call() ?? const <String>[],
        'hubId': h['deviceId'], 'floorId': h['floorId'], 'floorName': h['floorName'], 'staffAnyFloor': h['staffAnyFloor'] != false,
        // the branch's other main devices: a phone that walks to their floor trusts only these certificates
        'peers': [
          for (final p in (h['peers'] as List?) ?? const [])
            if (p is Map && p['fingerprint'] != null) {'fingerprint': p['fingerprint'], 'floorId': p['floorId'], 'floorName': p['floorName'], 'name': p['name']},
        ],
        // one cloud relay per branch: only the primary main device offers it
        'cloudUrl': h['isPrimary'] == false ? null : cloudUrl});
    });
    // a fresh pass for this device (to move to another floor's main device), null with a single main device
    r.get('/pairing/pass', (Request q) async => _json({'devicePass': await hub.devicePass(await hub.authenticateDevice(q.headers['x-device-token']))}));
    r.post('/pairing/roam', (Request q) async {
      if (q.headers[relayHeader] != null) throw HubError(403, 'not_relayed', 'Moving to another floor works on that floor\'s Wi-Fi');
      final b = await _body(q);
      return _json(await hub.roam(b['devicePass'] as String?, b['sessionPass'] as String?), 201);
    });
    // another floor's main device on this network reads this one's orders (Setup C: floors share one network)
    r.get('/peer/events', (Request q) async {
      if (q.headers[relayHeader] != null) throw HubError(403, 'not_relayed', 'Main devices sync with each other only on the restaurant network');
      await hub.checkPeerKey(q.headers['x-peer-key']);
      return _json(await hub.peerEvents(int.tryParse(q.url.queryParameters['after'] ?? '') ?? 0));
    });

    // the relay asks whether a device token is one of this hub's devices before it sends live events to it
    r.get('/whoami', (Request q) async {
      final deviceId = await hub.authenticateDevice(q.headers['x-device-token']);
      return _json({'deviceId': deviceId});
    });
    r.post('/pairing/claim', (Request q) async {
      if (q.headers[relayHeader] != null) throw HubError(403, 'not_relayed', 'Join the main device once on its Wi-Fi');
      final b = await _body(q);
      return _json(await hub.claimPairing('${b['code'] ?? ''}', '${b['deviceName'] ?? 'Device'}', '${b['platform'] ?? ''}'), 201);
    });

    // a new device joins with a staff member's email + PIN (the main device checks it against its synced staff list)
    r.post('/pairing/staff-claim', (Request q) async {
      // a 4-digit PIN must not be guessable from the internet: a device joins once on the main device's Wi-Fi
      if (q.headers[relayHeader] != null) throw HubError(403, 'not_relayed', 'Join the main device once on its Wi-Fi');
      final b = await _body(q);
      final preview = b['preview'] == true;
      return _json(await hub.claimWithStaff('${b['email'] ?? ''}', '${b['pin'] ?? ''}', '${b['deviceName'] ?? 'Device'}', '${b['platform'] ?? ''}', preview: preview),
          preview ? 200 : 201);
    });

    // a phone with no route to this main device asks through the cloud relay; the owner approves it here, on the main device
    r.post('/pairing/staff-requests', (Request q) async {
      if (q.headers[relayHeader] == null) throw HubError(400, 'use_staff_claim', 'Join on the restaurant Wi-Fi with email + PIN');
      final b = await _body(q);
      return _json(await hub.requestStaffJoin('${b['email'] ?? ''}', '${b['pin'] ?? ''}', '${b['deviceName'] ?? 'Device'}', '${b['platform'] ?? ''}'), 202);
    });
    r.get('/pairing/staff-requests/<id>', (Request q, String id) async {
      final s = hub.joinRequestStatus(id);
      if (s == null) throw HubError(404, 'not_found', 'This request expired. Sign in again.');
      return _json(s);
    });
    r.get('/pairing/staff-requests', (Request q) async {
      if (q.headers[relayHeader] != null) throw HubError(403, 'not_relayed', 'Approve new devices on the main device');
      final a = await _staff(q);
      a.require('staff.manage');
      return _json({'requests': hub.pendingJoinRequests()});
    });
    r.post('/pairing/staff-requests/<id>/decide', (Request q, String id) async {
      if (q.headers[relayHeader] != null) throw HubError(403, 'not_relayed', 'Approve new devices on the main device');
      final a = await _staff(q);
      a.require('staff.manage');
      final b = await _body(q);
      return _json(await hub.decideJoinRequest(id, approve: b['approve'] == true));
    });

    // ---- session
    r.post('/session/login', (Request q) async {
      final deviceId = await hub.authenticateDevice(q.headers['x-device-token']);
      final b = await _body(q);
      try { await refreshStaff?.call().timeout(const Duration(seconds: 5)); } catch (_) { /* Offline: use the last synced PIN. */ }
      return _json(await hub.staffLogin(deviceId, '${b['userId']}', '${b['pin']}'));
    });

    // ---- state & reads
    r.get('/staff', (Request q) async {
      await _actor(q);
      return _json(await hub.staff());
    });
    // owner / Restaurant Admin adds a person from the POS: checked here, forwarded to the cloud (which re-checks and
    // enforces email + plan rules), then pulled straight back so the new person can sign in on any device at once
    r.post('/staff', (Request q) async {
      final a = await _staff(q);
      a.require('staff.manage');
      final add = addStaff;
      if (add == null) throw HubError(503, 'offline', 'This main device has no cloud link');
      final b = await _body(q);
      final created = await add({
        'actorUserId': a.userId,
        for (final k in ['name', 'email', 'phone', 'role', 'customRoleId', 'pin', 'canDiscount']) if (b[k] != null) k: b[k],
      });
      try {
        await refreshStaff?.call().timeout(const Duration(seconds: 10));
      } catch (_) {
        // the regular sync brings them within a minute
      }
      return _json(created, 201);
    });

    // the owner console in the POS opens signed in as the owner / Restaurant Admin using this device (no second sign-in)
    r.post('/console-session', (Request q) async {
      final a = await _staff(q);
      a.require('staff.manage'); // owner and Restaurant Admin; the cloud checks the role again
      final cs = consoleSession;
      if (cs == null) throw HubError(503, 'offline', 'This main device has no cloud link');
      return _json(await cs(a.userId!));
    });

    r.get('/menu', (Request q) async {
      await _actor(q);
      return _json(await hub.menu());
    });
    r.post('/menu/items/<id>/toggle-availability', (Request q, String id) async {
      final a = await _staff(q);
      return _json(await hub.toggleItemAvailability(a, id));
    });
    r.get('/media/<id>', (Request q, String id) async {
      await _actor(q);
      final m = await hub.media(id);
      if (m == null) throw notFound('Image');
      return Response.ok(m.bytes, headers: {'content-type': m.contentType, 'cache-control': 'private, max-age=86400'});
    });
    r.get('/branch', (Request q) async {
      await _actor(q);
      return _json(await hub.branchInfo());
    });
    r.get('/state', (Request q) async {
      await _actor(q);
      return _json(await hub.state());
    });
    r.get('/orders/<id>', (Request q, String id) async {
      (await _staff(q)).require('order.read');
      return _json(await hub.getOrder(id));
    });
    r.get('/bills', (Request q) async {
      (await _staff(q)).require('order.read');
      final d = q.url.queryParameters['date'];
      return _json(await hub.billsOn(d == null ? DateTime.now().toUtc().add(const Duration(hours: 5, minutes: 30)) : DateTime.parse(d)));
    });
    r.get('/reports/tips', (Request q) async {
      final a = await _staff(q);
      if (a.permissions.contains('reports.read') || a.permissions.contains('payment.take')) return _json(await hub.tipsByWaiter());
      // waiters (reports.own) see only their own tips
      if (a.permissions.contains('reports.own')) return _json(await hub.tipsByWaiter(waiterId: a.userId));
      throw forbidden('missing_permission', 'Missing permission: reports.read');
    });

    // ---- kitchen display
    r.get('/kds/tickets', (Request q) async {
      (await _staff(q)).require('kds.read');
      return _json(await hub.kdsTickets());
    });
    r.post('/kds/tickets/<id>/status', (Request q, String id) async {
      final a = await _staff(q);
      return _json(await hub.setTicketStatus(a, id, '${(await _body(q))['status']}'));
    });
    r.get('/sync/status', (Request q) async {
      await _actor(q);
      return _json(await hub.syncStatus());
    });

    // ---- orders
    r.post('/orders', (Request q) async {
      final a = await _staff(q);
      final b = await _body(q);
      return _json(await hub.openOrder(a, type: '${b['type']}', tableId: b['tableId'] as String?, waiterId: b['waiterId'] as String?), 201);
    });
    r.post('/orders/<id>/lines', (Request q, String id) async {
      final a = await _staff(q);
      final b = await _body(q);
      final lines = ((b['lines'] as List?) ?? const []).cast<Map<String, Object?>>();
      return _json(await hub.addLines(a, id, lines, version: _int(b['version'])), 201);
    });
    r.patch('/orders/<id>/lines/<lineId>', (Request q, String id, String lineId) async {
      final a = await _staff(q);
      final b = await _body(q);
      return _json(await hub.updateLine(a, id, lineId, qty: _int(b['qty']), notes: b['notes'] as String?, version: _int(b['version'])));
    });
    r.post('/orders/<id>/kot', (Request q, String id) async {
      final a = await _staff(q);
      final kot = await hub.sendKot(a, id);
      // Auto-print to the kitchen printer when one is set up; the KOT is committed either way.
      final print = await hub.hasPrinter('kot')
          ? (await hub.printDocument(a, 'kot', kot['ticketId']! as String)).toJson()
          : {'status': 'no_printer'};
      return _json({...kot, 'print': print}, 201);
    });
    r.post('/kot/<id>/print', (Request q, String id) async => _printed(await hub.printDocument(await _staff(q), 'kot', id, pdfOnly: (await _body(q))['pdf'] == true)));
    r.post('/orders/<id>/lines/<lineId>/reverse', (Request q, String id, String lineId) async {
      final a = await _staff(q);
      final b = await _body(q);
      return _json(await hub.reverseLine(a, id, lineId,
          reason: b['reason'] as String?, approverUserId: b['approverUserId'] as String?, approverPin: b['approverPin'] as String?));
    });
    r.post('/orders/<id>/transfer', (Request q, String id) async {
      final a = await _staff(q);
      final b = await _body(q);
      return _json(await hub.transfer(a, id, '${b['toTableId']}', version: _int(b['version'])));
    });
    r.post('/orders/<id>/bill', (Request q, String id) async {
      final a = await _staff(q);
      final b = await _body(q);
      return _json(await hub.generateBill(a, id, discount: b['discount'] as Map<String, Object?>?, discountReason: b['discountReason'] as String?), 201);
    });

    // ---- bills
    r.post('/bills/<id>/print', (Request q, String id) async {
      final a = await _staff(q);
      final b = await _body(q);
      // ifPrinter: the POS auto-prints after billing only when a printer is set up (no PDF, no copy counted)
      if (b['ifPrinter'] == true && !await hub.hasPrinter('bill')) return _json({'status': 'no_printer'});
      return _printed(await hub.printDocument(a, 'bill', id, pdfOnly: b['pdf'] == true));
    });
    r.post('/bills/<id>/payments', (Request q, String id) async {
      final a = await _staff(q);
      final b = await _body(q);
      final res = await hub.addPayment(a, id, q.headers['idempotency-key'],
          mode: '${b['mode']}', amountPaise: _int(b['amountPaise']), tenderedPaise: _int(b['tenderedPaise']), reference: b['reference'] as String?);
      return _json(res, res['replayed'] == true ? 200 : 201);
    });
    r.post('/bills/<id>/tip', (Request q, String id) async {
      final a = await _staff(q);
      final b = await _body(q);
      final amt = _int(b['amountPaise']);
      if (amt == null) throw badRequest('amount_required', 'amountPaise is required');
      return _json(await hub.assignTip(a, id, amountPaise: amt, waiterId: b['waiterId'] as String?));
    });
    r.post('/bills/<id>/adjustments', (Request q, String id) async {
      final a = await _staff(q);
      final b = await _body(q);
      final amt = _int(b['amountPaise']);
      if (amt == null) throw badRequest('amount_required', 'amountPaise is required');
      return _json(await hub.addAdjustment(a, id, amountPaise: amt, reason: b['reason'] as String?,
          approverUserId: b['approverUserId'] as String?, approverPin: b['approverPin'] as String?), 201);
    });

    // ---- printers (T3)
    r.get('/printers', (Request q) async {
      (await _staff(q)).require('device.manage');
      return _json({for (final e in (await hub.printerSettings()).entries) e.key: e.value.toJson()});
    });
    r.put('/printers', (Request q) async {
      final a = await _staff(q);
      return _json(await hub.setPrinterSettings(a, await _body(q)));
    });
    r.post('/printers/<target>/test', (Request q, String target) async => _json(await hub.testPrint(await _staff(q), target)));

    // ---- events (WebSocket): state.snapshot on connect, then deltas
    r.get('/events', (Request q) async {
      await hub.authenticateDevice(q.headers['x-device-token'] ?? q.url.queryParameters['deviceToken']);
      return webSocketHandler((WebSocketChannel ch, _) async {
        _sockets.add(ch);
        ch.sink.add(jsonEncode({'type': 'state.snapshot', 'branch_id': hub.config.branchId, 'at': nowIso(), 'data': await hub.state()}));
        ch.stream.listen((_) {}, onDone: () => _sockets.remove(ch), onError: (_) => _sockets.remove(ch));
      })(q);
    });

    return r;
  }

  Middleware get _errors => (inner) => (req) async {
        try {
          return await inner(req);
        } on HubError catch (e) {
          return _json(e.toJson(), e.status);
        } on HijackException {
          rethrow; // WebSocket upgrade — shelf handles it
        } catch (e, st) {
          stderr.writeln('hub error: $e\n$st');
          return _json({'statusCode': 500, 'code': 'internal', 'message': 'Internal error'}, 500);
        }
      };

  Handler get handler {
    final root = Router()..mount('/hub/v1/', router.call);
    return const Pipeline().addMiddleware(_errors).addMiddleware(_floorRouting).addHandler(root.call);
  }

  /// A waiter works on any floor from any main device: a request about another floor's table, order, bill or kitchen
  /// ticket is passed on to that floor's main device (its single writer) over the restaurant network, as that waiter,
  /// and its answer returned. Separate networks: that main device cannot be reached and the waiter is told so.
  Middleware get _floorRouting => (inner) => (Request r) async {
        final path = r.url.path;
        if (!path.startsWith('hub/v1/') || r.headers['x-peer-actor'] != null) return inner(r);
        final seg = path.substring('hub/v1/'.length).split('/');
        if (!const {'orders', 'bills', 'kds', 'kot'}.contains(seg.first)) return inner(r);
        final text = await r.readAsString();
        final req = r.change(body: text);
        Map<String, Object?> body = const {};
        try {
          final v = text.isEmpty ? null : jsonDecode(text);
          if (v is Map<String, Object?>) body = v;
        } catch (_) {}
        final owner = await hub.ownerOfRequest(r.method, seg, body);
        if (owner == null) return inner(req);
        final key = (await hub.hubInfo())['branchKey'] as String?;
        final a = await _actor(req); // this waiter, checked here first
        final p = owner.peer;
        final fp = p['fingerprint'] as String?;
        final addrs = [for (final x in (p['addresses'] as List?) ?? const []) '$x'];
        if (key != null && fp != null) {
          final c = _peerClientFor(fp);
          try {
            for (final addr in addrs) {
              try {
                final out = http.Request(r.method, Uri.parse('https://$addr:$peerPort/$path${r.url.hasQuery ? '?${r.url.query}' : ''}'))
                  ..headers.addAll({
                    'content-type': 'application/json',
                    'x-peer-key': HubService.peerKey(key),
                    'x-peer-actor': jsonEncode({'userId': a.userId, 'deviceId': a.deviceId}),
                    if (r.headers['idempotency-key'] != null) 'idempotency-key': r.headers['idempotency-key']!,
                  })
                  ..body = text;
                final res = await http.Response.fromStream(await c.send(out).timeout(const Duration(seconds: 15)));
                if (r.method != 'GET' && res.statusCode < 400) {
                  try {
                    await afterPeerWrite?.call().timeout(const Duration(seconds: 8));
                  } catch (_) {
                    // shows here with the next sync
                  }
                }
                return Response(res.statusCode, body: res.bodyBytes, headers: {
                  for (final e in res.headers.entries)
                    if (e.key == 'content-type' || e.key.startsWith('x-print-')) e.key: e.value,
                });
              } catch (_) {
                // that address does not answer: try the next one
              }
            }
          } finally {
            c.close();
          }
        }
        final f = owner.floorId == null ? null : await hub.db.selectOne('SELECT name FROM floors WHERE id = ?', [owner.floorId]);
        throw HubError(409, 'other_floor_unreachable',
            '${f?['name'] ?? 'That floor'} has its own main device ("${p['name'] ?? 'main device'}"), and it cannot be reached on this Wi-Fi. '
            'Check it is on with BhojMitra open, or take the order on a device on that floor.');
      };

  /// Starts on [port] (0 = any). Pass a [SecurityContext] to serve HTTPS with the pinned self-signed cert.
  Future<HttpServer> start({InternetAddress? address, int port = 8443, SecurityContext? tls}) async {
    _sub = hub.events.listen((e) {
      final msg = jsonEncode(e.toJson(hub.config.branchId));
      for (final s in _sockets.toList()) {
        s.sink.add(msg);
      }
    });
    _server = await io.serve(handler, address ?? InternetAddress.anyIPv4, port, securityContext: tls);
    return _server!;
  }

  Future<void> stop() async {
    await _sub?.cancel();
    for (final s in _sockets.toList()) {
      await s.sink.close();
    }
    await _server?.close(force: true);
  }
}
