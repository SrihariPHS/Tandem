package com.srihari.tandem

import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.util.Log
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/**
 * An optional push can accelerate reconnect while the user has sharing enabled.
 * Data payload: {"action":"wake","sentAt":"<epoch ms>"} — only non-sensitive
 * routing fields, never commands or credentials.
 */
class TandemMessagingService : FirebaseMessagingService() {

    override fun onNewToken(token: String) {
        super.onNewToken(token)
        SettingsStore(this).pushToken = token
        Log.i(TAG, "FCM token registered (${token.length} chars)")
        // If the relay is connected right now, RelayClient re-registers on
        // its next reconnect via hello; no socket work needed here.
    }

    override fun onMessageReceived(message: RemoteMessage) {
        val receivedAt = System.currentTimeMillis()
        val settings = SettingsStore(this)
        if (!settings.wantsConnection || !settings.isConfigured()) return
        settings.pendingWakeAtMs = receivedAt
        val sentAt = message.data["sentAt"]?.toLongOrNull()
        Log.i(
            TAG,
            "wake push received action=${message.data["action"]} " +
                "sentAtAgeMs=${sentAt?.let { receivedAt - it }}"
        )
        val action = message.data["action"]
        if (action != null && action != "wake") {
            Log.i(TAG, "ignoring push with action=$action")
            return
        }
        // Short wakelock so the service start and first connect are not
        // raced by doze; released on connect (see RelayClient.serve).
        try {
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            pendingWakeLock?.let { if (it.isHeld) it.release() }
            pendingWakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pocketdeck:wake")
                .apply { acquire(15_000) }
        } catch (error: Exception) {
            Log.w(TAG, "wakelock failed", error)
        }
        val intent = Intent(this, CompanionService::class.java)
        try {
            ContextCompat.startForegroundService(this, intent)
        } catch (error: Exception) {
            Log.e(TAG, "could not start companion service from push", error)
        }
    }

    companion object {
        private const val TAG = "TandemFCM"

        @Volatile
        private var pendingWakeLock: PowerManager.WakeLock? = null

        fun releasePendingWakeLock() {
            try {
                pendingWakeLock?.let { if (it.isHeld) it.release() }
            } catch (_: Throwable) {
            }
            pendingWakeLock = null
        }
    }
}
