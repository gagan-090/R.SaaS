import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:rsaas_hub/rsaas_hub.dart';
import 'package:test/test.dart';

import 'harness.dart';

void main() {
  late Harness h;
  setUp(() async => h = await Harness.start());
  tearDown(() => h.close());

  Map<String, Object?> body(String pin, {String email = 'ravi@demo.test'}) => {'email': email, 'pin': pin, 'deviceName': 'Ravi phone', 'platform': 'android'};

  // a relayed request: the hub's own relay client adds the marker header
  Future<Map<String, Object?>> relayed(String method, String path, {Map<String, Object?>? json}) async {
    final c = RelayClient('https://cloud.test/api/v1', 'hub-cloud-token', h.server.handler);
    final r = await c.handle({'id': 'r${DateTime.now().microsecondsSinceEpoch}', 'method': method, 'path': path,
      'headers': {'content-type': 'application/json'}, if (json != null) 'body': jsonEncode(json)});
    return {'status': r['status'], 'body': jsonDecode(utf8.decode(base64Decode(r['bodyB64'] as String)))};
  }

  test('a relayed join waits for the owner; approval hands the token over once', () async {
    final req = await relayed('POST', 'pairing/staff-requests', json: body(Harness.pins[Harness.cashier]!));
    expect(req['status'], 202);
    final id = (req['body'] as Map)['requestId'] as String;

    final pending = await relayed('GET', 'pairing/staff-requests/$id');
    expect(pending['body'], {'status': 'pending'});

    final owner = await h.login(Harness.owner);
    final list = await h.get('/pairing/staff-requests', session: owner);
    final publicId = ((list.body as Map)['requests'] as List).single['requestId'] as String;
    // the owner's list never shows the phone's poll secret
    expect(publicId, isNot(id));
    expect(list.body.toString(), isNot(contains(id)));

    expect((await h.post('/pairing/staff-requests/$publicId/decide', session: owner, body: {'approve': true})).status, 200);

    final done = await relayed('GET', 'pairing/staff-requests/$id');
    expect(done['body'], containsPair('status', 'approved'));
    expect((done['body'] as Map)['deviceToken'], isA<String>());
    expect(await relayed('GET', 'pairing/staff-requests/$id'), {'status': 404, 'body': isA<Map>()});
  });

  test('a denied join gets no token', () async {
    final id = ((await relayed('POST', 'pairing/staff-requests', json: body(Harness.pins[Harness.cashier]!)))['body'] as Map)['requestId'] as String;
    final owner = await h.login(Harness.owner);
    final publicId = ((await h.get('/pairing/staff-requests', session: owner)).body as Map)['requests'].single['requestId'] as String;
    await h.post('/pairing/staff-requests/$publicId/decide', session: owner, body: {'approve': false});
    final r = await relayed('GET', 'pairing/staff-requests/$id');
    expect(r['body'], {'status': 'denied'});
  });

  test('a wrong PIN is refused and counts toward the lockout', () async {
    for (var i = 0; i < 5; i++) {
      expect((await relayed('POST', 'pairing/staff-requests', json: body('0000')))['status'], 401);
    }
    expect((await relayed('POST', 'pairing/staff-requests', json: body(Harness.pins[Harness.cashier]!)))['status'], 429);
    // the restaurant's own Wi-Fi keeps its own counter: internet guesses do not lock it out
    expect((await h.post('/pairing/staff-claim', body: {...body(Harness.pins[Harness.cashier]!), 'preview': true})).status, 200);
  });

  test('only the main device\'s own staff can list or approve; a request is refused on the Wi-Fi route', () async {
    final id = ((await relayed('POST', 'pairing/staff-requests', json: body(Harness.pins[Harness.cashier]!)))['body'] as Map)['requestId'] as String;
    final cashier = await h.login(Harness.cashier);
    expect((await h.get('/pairing/staff-requests', session: cashier)).status, 403);
    expect((await h.post('/pairing/staff-requests/$id/decide', session: cashier, body: {'approve': true})).status, 403);
    // the poll secret is not an approval id
    final owner = await h.login(Harness.owner);
    expect((await h.post('/pairing/staff-requests/$id/decide', session: owner, body: {'approve': true})).status, 404);
    // the same route without the relay marker is refused (phones on the Wi-Fi use /pairing/staff-claim)
    final direct = await http.post(Uri.parse('${h.base}/pairing/staff-requests'), headers: {'content-type': 'application/json'}, body: jsonEncode(body('1234')));
    expect(direct.statusCode, 400);
    // pending requests are not visible to the phone's poll as a token
    expect((await relayed('GET', 'pairing/staff-requests/$id'))['body'], {'status': 'pending'});
  });
}
