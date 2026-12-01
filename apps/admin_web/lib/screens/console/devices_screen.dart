import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:rsaas_ui_kit/rsaas_ui_kit.dart';

import '../../api/api_client.dart';
import '../../state/providers.dart';
import '../../widgets/common.dart';
import '../../widgets/labels.dart';
import 'staff_screen.dart' show roleInfo;

String ago(Object? iso) {
  final d = DateTime.tryParse('${iso ?? ''}');
  if (d == null) return 'never';
  final m = DateTime.now().difference(d).inMinutes;
  if (m < 1) return 'just now';
  if (m < 60) return '$m min ago';
  if (m < 60 * 24) return '${m ~/ 60} h ago';
  return shortDate(iso);
}

/// T1 Hubs & devices: the branch hub (the cashier device that keeps working offline) and every paired terminal.
/// A hub is added from the POS app itself ("This device is the hub"); this page shows how, and lets you revoke.
class DevicesScreen extends ConsumerStatefulWidget {
  const DevicesScreen({super.key});
  @override
  ConsumerState<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends ConsumerState<DevicesScreen> {
  int _reload = 0;

  @override
  Widget build(BuildContext context) {
    final api = ref.read(apiProvider);
    final me = ref.watch(authProvider);
    final email = me is SignedIn ? '${me.me['email'] ?? ''}' : '';
    return AsyncView<List<dynamic>>(
      key: ValueKey(_reload),
      load: api.devices,
      builder: (c, data, reload) {
        final devices = data.cast<Json>();
        final active = devices.where((d) => d['revokedAt'] == null).toList();
        final revoked = devices.where((d) => d['revokedAt'] != null).toList();
        final hub = active.where((d) => d['isHub'] == true).firstOrNull;
        final howTo = _HowTo(apiUrl: api.baseUrl, email: email, hasHub: hub != null);
        return PageFrame(
          title: 'Hubs & devices',
          subtitle: hub == null ? 'No hub yet — set one up below' : 'Hub: ${hub['name']} · ${hub['online'] == true ? 'online' : 'last seen ${ago(hub['lastSeenAt'])}'}',
          actions: [IconButton(tooltip: 'Refresh', onPressed: () => setState(() => _reload++), icon: const Icon(Icons.refresh_rounded))],
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            // with a hub in place the device list comes first; a new restaurant sees the setup steps first
            if (hub == null) ...[howTo, const SizedBox(height: HPSpace.lg)],
            // one main device per floor: may staff take their phone to another floor?
            if (active.where((d) => d['isHub'] == true && d['floorId'] != null).isNotEmpty) ...[const _FloorRules(), const SizedBox(height: HPSpace.lg)],
            if (active.isNotEmpty)
              Card(
                child: Column(children: [
                  for (final (i, d) in active.indexed) ...[
                    if (i > 0) const Divider(indent: 72),
                    _DeviceRow(
                      device: d,
                      // a main device itself: with several of them it can be moved to another floor
                      onMakeHub: d['becomingHub'] == true || (d['isHub'] == true && active.where((x) => x['isHub'] == true).length < 2)
                          ? null
                          : () async {
                              final lan = d['lan'] == true;
                              if (d['isHub'] == true) {
                                final pick = await _pickFloor(context, await _floorsFor(api, d['id'] as String));
                                if (pick == null) return;
                                try {
                                  await api.makeHub(d['id'] as String, floorId: pick == '*' ? null : pick, allFloors: pick == '*');
                                  if (context.mounted) showDone(context, '${d['name']} moved');
                                  setState(() => _reload++);
                                } catch (e) {
                                  if (context.mounted) showError(context, e);
                                }
                                return;
                              }
                              if (!await confirm(context,
                                  title: 'Make ${d['name']} the main device?',
                                  message: lan
                                      ? '${d['name']} becomes the hub within a minute (it needs internet once). ${hub?['name'] ?? 'The current hub'} keeps its bills and still uploads them. Other devices then sign in to ${d['name']} with email + PIN on the restaurant Wi-Fi.'
                                      : '${d['name']} becomes the hub at once. Keep the app open on it. Other devices then sign in to it with email + PIN on the restaurant Wi-Fi.',
                                  confirmLabel: 'Make main device',
                                  destructive: false)) {
                                return;
                              }
                              try {
                                Json r;
                                try {
                                  r = await api.makeHub(d['id'] as String);
                                } on ApiException catch (e) {
                                  // one main device per floor: which floor does it serve? Only that floor's main device changes.
                                  if (e.code != 'floor_required' || !context.mounted) rethrow;
                                  final pick = await _pickFloor(context, [for (final f in (e.details['floors'] as List? ?? const [])) (f as Map).cast<String, dynamic>()]);
                                  if (pick == null) return;
                                  r = await api.makeHub(d['id'] as String, floorId: pick == '*' ? null : pick, allFloors: pick == '*');
                                }
                                if (context.mounted) {
                                  showDone(context, r['status'] == 'pending' ? 'Asked ${d['name']} to become the main device' : '${d['name']} is the main device now');
                                }
                                setState(() => _reload++);
                              } catch (e) {
                                if (context.mounted) showError(context, e);
                              }
                            },
                      // Wi-Fi terminals are managed on the main device itself
                      onRevoke: d['lan'] == true ? null : () async {
                        final reason = await ReasonDialog.show(context,
                            title: 'Revoke ${d['name']}?', confirmLabel: 'Revoke', message: 'It stops syncing immediately. To use it again, set it up from the POS app.');
                        if (reason == null) return;
                        try {
                          await api.revokeDevice(d['id'] as String, reason);
                          if (context.mounted) showDone(context, '${d['name']} revoked');
                          setState(() => _reload++);
                        } catch (e) {
                          if (context.mounted) showError(context, e);
                        }
                      },
                    ),
                  ],
                ]),
              ),
            if (hub != null) ...[const SizedBox(height: HPSpace.lg), howTo],
            if (revoked.isNotEmpty) ...[
              const SizedBox(height: HPSpace.lg),
              SectionHeader('Revoked · ${revoked.length}'),
              Card(child: Column(children: [for (final d in revoked) _DeviceRow(device: d)])),
            ],
          ]),
        );
      },
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.device, this.onRevoke, this.onMakeHub});
  final Json device;
  final VoidCallback? onRevoke, onMakeHub;
  @override
  Widget build(BuildContext context) {
    final p = context.hp;
    final revoked = device['revokedAt'] != null;
    final online = device['online'] == true;
    final lan = device['lan'] == true;
    final user = device['user'] as Map?;
    final roles = ((user?['roles'] as List?) ?? const []).map((r) => roleInfo['$r']?.$1 ?? titleCase('$r')).join(', ');
    final who = user == null
        ? 'Nobody signed in yet'
        : '${user['name']}${roles.isEmpty ? '' : ' · $roles'} · ${device['signedIn'] == true ? 'signed in' : 'last signed in'} ${ago(device['signedInAt'])}';
    return ListTile(
      key: Key('device-${device['name']}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: HPSpace.lg, vertical: HPSpace.xs),
      leading: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(color: p.raised, borderRadius: BorderRadius.circular(12)),
        child: Icon(device['isHub'] == true ? Icons.router_rounded : (device['platform'] == 'windows' ? Icons.desktop_windows_outlined : Icons.phone_android_rounded), color: revoked ? p.faint : p.text),
      ),
      title: Wrap(spacing: HPSpace.sm, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Text('${device['name']}', style: HPType.label(revoked ? p.faint : p.text), overflow: TextOverflow.ellipsis),
        if (device['isHub'] == true) const StatusChip(label: 'Hub', tone: HPTone.saffron),
        if (lan) const StatusChip(label: 'Wi-Fi', tone: HPTone.neutral),
        if (device['becomingHub'] == true) const StatusChip(label: 'Becoming hub…', tone: HPTone.saffron),
        if (!revoked) StatusChip(label: online ? 'Online' : 'Offline', tone: online ? HPTone.success : HPTone.neutral),
      ]),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (!revoked) Text(who, key: Key('device-user-${device['name']}'), style: HPType.body(p.text), maxLines: 2, overflow: TextOverflow.ellipsis),
        Text(
          revoked
              ? 'Revoked ${shortDate(device['revokedAt'])}'
              : lan
                  ? '${titleCase('${device['platform']}')} · joined ${device['via']} over Wi-Fi ${shortDate(device['pairedAt'])}'
                  : '${titleCase('${device['platform']}')} · ${(device['branch'] as Map?)?['name'] ?? ''} · paired ${shortDate(device['pairedAt'])} · seen ${ago(device['lastSeenAt'])}',
          style: HPType.body(p.muted),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ]),
      trailing: revoked
          ? null
          : Row(mainAxisSize: MainAxisSize.min, children: [
              if (onMakeHub != null)
                IconButton(key: Key('make-hub-${device['name']}'), tooltip: 'Make main device (hub)', icon: const Icon(Icons.router_outlined), onPressed: onMakeHub),
              if (onRevoke != null) IconButton(tooltip: 'Revoke', icon: const Icon(Icons.link_off_rounded), onPressed: onRevoke),
            ]),
    );
  }
}

