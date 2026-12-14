package com.srihari.tandem

import android.service.notification.NotificationListenerService
import org.json.JSONArray
import org.json.JSONObject

class PhoneNotificationListener : NotificationListenerService() {
    override fun onListenerConnected() {
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    companion object {
        @Volatile
        var instance: PhoneNotificationListener? = null
            private set

        fun active(): JSONArray {
            val service = instance ?: return JSONArray()
            val array = JSONArray()
            val notifications = try {
                service.activeNotifications ?: return array
            } catch (_: Exception) {
                return array
            }
            for (notification in notifications.take(50)) {
                val extras = notification.notification.extras
                array.put(
                    JSONObject()
                        .put("package", notification.packageName?.toString() ?: "")
                        .put("title", extras.getCharSequence("android.title")?.toString() ?: "")
                        .put("text", extras.getCharSequence("android.text")?.toString() ?: "")
                        .put("time", notification.postTime)
                )
            }
            return array
        }
    }
}
