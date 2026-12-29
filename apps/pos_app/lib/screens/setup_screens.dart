import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:rsaas_ui_kit/rsaas_ui_kit.dart';

import '../hub/hub_api.dart';
import '../hub/device_network.dart';
import '../hub/hub_mode.dart';
import '../hub/pinning.dart' show ProbedHub;
import 'admin_screens.dart' show planProvider;
import 'owner_console.dart' show canOpenOwnerConsole;
import '../state/app_state.dart';
import '../ui/common.dart';
import '../ui/media.dart';
import '../ui/shell.dart';

/// Finds the main device on this Wi-Fi and joins it with email + PIN: overridable so tests do not open sockets.
typedef JoinHubFn = Future<JoinedHub?> Function({required String email, required String pin, required String deviceName, required String platform, String? host,
    Future<ProbedHub?> Function(List<ProbedHub> hubs)? choose});
final joinHubFnProvider = Provider<JoinHubFn>((ref) => findAndJoinHub);

/// Pairs with a hub using a one-time code (kept for older hubs and support; the setup screen uses email + PIN).
final pairFnProvider = Provider<Future<String> Function(PairingPayload, String name, String platform)>(
  (ref) => (p, name, platform) => claimPairing(p, deviceName: name, platform: platform),
);

/// The cloud calls of the owner's first-device sign-in: overridable so tests need no server.
final setupHttpClientProvider = Provider<http.Client>((ref) => http.Client());

class _Brand extends StatelessWidget {
  const _Brand();
  @override
  Widget build(BuildContext context) => const BhojMitraLogo(height: 96);
}

/// S1 Device setup — one sign-in, no "join a hub" choice:
/// - email + 4–8 digit PIN: this device finds the restaurant's main device on the Wi-Fi and joins it (employees, or the
///   owner on a second device). Works without internet.
/// - email + password: the owner's (or IT admin's) first device signs in to the cloud and becomes the main device. If
///   the restaurant already has one, the server says so and the person is asked to use their PIN on that Wi-Fi.
class DeviceSetupScreen extends ConsumerStatefulWidget {
  const DeviceSetupScreen({super.key, this.takeOver = false, this.email});

  /// Opened from Hub & devices on a device that joined the main device: the owner signs in with their password and
  /// this device becomes the main device in place of the current one (Professional / Premium).
  final bool takeOver;
  final String? email;
  @override
  ConsumerState<DeviceSetupScreen> createState() => _DeviceSetupScreenState();
}

class _DeviceSetupScreenState extends ConsumerState<DeviceSetupScreen> {
  final _name = TextEditingController(), _hubAddress = TextEditingController();
  final _cloud = TextEditingController(text: const String.fromEnvironment('API_BASE_URL', defaultValue: 'http://localhost:3000/api/v1')),
      _email = TextEditingController(), _password = TextEditingController(), _mfa = TextEditingController(),
      _newPin = TextEditingController(), _newPinAgain = TextEditingController();
  bool _busy = false, _needMfa = false, _needPin = false, _showPassword = false, _showAddress = false, _showServer = false;
  String? _access; // kept while the owner chooses a PIN, so they do not sign in twice
  String? _challenge, _error, _status;
  /// The cloud already has a main device for this restaurant (often this same device before the app was reinstalled):
  /// its name, while the owner chooses between making this device the main one and joining it with the PIN.
  String? _existingHub;

  String get _platform => switch (Theme.of(context).platform) {
        TargetPlatform.windows => 'windows',
        TargetPlatform.iOS => 'ios',
        _ => 'android',
      };

  static final _pinShape = RegExp(r'^\d{4,8}$');

  @override
  void initState() {
    super.initState();
    if (widget.email != null) _email.text = widget.email!;
  }

  /// The name shown for this device in Hubs & devices: what was typed, else the part of the email before "@".
  String get _deviceName {
    final n = _name.text.trim();
    if (n.isNotEmpty) return n;
    final e = _email.text.trim();
    return e.contains('@') ? e.split('@').first : 'Owner';
  }