/// The floors to pick from (the server lists them with each floor's main device when asked without one).
Future<List<Json>> _floorsFor(ApiClient api, String deviceId) async {
  try {
    await api.makeHub(deviceId);
  } on ApiException catch (e) {
    if (e.code == 'floor_required') return [for (final f in (e.details['floors'] as List? ?? const [])) (f as Map).cast<String, dynamic>()];
  }
  return const [];
}

/// Floor picker for "make main device": the floor's current main device is shown, "All floors" replaces every one.
Future<String?> _pickFloor(BuildContext context, List<Json> floors) => showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Main device for which floor?'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final f in floors)
            ListTile(
              key: Key('make-hub-floor-${f['id']}'),
              title: Text('${f['name']}'),
              subtitle: Text(f['hubName'] == null ? 'No main device yet' : 'Replaces ${f['hubName']} on this floor only'),
              onTap: () => Navigator.pop(c, f['id'] as String),
            ),
          ListTile(key: const Key('make-hub-floor-all'), title: const Text('All floors'), subtitle: const Text('One main device for the whole restaurant (replaces every floor\'s)'),
              onTap: () => Navigator.pop(c, '*')),
        ]),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel'))],
      ),
    );

class _FloorRules extends ConsumerStatefulWidget {
  const _FloorRules();
  @override
  ConsumerState<_FloorRules> createState() => _FloorRulesState();
}

