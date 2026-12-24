import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rsaas_pos/hub/hub_api.dart';

void main() {
  const branch = '0190a000-0000-7000-8000-00000000b001';
  const req = 'R3q0c2Vzc2lvbi10b2tlbi1mb3ItdGVzdGluZy1vbmx5';

  test('a phone with no Wi-Fi route waits for the owner, then joins through the cloud relay', () async {
    var polls = 0;
    final client = MockClient((r) async {
      if (r.url.path == '/api/v1/relay/join-requests') {
        expect(jsonDecode(r.body), {'email': 'ravi@demo.test', 'pin': '1234', 'deviceName': 'Ravi phone', 'platform': 'android'});
        return http.Response(jsonEncode({'requestId': req, 'branchId': branch, 'user': {'name': 'Ravi'}}), 202, headers: {'content-type': 'application/json'});
      }
      expect(r.url.path, '/api/v1/relay/b/$branch/join-requests/$req');
      polls++;
      final body = polls < 2 ? {'status': 'pending'} : {'status': 'approved', 'deviceToken': 'tok', 'user': {'id': 'u1', 'name': 'Ravi'}, 'devicePass': 'dp'};
      return http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});
    });
    final statuses = <String>[];
    final joined = await joinThroughCloud(cloudUrl: 'https://cloud.test/api/v1/', email: 'ravi@demo.test', pin: '1234', deviceName: 'Ravi phone',
        platform: 'android', every: const Duration(milliseconds: 1), client: client, onStatus: statuses.add);
    expect(polls, 2);
    expect(statuses, isNotEmpty);
    expect(joined.baseUrl, 'https://cloud.test/api/v1/relay/b/$branch/hub/v1');
    expect(joined.relay, isTrue);
    expect(joined.fingerprint, isNull);
    expect(joined.deviceToken, 'tok');
    expect(joined.userId, 'u1');
  });

  test('a denied request gives the owner\'s answer, not a token', () async {
    final client = MockClient((r) async {
      if (r.method == 'POST') return http.Response(jsonEncode({'requestId': req, 'branchId': branch}), 202, headers: {'content-type': 'application/json'});
      return http.Response(jsonEncode({'status': 'denied'}), 200, headers: {'content-type': 'application/json'});
    });
    await expectLater(
      joinThroughCloud(cloudUrl: 'https://cloud.test/api/v1', email: 'ravi@demo.test', pin: '1234', deviceName: 'x', platform: 'android',
          every: const Duration(milliseconds: 1), client: client),
      throwsA(isA<HubApiException>().having((e) => e.code, 'code', 'denied')),
    );
  });

  test('the cloud refuses (main device offline) with its own message', () async {
    final client = MockClient((r) async => http.Response(jsonEncode({'code': 'hub_offline', 'message': 'The main device is not online.'}), 503,
        headers: {'content-type': 'application/json'}));
    await expectLater(
      joinThroughCloud(cloudUrl: 'https://cloud.test/api/v1', email: 'ravi@demo.test', pin: '1234', deviceName: 'x', platform: 'android', client: client),
      throwsA(isA<HubApiException>().having((e) => e.message, 'message', 'The main device is not online.')),
    );
  });
}