  /// The one button: PIN → join the main device on the Wi-Fi; password → the owner's first device becomes the main one.
  Future<void> _signIn() async {
    final email = _email.text.trim(), secret = _password.text;
    if (_existingHub != null) return;
    if (_access != null || _needMfa) return _becomeHub(); // owner half-way through MFA / choosing a PIN
    if (email.isEmpty || secret.isEmpty) return setState(() => _error = 'Enter your email and your PIN (or password)');
    if (widget.takeOver) {
      if (_pinShape.hasMatch(secret)) return setState(() => _error = 'Use your account password (not the PIN) to make this the main device');
      return _becomeHub(replace: true);
    }
    if (!_pinShape.hasMatch(secret)) return _becomeHub();
    setState(() {
      _busy = true;
      _error = null;
      _status = 'Looking for your restaurant\'s main device on this Wi-Fi…';
    });
    try {
      final cloud = _cloud.text.trim().replaceAll(RegExp(r'/$'), '');
      var joined = await ref.read(joinHubFnProvider)(email: email, pin: secret, deviceName: _deviceName, platform: _platform, host: _showAddress ? _hubAddress.text : null,
          choose: (hubs) => _pick<ProbedHub>('Which floor is this device for?', [
                for (final h in hubs) (h, '${h.info['floorName'] ?? h.info['hubName'] ?? h.host}', 'Main device: ${h.info['hubName'] ?? h.host}'),
              ]));
      if (joined == null && _cloud.text.trim().isNotEmpty) {
        // no main device on this Wi-Fi: the owner approves this phone on the main device, from any network
        try {
          joined = await joinThroughCloud(cloudUrl: _cloud.text, email: email, pin: secret, deviceName: _deviceName, platform: _platform,
              onStatus: (t) {
            if (mounted) setState(() => _status = t);
          });
        } on HubApiException catch (e) {
          // the main device is gone (reset / new phone): a Super Main Device signs in and this phone takes over
          if (e.code == 'hub_offline' && await _recoverHub(cloud, email, secret)) return;
          // the cloud answered for the restaurant (main device offline, wrong PIN, denied…): say so; anything else
          // (no internet, a server error) gets the Wi-Fi message below, which says what to do
          const answers = {'hub_offline', 'invalid_credentials', 'too_many_attempts', 'too_many_requests', 'denied', 'timeout', 'expired'};
          if (answers.contains(e.code)) rethrow;
          joined = null;
        } catch (_) {
          joined = null; // no internet here either
        }
      }
      if (joined == null) {
        setState(() {
          _showAddress = true;
          _error = 'No main device found on this Wi-Fi. Connect this device to the restaurant Wi-Fi, keep the main device open, '
              'and try again — or type the address shown on the main device under More → Hub & devices.\n'
              'Owner setting up the very first device? Sign in with your password instead of your PIN.'
              '${_platform == 'ios' ? '\nOn iPhone / iPad: Settings → BhojMitra POS → turn on "Local Network".' : ''}';
        });
        return;
      }
      // the same email + PIN signs the person in: no "Who is working?" step after joining
      ref.read(joinPinProvider.notifier).state = joined.userId == null ? null : secret;
      await ref.read(setupProvider.notifier).save(DeviceSetup(hubBaseUrl: joined.baseUrl, deviceToken: joined.deviceToken, fingerprint: joined.fingerprint,
          devicePass: joined.devicePass, userId: joined.userId, relayUrl: joined.relay ? joined.baseUrl : null));
    } catch (e) {
      if (mounted) setState(() => _error = errText(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = null;
        });
      }
    }
  }

  /// The owner's first device: signs in to the cloud once; the cloud registers this device as the branch's main device.
  Future<void> _becomeHub({bool replace = false}) async {
    if (!HubHost.supported) {
      return setState(() => _error = 'This device cannot be the main device. Sign in with your email and PIN while on the restaurant Wi-Fi to join the main device.');
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    final base = _cloud.text.trim().replaceAll(RegExp(r'/$'), '');
    final client = ref.read(setupHttpClientProvider);
    String? hubName;
    List<dynamic>? floorOffer;
    Future<Map<String, dynamic>> call(String method, String path, {Object? body, String? bearer}) async {
      final http.Response r;
      try {
        final headers = {'content-type': 'application/json', if (bearer != null) 'authorization': 'Bearer $bearer'};
        final uri = Uri.parse('$base$path');
        r = await (switch (method) {
          'GET' => client.get(uri, headers: headers),
          'PUT' => client.put(uri, headers: headers, body: jsonEncode(body)),
          _ => client.post(uri, headers: headers, body: jsonEncode(body)),
        })
            .timeout(const Duration(seconds: 60)); // a sleeping cloud server can take most of a minute to wake
      } catch (_) {
        throw HubApiException(0, 'unreachable', 'No internet. The first (main) device needs internet once to sign in. '
            'Other devices join the main device with email + PIN over Wi-Fi, without internet.');
      }
      final j = r.body.isEmpty ? <String, dynamic>{} : jsonDecode(r.body) as Map<String, dynamic>;
      if (j['hubName'] is String) hubName = j['hubName'] as String;
      if (j['floors'] is List) floorOffer = j['floors'] as List;
      if (r.statusCode >= 400) throw HubApiException(r.statusCode, '${j['code']}', '${j['message']}');
      return j;
    }

    Future<Map<String, dynamic>> post(String path, Object body, {String? bearer}) => call('POST', path, body: body, bearer: bearer);

    try {
      var access = _access;
      if (access == null) {
        if (_needMfa) {
          access = (await post('/auth/mfa/verify', {'challengeToken': _challenge, 'code': _mfa.text.trim()}))['accessToken'] as String;
        } else {
          final l = await post('/auth/login', {'email': _email.text.trim(), 'password': _password.text});
          if (l['status'] == 'mfa_required') {
            setState(() {
              _needMfa = true;
              _challenge = l['challengeToken'] as String;
            });
            return;
          }
          access = l['accessToken'] as String;
        }
      }
      if (replace) {
        // the owner chose to make this device the main device: same sign-in, no second password
      } else if (!_needPin) {
        // Everyone signs in on the POS with a PIN. An owner who signed up on the web has none yet: choose it now.
        final me = await call('GET', '/me', bearer: access);
        if (me['hasPin'] == false) {
          setState(() {
            _access = access;
            _needPin = true;
          });
          return;
        }
      } else {
        final pin = _newPin.text.trim();
        if (!_pinShape.hasMatch(pin)) throw HubApiException(400, 'pin', 'PIN must be 4–8 digits');
        if (pin != _newPinAgain.text.trim()) throw HubApiException(400, 'pin', 'The two PINs do not match');
        await call('PUT', '/me/pin', body: {'pin': pin}, bearer: access);
      }
      Map<String, dynamic> reg;
      var floor = <String, Object>{};
      try {
        try {
          reg = await post('/devices/register-hub', {'name': _deviceName, 'platform': _platform, if (replace) 'replace': true}, bearer: access);
        } on HubApiException catch (e) {
          // one main device per floor (plan feature): the owner picks the floor this device serves
          if (e.code != 'floor_required' || floorOffer == null) rethrow;
          setState(() => _busy = false); // no spinner behind the list
          final pick = await _pick<String>('This device is the main device for…', [
            for (final f in floorOffer!.cast<Map>())
              ('${f['id']}', '${f['name']}', f['hubName'] == null ? 'No main device yet' : 'Now: ${f['hubName']}'),
            ('*', 'All floors', 'One main device for the whole restaurant'),
          ]);
          if (pick == null) return;
          setState(() => _busy = true);
          floor = pick == '*' ? {'allFloors': true} : {'floorId': pick};
          reg = await post('/devices/register-hub', {'name': _deviceName, 'platform': _platform, if (replace) 'replace': true, ...floor}, bearer: access);
        }
      } on HubApiException catch (e) {
        if (e.code != 'hub_exists') rethrow;
        // the restaurant already has a main device: the owner picks — this device takes over, or it joins that one
        setState(() {
          _access = access;
          _needMfa = false;
          _needPin = false;
          _existingHub = hubName ?? 'another device';
        });
        return;
      }
      await _startHub(base, reg);
    } catch (e) {
      if (mounted) setState(() => _error = errText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Starts this phone's own hub from the cloud's answer (register-hub or recover-hub) and saves it as this device's setup.
  Future<void> _startHub(String base, Map<String, dynamic> reg) async {
    final cfg = HubHostConfig(cloudUrl: base, cloudDeviceToken: reg['deviceToken'] as String, branchId: reg['branchId'] as String,
        branchCode: reg['branchCode'] as String, licensePublicKey: reg['licensePublicKey'] as String);
    final host = ref.read(hubHostProvider);
    await host.start(cfg);
    await ref.read(setupProvider.notifier).save(DeviceSetup(
        hubBaseUrl: 'https://127.0.0.1:${host.port}/hub/v1', deviceToken: host.localDeviceToken!, fingerprint: host.fingerprint, hubConfig: cfg));
    if (widget.takeOver && mounted) {
      ref.read(sessionProvider.notifier).state = null; // sign in again on this device's own hub
      Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  /// Super Main Device: this phone replaces a main device that is offline (reset, new phone, Wi-Fi change). The cloud
  /// refuses while the main device is still online, or when the person is not a Super Main Device: then false.
  Future<bool> _recoverHub(String base, String email, String pin) async {
    if (!HubHost.supported) return false;
    final http.Response r;
    try {
      r = await ref.read(setupHttpClientProvider).post(Uri.parse('$base/devices/recover-hub'), headers: {'content-type': 'application/json'},
          body: jsonEncode({'email': email, 'pin': pin, 'name': _deviceName, 'platform': _platform})).timeout(const Duration(seconds: 60));
    } catch (_) {
      return false;
    }
    if (r.statusCode >= 400) return false;
    await _startHub(base, jsonDecode(r.body) as Map<String, dynamic>);
    return true;
  }

  /// A list to pick one from (floors); null when closed.
  Future<T?> _pick<T>(String title, List<(T, String, String)> options) => showDialog<T>(
        context: context,
        builder: (c) => HPDialog(
          title: title,
          actions: [SecondaryButton(label: 'Cancel', onPressed: () => Navigator.pop(c))],
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final (i, (value, label, hint)) in options.indexed)
              ListTile(key: Key('pick-$i'), title: Text(label), subtitle: Text(hint), onTap: () => Navigator.pop(c, value)),
          ]),
        ),
      );

  /// Make this device the main device in place of [_existingHub] (signed in already: no second password).
  Future<void> _takeOver() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Make this the main device?'),
        content: Text('"$_existingHub" stops being the main device. Its bills already taken are kept and still upload. '
            'Other devices then join this one: email + PIN on the restaurant Wi-Fi.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(key: const Key('confirm-take-over'), onPressed: () => Navigator.pop(c, true), child: const Text('Make main device')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _existingHub = null);
    await _becomeHub(replace: true);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.hp;
    final ownerStep = _needMfa || _needPin || _existingHub != null;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.all(context.gutter),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: AutofillGroup(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Wrap(alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center, spacing: HPSpace.md, runSpacing: HPSpace.sm, children: [
                    const _Brand(),
                    ThemeModeSwitch(compact: true, value: ref.watch(themeModeProvider), onChanged: ref.read(themeModeProvider.notifier).set),
                  ]),
                  const SizedBox(height: HPSpace.x2),
                  if (widget.takeOver) ...[
                    Text('Make this the main device', style: HPType.titleScreen(p.text)),
                    const SizedBox(height: HPSpace.xs),
                    Text('Sign in with your account password. This device then keeps billing running (also offline) and the other '
                        'devices join it with email + PIN on the restaurant Wi-Fi. The old main device keeps its bills and still uploads them.',
                        style: HPType.body(p.muted).copyWith(fontSize: 15)),
                  ] else ...[
                    Text('Sign in to set up this device', style: HPType.titleScreen(p.text)),
                    const SizedBox(height: HPSpace.xs),
                    Text('Owner, first device: use your password — it becomes the main device. Everyone else (and the owner on '
                        'more devices): use your email and POS PIN while on the restaurant Wi-Fi.', style: HPType.body(p.muted).copyWith(fontSize: 15)),
                  ],
                  const SizedBox(height: HPSpace.x2),
                  Card(
                    child: Padding(
                      padding: EdgeInsets.all(context.isNarrow ? HPSpace.lg : HPSpace.x2),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        TextField(
                          key: const Key('setup-email'),
                          controller: _email,
                          enabled: !ownerStep,
                          keyboardType: TextInputType.emailAddress,
                          autofillHints: const [AutofillHints.email],
                          decoration: const InputDecoration(labelText: 'Email', prefixIcon: Icon(Icons.alternate_email_rounded)),
                        ),
                        const SizedBox(height: HPSpace.md),
                        TextField(
                          key: const Key('setup-secret'),
                          controller: _password,
                          enabled: !ownerStep,
                          obscureText: !_showPassword,
                          autofillHints: const [AutofillHints.password],
                          decoration: InputDecoration(
                            labelText: 'PIN or password',
                            helperText: 'PIN (4–8 digits) to join the main device · password for the owner\'s first device',
                            helperMaxLines: 2,
                            prefixIcon: const Icon(Icons.lock_outline_rounded),
                            suffixIcon: IconButton(
                              tooltip: _showPassword ? 'Hide' : 'Show',
                              icon: Icon(_showPassword ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                              onPressed: () => setState(() => _showPassword = !_showPassword),
                            ),
                          ),
                          onSubmitted: (_) => _signIn(),
                        ),
                        if (_needPin) ...[
                          const SizedBox(height: HPSpace.lg),
                          Container(
                            key: const Key('choose-pin'),
                            padding: const EdgeInsets.all(HPSpace.md),
                            decoration: BoxDecoration(color: HPColors.saffron.withValues(alpha: .14), borderRadius: BorderRadius.circular(12)),
                            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                              Text('Choose your POS PIN', style: HPType.titleCard(p.text)),
                              const SizedBox(height: 2),
                              Text('You have no PIN yet. Everyone signs in on the POS with a PIN, 4 to 8 digits. You also use it to add more devices.', style: HPType.body(p.muted)),
                              const SizedBox(height: HPSpace.md),
                              TextField(key: const Key('new-pin'), controller: _newPin, autofocus: true, obscureText: true, maxLength: 8, keyboardType: TextInputType.number, inputFormatters: [FilteringTextInputFormatter.digitsOnly], decoration: const InputDecoration(labelText: 'New PIN', counterText: '', prefixIcon: Icon(Icons.pin_outlined))),
                              const SizedBox(height: HPSpace.sm),
                              TextField(key: const Key('new-pin-again'), controller: _newPinAgain, obscureText: true, maxLength: 8, keyboardType: TextInputType.number, inputFormatters: [FilteringTextInputFormatter.digitsOnly], decoration: const InputDecoration(labelText: 'Type it again', counterText: '', prefixIcon: Icon(Icons.pin_outlined)), onSubmitted: (_) => _signIn()),
                            ]),
                          ),
                        ],
                        if (_needMfa) ...[
                          const SizedBox(height: HPSpace.md),
                          TextField(key: const Key('setup-mfa'), controller: _mfa, autofocus: true, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Authenticator code', prefixIcon: Icon(Icons.verified_user_outlined)), onSubmitted: (_) => _signIn()),
                        ],
                        const SizedBox(height: HPSpace.md),
                        TextField(key: const Key('setup-device-name'), controller: _name, textCapitalization: TextCapitalization.words, decoration: const InputDecoration(labelText: 'Name', hintText: 'Enter owner name', prefixIcon: Icon(Icons.person_outline_rounded))),
                        if (_showAddress) ...[
                          const SizedBox(height: HPSpace.md),
                          TextField(
                            key: const Key('setup-hub-address'),
                            controller: _hubAddress,
                            keyboardType: TextInputType.url,
                            decoration: const InputDecoration(labelText: 'Main device address (optional)', hintText: 'e.g. 192.168.1.20', prefixIcon: Icon(Icons.router_outlined)),
                          ),
                        ],
                        const SizedBox(height: HPSpace.x2),
                        if (_existingHub != null)
                          _HubExistsChoice(
                            hubName: _existingHub!,
                            busy: _busy,
                            onTakeOver: _takeOver,
                            onJoin: () => setState(() {
                              _existingHub = null;
                              _access = null;
                              _password.clear();
                              _showAddress = true;
                              _error = null;
                            }),
                          )
                        else
                        PrimaryButton(
                          key: const Key('setup-sign-in'),
                          label: _needPin ? 'Save PIN and continue' : (_needMfa ? 'Verify' : (widget.takeOver ? 'Make main device' : 'Sign in')),
                          icon: Icons.login_rounded,
                          busy: _busy,
                          onPressed: _signIn,
                        ),
                        if (_status != null) ...[
                          const SizedBox(height: HPSpace.md),
                          Row(children: [
                            const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                            const SizedBox(width: HPSpace.sm),
                            Expanded(child: Text(_status!, key: const Key('setup-status'), style: HPType.body(p.muted))),
                          ]),
                        ],
                        if (HubHost.supported)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: () => setState(() => _showServer = !_showServer),
                              icon: Icon(_showServer ? Icons.expand_less_rounded : Icons.expand_more_rounded),
                              label: const Text('Server settings'),
                            ),
                          ),
                        if (_showServer)
                          TextField(controller: _cloud, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'Server address', prefixIcon: Icon(Icons.cloud_outlined))),
                      ]),
                    ),
                  ),
                  if (_error != null)
                    Container(
                      margin: const EdgeInsets.only(top: HPSpace.md),
                      padding: const EdgeInsets.all(HPSpace.md),
                      decoration: BoxDecoration(color: p.danger.withValues(alpha: .12), borderRadius: BorderRadius.circular(12)),
                      child: Row(children: [
                        Icon(Icons.error_outline_rounded, color: p.danger),
                        const SizedBox(width: HPSpace.sm),
                        Expanded(child: Text(_error!, key: const Key('setup-error'), style: HPType.body(p.text))),
                      ]),
                    ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The restaurant already has a main device: this device takes over (reinstalled / new phone), or joins it with the PIN.
/// Android main device: battery saving can still stop the app after a while with the screen off. Shown until the
/// owner allows it to run without battery limits.
class _KeepRunningCard extends StatefulWidget {
  const _KeepRunningCard();
  @override
  State<_KeepRunningCard> createState() => _KeepRunningCardState();
}

class _KeepRunningCardState extends State<_KeepRunningCard> with WidgetsBindingObserver {
  bool _limited = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) _check(); // back from the battery settings
  }

  Future<void> _check() async {
    final limited = await batteryLimited();
    if (mounted && limited != _limited) setState(() => _limited = limited);
  }

  @override
  Widget build(BuildContext context) {
    if (!_limited) return const SizedBox.shrink();
    final p = context.hp;
    return Card(
      key: const Key('keep-running'),
      child: Padding(
        padding: const EdgeInsets.all(HPSpace.lg),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Keep the main device running', style: HPType.titleCard(p.text)),
          const SizedBox(height: HPSpace.xs),
          Text('Battery saving can stop BhojMitra with the screen off, and then no other device can take orders. Choose BhojMitra → '
              'Don\'t optimise (or Unrestricted). Also give this device a fixed address on the router (DHCP reservation).', style: HPType.body(p.muted)),
          const SizedBox(height: HPSpace.md),
          SecondaryButton(label: 'Open battery settings', icon: Icons.battery_charging_full_rounded, onPressed: openBatterySettings),
        ]),
      ),
    );
  }
}

