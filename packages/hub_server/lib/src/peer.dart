import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'hub_service.dart';
import 'tls.dart';
import 'util.dart';

/// Main devices of one branch on a shared network (Setup C) read each other's orders, KOTs and bills every [every],
/// so each floor sees the others with the internet down. Only certificates the cloud listed for the branch are trusted;
/// the requests carry a key derived from the branch key. On separate networks the peers just stay unreachable and the
/// floors join up through the cloud instead.
class PeerSync {
  PeerSync(this.hub, {this.every = const Duration(seconds: 10), this.port = 8443, http.Client Function(String fingerprint)? clientFor})
      : _clientFor = clientFor ?? ((fp) => IOClient(HubTls.pinnedClient(fp)..connectionTimeout = const Duration(seconds: 4)));

  final HubService hub;
  final Duration every;
  final int port;
  final http.Client Function(String fingerprint) _clientFor;
  Timer? _timer;
  bool _busy = false;

  void start() => _timer ??= Timer.periodic(every, (_) => syncOnce());

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// One round over every peer; returns how many rows were written here.
  Future<int> syncOnce() async {
    if (_busy) return 0;
    _busy = true;
    var applied = 0;
    try {
      final h = await hub.hubInfo();
      final key = h['branchKey'] as String?;
      if (key == null) return 0;
      final status = <Map<String, Object?>>[];
      for (final p in ((h['peers'] as List?) ?? const []).whereType<Map<String, Object?>>()) {
        final fp = p['fingerprint'] as String?, id = '${p['hubId']}';
        final addrs = ((p['addresses'] as List?) ?? const []).map((a) => '$a').toList();
        var ok = false;
        if (fp != null) {
          final c = _clientFor(fp);
          try {
            for (final a in addrs) {
              try {
                applied += await _pull(c, 'https://$a:$port/hub/v1', id, HubService.peerKey(key));
                ok = true;
                break;
              } catch (_) {
                // not reachable on this address (another network, or off)
              }
            }
          } finally {
            c.close();
          }
        }
        final before = await hub.db.getMeta('peer_ok:$id');
        if (ok) await hub.db.setMeta('peer_ok:$id', nowIso());
        status.add({'hubId': id, 'name': p['name'], 'floorName': p['floorName'], 'reachable': ok, 'lastSyncAt': ok ? nowIso() : before});
      }
      await hub.db.setMeta('peer_status', jsonEncode(status));
    } finally {
      _busy = false;
    }
    return applied;
  }

  Future<int> _pull(http.Client c, String base, String id, String peerKey) async {
    var n = 0;
    for (var page = 0; page < 20; page++) {
      var cursor = int.tryParse(await hub.db.getMeta('peer_cursor:$id') ?? '') ?? 0;
      final r = await c.get(Uri.parse('$base/peer/events?after=$cursor'), headers: {'x-peer-key': peerKey}).timeout(const Duration(seconds: 8));
      if (r.statusCode != 200) throw http.ClientException('peer ${r.statusCode}');
      final j = jsonDecode(r.body) as Map<String, Object?>;
      if (cursor > ((j['maxSeq'] as int?) ?? 0)) {
        // that main device was set up again: read it from the start
        await hub.db.setMeta('peer_cursor:$id', '0');
        continue;
      }
      n += await hub.applyHistory(((j['events'] as List?) ?? const []).cast<Map<String, Object?>>());
      cursor = (j['last'] as int?) ?? cursor;
      await hub.db.setMeta('peer_cursor:$id', '$cursor');
      if (j['more'] != true) break;
    }
    return n;
  }
}
