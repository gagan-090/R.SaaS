import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rsaas_hub/rsaas_hub.dart' show HubTls;
import 'package:rsaas_pos/hub/hub_api.dart';
import 'package:rsaas_pos/hub/pinning.dart';

/// A TCP front that forwards to [target] after [delay] (a main device that is slow to answer the TLS handshake).
Future<ServerSocket> slowFront(int target, Duration delay) async {
  final s = await ServerSocket.bind('127.0.0.1', 0);
  s.listen((c) async {
    final up = await Socket.connect('127.0.0.1', target);
    await Future<void>.delayed(delay);
    c.listen(up.add, onDone: up.destroy, onError: (_) => up.destroy());
    up.listen(c.add, onDone: c.destroy, onError: (_) => c.destroy());
  });
  return s;
}

void main() {
  test('a frozen main device (accepts the connection, never answers) ends the live connection instead of hanging', () async {
    final s = await ServerSocket.bind('127.0.0.1', 0);
    final held = <Socket>[];
    s.listen(held.add);
    final api = HttpHubApi(baseUrl: 'https://127.0.0.1:${s.port}/hub/v1', deviceToken: 'd', certFingerprint: 'AA');
    await expectLater(api.events().drain<void>().timeout(const Duration(seconds: 20)), throwsA(isNot(predicate((e) => '$e'.contains('0:00:20')))));
    for (final c in held) {
      c.destroy();
    }
    await s.close();
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('the scan finds a main device that takes 1.5 s to answer', () async {
    final tls = HubTls.generate();
    final hub = await HttpServer.bindSecure('127.0.0.1', 0, tls.context());
    hub.listen((r) {
      r.response.write(jsonEncode({'app': 'bhojmitra-hub', 'certFingerprint': tls.fingerprint}));
      r.response.close();
    });
    final front = await slowFront(hub.port, const Duration(milliseconds: 1500));
    final found = await probeHubs(hosts: const ['127.0.0.1'], port: front.port);
    expect(found.single.fingerprint, tls.fingerprint);
    await front.close();
    await hub.close(force: true);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
