import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('bhojmitra/network');

Future<bool> _call(String method, bool on) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
  try {
    return await _channel.invokeMethod<bool>(method, on) ?? false;
  } catch (_) {
    return false; // no platform side (tests) or refused: carry on without it
  }
}

/// Android sends an app's traffic over mobile data (or a VPN) when the Wi-Fi has no internet, so a main device on that
/// Wi-Fi cannot be reached. [on] sends this app's new connections over the Wi-Fi instead; false = only when needed
/// and there is a Wi-Fi. Off goes back to the phone's own choice.
Future<bool> useWifi(bool on) => _call('useWifi', on);

/// Main device on Android: a foreground service with Wi-Fi and CPU locks, so other devices still reach it while the
/// screen is off or another app is open.
Future<bool> keepHubRunning(bool on) => _call('keepHubRunning', on);

/// Android battery saving may still stop this app (main device); true = it is limited.
Future<bool> batteryLimited() => _call('batteryLimited', true);

/// Opens the system list where BhojMitra can be set to run without battery limits.
Future<bool> openBatterySettings() => _call('batterySettings', true);
