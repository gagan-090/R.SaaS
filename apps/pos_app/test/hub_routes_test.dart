import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:rsaas_pos/hub/hub_api.dart';
import 'package:rsaas_pos/hub/pinning.dart' show ProbedHub;
import 'package:rsaas_pos/state/app_state.dart';

const lan1 = 'https://192.168.1.5:8443/hub/v1';
const lan2 = 'https://192.168.2.9:8443/hub/v1';
const relay = 'https://cloud.test/api/v1/relay/b/01900000-0000-7000-8000-000000000b01/hub/v1';

http.Response json(Object body, [int status = 200]) => http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

void main() {
  test('a dead address costs nothing: the hub address that answers is used, and its other routes are learned', () async {
    final seen = <String>[];
    (List<String>, String?)? learned;
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      certFingerprint: 'AA:BB',
      alternates: const [lan2],
      onRoutes: (l, r) => learned = (l, r),
      scan: () async => const [],
      client: MockClient((r) async {
        seen.add(r.url.toString());
        if (r.url.host == '192.168.1.5') throw http.ClientException('No route to host');
        if (r.url.path.endsWith('/pairing/info')) {
          return json({'certFingerprint': 'AA:BB', 'addresses': ['192.168.2.9', '100.101.1.2'], 'cloudUrl': 'https://cloud.test/api/v1', 'branchId': '01900000-0000-7000-8000-000000000b01'});
        }
        return json({'ok': true});
      }),
    );
    expect(await api.state(), {'ok': true});
    expect(api.activeUrl, lan2);
    expect(seen.where((u) => u.endsWith('/state')), ['$lan2/state']);
    await Future<void>.delayed(Duration.zero);
    expect(learned, isNotNull);
    expect(learned!.$1, [lan2, 'https://100.101.1.2:8443/hub/v1']);
    expect(learned!.$2, relay);
  });

  test('no hub address answers: the request goes through the cloud relay, and photos come from the cloud', () async {
    final seen = <http.BaseRequest>[];
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      certFingerprint: 'AA:BB',
      relayUrl: relay,
      onRoutes: (_, _) {},
      scan: () async => const [],
      client: MockClient((r) async {
        seen.add(r);
        if (r.url.host != 'cloud.test') throw http.ClientException('Connection refused');
        if (r.url.path.endsWith('/media/m1')) return http.Response.bytes([1, 2, 3], 200);
        return json({'id': 'o1'}, 201);
      }),
    );
    expect(await api.openOrder(type: 'takeaway'), {'id': 'o1'});
    expect(api.viaRelay, isTrue);
    final post = seen.lastWhere((r) => r.method == 'POST');
    expect(post.url.toString(), '$relay/orders');
    expect(post.headers['x-device-token'], 'dev');
    expect(post.headers['x-relay-timeout'], '20');
    expect(await api.media('m1'), [1, 2, 3]);
    expect(seen.last.url.toString(), 'https://cloud.test/api/v1/media/m1');
  });

  test('the relay says the main device is offline: "Kitchen hub offline"', () async {
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      relayUrl: relay,
      client: MockClient((r) async {
        if (r.url.host != 'cloud.test') throw http.ClientException('Connection refused');
        return json({'statusCode': 503, 'code': 'hub_offline', 'message': 'The main device is offline or has no internet'}, 503);
      }),
    );
    await expectLater(api.state(), throwsA(isA<HubApiException>().having((e) => e.code, 'code', 'hub_offline')));
  });

  test('the main device got a new IP on this Wi-Fi: a scan finds the same certificate and uses it', () async {
    final found = <(List<String>, String?)>[];
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      certFingerprint: 'AA:BB',
      alternates: const [lan2],
      onRoutes: (l, r) => found.add((l, r)),
      scan: () async => [
        (host: '192.168.1.77', port: 8443, fingerprint: 'CC:DD', info: const <String, dynamic>{}), // another restaurant's hub
        (host: '192.168.1.40', port: 8443, fingerprint: 'AA:BB', info: const <String, dynamic>{}),
      ],
      client: MockClient((r) async {
        if (r.url.host != '192.168.1.40') throw http.ClientException('No route to host');
        return json({'ok': true});
      }),
    );
    await expectLater(api.state(), throwsA(isA<HubApiException>()));
    await Future<void>.delayed(Duration.zero);
    expect(api.activeUrl, 'https://192.168.1.40:8443/hub/v1');
    expect(found.last.$1.first, 'https://192.168.1.40:8443/hub/v1');
    expect(await api.state(), {'ok': true});
  });

  test('live events through the relay: the state first, then each change in order', () async {
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      relayUrl: relay,
      client: MockClient((r) async {
        if (r.url.host != 'cloud.test') throw http.ClientException('Connection refused');
        if (r.url.path.endsWith('/events')) {
          return switch (r.url.queryParameters['after']) {
            null => json({'seq': 4, 'events': [], 'reset': false}),
            '4' => json({'seq': 6, 'events': [{'type': 'kds.updated', 'n': 5}, {'type': 'order.updated', 'n': 6}], 'reset': false}),
            _ => json({'statusCode': 503, 'code': 'hub_offline'}, 503),
          };
        }
        return json({'openOrders': []});
      }),
    );
    final got = <Map<String, dynamic>>[];
    await expectLater(api.events().forEach(got.add), throwsA(isA<HubApiException>()));
    expect(got.map((e) => e['type']), ['state.snapshot', 'kds.updated', 'order.updated']);
    expect(got.first['data'], {'openOrders': []});
  });

  test('a freshly joined device (one address, no relay yet) learns the relay on its Wi-Fi and uses it on another floor', () async {
    var sameWifi = true;
    (List<String>, String?)? learned;
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      certFingerprint: 'AA:BB',
      onRoutes: (l, r) => learned = (l, r),
      scan: () async => const [],
      client: MockClient((r) async {
        if (r.url.host == 'cloud.test') return json({'via': 'relay'});
        if (!sameWifi) throw http.ClientException('No route to host');
        if (r.url.path.endsWith('/pairing/info')) {
          return json({'certFingerprint': 'AA:BB', 'addresses': ['192.168.1.5'], 'cloudUrl': 'https://cloud.test/api/v1', 'branchId': '01900000-0000-7000-8000-000000000b01'});
        }
        return json({'via': 'lan'});
      }),
    );
    expect(await api.state(), {'via': 'lan'});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(learned?.$2, relay);
    sameWifi = false;
    expect(await api.state(), {'via': 'relay'});
  });

  test('a live connection that drops picks the route again, with no request needed (idle device on another floor)', () async {
    final api = HttpHubApi(
      baseUrl: 'https://127.0.0.1:1/hub/v1', // health answers through the mock; the WebSocket cannot connect
      deviceToken: 'dev',
      relayUrl: relay,
      client: MockClient((r) async => json({'ok': true})),
    );
    expect(await api.state(), {'ok': true});
    expect(api.activeUrl, isNotNull);
    await expectLater(api.events().drain<void>(), throwsA(anything));
    expect(api.activeUrl, isNull);
  });

  test('the phone prefers mobile data (Wi-Fi without internet): the main device is reached over the Wi-Fi itself', () async {
    var onWifi = false;
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      certFingerprint: 'AA:BB',
      onRoutes: (_, _) {},
      scan: () async => const [],
      wifi: (on) async {
        onWifi = on;
        return true;
      },
      client: MockClient((r) async {
        if (!onWifi) throw http.ClientException('No route to host');
        return json({'ok': true});
      }),
    );
    expect(await api.state(), {'ok': true});
    expect(onWifi, isTrue);
  });

  test('not found on the Wi-Fi either: the phone goes back to its own network for the relay', () async {
    final calls = <bool>[];
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      certFingerprint: 'AA:BB',
      relayUrl: relay,
      onRoutes: (_, _) {},
      scan: () async => const [],
      wifi: (on) async {
        calls.add(on);
        return true;
      },
      client: MockClient((r) async => r.url.host == 'cloud.test' ? json({'ok': true}) : throw http.ClientException('x')),
    );
    expect(await api.state(), {'ok': true});
    expect(calls, [true, false]);
  });

  test('the main device was set up again: says to join again and never connects to the new certificate', () async {
    final api = HttpHubApi(
      baseUrl: lan1,
      deviceToken: 'dev',
      certFingerprint: 'AA:BB',
      relayUrl: relay,
      onRoutes: (_, _) {},
      scan: () async => [(host: '192.168.1.40', port: 8443, fingerprint: 'CC:DD', info: const <String, dynamic>{'branchId': '01900000-0000-7000-8000-000000000b01'})],
      client: MockClient((r) async => r.url.host == 'cloud.test' ? json({'code': 'hub_offline'}, 503) : throw http.ClientException('x')),
    );
    await expectLater(api.state(), throwsA(isA<HubApiException>()));
    await Future<void>.delayed(Duration.zero);
    await expectLater(api.state(), throwsA(isA<HubApiException>().having((e) => e.message, 'message', contains('join it again'))));
    expect(api.activeUrl, isNull);
  });

  group('joining when several main devices answer (one per floor)', () {
    ProbedHub hub(String host, String floor, {String restaurant = 'Demo'}) =>
        (host: host, port: 8443, fingerprint: 'FP-$host', info: <String, dynamic>{'floorId': floor, 'floorName': 'Floor $floor', 'restaurant': restaurant});
    final hubs = [hub('10.0.0.2', 'f1'), hub('10.0.0.3', 'f2'), hub('10.0.0.9', 'x', restaurant: 'Next door')];

    Future<(JoinedHub?, List<String>)> join({String? usual, Future<ProbedHub?> Function(List<ProbedHub>)? choose}) async {
      final calls = <String>[];
      final j = await findAndJoinHub(email: 'ravi@demo.test', pin: '1234', deviceName: 'Phone', platform: 'android', choose: choose, scan: () async => hubs,
          clientFor: (fp) => MockClient((r) async {
                final b = jsonDecode(r.body) as Map;
                calls.add('${r.url.host}${b['preview'] == true ? ' preview' : ''}');
                if (r.url.host == '10.0.0.9') return json({'code': 'invalid_credentials', 'message': 'Wrong email or PIN'}, 401);
                if (b['preview'] == true) return json({'user': {'id': 'u1', 'name': 'Ravi', 'assignedFloorId': usual}});
                return json({'deviceId': 'd1', 'deviceToken': 'tok-${r.url.host}', 'user': {'name': 'Ravi'}}, 201);
              }));
      return (j, calls);
    }

    test('the person\'s usual floor is joined; another restaurant\'s main device is never joined', () async {
      final (j, calls) = await join(usual: 'f2');
      expect(j!.baseUrl, 'https://10.0.0.3:8443/hub/v1');
      expect(j.fingerprint, 'FP-10.0.0.3');
      expect(calls, ['10.0.0.2 preview', '10.0.0.3 preview', '10.0.0.9 preview', '10.0.0.3']);
    });

    test('a main device the owner replaced is never offered or joined', () async {
      final calls = <String>[];
      final old = (host: '10.0.0.4', port: 8443, fingerprint: 'FP-old', info: <String, dynamic>{'retired': true, 'hubName': 'Old cashier'});
      final j = await findAndJoinHub(email: 'ravi@demo.test', pin: '1234', deviceName: 'Phone', platform: 'android',
          choose: (_) async => fail('nothing to choose'), scan: () async => [old, hubs.first],
          clientFor: (fp) => MockClient((r) async {
                calls.add(r.url.host);
                return json({'deviceId': 'd1', 'deviceToken': 'tok-${r.url.host}', 'user': {'name': 'Ravi'}}, 201);
              }));
      expect(j!.deviceToken, 'tok-10.0.0.2');
      expect(calls, ['10.0.0.2']);
      await expectLater(findAndJoinHub(email: 'e', pin: '1', deviceName: 'p', platform: 'android', scan: () async => [old]),
          throwsA(isA<HubApiException>().having((e) => e.code, 'code', 'not_main_device')));
    });

    test('no usual floor: the person picks it; closing the list joins nothing', () async {
      final (j, _) = await join(choose: (l) async => l.firstWhere((h) => h.info['floorId'] == 'f1'));
      expect(j!.deviceToken, 'tok-10.0.0.2');
      await expectLater(join(choose: (_) async => null), throwsA(isA<HubApiException>().having((e) => e.code, 'code', 'cancelled')));
    });
  });

  group('a waiter walks to another floor (one main device per floor)', () {
    test('this floor\'s main device is not here but another floor\'s is: the device moves there, keeping the sign-in', () async {
      final roamed = <(String, String?)>[];
      final api = HttpHubApi(
        baseUrl: lan1,
        deviceToken: 'dev',
        certFingerprint: 'AA:BB',
        peers: const ['CC:DD'],
        onRoutes: (_, _) {},
        onRoam: (h, sp) async {
          roamed.add((h.host, sp));
          return true;
        },
        scan: () async => [
          (host: '10.1.0.5', port: 8443, fingerprint: 'EE:FF', info: const <String, dynamic>{}), // not one of ours
          (host: '10.1.0.7', port: 8443, fingerprint: 'CC:DD', info: const <String, dynamic>{}),
        ],
        client: MockClient((r) async {
          if (r.url.path.endsWith('/session/login')) return json({'sessionToken': 's1', 'sessionPass': 'pass-1', 'user': {'id': 'u'}});
          throw http.ClientException('No route to host');
        }),
      );
      api.sessionPass = 'pass-1';
      await expectLater(api.state(), throwsA(isA<HubApiException>()));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(roamed, [('10.1.0.7', 'pass-1')]);
    });

    test('while connected it learns the other floors\' main devices and a fresh pass', () async {
      (List<String>, String?)? got;
      final api = HttpHubApi(
        baseUrl: lan1,
        deviceToken: 'dev',
        certFingerprint: 'AA:BB',
        onRoutes: (_, _) {},
        onPeers: (p, pass) => got = (p, pass),
        scan: () async => const [],
        client: MockClient((r) async {
          if (r.url.path.endsWith('/pairing/info')) {
            return json({'certFingerprint': 'AA:BB', 'peers': [{'fingerprint': 'CC:DD', 'floorName': 'First floor'}, {'floorName': 'no cert yet'}]});
          }
          if (r.url.path.endsWith('/pairing/pass')) return json({'devicePass': 'dp-2'});
          return json({'ok': true});
        }),
      );
      await api.state();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(got!.$1, ['CC:DD']);
      expect(got!.$2, 'dp-2');
    });

    test('the move: new main device saved, the person stays signed in there', () async {
      final store = MemoryDeviceStore(const DeviceSetup(hubBaseUrl: lan1, deviceToken: 'old', fingerprint: 'AA:BB', devicePass: 'dp-1', peers: ['CC:DD']));
      final sent = <Map<String, dynamic>>[];
      final c = ProviderContainer(overrides: [
        deviceStoreProvider.overrideWithValue(store),
        roamHttpProvider.overrideWithValue((fp) => MockClient((r) async {
              expect(fp, 'CC:DD');
              sent.add(jsonDecode(r.body) as Map<String, dynamic>);
              return json({'deviceId': 'd1', 'deviceToken': 'new-token', 'devicePass': 'dp-2', 'sessionToken': 'sess-new'}, 201);
            })),
      ]);
      addTearDown(c.dispose);
      await c.read(setupProvider.future);
      final ok = await c.read(setupProvider.notifier).roam((host: '10.1.0.7', port: 8443, fingerprint: 'CC:DD', info: const <String, dynamic>{}), 'sp-1');
      expect(ok, isTrue);
      expect(sent.single, {'devicePass': 'dp-1', 'sessionPass': 'sp-1'});
      expect(store.value!.hubBaseUrl, 'https://10.1.0.7:8443/hub/v1');
      expect(store.value!.deviceToken, 'new-token');
      expect(store.value!.devicePass, 'dp-2');
      expect(store.value!.peers, ['AA:BB']); // and back again later
      expect(c.read(hubApiProvider)!.sessionToken, 'sess-new');
    });
  });

  test('one address and no relay: requests go straight to it, as before', () async {
    final seen = <String>[];
    final api = HttpHubApi(baseUrl: lan1, deviceToken: 'dev', client: MockClient((r) async {
      seen.add(r.url.toString());
      return json({'ok': true});
    }));
    await api.state();
    expect(seen, ['$lan1/state']);
  });

  test('the learned routes are kept with the device setup', () {
    const s = DeviceSetup(hubBaseUrl: lan1, deviceToken: 't', fingerprint: 'AA:BB', altUrls: [lan2], relayUrl: relay, devicePass: 'dp', peers: ['CC:DD']);
    final back = DeviceSetup.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
    expect(back.altUrls, [lan2]);
    expect(back.relayUrl, relay);
    expect(back.devicePass, 'dp');
    expect(back.peers, ['CC:DD']);
    final old = DeviceSetup.fromJson({'hubBaseUrl': lan1, 'deviceToken': 't'});
    expect(old.altUrls, isEmpty);
    expect(old.relayUrl, isNull);
  });
}
