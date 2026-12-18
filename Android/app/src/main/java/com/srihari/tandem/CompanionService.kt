package com.srihari.tandem

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/** Keep the user-enabled relay available even on builds without Firebase. */
class CompanionService : Service() {
    private var relay: RelayClient? = null
    private var dispatcher: CommandDispatcher? = null
    override fun onCreate() {
        super.onCreate()
        running = true
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.channel_name),
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = getString(R.string.channel_description)
        }
        (getSystemService(NOTIFICATION_SERVICE) as NotificationManager)
            .createNotificationChannel(channel)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Recheck consent on sticky recreation and delayed boot/push delivery.
        startInForeground()
        val settings = SettingsStore(this)
        if (!settings.wantsConnection || !settings.isConfigured()) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (relay == null) {
            dispatcher = CommandDispatcher(this)
            relay = RelayClient(this, settings, dispatcher!!).also { it.start() }
        } else {
            relay?.retryNow()
        }
        return START_STICKY
    }

    private fun startInForeground() {
        val openApp = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notification: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(RelayClient.latestStatus.summary)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentIntent(openApp)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onDestroy() {
        running = false
        stopService(Intent(this, ScreenShare::class.java))
        relay?.stop()
        relay = null
        dispatcher?.close()
        dispatcher = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        const val CHANNEL_ID = "companion"
        const val NOTIFICATION_ID = 1
        @Volatile
        var running = false
            private set
    }
}