class _FloorRulesState extends ConsumerState<_FloorRules> {
  List<Json>? _rules;

  @override
  void initState() {
    super.initState();
    ref.read(apiProvider).floorRules().then((r) {
      if (mounted) setState(() => _rules = r.cast<Json>());
    }).catchError((Object _) {});
  }

  Future<void> _set(Json r, bool v) async {
    try {
      await ref.read(apiProvider).setFloorRules(r['branchId'] as String, v);
      setState(() => r['staffAnyFloor'] = v);
    } on ApiException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  @override
  Widget build(BuildContext context) => Card(
        child: Column(children: [
          for (final r in _rules ?? const <Json>[])
            SwitchListTile(
              key: Key('staff-any-floor-${r['branchId']}'),
              value: r['staffAnyFloor'] == true,
              onChanged: (v) => _set(r, v),
              title: Text('Staff can work on any floor${(_rules?.length ?? 0) > 1 ? ' · ${r['name']}' : ''}'),
              subtitle: const Text('A phone taken to another floor connects to that floor\'s main device by itself, still signed in. Turn off to keep staff on their own floor.'),
            ),
        ]),
      );
}

class _HowTo extends StatelessWidget {
  const _HowTo({required this.apiUrl, required this.email, required this.hasHub});
  final String apiUrl, email;
  final bool hasHub;
  @override
  Widget build(BuildContext context) {
    final p = context.hp;
    Widget step(int n, String title, Widget body) => Padding(
          padding: const EdgeInsets.only(bottom: HPSpace.lg),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            CircleAvatar(radius: 14, backgroundColor: HPColors.saffron, child: Text('$n', style: HPType.label(HPColors.onSaffron).copyWith(fontSize: 13))),
            const SizedBox(width: HPSpace.md),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(title, style: HPType.label(p.text)), const SizedBox(height: 4), body])),
          ]),
        );
    return SectionCard(
      title: hasHub ? 'Add another terminal or replace the hub' : 'Set up your hub',
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(
          'The hub is the main cashier device (Windows PC or Android). It keeps billing running when the internet drops and syncs to the cloud when it is back. Staff phones and tablets join it over Wi-Fi with their email and PIN.',
          style: HPType.body(p.muted),
        ),
        const SizedBox(height: HPSpace.lg),
        step(1, 'Install BhojMitra POS on the cashier device', Text('Android: install the APK. Windows: run the installer.', style: HPType.body(p.muted))),
        step(
          2,
          'Open it on the first device (needs internet once)',
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('If it asks for a server (Server settings), use this address:', style: HPType.body(p.muted)),
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.fromLTRB(HPSpace.md, 4, 4, 4),
              decoration: BoxDecoration(color: p.raised, borderRadius: BorderRadius.circular(12)),
              child: Row(children: [
                Expanded(child: SelectableText(apiUrl, key: const Key('hub-api-url'), style: HPType.mono(p.text))),
                IconButton(
                  tooltip: 'Copy',
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: apiUrl));
                    if (context.mounted) showDone(context, 'Address copied');
                  },
                ),
              ]),
            ),
          ]),
        ),
        step(3, 'Sign in as the owner with your password', Text(email.isEmpty ? 'Use your console email and password. This device becomes the main device.' : 'For example $email and your console password. This device becomes the main device.', style: HPType.body(p.muted))),
        step(4, 'More devices: email + PIN on the same Wi-Fi', Text('Add staff (email + PIN). On each new device, open BhojMitra POS on the restaurant Wi-Fi and sign in with that email and PIN — it connects to the main device by itself, also without internet.', style: HPType.body(p.muted))),
        if (hasHub)
          step(5, 'Make another device the main device', Text('Tap the hub button next to any device above. A Wi-Fi device switches over by itself within a minute (it needs internet once). Or on that device: More → Hub & devices → Make this the main device.', style: HPType.body(p.muted))),
      ]),
    );
  }
}