class _HubExistsChoice extends StatelessWidget {
  const _HubExistsChoice({required this.hubName, required this.busy, required this.onTakeOver, required this.onJoin});
  final String hubName;
  final bool busy;
  final VoidCallback onTakeOver, onJoin;

  @override
  Widget build(BuildContext context) {
    final p = context.hp;
    return Container(
      key: const Key('hub-exists'),
      padding: const EdgeInsets.all(HPSpace.md),
      decoration: BoxDecoration(color: HPColors.saffron.withValues(alpha: .14), borderRadius: BorderRadius.circular(12)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Your restaurant already has a main device', style: HPType.titleCard(p.text)),
        const SizedBox(height: 2),
        Text('"$hubName" is the main device now. Reinstalled the app, or moving to a new phone? Make this one the main '
            'device. Otherwise join "$hubName" with your PIN on the restaurant Wi-Fi.', style: HPType.body(p.muted)),
        const SizedBox(height: HPSpace.md),
        PrimaryButton(key: const Key('take-over-hub'), label: 'Make this the main device', icon: Icons.star_rounded, busy: busy, onPressed: onTakeOver),
        const SizedBox(height: HPSpace.sm),
        OutlinedButton.icon(key: const Key('join-instead'), onPressed: busy ? null : onJoin, icon: const Icon(Icons.wifi_rounded), label: Text('Join "$hubName" with my PIN')),
      ]),
    );
  }
}

