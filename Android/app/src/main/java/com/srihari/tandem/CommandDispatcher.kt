package com.srihari.tandem

import android.app.KeyguardManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.media.AudioManager
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.util.Base64
import android.view.KeyEvent
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * Executes one JSON command from the relay and returns one JSON result.
 * Commands are serialized by the relay connection, so simple mutable state
 * (the last snapshot) is safe.
 */
class CommandDispatcher(private val context: Context) {
    private var lastNodes: List<JSONObject> = emptyList()
    private var wakeLock: PowerManager.WakeLock? = null

    companion object {
        private val BLOCKED_WHILE_UNLOCKING = setOf(
            "tap", "longPress", "longpress", "long_press", "click", "focus",
            "type", "setText", "text", "paste", "swipe", "pinch", "scroll",
            "key", "global", "launch", "openUrl", "open", "clipboard",
            "notifications", "apps", "act"
        )

        /** Last time any command ran; the service uses it for idle shutdown. */
        @Volatile
        var lastCommandAtMs: Long = System.currentTimeMillis()
    }

    // One worker keeps commands serialized; the deadline keeps a hung native
    // call from wedging the relay (the worker finishes it in the background).
    private val worker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "motomirror-command").apply { isDaemon = true }
    }

    // Unlock waits on a human for up to minutes; it must not occupy the
    // command worker, or unlockStatus/snapshot would queue behind the prompt.
    private val unlockWorker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "motomirror-unlock").apply { isDaemon = true }
    }

    /** Releases the agent wakelock and stops workers (service teardown). */
    fun close() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Throwable) {
        }
        wakeLock = null
        worker.shutdownNow()
        unlockWorker.shutdownNow()
    }

    fun handle(request: JSONObject): JSONObject {
        lastCommandAtMs = System.currentTimeMillis()
        val id = request.optString("id")
        val command = request.optString("cmd")
        val arguments = request.optJSONObject("args") ?: JSONObject()
        val response = JSONObject().put("id", id).put("type", "result")
        val executor = if (command == "unlock" || command == "unlockRequest") unlockWorker else worker
        val future = executor.submit<Any> { execute(command, arguments) }
        return try {
            val result = future.get(timeoutMillis(command, arguments), TimeUnit.MILLISECONDS)
            lastCommandAtMs = System.currentTimeMillis() // idle window runs from completion
            response.put("ok", true).put("result", result)
        } catch (_: TimeoutException) {
            // Cancel so queued work never executes stale after the agent
            // was told it failed.
            future.cancel(true)
            lastCommandAtMs = System.currentTimeMillis()
            response.put("ok", false).put("error", "timed out (native call cancelled)")
        } catch (error: ExecutionException) {
            lastCommandAtMs = System.currentTimeMillis()
            val cause = error.cause
            response.put(
                "ok", false
            ).put("error", cause?.message ?: cause?.javaClass?.simpleName ?: "failed")
        } catch (error: Exception) {
            lastCommandAtMs = System.currentTimeMillis()
            response.put("ok", false)
                .put("error", error.message ?: error.javaClass.simpleName)
        }
    }

    private fun timeoutMillis(command: String, args: JSONObject): Long = when (command) {
        // Unlock waits on a human: outlive the prompt by a grace margin.
        "unlock", "unlockRequest" -> (args.optInt("timeoutSeconds", args.optInt("timeout", 120))
            .coerceIn(10, 600) + 15) * 1000L
        "act" -> 130_000
        "wait" -> (args.optLong("timeout", 15).coerceIn(1, 300) + 10) * 1000L
        "snapshot", "screenshot" -> 20_000
        "swipe", "longPress", "pinch", "tap", "click", "type", "paste", "focus" -> 15_000
        else -> 10_000
    }

    private fun execute(command: String, args: JSONObject): Any {
        // While an unlock consent prompt is up, the agent must not be able
        // to tap/type its own Allow button: input commands are refused
        // until the user resolves the prompt. Observation stays allowed.
        if (UnlockManager.awaiting && command in BLOCKED_WHILE_UNLOCKING) {
            throw IllegalStateException(
                "denied: an unlock consent prompt is awaiting the user; " +
                    "input is blocked until it resolves"
            )
        }
        val service = PhoneAccessibilityService.instance
        return when (command) {
            "status", "deviceInfo", "info" -> deviceInfo()
            "snapshot" -> {
                val maximum = args.optInt("maxNodes", 400)
                val svc = requireService(service)
                var snapshot = svc.snapshot(maximum)
                // A window transition can expose no root for a moment; retry once or twice.
                var attempts = 0
                while ((snapshot.optBoolean("rootAvailable") == false ||
                        (snapshot.optJSONArray("nodes")?.length() ?: 0) == 0) && attempts < 2
                ) {
                    Thread.sleep(300)
                    snapshot = svc.snapshot(maximum)
                    attempts++
                }
                val raw = snapshot.optJSONArray("nodes") ?: JSONArray()
                val parsed = (0 until raw.length()).map { raw.getJSONObject(it) }
                val nodes = if (args.optBoolean("raw", false)) parsed.take(maximum) else distill(parsed, maximum)
                lastNodes = nodes
                val numbered = JSONArray()
                nodes.forEachIndexed { index, node ->
                    // index for compatibility; eid ("e12") is the stable-ish
                    // handle agents should quote back within a snapshot.
                    numbered.put(JSONObject(node.toString()).put("index", index).put("eid", "e${index + 1}"))
                }
                snapshot.put("nodes", numbered).put("elementCount", nodes.size)
            }
            "wait" -> {
                val svc = requireService(service)
                val deadline = System.currentTimeMillis() + args.optLong("timeout", 15) * 1000
                val text = args.optText("text")
                val id = args.optText("id")
                val desc = args.optText("desc")
                if (text == null && id == null && desc == null) {
                    throw IllegalArgumentException("Give text, id, or desc to wait for")
                }
                while (System.currentTimeMillis() < deadline) {
                    val candidates = svc.snapshot().optJSONArray("nodes") ?: JSONArray()
                    for (position in 0 until candidates.length()) {
                        val node = candidates.getJSONObject(position)
                        val matched =
                            (text == null || node.optString("text").contains(text, true) ||
                                node.optString("desc").contains(text, true)) &&
                            (id == null || node.optString("id").contains(id, true)) &&
                            (desc == null || node.optString("desc").contains(desc, true))
                        if (matched) {
                            return JSONObject()
                                .put("found", true)
                                .put("text", node.optString("text"))
                                .put("desc", node.optString("desc"))
                                .put("x", node.optInt("x") + node.optInt("w") / 2)
                                .put("y", node.optInt("y") + node.optInt("h") / 2)
                        }
                    }
                    Thread.sleep(400)
                }
                throw IllegalStateException("Timed out waiting for the element")
            }
            "tap" -> {
                val svc = requireService(service)
                val target = resolveTarget(svc, args)
                if (!target.tap(svc)) throw IllegalStateException("Tap gesture was rejected.")
                JSONObject().put("tapped", target.description)
            }
            "longPress", "longpress", "long_press" -> {
                val svc = requireService(service)
                val target = resolveTarget(svc, args)
                val duration = args.optLong("duration", 800).coerceIn(300, 10_000)
                if (!target.longPress(svc, duration)) {
                    throw IllegalStateException("Long-press gesture was rejected.")
                }
                JSONObject().put("longPressed", target.description)
            }
            "click" -> {
                val clicked = requireService(service).click(
                    args.optText("text"), args.optText("id"), args.optText("desc")
                )
                if (!clicked) throw IllegalStateException("No matching clickable element.")
                JSONObject().put("clicked", true)
            }
            "focus" -> {
                val focused = requireService(service).focus(
                    args.optText("text"), args.optText("id"), args.optText("desc")
                )
                if (!focused) throw IllegalStateException("No matching element to focus.")
                JSONObject().put("focused", true)
            }
            "type", "setText", "text" -> {
                val text = args.optString("text")
                if (text.isEmpty()) throw IllegalArgumentException("text is required")
                val svc = requireService(service)
                val typed = svc.setText(text, args.optText("targetText"), args.optText("targetId"))
                if (!typed) {
                    // Fall back to clipboard + ACTION_PASTE, which also handles
                    // editors that refuse ACTION_SET_TEXT.
                    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    clipboard.setPrimaryClip(ClipData.newPlainText("Tandem", text))
                    if (!svc.paste()) throw IllegalStateException("No focused editable field.")
                    clearClipboardIfOurs(clipboard, text)
                }
                JSONObject().put("typed", text.length)
            }
            "paste" -> {
                val text = args.optString("text")
                if (text.isEmpty()) throw IllegalArgumentException("text is required")
                val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                clipboard.setPrimaryClip(ClipData.newPlainText("Tandem", text))
                if (!requireService(service).paste()) {
                    throw IllegalStateException("No focused editable field.")
                }
                JSONObject().put("pasted", text.length)
            }
            "volume" -> {
                val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                val maximum = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                if (args.optString("action", "get") == "set") {
                    val level = args.optInt("level", maximum / 2).coerceIn(0, maximum)
                    audio.setStreamVolume(AudioManager.STREAM_MUSIC, level, 0)
                }
                JSONObject()
                    .put("level", audio.getStreamVolume(AudioManager.STREAM_MUSIC))
                    .put("max", maximum)
            }
            "media" -> {
                val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                val action = args.optString("action", "playPause")
                val keyCode = when (action) {
                    "play" -> KeyEvent.KEYCODE_MEDIA_PLAY
                    "pause" -> KeyEvent.KEYCODE_MEDIA_PAUSE
                    "playPause", "toggle" -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
                    "next" -> KeyEvent.KEYCODE_MEDIA_NEXT
                    "previous", "prev" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
                    "stop" -> KeyEvent.KEYCODE_MEDIA_STOP
                    else -> throw IllegalArgumentException(
                        "media action must be play, pause, playPause, next, previous, or stop"
                    )
                }
                audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, keyCode))
                audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, keyCode))
                JSONObject().put("media", action)
            }
            "swipe" -> {
                val done = requireService(service).swipe(
                    args.optDouble("x1").toFloat(), args.optDouble("y1").toFloat(),
                    args.optDouble("x2").toFloat(), args.optDouble("y2").toFloat(),
                    args.optLong("duration", 300)
                )
                if (!done) throw IllegalStateException("Swipe gesture was rejected.")
                JSONObject().put("swiped", true)
            }
            "pinch" -> {
                val scale = args.optDouble("scale", 2.0).toFloat()
                val done = requireService(service).pinch(
                    args.optDouble("x", 540.0).toFloat(),
                    args.optDouble("y", 1200.0).toFloat(),
                    scale, args.optLong("duration", 400)
                )
                if (!done) throw IllegalStateException("Pinch gesture was rejected.")
                JSONObject().put("pinched", scale)
            }
            "scroll" -> {
                val direction = args.optString("direction", "down")
                val forward = args.optBoolean("forward", direction == "down" || direction == "right")
                val scrolled = requireService(service).scroll(direction, forward)
                if (!scrolled) throw IllegalStateException("No scrollable element.")
                JSONObject().put("scrolled", direction)
            }
            "key", "global" -> {
                val action = args.optString("action", args.optString("name"))
                if (action.isEmpty()) throw IllegalArgumentException("action is required")
                val done = requireService(service).globalAction(action)
                if (!done) throw IllegalStateException("Unsupported or failed global action: $action")
                JSONObject().put("action", action)
            }
            "screenshot" -> screenshot(args)
            "notifications" -> JSONObject()
                .put("notifications", PhoneNotificationListener.active())
            "clipboard" -> clipboard(args)
            "apps" -> apps(args)
            "current" -> JSONObject().put(
                "package", PhoneAccessibilityService.instance?.lastPackage ?: JSONObject.NULL
            )
            "launch" -> launch(args.optString("package"))
            "openUrl", "open" -> openUrl(args.optString("url"))
            "unlock", "unlockRequest" -> unlock(args)
            "unlockStatus" -> unlockStatus()
            "act" -> act(args)
            "keepAwake", "awake" -> {
                val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
                val seconds = args.optLong("seconds", 600).coerceIn(30, 3600)
                wakeLock?.let { if (it.isHeld) it.release() }
                wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "motomirror:agent")
                    .apply { acquire(seconds * 1000) }
                JSONObject().put("held", true).put("seconds", seconds)
            }
            "releaseAwake" -> {
                wakeLock?.let { if (it.isHeld) it.release() }
                wakeLock = null
                JSONObject().put("held", false)
            }
            "shutdown", "park" -> {
                // Park: stop the service so the phone goes fully idle. The
                // process stays cached (not force-stopped), so a later FCM
                // wake push can revive it — unlike a force-stop. Delayed so
                // this result actually reaches the relay before teardown.
                Thread {
                    Thread.sleep(500)
                    context.stopService(Intent(context, CompanionService::class.java))
                }.apply { isDaemon = true }.start()
                JSONObject().put("stopping", true)
            }
            "ping" -> JSONObject().put("pong", System.currentTimeMillis())
            else -> throw IllegalArgumentException("Unknown command: $command")
        }
    }

    // MARK: - Unlock consent

    private fun unlock(args: JSONObject): JSONObject {
        val consent = ConsentStore(context)
        val keyguard = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        if (!SettingsStore(context).allowUnlock) {
            consent.record("disabled", "unlock request while requests are disabled")
            throw IllegalStateException(
                "denied: unlock requests are disabled in the companion app " +
                    "(Allow agents to request unlock is off)"
            )
        }
        val reason = args.optString("reason", "Tandem agent").takeIf { it.isNotEmpty() }
            ?: "Tandem agent"
        val timeoutSeconds = args.optInt("timeoutSeconds", args.optInt("timeout", 120))
            .coerceIn(10, 600)
        val grantMinutes = args.optInt("grantMinutes", 30).coerceIn(1, 30) // agent-requestable cap
        if (!keyguard.isKeyguardLocked) {
            consent.record("already-unlocked", "device was not locked")
            return JSONObject()
                .put("unlocked", true)
                .put("state", "already-unlocked")
                .put("wasLocked", false)
                .put("secure", keyguard.isDeviceSecure)
                .put("grantActive", consent.grantActive())
                .put("grantUntilMs", consent.grantUntilMs)
        }
        // Logs an "expired" entry as a side effect when a stale grant lapses.
        val grantActive = consent.grantActive()
        consent.record(
            "requested",
            "$reason (${if (grantActive) "active grant" else "awaiting consent"})",
            if (grantActive) consent.grantMinutes else grantMinutes
        )
        UnlockManager.begin()
        context.startActivity(
            Intent(context, UnlockActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                .putExtra(UnlockActivity.EXTRA_REASON, reason)
                .putExtra(UnlockActivity.EXTRA_GRANT_MINUTES, grantMinutes)
                .putExtra(UnlockActivity.EXTRA_TIMEOUT_SECONDS, timeoutSeconds)
                .putExtra(UnlockActivity.EXTRA_CONSENT_GRANTED, grantActive)
        )
        // +2s grace so the activity's own timeout outcome wins the race
        // and is the single audit entry.
        val deadline = System.currentTimeMillis() + (timeoutSeconds + 2) * 1000L
        val result = UnlockManager.await(deadline) {
            if (!keyguard.isKeyguardLocked) {
                consent.record("unlocked", "poll: keyguard no longer locked")
                UnlockManager.Result(UnlockManager.Outcome.UNLOCKED, "unlocked on device")
            } else {
                null
            }
        }
        return when (result?.outcome) {
            UnlockManager.Outcome.UNLOCKED -> JSONObject()
                .put("unlocked", true)
                .put("state", "unlocked")
                .put("wasLocked", true)
                .put("secure", keyguard.isDeviceSecure)
                .put("detail", result.detail)
                .put("grantActive", consent.grantActive())
                .put("grantUntilMs", consent.grantUntilMs)
                .put(
                    "consent",
                    "User authenticated to Android directly; no credential was seen or stored."
                )
            UnlockManager.Outcome.DENIED ->
                throw IllegalStateException("denied: ${result.detail}")
            else -> {
                // The activity already logged its own timeout when it fired;
                // only log here when the deadline passed with no outcome at all.
                if (result == null) {
                    consent.record("timeout", "no outcome within ${timeoutSeconds}s (command deadline)")
                }
                throw IllegalStateException(
                    "timeout: user did not respond to the unlock request within ${timeoutSeconds}s"
                )
            }
        }
    }

    private fun unlockStatus(): JSONObject {
        val consent = ConsentStore(context)
        val keyguard = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        val events = consent.events()
        val recent = JSONArray()
        for (index in maxOf(0, events.length() - 10) until events.length()) {
            recent.put(events.optJSONObject(index))
        }
        return JSONObject()
            .put("locked", keyguard.isKeyguardLocked)
            .put("secure", keyguard.isDeviceSecure)
            .put("screenOn", (context.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive)
            .put("allowUnlock", SettingsStore(context).allowUnlock)
            .put("grantActive", consent.grantActive())
            .put("grantUntilMs", consent.grantUntilMs)
            .put("grantMinutes", consent.grantMinutes)
            .put("promptPending", UnlockManager.awaiting)
            .put("events", recent)
    }

    // MARK: - Batched actions

    /**
     * Runs a predictable batch on the worker in one round trip, then takes a
     * fresh snapshot and reports what changed. Stops at the first failure.
     */
    private fun act(args: JSONObject): JSONObject {
        val actions = args.optJSONArray("actions")
            ?: throw IllegalArgumentException("actions array is required")
        val before = screenSummary()
        val results = JSONArray()
        var failure: String? = null
        for (position in 0 until actions.length()) {
            val spec = actions.getJSONObject(position)
            val cmd = spec.optString("cmd")
            if (cmd == "act" || cmd == "unlock" || cmd == "unlockRequest" || cmd == "shutdown" || cmd == "park") {
                val why = "nested $cmd not allowed in act (run it as its own call)"
                results.put(JSONObject().put("cmd", cmd).put("ok", false).put("error", why))
                failure = "$cmd: $why"
                break
            }
            val nested = spec.optJSONObject("args") ?: JSONObject().apply {
                val keys = spec.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    if (key != "cmd") put(key, spec.get(key))
                }
            }
            try {
                val outcome = execute(cmd, nested)
                results.put(JSONObject().put("cmd", cmd).put("ok", true).put("result", outcome))
            } catch (error: Exception) {
                val message = error.message ?: error.javaClass.simpleName
                results.put(JSONObject().put("cmd", cmd).put("ok", false).put("error", message))
                failure = "$cmd: $message"
                break
            }
        }
        val after = screenSummary()
        val changed = JSONObject()
            .put("packageBefore", before?.first ?: JSONObject.NULL)
            .put("packageAfter", after?.first ?: JSONObject.NULL)
            .put("elementsBefore", before?.second?.size ?: JSONObject.NULL)
            .put("elementsAfter", after?.second?.size ?: JSONObject.NULL)
        if (before != null && after != null) {
            val added = (after.second - before.second.toSet()).take(5)
            val removed = (before.second - after.second.toSet()).take(5)
            changed.put("added", JSONArray(added)).put("removed", JSONArray(removed))
            val parts = ArrayList<String>()
            if (before.first != after.first) parts.add("app ${before.first} -> ${after.first}")
            if (added.isNotEmpty()) parts.add("appeared: ${added.joinToString(" | ")}")
            if (removed.isNotEmpty()) parts.add("gone: ${removed.joinToString(" | ")}")
            if (parts.isEmpty()) parts.add("no visible change")
            changed.put("summary", parts.joinToString("; "))
        }
        return JSONObject()
            .put("results", results)
            .put("executed", (0 until results.length()).count { results.getJSONObject(it).optBoolean("ok") })
            .put("failed", failure != null)
            .put("error", failure ?: JSONObject.NULL)
            .put("changed", changed)
    }

    /** (package, distilled labels) for change reports; null without a11y. */
    private fun screenSummary(): Pair<String?, List<String>>? {
        val service = PhoneAccessibilityService.instance ?: return null
        val snapshot = service.snapshot(400)
        val raw = snapshot.optJSONArray("nodes") ?: JSONArray()
        val parsed = (0 until raw.length()).map { raw.getJSONObject(it) }
        val labels = distill(parsed, 400).map { node ->
            node.optString("text").ifEmpty { node.optString("desc") }
                .ifEmpty { node.optString("id") }
        }.filter { it.isNotEmpty() }
        return (snapshot.optString("package").takeIf { it.isNotEmpty() }) to labels
    }

    // MARK: - Targets

    private inner class Target(
        val x: Float,
        val y: Float,
        val description: String
    ) {
        fun tap(service: PhoneAccessibilityService): Boolean = service.tap(x, y)
        fun longPress(service: PhoneAccessibilityService, duration: Long): Boolean =
            service.longPress(x, y, duration)
    }

    private fun resolveTarget(service: PhoneAccessibilityService, args: JSONObject): Target {
        if (args.has("x") && args.has("y")) {
            return Target(
                args.optDouble("x").toFloat(),
                args.optDouble("y").toFloat(),
                "${args.optDouble("x")},${args.optDouble("y")}"
            )
        }
        val eid = args.optString("eid").ifEmpty { args.optString("elementId") }
        if (eid.isNotEmpty()) {
            val index = eid.removePrefix("e").removePrefix("E").toIntOrNull()?.minus(1)
                ?: throw IllegalArgumentException("Bad element id $eid (want e12)")
            val node = lastNodes.firstOrNull { it.optInt("index") == index }
                ?: throw IllegalArgumentException("No element $eid; take a snapshot first.")
            return Target(
                node.optDouble("x").toFloat() + node.optInt("w") / 2f,
                node.optDouble("y").toFloat() + node.optInt("h") / 2f,
                "$eid ${node.optString("text").ifEmpty { node.optString("desc") }}"
            )
        }
        if (args.has("index")) {
            val index = args.optInt("index")
            val node = lastNodes.firstOrNull { it.optInt("index") == index }
                ?: throw IllegalArgumentException("No element #$index; take a snapshot first.")
            return Target(
                node.optDouble("x").toFloat() + node.optInt("w") / 2f,
                node.optDouble("y").toFloat() + node.optInt("h") / 2f,
                "#$index ${node.optString("text").ifEmpty { node.optString("desc") }}"
            )
        }
        val snapshotNodes = currentNodeSnapshot()
        val text = args.optText("text")
        val id = args.optText("id")
        val desc = args.optText("desc")
        val node = snapshotNodes.firstOrNull { candidate ->
            (text == null || candidate.optString("text").contains(text, true) ||
                candidate.optString("desc").contains(text, true)) &&
                (id == null || candidate.optString("id").contains(id, true)) &&
                (desc == null || candidate.optString("desc").contains(desc, true))
        } ?: throw IllegalArgumentException("No UI element matched.")
        return Target(
            node.optDouble("x").toFloat() + node.optInt("w") / 2f,
            node.optDouble("y").toFloat() + node.optInt("h") / 2f,
            node.optString("text").ifEmpty { node.optString("desc") }
        )
    }

    /** Keeps labelled or actionable nodes, removes duplicates, orders top-to-bottom. */
    private fun distill(nodes: List<JSONObject>, maximum: Int): List<JSONObject> {
        val seen = HashSet<String>()
        val items = ArrayList<JSONObject>()
        for (node in nodes) {
            val width = node.optInt("w")
            val height = node.optInt("h")
            if (width <= 0 || height <= 0) continue
            val label = node.optString("text")
                .ifEmpty { node.optString("desc") }
                .ifEmpty { node.optString("hint") }
            if (label.isEmpty() && !node.optBoolean("clickable") && !node.optBoolean("editable")) continue
            val key = "$label|${node.optInt("x")},${node.optInt("y")},$width,$height"
            if (!seen.add(key)) continue
            items.add(node)
        }
        items.sortWith(compareBy({ it.optInt("y") }, { it.optInt("x") }))
        return items.take(maximum)
    }

    private fun currentNodeSnapshot(): List<JSONObject> {
        val service = PhoneAccessibilityService.instance ?: return emptyList()
        val nodes = service.snapshot().optJSONArray("nodes") ?: return emptyList()
        return (0 until nodes.length()).map { nodes.getJSONObject(it) }
    }

    // MARK: - Device features

    private fun deviceInfo(): JSONObject {
        val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        val battery = context.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        val version = try {
            context.packageManager.getPackageInfo(context.packageName, 0).versionName
        } catch (_: Exception) {
            "unknown"
        }
        return JSONObject()
            .put("model", Build.MODEL)
            .put("manufacturer", Build.MANUFACTURER)
            .put("android", Build.VERSION.RELEASE)
            .put("sdk", Build.VERSION.SDK_INT)
            .put("version", version ?: "unknown")
            .put("accessibility", PhoneAccessibilityService.isRunning())
            .put("notificationListener", PhoneNotificationListener.instance != null)
            .put("screenOn", power.isInteractive)
            .put("locked", (context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked)
            .put("secure", (context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isDeviceSecure)
            .put("unlockGrantActive", ConsentStore(context).grantActive())
            .put("transport", RelayClient.latestStatus.transport)
            .put("relayHost", RelayClient.latestStatus.host)
            .put("relayPort", RelayClient.latestStatus.port)
            .put("connectMs", RelayClient.latestStatus.connectMs)
            .put("rttMs", RelayClient.latestStatus.rttMs)
            .put("pushWakeMs", RelayClient.latestStatus.wakeMs)
            .put("batteryExempt", power.isIgnoringBatteryOptimizations(context.packageName))
            .put("rttSampleAtMs", RelayClient.latestStatus.rttAtMs)
            .put("battery", battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY))
            .put("charging", battery.isCharging)
            .put(
                "currentApp",
                PhoneAccessibilityService.instance?.lastPackage ?: JSONObject.NULL
            )
    }

    private fun screenshot(args: JSONObject): JSONObject {
        val service = requireService(PhoneAccessibilityService.instance)
        var capture = service.screenshot()
        if (capture.bitmap == null && capture.errorCode == PhoneAccessibilityService.ERROR_RATE_LIMIT) {
            // Android allows about one accessibility screenshot per second.
            Thread.sleep(1_200)
            capture = service.screenshot()
        }
        val captured = capture.bitmap ?: throw IllegalStateException(
            when (capture.errorCode) {
                PhoneAccessibilityService.ERROR_RATE_LIMIT -> "Screenshot rate limit; try again in a second."
                PhoneAccessibilityService.ERROR_SECURE_WINDOW -> "The screen is secure and cannot be captured."
                null -> "Screenshot needs Android 11 or newer."
                else -> "Screenshot failed (code ${capture.errorCode})."
            }
        )
        // Full-resolution PNGs take seconds to compress and ship; an agent
        // rarely needs more than a readable 1600 px edge.
        val maxDimension = args.optInt("max", 1600).coerceIn(320, 4000)
        val format = args.optString("format", "jpg").lowercase()
        val scale = minOf(1f, maxDimension.toFloat() / maxOf(captured.width, captured.height))
        val bitmap = if (scale < 1f) {
            Bitmap.createScaledBitmap(
                captured,
                (captured.width * scale).toInt().coerceAtLeast(1),
                (captured.height * scale).toInt().coerceAtLeast(1),
                true
            ).also { captured.recycle() }
        } else {
            captured
        }
        val stream = ByteArrayOutputStream()
        val encoding = if (format == "png") Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
        val quality = args.optInt("quality", 85).coerceIn(1, 100)
        bitmap.compress(encoding, if (format == "png") 100 else quality, stream)
        val bytes = stream.toByteArray()
        val payload = JSONObject()
            .put("width", bitmap.width)
            .put("height", bitmap.height)
            .put("format", if (format == "png") "png" else "jpg")
            .put("base64", Base64.encodeToString(bytes, Base64.NO_WRAP))
        bitmap.recycle()
        return payload
    }

    private fun clipboard(args: JSONObject): JSONObject {
        val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        return when (args.optString("action", "get")) {
            "set" -> {
                manager.setPrimaryClip(ClipData.newPlainText("Tandem", args.optString("text")))
                JSONObject().put("set", true)
            }
            else -> {
                val clip = manager.primaryClip
                val text = if (clip != null && clip.itemCount > 0) {
                    clip.getItemAt(0).coerceToText(context).toString()
                } else {
                    ""
                }
                JSONObject().put("text", text)
            }
        }
    }

    private fun apps(args: JSONObject): JSONObject {
        return when (args.optString("action", "current")) {
            "launch" -> launch(args.optString("package"))
            "current" -> JSONObject()
                .put("package", PhoneAccessibilityService.instance?.lastPackage ?: JSONObject.NULL)
            "list" -> {
                val packages = context.packageManager.getInstalledPackages(0)
                    .map { it.packageName }
                    .sorted()
                JSONObject().put("packages", JSONArray(packages))
            }
            else -> throw IllegalArgumentException("apps action must be list, current, or launch")
        }
    }

    private fun launch(packageName: String): JSONObject {
        if (packageName.isEmpty()) throw IllegalArgumentException("package is required")
        val intent = context.packageManager.getLaunchIntentForPackage(packageName)
            ?: throw IllegalArgumentException("No launcher activity for $packageName")
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return JSONObject().put("launched", packageName)
    }

    private fun openUrl(url: String): JSONObject {
        if (url.isEmpty()) throw IllegalArgumentException("url is required")
        val intent = Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return JSONObject().put("opened", url)
    }

    /** Best-effort: scrub typed text from the clipboard shortly after a
     * fallback paste, unless the user has since copied something else. */
    private fun clearClipboardIfOurs(clipboard: ClipboardManager, text: String) {
        Thread {
            try {
                Thread.sleep(2_000)
                val clip = clipboard.primaryClip
                val current = if (clip != null && clip.itemCount > 0) {
                    clip.getItemAt(0).coerceToText(context).toString()
                } else {
                    null
                }
                if (current == text) {
                    clipboard.setPrimaryClip(ClipData.newPlainText("Tandem", ""))
                }
            } catch (_: Exception) {
            }
        }.apply { isDaemon = true }.start()
    }

    private fun requireService(service: PhoneAccessibilityService?): PhoneAccessibilityService =
        service ?: throw IllegalStateException(
            "Accessibility service is off. Enable Tandem phone control in Settings > Accessibility."
        )
}

private fun JSONObject.optText(key: String): String? =
    if (has(key) && !isNull(key)) optString(key).takeIf { it.isNotEmpty() } else null
