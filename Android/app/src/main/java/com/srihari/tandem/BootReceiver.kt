package com.srihari.tandem

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED && intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val settings = SettingsStore(context)
        if (!settings.autoStart || !settings.wantsConnection) return
        val service = Intent(context, CompanionService::class.java)
        // Every boot start is short-lived (service default): connect,
        // serve briefly, then stop to zero idle. Later wakes come from
        // FCM when a push token is registered.
        if (settings.pushToken.isNotEmpty()) {
            service.putExtra(CompanionService.EXTRA_IDLE_MINUTES, 5)
        }
        if (Build.VERSION.SDK_INT >= 26) {
            context.startForegroundService(service)
        } else {
            context.startService(service)
        }
    }
}