/// S2 Hub & devices (on the main device): how to add staff devices (email + PIN, no code), sync health, reset.
class HubStatusScreen extends ConsumerStatefulWidget {
  const HubStatusScreen({super.key});
  @override
  ConsumerState<HubStatusScreen> createState() => _HubStatusScreenState();
}

class _HubStatusScreenState extends ConsumerState<HubStatusScreen> {
  Future<void> _changeServer(BuildContext context) async {
    final ctl = TextEditingController(text: ref.read(setupProvider).valueOrNull?.hubConfig?.cloudUrl ?? '');
    final url = await showDialog<String>(
      context: context,
      builder: (c) => HPDialog(
        title: 'Change server address',
        actions: [SecondaryButton(label: 'Cancel', onPressed: () => Navigator.pop(c)), PrimaryButton(key: const Key('save-server'), label: 'Save', height: 56, onPressed: () => Navigator.pop(c, ctl.text))],
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Use this when the server moved, for example its Wi-Fi IP changed. Staff stay signed in.', style: HPType.body(c.hp.muted)),
          const SizedBox(height: HPSpace.md),
          TextField(key: const Key('server-url'), controller: ctl, autofocus: true, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'Server address', hintText: 'http://10.0.0.5:3000/api/v1')),
        ]),
      ),
    );
    if (url == null || !context.mounted) return;
    try {
      await ref.read(setupProvider.notifier).changeServer(url);
      if (context.mounted) toast(context, 'Server address saved — syncing with it now');
    } catch (e) {
      if (context.mounted) toast(context, e is FormatException ? e.message : '$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final host = ref.read(hubHostProvider);
    final api = ref.watch(hubApiProvider);
    ref.watch(hubTickProvider);
    final pairing = host.pairing;
    final p = context.hp;
    return Scaffold(
      body: Column(children: [
        const PosTopBar(title: 'Hub & devices'),
        Expanded(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: ListView(padding: const EdgeInsets.all(HPSpace.lg), children: [
                if (pairing != null) const _KeepRunningCard(),
                if (pairing != null)
                  Card(
                    key: const Key('add-device-help'),
                    child: Padding(
                      padding: const EdgeInsets.all(HPSpace.x2),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Icon(Icons.add_to_home_screen_rounded, color: p.accentInk),
                          const SizedBox(width: HPSpace.sm),
                          Expanded(child: Text('Add a device', style: HPType.titleCard(p.text))),
                        ]),
                        const SizedBox(height: HPSpace.sm),
                        Text('This is the main device. To add a phone or PC for an employee:', style: HPType.body(p.muted)),
                        const SizedBox(height: HPSpace.sm),
                        for (final (i, step) in const [
                          'Add the employee under More → Staff (email + PIN), or let them set their PIN from the invite email.',
                          'Connect the new device to this restaurant Wi-Fi and install BhojMitra POS.',
                          'Open the app and sign in with the employee\'s email and PIN. It connects here by itself — no code, no internet needed.',
                        ].indexed)
                          Padding(
                            padding: const EdgeInsets.only(bottom: HPSpace.xs),
                            child: Text('${i + 1}. $step', style: HPType.body(p.text)),
                          ),
                        const SizedBox(height: HPSpace.sm),
                        Text('If the new device cannot find this one, type this address on it:', style: HPType.body(p.muted)),
                        SelectableText(pairing.host, key: const Key('hub-address'), style: HPType.mono(p.text).copyWith(fontSize: 18)),
                        const SizedBox(height: HPSpace.md),
                        Text(
                          'Another floor on a different Wi-Fi or internet line? Sign the device in once on this Wi-Fi. After that it '
                          'reaches this device from any floor: over the Wi-Fi when it can, otherwise through the internet.',
                          key: const Key('other-floors-help'),
                          style: HPType.body(p.muted),
                        ),
                      ]),
                    ),
                  )
                else ...[
                  if (api is HttpHubApi && api.viaRelay)
                    const EmptyState(
                        key: Key('connected-via-relay'),
                        title: 'Connected through the internet',
                        message: 'The main device is not on this Wi-Fi, so this device reaches it through the internet. Both need internet; on the same Wi-Fi it switches back by itself.',
                        icon: Icons.cloud_sync_rounded)
                  else
                    const EmptyState(title: 'Connected to the main device', message: 'This device works with the main device on your restaurant Wi-Fi, also without internet.', icon: Icons.link_rounded),
                  // Professional / Premium: the owner (or Restaurant Admin) may make any of their devices the main device
                  if (HubHost.supported &&
                      canOpenOwnerConsole(ref.watch(sessionProvider)) &&
                      (((ref.watch(planProvider).valueOrNull?['features'] as List?) ?? const []).contains('lan_hub')))
                    Padding(
                      padding: const EdgeInsets.only(top: HPSpace.md),
                      child: SecondaryButton(
                        key: const Key('make-main-device'),
                        label: 'Make this the main device',
                        icon: Icons.star_rounded,
                        onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const DeviceSetupScreen(takeOver: true))),
                      ),
                    ),
                ],
                const SizedBox(height: HPSpace.lg),
                if (api != null)
                  FutureBuilder<Json>(
                    future: api.syncStatus(),
                    builder: (c, s) => s.hasData
                        ? Card(
                            child: Padding(
                              padding: const EdgeInsets.all(HPSpace.lg),
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text('CLOUD SYNC', style: HPType.overline(p.muted)),
                                const SizedBox(height: HPSpace.sm),
                                Wrap(spacing: HPSpace.sm, runSpacing: HPSpace.sm, children: [
                                  StatusChip(label: '${s.data!['pending']} waiting', tone: (s.data!['pending'] as int) > 0 ? HPTone.saffron : HPTone.success),
                                  StatusChip(label: '${s.data!['failed']} failed', tone: (s.data!['failed'] as int) > 0 ? HPTone.danger : HPTone.neutral),
                                  StatusChip(label: '${s.data!['pushed']} synced', tone: HPTone.success),
                                ]),
                              ]),
                            ),
                          )
                        : const SkeletonBox(height: 80),
                  ),
                if ((ref.watch(sessionProvider)?.can('device.manage') ?? false) && ref.watch(setupProvider).valueOrNull?.hubConfig != null) ...[
                  const SizedBox(height: HPSpace.lg),
                  Card(
                    child: ListTile(
                      key: const Key('server-address'),
                      contentPadding: const EdgeInsets.symmetric(horizontal: HPSpace.lg, vertical: HPSpace.xs),
                      leading: const Icon(Icons.cloud_outlined),
                      title: Text('Server address', style: HPType.label(p.text)),
                      subtitle: Text(ref.watch(setupProvider).valueOrNull!.hubConfig!.cloudUrl, style: HPType.mono(p.muted)),
                      trailing: TextButton(onPressed: () => _changeServer(context), child: const Text('Change')),
                    ),
                  ),
                ],
                if (ref.watch(sessionProvider)?.can('device.manage') ?? false) ...[
                  const SizedBox(height: HPSpace.x2),
                  DangerButton(
                    label: 'Reset this device',
                    icon: Icons.restart_alt_rounded,
                    onPressed: () async {
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (c) => HPDialog(
                          title: 'Reset this device?',
                          actions: [
                            SecondaryButton(label: 'Cancel', onPressed: () => Navigator.pop(c)),
                            DangerButton(label: 'Reset', onPressed: () => Navigator.pop(c, true)),
                          ],
                          child: const Text('It forgets its hub pairing and must be set up again. Bills already on the hub are kept.'),
                        ),
                      );
                      if (ok != true || !context.mounted) return;
                      switchUser(context, ref);
                      await ref.read(setupProvider.notifier).reset();
                    },
                  ),
                ],
              ]),
            ),
          ),
        ),
      ]),
    );
  }
}

