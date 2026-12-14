package com.srihari.tandem

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject

/**
 * Time-limited unlock consent grants and their audit log.
 *
 * A grant never bypasses the device credential: it only skips the extra
 * Allow/Deny tap on later requests. The system lock prompt (PIN, pattern or
 * biometric) still happens every time, and nothing here ever sees it.
 */
class ConsentStore(context: Context) {
    companion object {
        // Shared across instances: callers construct fresh ConsentStores,
        // so an instance lock would not actually exclude anyone.
        private val LOCK = Object()
    }

    private val prefs: SharedPreferences =
        context.getSharedPreferences("unlock_consent", Context.MODE_PRIVATE)

    var grantUntilMs: Long
        get() = prefs.getLong("grantUntilMs", 0)
        set(value) { prefs.edit().putLong("grantUntilMs", value).apply() }

    var grantMinutes: Int
        get() = prefs.getInt("grantMinutes", 0)
        set(value) { prefs.edit().putInt("grantMinutes", value).apply() }

    /** True while a previously approved grant is still in its window. */
    fun grantActive(nowMs: Long = System.currentTimeMillis()): Boolean = synchronized(LOCK) { grantActiveLocked(nowMs) }

    private fun grantActiveLocked(nowMs: Long): Boolean {
        val until = grantUntilMs
        if (until <= 0L) return false
        if (nowMs < until) return true
        // Expired: clear it and leave exactly one audit entry.
        val minutes = grantMinutes
        grantUntilMs = 0
        grantMinutes = 0
        record("expired", "consent grant ($minutes min) expired", minutes)
        return false
    }

    fun setGrant(minutes: Int, nowMs: Long = System.currentTimeMillis()) {
        synchronized(LOCK) {
            grantMinutes = minutes
            grantUntilMs = nowMs + minutes * 60_000L
        }
    }

    fun record(event: String, detail: String = "", minutes: Int = 0) {
        synchronized(LOCK) { recordLocked(event, detail, minutes) }
    }

    private fun recordLocked(event: String, detail: String = "", minutes: Int = 0) {
        val entries = events()
        val entry = JSONObject()
            .put("ts", System.currentTimeMillis())
            .put("event", event)
            .put("detail", detail)
            .put("grantMinutes", minutes)
        entries.put(entry)
        // Keep the newest 60 entries; the phone does not need a long history.
        val trimmed = JSONArray()
        val from = maxOf(0, entries.length() - 60)
        for (index in from until entries.length()) trimmed.put(entries.optJSONObject(index))
        prefs.edit().putString("log", trimmed.toString()).apply()
    }

    fun events(): JSONArray = try {
        JSONArray(prefs.getString("log", "[]") ?: "[]")
    } catch (_: Exception) {
        JSONArray()
    }

    /** Newest-first, human-readable lines for the companion home screen. */
    fun recentLines(limit: Int = 8): List<String> {
        val all = events()
        val lines = ArrayList<String>()
        for (index in all.length() - 1 downTo maxOf(0, all.length() - limit)) {
            val entry = all.optJSONObject(index) ?: continue
            val stamp = java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US)
                .format(java.util.Date(entry.optLong("ts")))
            val detail = entry.optString("detail")
            lines.add("$stamp  ${entry.optString("event")}" + if (detail.isNotEmpty()) " — $detail" else "")
        }
        return lines
    }
}

/**
 * One-shot result channel between UnlockActivity and the command worker that
 * asked for the unlock. The first outcome wins; later ones are ignored.
 */
object UnlockManager {
    enum class Outcome { UNLOCKED, DENIED, TIMEOUT }

    data class Result(val outcome: Outcome, val detail: String, val atMs: Long = System.currentTimeMillis())

    @Volatile
    var pending: Result? = null
        private set

    /** True between begin() and the first outcome — a prompt is on screen. */
    @Volatile
    var awaiting: Boolean = false
        private set

    private val lock = Object()

    fun begin() {
        synchronized(lock) {
            pending = null
            awaiting = true
        }
    }

    fun complete(result: Result): Boolean = synchronized(lock) {
        if (pending != null) return false
        pending = result
        awaiting = false
        lock.notifyAll()
        true
    }

    /**
     * Waits for an outcome until [deadlineMs]. [poll] runs on every wake so
     * the caller can also notice a device-level unlock (KeyguardManager
     * unlocked, e.g. a fingerprint on the lock screen) and report it.
     */
    fun await(deadlineMs: Long, poll: () -> Result?): Result? {
        synchronized(lock) {
            while (pending == null) {
                val left = deadlineMs - System.currentTimeMillis()
                if (left <= 0) {
                    pending = poll()
                    if (pending == null) awaiting = false
                    break
                }
                lock.wait(minOf(left, 250L))
                if (pending == null) pending = poll()
            }
            return pending
        }
    }
}
