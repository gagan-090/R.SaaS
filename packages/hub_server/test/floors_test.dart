import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rsaas_hub/rsaas_hub.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'harness.dart';

/// One main device per floor (plan feature multi_floor_hub): each floor's main device is the only writer for its tables.
void main() {
  group('hybrid logical clock', () {
    test('never goes backwards, and moves past clocks seen from other floors', () {
      var now = DateTime.utc(2026, 11, 30, 10, 31, 22, 120);
      final c = Hlc('aaaa0001', clock: () => now);
      final a = c.now(), b = c.now();
      expect(a, '2026-11-30T10:31:22.120Z-0000-aaaa0001');
      expect(b, '2026-11-30T10:31:22.120Z-0001-aaaa0001');
      now = now.subtract(const Duration(minutes: 5)); // the device clock was set back
      expect(c.now().compareTo(b), greaterThan(0));
      c.receive('2026-11-30T11:00:00.000Z-0007-bbbb0002'); // another floor's main device is ahead
      final after = c.now();
      expect(after.compareTo('2026-11-30T11:00:00.000Z-0007-bbbb0002'), greaterThan(0));
      expect(after.startsWith('2026-11-30T11:00:00.000Z-0009'), isTrue);
      c.receive('not a clock');
    });
  });

  group('floor main devices', () {
    late Harness h;
    const f2 = 'f2';

    Future<void> floors({String? mine, String? code, List<String> others = const []}) async {
      await h.hub.applyConfig({
        'hub': {'deviceId': '01900000-0000-7000-8000-00000000ab01', 'floorId': mine, 'floorCode': code, 'floorName': mine == null ? null : 'Ground',
          'isPrimary': mine == null || mine == 'f1', 'floorHubs': [for (final o in others) {'floorId': o, 'name': 'POS $o'}]},
        'floors': [{'id': 'f1', 'name': 'Ground', 'sortOrder': 0, 'deleted': false}, {'id': f2, 'name': 'First floor', 'sortOrder': 1, 'deleted': false}],
        'tables': [{'id': Harness.t3, 'floorId': f2, 'name': '3', 'seats': 4, 'layoutX': 0, 'layoutY': 0, 'deleted': false}],
      });
    }

    setUp(() async => h = await Harness.start());
    tearDown(() => h.close());

    test('writes only its own floor; its own KOT and bill series; events carry clock, floor and main device', () async {
      await floors(mine: 'f1', code: 'G', others: [f2]);
      final s = await h.login(Harness.cashier);
      final o = (await h.post('/orders', session: s, body: {'type': 'dine_in', 'tableId': Harness.t1})).json;
      expect(o['floor_id'], 'f1');
      final other = await h.post('/orders', session: s, body: {'type': 'dine_in', 'tableId': Harness.t3});
      expect(other.status, 409);
      expect(other.code, 'other_floor');
      expect(other.json['message'], contains('First floor'));

      await h.post('/orders/${o['id']}/lines', session: s, body: {'lines': [{'menuItemId': Harness.naan, 'qty': 2}]});
      final kot = (await h.post('/orders/${o['id']}/kot', session: s)).json;
      expect(kot['kotLabel'], 'G-1');
      final bill = (await h.post('/orders/${o['id']}/bill', session: s)).json;
      expect(bill['invoice_no'], matches(RegExp(r'^[0-9A-F]{4}-G/\d{8}/\d{9}$')));
      // a transfer to the other floor's table is refused (needs both main devices)
      expect((await h.post('/orders/${o['id']}/transfer', session: s, body: {'toTableId': Harness.t3})).code, 'other_floor');

      final rows = await h.hub.db.query('SELECT hlc, payload FROM sync_outbox ORDER BY seq');
      final clocks = [for (final r in rows) r['hlc']! as String];
      expect(clocks, everyElement(endsWith('-0000ab01')));
      expect([...clocks]..sort(), clocks);
      final order = rows.map((r) => jsonDecode(r['payload']! as String) as Map).firstWhere((p) => p['id'] == o['id']);
      expect(order, containsPair('floorId', 'f1'));
      expect(order, containsPair('hubId', '01900000-0000-7000-8000-00000000ab01'));
    });

    test('another floor\'s orders (from the cloud) show here but stay read-only; its kitchen tickets stay on its floor', () async {
      await floors(mine: 'f1', code: 'G', others: [f2]);
      const theirs = '01900000-0000-7000-8000-0000000000e9';
      await h.hub.applyHistory([
        {'eventId': '01900000-0000-7000-8000-0000000000e1', 'entity': 'order', 'entityId': theirs, 'op': 'create', 'createdAt': '2026-11-30T10:00:00.000Z',
          'hlc': '2026-11-30T10:00:00.000Z-0000-0000ab02',
          'payload': {'id': theirs, 'type': 'dine_in', 'table_id': Harness.t3, 'status': 'open', 'opened_by': Harness.waiter, 'opened_at': '2026-11-30T10:00:00.000Z',
            'version': 1, 'updated_at': '2026-11-30T10:00:00.000Z', 'floor_id': f2}},
        {'eventId': '01900000-0000-7000-8000-0000000000e2', 'entity': 'kitchen_ticket', 'entityId': '01900000-0000-7000-8000-0000000000e3', 'op': 'create',
          'createdAt': '2026-11-30T10:00:01.000Z',
          'payload': {'id': '01900000-0000-7000-8000-0000000000e3', 'order_id': theirs, 'kot_no': 1, 'series': 'F1', 'line_ids_json': '[]', 'status': 'new', 'created_at': '2026-11-30T10:00:01.000Z'}},
      ]);
      final s = await h.login(Harness.cashier);
      final state = (await h.get('/state', session: s)).json;
      expect((state['tables'] as List).firstWhere((t) => (t as Map)['id'] == Harness.t3), containsPair('status', 'occupied'));
      expect([for (final f in state['floors']! as List) (f as Map)['own']], [true, false]);
      expect(state['kds'], isEmpty);
      expect((await h.post('/orders/$theirs/lines', session: s, body: {'lines': [{'menuItemId': Harness.naan, 'qty': 1}]})).code, 'other_floor');
      // our clock moved past the other floor's
      await h.post('/orders', session: s, body: {'type': 'takeaway'});
      final mine = (await h.hub.db.selectOne('SELECT max(hlc) AS h FROM sync_outbox'))!['h']! as String;
      expect(mine.compareTo('2026-11-30T10:00:00.000Z-0000-0000ab02'), greaterThan(0));
    });

    test('a main device for every floor keeps the floors that have no main device of their own', () async {
      await floors(others: [f2]);
      final s = await h.login(Harness.cashier);
      expect((await h.post('/orders', session: s, body: {'type': 'dine_in', 'tableId': Harness.t1})).status, 201);
      expect((await h.post('/orders', session: s, body: {'type': 'dine_in', 'tableId': Harness.t3})).code, 'other_floor');
      final o = (await h.post('/orders', session: s, body: {'type': 'takeaway'})).json;
      await h.post('/orders/${o['id']}/lines', session: s, body: {'lines': [{'menuItemId': Harness.naan, 'qty': 1}]});
      expect((await h.post('/orders/${o['id']}/kot', session: s)).json['kotLabel'], '1'); // no floor series: as before
    });

    test('joining: a preview says who it is and their usual floor without adding a device; pairing info names the floor', () async {
      await floors(mine: f2, code: 'F1', others: ['f1']);
      await h.hub.db.execute('UPDATE users SET assigned_floor_id = ? WHERE id = ?', [f2, Harness.cashier]);
      final before = (await h.hub.db.selectOne('SELECT count(*) AS n FROM devices'))!['n'];
      final p = await h.post('/pairing/staff-claim', body: {'email': 'ravi@demo.test', 'pin': Harness.pins[Harness.cashier], 'preview': true, 'platform': 'android'});
      expect(p.status, 200);
      expect(p.json['user'], containsPair('assignedFloorId', f2));
      expect(p.json.containsKey('deviceToken'), isFalse);
      expect((await h.hub.db.selectOne('SELECT count(*) AS n FROM devices'))!['n'], before);
      expect((await h.post('/pairing/staff-claim', body: {'email': 'ravi@demo.test', 'pin': '0000', 'preview': true})).status, 401);

      final s = HubServer(h.hub, hubName: 'x', cloudUrl: 'https://cloud.test/api/v1');
      final info = jsonDecode(await (await s.handler(Request('GET', Uri.parse('http://hub/hub/v1/pairing/info')))).readAsString()) as Map;
      expect(info, containsPair('floorId', f2));
      expect(info, containsPair('floorName', 'Ground'));
      expect(info['cloudUrl'], isNull); // not the primary: the branch's relay is on the primary
    });
  });

  test('a main device the owner replaced takes no new devices and says so; it gives its own name, not "localhost"', () async {
    final h = await Harness.start();
    addTearDown(h.close);
    await h.hub.applyConfig({'hub': {'deviceId': 'x', 'isHub': false, 'name': 'Ground cashier'}});
    final r = await h.post('/pairing/staff-claim', body: {'email': 'ravi@demo.test', 'pin': Harness.pins[Harness.cashier], 'deviceName': 'p', 'platform': 'android'});
    expect(r.status, 409);
    expect(r.code, 'not_main_device');
    final info = (await h.get('/pairing/info')).json;
    expect(info['retired'], isTrue);
    expect(info['hubName'], 'Ground cashier');
    // its own staff keep working on it
    expect((await h.post('/orders', session: await h.login(Harness.cashier), body: {'type': 'takeaway'})).status, 201);
  });

  group('two floors: moving a phone and syncing on a shared network', () {
    late Harness g, f;
    const a = '01900000-0000-7000-8000-00000000ab01', b = '01900000-0000-7000-8000-00000000ab02';
    Future<void> setup(Harness h, String me, String floor, String code, String other, String otherFloor, {bool anyFloor = true}) => h.hub.applyConfig({
          'hub': {'deviceId': me, 'floorId': floor, 'floorCode': code, 'floorName': floor, 'isPrimary': floor == 'f1', 'branchKey': 'k-shared', 'staffAnyFloor': anyFloor,
            'floorHubs': [{'floorId': otherFloor}],
            'peers': [{'hubId': other, 'floorId': otherFloor, 'floorName': otherFloor, 'name': 'POS', 'fingerprint': 'FP-$other', 'addresses': ['10.0.0.9']}]},
          'floors': [{'id': 'f1', 'name': 'Ground', 'sortOrder': 0, 'deleted': false}, {'id': 'f2', 'name': 'First floor', 'sortOrder': 1, 'deleted': false}],
          'tables': [{'id': Harness.t3, 'floorId': 'f2', 'name': '3', 'seats': 4, 'layoutX': 0, 'layoutY': 0, 'deleted': false}],
        });
    setUp(() async {
      g = await Harness.start();
      f = await Harness.start();
      await setup(g, a, 'f1', 'G', b, 'f2');
      await setup(f, b, 'f2', 'F1', a, 'f1');
    });
    tearDown(() async {
      await g.close();
      await f.close();
    });

    test('a waiter walks to the other floor: the phone moves there by itself and stays signed in', () async {
      final joined = await f.hub.claimWithStaff('ravi@demo.test', Harness.pins[Harness.cashier]!, 'Ravi phone', 'android');
      final session = await f.hub.staffLogin(joined['deviceId']! as String, Harness.cashier, Harness.pins[Harness.cashier]!);
      final moved = await g.hub.roam(joined['devicePass'] as String?, session['sessionPass'] as String?);
      expect(moved['deviceId'], joined['deviceId']);
      final actor = await g.hub.authenticate(moved['deviceToken']! as String, moved['sessionToken']! as String);
      expect(actor.userId, Harness.cashier);
      // a second move (back and forth) just renews it
      expect((await g.hub.roam(moved['devicePass'] as String?, null))['sessionToken'], isNull);
      // tampered or another restaurant's pass: no
      await expectLater(g.hub.roam('${joined['devicePass']}x', null), throwsA(isA<HubError>().having((e) => e.status, 'status', 401)));
      await expectLater(g.hub.roam(signPass('other-key', {'t': 'device', 'b': Harness.branchId, 'd': 'x', 'exp': '2999-01-01T00:00:00Z'}), null), throwsA(isA<HubError>()));
      // never through the internet
      final relayed = await g.server.handler(Request('POST', Uri.parse('http://hub/hub/v1/pairing/roam'), headers: {'x-rsaas-relay': '1', 'content-type': 'application/json'},
          body: jsonEncode({'devicePass': joined['devicePass']})));
      expect(relayed.statusCode, 403);
    });

    test('the owner keeps staff on their own floor: moving is refused', () async {
      await setup(g, a, 'f1', 'G', b, 'f2', anyFloor: false);
      final joined = await f.hub.claimWithStaff('ravi@demo.test', Harness.pins[Harness.cashier]!, 'Ravi phone', 'android');
      await expectLater(g.hub.roam(joined['devicePass'] as String?, null), throwsA(isA<HubError>().having((e) => e.code, 'code', 'floor_locked')));
    });

    test('shared network: each floor\'s main device reads the other\'s orders, only with the branch key', () async {
      final s = await g.login(Harness.cashier);
      final o = (await g.post('/orders', session: s, body: {'type': 'dine_in', 'tableId': Harness.t1})).json;
      await g.post('/orders/${o['id']}/lines', session: s, body: {'lines': [{'menuItemId': Harness.naan, 'qty': 2}]});
      await g.post('/orders/${o['id']}/kot', session: s);
      final seen = <String>[];
      http.Client toGround(String fp) => MockClient((r) async {
            seen.add('$fp ${r.url.host}');
            final res = await g.server.handler(Request(r.method, Uri.parse('http://hub${r.url.path}?${r.url.query}'), headers: r.headers));
            return http.Response(await res.readAsString(), res.statusCode);
          });
      final sync = PeerSync(f.hub, clientFor: toGround);
      expect(await sync.syncOnce(), greaterThan(0));
      expect(seen.first, 'FP-$a 10.0.0.9'); // only the certificate the cloud listed
      final fs = await f.login(Harness.cashier);
      final state = (await f.get('/state', session: fs)).json;
      expect((state['tables'] as List).firstWhere((t) => (t as Map)['id'] == Harness.t1), containsPair('status', 'occupied'));
      expect((await f.get('/sync/status', session: fs)).json['peers'], [containsPair('reachable', true)]);
      expect(await sync.syncOnce(), 0); // nothing new: the cursor moved on
      // without the key nothing is shared
      final res = await g.server.handler(Request('GET', Uri.parse('http://hub/hub/v1/peer/events?after=0'), headers: {'x-peer-key': 'nope'}));
      expect(res.statusCode, 401);
    });
  });

  group('one Wi-Fi, a main device per floor: a waiter works on every floor from the main device he joined', () {
    late Harness g, f;
    const a = '01900000-0000-7000-8000-00000000ab01', b = '01900000-0000-7000-8000-00000000ab02';
    Future<void> setup(Harness h, String me, String floor, String code, String other, String otherFloor) => h.hub.applyConfig({
          'hub': {'deviceId': me, 'isHub': true, 'floorId': floor, 'floorCode': code, 'floorName': floor, 'isPrimary': floor == 'f1', 'branchKey': 'k-shared',
            'staffAnyFloor': true, 'floorHubs': [{'floorId': otherFloor}],
            'peers': [{'hubId': other, 'floorId': otherFloor, 'floorName': otherFloor, 'name': 'POS $otherFloor', 'fingerprint': 'FP-$other', 'addresses': ['10.0.0.9']}]},
          'floors': [{'id': 'f1', 'name': 'Ground', 'sortOrder': 0, 'deleted': false}, {'id': 'f2', 'name': 'First floor', 'sortOrder': 1, 'deleted': false}],
          'tables': [{'id': Harness.t3, 'floorId': 'f2', 'name': '3', 'seats': 4, 'layoutX': 0, 'layoutY': 0, 'deleted': false}],
        });
    setUp(() async {
      g = await Harness.start();
      f = await Harness.start();
      await setup(g, a, 'f1', 'G', b, 'f2');
      await setup(f, b, 'f2', 'F1', a, 'f1');
    });
    tearDown(() async {
      await g.close();
      await f.close();
    });

    /// The ground floor's main device as the waiter's phone sees it, reaching the 1st floor's one over "the Wi-Fi".
    HubServer ground({bool reachable = true}) {
      late final HubServer s;
      final sync = PeerSync(g.hub, clientFor: (fp) => MockClient((r) async {
            final res = await f.server.handler(Request(r.method, Uri.parse('http://hub${r.url.path}?${r.url.query}'), headers: r.headers));
            return http.Response(await res.readAsString(), res.statusCode);
          }));
      s = HubServer(g.hub, hubName: 'G', afterPeerWrite: () => sync.syncOnce(), peerClientFor: (fp) {
        expect(fp, 'FP-$b'); // only the certificate the cloud listed
        return MockClient((r) async {
          if (!reachable) throw http.ClientException('No route to host');
          final res = await f.server.handler(Request(r.method, Uri.parse('http://hub${r.url.path}${r.url.hasQuery ? '?${r.url.query}' : ''}'),
              headers: r.headers, body: r.body));
          return http.Response.bytes(await res.read().expand((x) => x).toList(), res.statusCode, headers: res.headers);
        });
      });
      return s;
    }

    Future<(int, Map<String, Object?>)> call(HubServer s, String session, String method, String path, [Object? body]) async {
      final res = await s.handler(Request(method, Uri.parse('http://hub/hub/v1$path'),
          headers: {'x-device-token': g.deviceToken, 'authorization': 'Bearer $session', 'content-type': 'application/json', 'idempotency-key': 'k-$path'},
          body: body == null ? null : jsonEncode(body)));
      final t = await res.readAsString();
      return (res.statusCode, t.isEmpty ? <String, Object?>{} : (jsonDecode(t) as Map).cast<String, Object?>());
    }

    test('order, KOT, bill and payment on the 1st floor through the ground floor\'s main device', () async {
      final s = ground();
      final session = await g.login(Harness.waiter);
      final (st, o) = await call(s, session, 'POST', '/orders', {'type': 'dine_in', 'tableId': Harness.t3});
      expect(st, 201, reason: '$o');
      expect(o['floor_id'], 'f2');
      // written by the 1st floor's main device, its single writer, as this waiter
      expect((await f.hub.db.selectOne('SELECT opened_by FROM orders WHERE id = ?', [o['id']]))!['opened_by'], Harness.waiter);
      // and already here, so this phone's table map shows it
      expect(await g.hub.db.selectOne('SELECT 1 FROM orders WHERE id = ?', [o['id']]), isNotNull);
      expect((await call(s, session, 'POST', '/orders/${o['id']}/lines', {'lines': [{'menuItemId': Harness.naan, 'qty': 2}]})).$1, 201);
      final kot = await call(s, session, 'POST', '/orders/${o['id']}/kot');
      expect(kot.$2['kotLabel'], 'F1-1');
      expect((await call(s, session, 'GET', '/orders/${o['id']}')).$2['lines'], hasLength(1));
      final cashier = await g.login(Harness.cashier);
      final bill = await call(s, cashier, 'POST', '/orders/${o['id']}/bill');
      expect(bill.$1, 201, reason: '${bill.$2}');
      expect(bill.$2['invoice_no'], contains('-F1/'));
      final pay = await call(s, cashier, 'POST', '/bills/${bill.$2['id']}/payments', {'mode': 'cash', 'tenderedPaise': 1000000});
      expect(pay.$1, anyOf(200, 201), reason: '${pay.$2}');
      expect((await f.hub.db.selectOne('SELECT status FROM bills WHERE id = ?', [bill.$2['id']]))!['status'], 'paid');
      // its own floor still works locally
      expect((await call(s, session, 'POST', '/orders', {'type': 'dine_in', 'tableId': Harness.t1})).$1, 201);
    });

    test('permissions are checked as that person: a waiter cannot take payment on another floor either', () async {
      final s = ground();
      final session = await g.login(Harness.waiter);
      final (_, o) = await call(s, session, 'POST', '/orders', {'type': 'dine_in', 'tableId': Harness.t3});
      expect((await call(s, session, 'POST', '/orders/${o['id']}/bill')).$1, 403);
    });

    test('separate networks: the other floor\'s main device cannot be reached, and the waiter is told why', () async {
      final r = await call(ground(reachable: false), await g.login(Harness.waiter), 'POST', '/orders', {'type': 'dine_in', 'tableId': Harness.t3});
      expect(r.$1, 409);
      expect(r.$2['code'], 'other_floor_unreachable');
      expect('${r.$2['message']}', contains('First floor'));
    });

    test('a passed-on request needs the branch key', () async {
      final res = await f.server.handler(Request('POST', Uri.parse('http://hub/hub/v1/orders'),
          headers: {'x-peer-actor': jsonEncode({'userId': Harness.owner}), 'x-peer-key': 'guess', 'content-type': 'application/json'},
          body: jsonEncode({'type': 'dine_in', 'tableId': Harness.t3})));
      expect(res.statusCode, 401);
    });
  });
}