/// S3 Staff login: who is working (tiles with role colours) → PIN pad. A wrong PIN shakes the dots.
class StaffLoginScreen extends ConsumerStatefulWidget {
  const StaffLoginScreen({super.key});
  @override
  ConsumerState<StaffLoginScreen> createState() => _StaffLoginScreenState();
}

class _StaffLoginScreenState extends ConsumerState<StaffLoginScreen> with SingleTickerProviderStateMixin {
  Json? _user;
  String _pin = '';
  String? _error;
  bool _busy = false;
  late final AnimationController _shake;
  Future<List<Json>>? _staff;

  /// Signing in straight after the join (the PIN pad is not shown meanwhile).
  bool _signingIn = false;

  @override
  void initState() {
    super.initState();
    _shake = AnimationController(vsync: this, duration: const Duration(milliseconds: 380));
    // the person who joined this device: signed in with the PIN they just typed, else offered their PIN pad first
    final me = ref.read(setupProvider).valueOrNull?.userId;
    final pin = ref.read(joinPinProvider);
    if (pin != null) Future.microtask(() => ref.read(joinPinProvider.notifier).state = null);
    if (me == null) return;
    _signingIn = pin != null;
    _staff = ref.read(hubApiProvider)!.staff();
    _staff!.then((list) {
      final u = list.where((x) => x['id'] == me && x['hasPin'] != false).firstOrNull;
      if (!mounted || _user != null) return;
      if (u == null) return setState(() => _signingIn = false);
      setState(() {
        _user = u;
        _pin = pin ?? '';
      });
      if (pin != null) _submit();
    }, onError: (Object _) {
      if (mounted) setState(() => _signingIn = false);
    });
  }

