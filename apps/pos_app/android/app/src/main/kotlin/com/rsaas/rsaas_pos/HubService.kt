package com.rsaas.rsaas_pos

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/** Main device: keeps the app's hub reachable on the Wi-Fi while the screen is off or another app is open. */
class HubService : Service() {
    private var wifi: WifiManager.WifiLock? = null
    private var cpu: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = build()
        if (Build.VERSION.SDK_INT >= 29) startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        else startForeground(1, notification)
        if (wifi == null) {
            @Suppress("DEPRECATION")
            wifi = (applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager)
                .createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "bhojmitra:hub").apply { setReferenceCounted(false); acquire() }
            cpu = (getSystemService(Context.POWER_SERVICE) as PowerManager)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "bhojmitra:hub").apply { setReferenceCounted(false); acquire() }
        }
        return START_NOT_STICKY // the hub lives in the app: without it there is nothing to keep alive
    }

    private fun build(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .createNotificationChannel(NotificationChannel("hub", "Main device", NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this, "hub")
        } else {
            @Suppress("DEPRECATION") Notification.Builder(this)
        }
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        return builder.setContentTitle("BhojMitra main device is running")
            .setContentText("Other devices can take orders. Keep it running.")
            .setSmallIcon(applicationInfo.icon).setContentIntent(open).setOngoing(true).build()
    }

    override fun onDestroy() {
        wifi?.release()
        cpu?.release()
        super.onDestroy()
    }
}
