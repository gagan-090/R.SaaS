package com.rsaas.rsaas_pos

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hub = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bhojmitra/network").setMethodCallHandler { call, result ->
            val on = call.arguments == true
            try {
                when (call.method) {
                    "useWifi" -> result.success(useWifi(on))
                    "keepHubRunning" -> result.success(keepHubRunning(on))
                    "batteryLimited" -> result.success(
                        Build.VERSION.SDK_INT >= 23 && !(getSystemService(Context.POWER_SERVICE) as PowerManager).isIgnoringBatteryOptimizations(packageName))
                    "batterySettings" -> {
                        if (Build.VERSION.SDK_INT >= 23) startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                        result.success(Build.VERSION.SDK_INT >= 23)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("failed", e.message, null)
            }
        }
    }

    private fun useWifi(on: Boolean): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        cm.bindProcessToNetwork(null)
        if (!on) return true
        fun plainWifi(c: NetworkCapabilities?) =
            c != null && c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) && !c.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        if (plainWifi(cm.getNetworkCapabilities(cm.activeNetwork))) return false // already the default
        @Suppress("DEPRECATION")
        val wifi = cm.allNetworks.firstOrNull { plainWifi(cm.getNetworkCapabilities(it)) } ?: return false
        return cm.bindProcessToNetwork(wifi)
    }

    private fun keepHubRunning(on: Boolean): Boolean {
        hub = on
        val service = Intent(this, HubService::class.java)
        if (!on) stopService(service)
        else if (Build.VERSION.SDK_INT >= 26) startForegroundService(service)
        else startService(service)
        return true
    }

    /** Back on the main device puts the app in the background instead of closing it (which would stop the hub). */
    override fun popSystemNavigator(): Boolean = if (hub) { moveTaskToBack(true); true } else super.popSystemNavigator()

    override fun onDestroy() {
        // the hub runs in this activity's engine: no engine, no hub, no notification
        if (hub && isFinishing) stopService(Intent(this, HubService::class.java))
        super.onDestroy()
    }
}