  @override
  void dispose() {
    _shake.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final api = ref.read(hubApiProvider)!;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final r = await api.login(_user!['id'] as String, _pin);
      final user = r['user'] as Map;
      HapticFeedback.lightImpact();
      ref.read(sessionProvider.notifier).state = StaffSession(
        userId: user['id'] as String,
        name: '${user['name']}'.split(' (').first,
        permissions: (r['permissions'] as List).cast<String>().toSet(),
        roles: ((user['roles'] as List?) ?? (_user!['roles'] as List? ?? const [])).map((e) => '$e').toList(),
      );
    } catch (e) {
      HapticFeedback.heavyImpact();
      _shake.forward(from: 0);
      if (mounted) {
        setState(() {
          _error = errText(e);
          _pin = '';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _signingIn = false;
        });
      }
    }
  }

  /// Someone without a PIN cannot use the pad: re-check (the hub pulls new PINs about every minute) and explain.
  Future<void> _pick(Json u) async {
    HapticFeedback.selectionClick();
    var user = u;
    if (u['hasPin'] == false) {
      final fresh = await ref.read(hubApiProvider)!.staff();
      user = fresh.firstWhere((x) => x['id'] == u['id'], orElse: () => u);
      if (mounted) {
        setState(() {
          _staff = Future.value(fresh);
        });
      }
      if (user['hasPin'] == false) {
        if (!mounted) return;
        final owner = (user['roles'] as List).contains('owner');
        await showDialog<void>(
          context: context,
          builder: (d) => HPDialog(
            title: '${'${user['name']}'.split(' (').first} has no PIN yet',
            actions: [PrimaryButton(label: 'OK', height: 56, onPressed: () => Navigator.pop(d))],
            child: Text(
              owner
                  ? 'Open the web console → Staff and tap "Set my PIN". This device gets it in about a minute; then tap your name again.'
                  : 'Ask the owner to set a PIN for you in the web console → Staff. This device gets it in about a minute.',
              key: const Key('no-pin-help'),
              style: HPType.body(context.hp.text),
            ),
          ),
        );
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _user = user;
      _pin = '';
      _error = null;
    });
  }

  void _key(String d) {
    if (_pin.length >= 8) return;
    setState(() {
      _pin += d;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final api = ref.watch(hubApiProvider)!;
    _staff ??= api.staff();
    // pull-down-to-refresh: new staff and new PINs from the hub
    ref.listen(refreshTickProvider, (_, _) => setState(() {
          _staff = api.staff();
        }));
    final p = context.hp;
    final narrow = isNarrow(context);
    return Scaffold(
      body: Column(children: [
        PosTopBar(title: _user == null ? 'Sign in' : 'Enter your PIN', showUser: false),
        Expanded(
          child: FutureBuilder<List<Json>>(
            future: _staff,
            builder: (c, s) {
              if (s.hasError) return ErrorState(message: errText(s.error!), onRetry: () => setState(() => _staff = api.staff()));
              if (!s.hasData || _signingIn) return LoadingState(label: _signingIn ? 'Signing you in…' : 'Loading staff…');
              return Center(
                child: SingleChildScrollView(
                  padding: EdgeInsets.all(narrow ? HPSpace.lg : HPSpace.x2),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 760),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 200),
                      child: _user == null ? _pickUser(s.data!, p, narrow) : _pinPad(p),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ]),
    );
  }

  Widget _pickUser(List<Json> staff, HPPalette p, bool narrow) => Column(key: const ValueKey('pick'), children: [
        const BhojMitraLogo(height: 88),
        const SizedBox(height: HPSpace.sm),
        const BrandLogo(height: 56, maxWidth: 200),
        if (ref.watch(posLookProvider).valueOrNull case (:final name, :final brand) when brand != null && name.isNotEmpty) ...[
          const SizedBox(height: HPSpace.sm),
          Text(HPType.heading(name), key: const Key('brand-name'), style: HPType.titleCard(p.accentInk), textAlign: TextAlign.center),
        ],
        const SizedBox(height: HPSpace.md),
        Text(HPType.heading('Who is working?'), style: HPType.titleScreen(p.text), textAlign: TextAlign.center),
        const SizedBox(height: HPSpace.xs),
        Text('Tap your name, then enter your PIN', style: HPType.body(p.muted)),
        SizedBox(height: narrow ? HPSpace.lg : HPSpace.x2),
        if (staff.isEmpty) const EmptyState(title: 'No staff yet', message: 'The owner adds staff and PINs in the web console. They arrive here within a minute.', icon: Icons.badge_outlined),
        Wrap(spacing: HPSpace.md, runSpacing: HPSpace.md, alignment: WrapAlignment.center, children: [
          for (final u in staff)
            SizedBox(
              width: MediaQuery.sizeOf(context).width < 360 ? 88 : (narrow ? 100 : 140),
              child: Material(
                color: p.surface,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(HPRadius.card), side: BorderSide(color: p.line)),
                child: InkWell(
                  key: Key('staff-${'${u['name']}'.split(' (').first}'),
                  borderRadius: BorderRadius.circular(HPRadius.card),
                  onTap: () => _pick(u),
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: narrow ? HPSpace.md : HPSpace.lg, horizontal: HPSpace.sm),
                    child: Column(children: [
                      _Avatar(name: '${u['name']}', role: (u['roles'] as List).isEmpty ? null : '${(u['roles'] as List).first}', radius: narrow ? 22 : 28),
                      const SizedBox(height: HPSpace.sm),
                      Text('${u['name']}'.split(' (').first, style: HPType.label(p.text), overflow: TextOverflow.ellipsis, textAlign: TextAlign.center),
                      Text(roleLabel(u['roles'] as List), style: HPType.body(p.muted).copyWith(fontSize: 12), overflow: TextOverflow.ellipsis, textAlign: TextAlign.center),
                      if (u['hasPin'] == false) Text('No PIN yet', style: HPType.body(p.danger).copyWith(fontSize: 12, fontWeight: FontWeight.w700)),
                    ]),
                  ),
                ),
              ),
            ),
        ]),
      ]);

  Widget _pinPad(HPPalette p) {
    final name = '${_user!['name']}'.split(' (').first;
    return SizedBox(
      key: const ValueKey('pin'),
      width: 340,
      child: Column(children: [
        if (!context.isShort) ...[
          _Avatar(name: name, role: (_user!['roles'] as List).isEmpty ? null : '${(_user!['roles'] as List).first}', radius: 34),
          const SizedBox(height: HPSpace.md),
        ],
        Text('Hello, $name', style: HPType.titleScreen(p.text).copyWith(fontSize: 26), textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis),
        SizedBox(height: context.isShort ? HPSpace.sm : HPSpace.lg),
        AnimatedBuilder(
          animation: _shake,
          builder: (c, child) => Transform.translate(offset: Offset(math.sin(_shake.value * math.pi * 6) * 10 * (1 - _shake.value), 0), child: child),
          child: Row(
            key: const Key('pin-dots'),
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < math.max(4, _pin.length); i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  margin: const EdgeInsets.symmetric(horizontal: 6),
                  width: 16,
                  height: 16,
                  decoration: BoxDecoration(
                    color: i < _pin.length ? (_error != null ? p.danger : HPColors.saffron) : Colors.transparent,
                    shape: BoxShape.circle,
                    border: Border.all(color: _error != null ? p.danger : p.outline, width: 2),
                  ),
                ),
            ],
          ),
        ),
        ConstrainedBox(constraints: const BoxConstraints(minHeight: 32), child: Center(child: _error == null ? null : Text(_error!, style: HPType.body(p.danger), textAlign: TextAlign.center))),
        NumericKeypad(onKey: _key, onBackspace: () => setState(() => _pin = _pin.isEmpty ? '' : _pin.substring(0, _pin.length - 1)), onClear: () => setState(() => _pin = '')),
        const SizedBox(height: HPSpace.lg),
        PrimaryButton(label: 'Sign in', busy: _busy, onPressed: _pin.length >= 4 ? _submit : null),
        TextButton(
          key: const Key('not-you'),
          // back to the names, refreshed: new staff and new PINs arrive from the hub
          onPressed: () => setState(() {
            _user = null;
            _staff = ref.read(hubApiProvider)!.staff();
          }),
          child: const Text('Not you?'),
        ),
      ]),
    );
  }
}

class _Avatar extends StatelessWidget {
  const _Avatar({required this.name, required this.role, this.radius = 28});
  final String name;
  final String? role;
  final double radius;
  @override
  Widget build(BuildContext context) {
    final c = roleColor(context, role);
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: c, width: 2)),
      child: CircleAvatar(
        radius: radius,
        backgroundColor: c.withValues(alpha: .18),
        child: Text(name.characters.first.toUpperCase(), style: HPType.titleCard(context.hp.text).copyWith(fontSize: radius * .8)),
      ),
    );
  }
}
