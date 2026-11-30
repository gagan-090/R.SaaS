import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// UDP port the main devices announce themselves on (the Wi-Fi scan stays as the fallback).
const discoveryPort = 8444;

/// Announces this main device on the Wi-Fi every [every] by UDP broadcast: restaurant, main device, floor, port.
/// No secrets: a device still checks the certificate and joins with an email + PIN (or a one-time code).
class HubAnnouncer {
  HubAnnouncer(this.payload, {this.every = const Duration(seconds: 3), this.port = discoveryPort});
  final Future<Map<String, Object?>> Function() payload;
  final Duration every;
  final int port;
  RawDatagramSocket? _socket;
  Timer? _timer;

  Future<void> start() async {
    try {
      _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0)..broadcastEnabled = true;
    } catch (_) {
      return; // no network permission / interface: devices still find it by the scan
    }
    _timer = Timer.periodic(every, (_) => _send());
    await _send();
  }

  Future<void> _send() async {
    try {
      _socket?.send(utf8.encode(jsonEncode({'app': 'bhojmitra-hub', 'v': 1, ...await payload()})), InternetAddress('255.255.255.255'), port);
    } catch (_) {
      // Wi-Fi off for a moment: the next tick tries again
    }
  }

  void stop() {
    _timer?.cancel();
    _socket?.close();
  }
}

/// Main devices announcing on this Wi-Fi within [wait]: their announcement plus `ip` (the address it came from).
Future<List<Map<String, Object?>>> listenForHubs({Duration wait = const Duration(milliseconds: 3500), int port = discoveryPort}) async {
  final RawDatagramSocket s;
  try {
    s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port, reuseAddress: true);
  } catch (_) {
    return const [];
  }
  final found = <String, Map<String, Object?>>{};
  final sub = s.listen((e) {
    if (e != RawSocketEvent.read) return;
    final d = s.receive();
    if (d == null) return;
    try {
      final j = jsonDecode(utf8.decode(d.data));
      if (j is Map<String, Object?> && j['app'] == 'bhojmitra-hub') found[d.address.address] = {...j, 'ip': d.address.address};
    } catch (_) {
      // not ours
    }
  });
  await Future<void>.delayed(wait);
  await sub.cancel();
  s.close();
  return found.values.toList();
}
