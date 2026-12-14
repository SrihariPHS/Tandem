package com.srihari.tandem

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * The on-device half of phone computer use. It reads the accessibility tree,
 * injects gestures, sets text, performs global actions, and takes screenshots
 * through AccessibilityService.takeScreenshot (no MediaProjection consent).
 */
class PhoneAccessibilityService : AccessibilityService() {
    @Volatile
    var lastPackage: String? = null
        private set

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        event?.packageName?.let { lastPackage = it.toString() }
    }

    override fun onInterrupt() = Unit

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    // MARK: - Observation

    fun snapshot(maxNodes: Int = 400): JSONObject {
        val root = rootInActiveWindow
            ?: return JSONObject().put("package", lastPackage ?: JSONObject.NULL)
                .put("nodes", JSONArray())
                .put("rootAvailable", false)
                .put("windows", windows.size)
        val nodes = JSONArray()
        val stack = ArrayDeque<Pair<AccessibilityNodeInfo, Int>>()
        stack.addLast(root to 0)
        var scanned = 0
        while (stack.isNotEmpty() && nodes.length() < maxNodes && scanned < 3000) {
            val (node, depth) = stack.removeLast()
            scanned++
            // Never expose a password field's contents to the agent. The lock
            // screen PIN, app passwords and one-time codes all set isPassword.
            val password = node.isPassword
            val text = if (password) "" else node.text?.toString()?.trim().orEmpty()
            val desc = if (password) "" else node.contentDescription?.toString()?.trim().orEmpty()
            val id = node.viewIdResourceName.orEmpty()
            val hint = if (!password && Build.VERSION.SDK_INT >= 26) node.hintText?.toString()?.trim().orEmpty() else ""
            val cls = node.className?.toString().orEmpty()
            if (text.isNotEmpty() || desc.isNotEmpty() || id.isNotEmpty() ||
                hint.isNotEmpty() || node.isClickable || node.isEditable
            ) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                if (rect.width() > 0 && rect.height() > 0) {
                    val entry = JSONObject()
                        .put("class", cls)
                        .put("x", rect.left)
                        .put("y", rect.top)
                        .put("w", rect.width())
                        .put("h", rect.height())
                        .put("clickable", node.isClickable)
                        .put("enabled", node.isEnabled)
                        .put("editable", node.isEditable)
                        .put("focused", node.isFocused)
                        .put("scrollable", node.isScrollable)
                        .put("depth", depth)
                    if (text.isNotEmpty()) entry.put("text", text)
                    if (desc.isNotEmpty()) entry.put("desc", desc)
                    if (id.isNotEmpty()) entry.put("id", id)
                    if (hint.isNotEmpty()) entry.put("hint", hint)
                    if (password) entry.put("password", true)
                    nodes.put(entry)
                }
            }
            for (index in node.childCount - 1 downTo 0) {
                node.getChild(index)?.let { stack.addLast(it to depth + 1) }
            }
        }
        return JSONObject()
            .put("package", lastPackage ?: root.packageName?.toString() ?: JSONObject.NULL)
            .put("nodes", nodes)
            .put("rootAvailable", true)
            .put("windows", windows.size)
            .put("rootChildren", root.childCount)
    }

    // MARK: - Gestures

    fun tap(x: Float, y: Float): Boolean {
        val path = Path().apply { moveTo(x, y) }
        return gesture(listOf(GestureDescription.StrokeDescription(path, 0, 60)))
    }

    fun longPress(x: Float, y: Float, duration: Long): Boolean {
        val path = Path().apply { moveTo(x, y) }
        return gesture(listOf(GestureDescription.StrokeDescription(path, 0, duration.coerceIn(300, 10_000))))
    }

    fun swipe(x1: Float, y1: Float, x2: Float, y2: Float, duration: Long): Boolean {
        val path = Path().apply {
            moveTo(x1, y1)
            lineTo(x2, y2)
        }
        return gesture(listOf(GestureDescription.StrokeDescription(path, 0, duration.coerceIn(50, 10_000))))
    }

    fun pinch(centerX: Float, centerY: Float, scale: Float, duration: Long): Boolean {
        val span = 200f
        val target = (span * scale.coerceIn(0.2f, 5f)).coerceIn(40f, 900f)
        val left = Path().apply {
            moveTo(centerX - span / 2, centerY)
            lineTo(centerX - target / 2, centerY)
        }
        val right = Path().apply {
            moveTo(centerX + span / 2, centerY)
            lineTo(centerX + target / 2, centerY)
        }
        val ms = duration.coerceIn(100, 3_000)
        return gesture(
            listOf(
                GestureDescription.StrokeDescription(left, 0, ms),
                GestureDescription.StrokeDescription(right, 0, ms)
            )
        )
    }

    private fun gesture(strokes: List<GestureDescription.StrokeDescription>): Boolean {
        val builder = GestureDescription.Builder()
        strokes.forEach { builder.addStroke(it) }
        val latch = CountDownLatch(1)
        val completed = AtomicBoolean(false)
        val accepted = dispatchGesture(
            builder.build(),
            object : GestureResultCallback() {
                override fun onCompleted(gestureDescription: GestureDescription?) {
                    completed.set(true)
                    latch.countDown()
                }

                override fun onCancelled(gestureDescription: GestureDescription?) {
                    latch.countDown()
                }
            },
            Handler(Looper.getMainLooper())
        )
        latch.await(12, TimeUnit.SECONDS)
        return accepted && completed.get()
    }

    // MARK: - Nodes

    fun click(text: String?, id: String?, desc: String?): Boolean {
        val node = find(text, id, desc) ?: return false
        var target: AccessibilityNodeInfo? = node
        while (target != null && !target.isClickable) target = target.parent
        return (target ?: node).performAction(AccessibilityNodeInfo.ACTION_CLICK)
    }

    fun focus(text: String?, id: String?, desc: String?): Boolean {
        val node = find(text, id, desc) ?: return false
        return node.performAction(AccessibilityNodeInfo.ACTION_FOCUS) ||
            node.performAction(AccessibilityNodeInfo.ACTION_CLICK)
    }

    fun setText(text: String, targetText: String? = null, targetId: String? = null): Boolean {
        val root = rootInActiveWindow ?: return false
        val node = if (targetText != null || targetId != null) {
            find(targetText, targetId, null)
        } else {
            root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                ?: firstEditable(root)
        }
        if (node == null || !node.isEditable) return false
        node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        val arguments = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        }
        return node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, arguments)
    }

    fun paste(): Boolean {
        val root = rootInActiveWindow ?: return false
        val node = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: firstEditable(root) ?: return false
        node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        return node.performAction(AccessibilityNodeInfo.ACTION_PASTE)
    }

    fun scroll(direction: String, forward: Boolean): Boolean {
        val root = rootInActiveWindow ?: return false
        val scrollable = findScrollable(root)
        val action = when (direction.lowercase()) {
            "down", "right" -> AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
            "up", "left" -> AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
            else -> if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
                    else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
        }
        return scrollable?.performAction(action) ?: false
    }

    fun globalAction(name: String): Boolean {
        val action = when (name.lowercase()) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recents", "recent" -> GLOBAL_ACTION_RECENTS
            "notifications", "notification_shade" -> GLOBAL_ACTION_NOTIFICATIONS
            "quick_settings", "quicksettings" -> GLOBAL_ACTION_QUICK_SETTINGS
            "power_dialog", "power" -> GLOBAL_ACTION_POWER_DIALOG
            "lock", "lock_screen" -> if (Build.VERSION.SDK_INT >= 28) GLOBAL_ACTION_LOCK_SCREEN else -1
            "screenshot" -> if (Build.VERSION.SDK_INT >= 30) GLOBAL_ACTION_TAKE_SCREENSHOT else -1
            else -> -1
        }
        return action >= 0 && performGlobalAction(action)
    }

    // MARK: - Screenshot

    data class Capture(val bitmap: Bitmap?, val errorCode: Int?)

    fun screenshot(): Capture {
        if (Build.VERSION.SDK_INT < 30) return Capture(null, null)
        val latch = CountDownLatch(1)
        val result = AtomicReference<Bitmap?>()
        val failure = AtomicReference<Int?>()
        takeScreenshot(
            Display.DEFAULT_DISPLAY,
            Executor { it.run() },
            object : AccessibilityService.TakeScreenshotCallback {
                override fun onSuccess(screenshot: AccessibilityService.ScreenshotResult) {
                    try {
                        val buffer = screenshot.hardwareBuffer
                        val bitmap = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
                        result.set(bitmap?.copy(Bitmap.Config.ARGB_8888, false))
                        buffer.close()
                    } catch (_: Exception) {
                        result.set(null)
                    } finally {
                        latch.countDown()
                    }
                }

                override fun onFailure(errorCode: Int) {
                    result.set(null)
                    failure.set(errorCode)
                    latch.countDown()
                }
            }
        )
        latch.await(10, TimeUnit.SECONDS)
        return Capture(result.get(), failure.get())
    }

    // MARK: - Helpers

    private fun find(text: String?, id: String?, desc: String?): AccessibilityNodeInfo? {
        val root = rootInActiveWindow ?: return null
        return findInTree(root, 0) { node ->
            matches(
                node.text?.toString(),
                node.contentDescription?.toString(),
                node.viewIdResourceName,
                text, id, desc
            )
        }
    }

    private fun findInTree(
        root: AccessibilityNodeInfo,
        depth: Int,
        predicate: (AccessibilityNodeInfo) -> Boolean
    ): AccessibilityNodeInfo? {
        if (depth > 60) return null
        if (predicate(root)) return root
        for (index in 0 until root.childCount) {
            val child = root.getChild(index) ?: continue
            val hit = findInTree(child, depth + 1, predicate)
            if (hit != null) return hit
        }
        return null
    }

    private fun firstEditable(root: AccessibilityNodeInfo): AccessibilityNodeInfo? =
        findInTree(root, 0) { it.isEditable }

    private fun findScrollable(root: AccessibilityNodeInfo): AccessibilityNodeInfo? =
        findInTree(root, 0) { it.isScrollable }

    private fun matches(
        text: String?, desc: String?, id: String?,
        wantText: String?, wantId: String?, wantDesc: String?
    ): Boolean {
        if (wantText.isNullOrEmpty() && wantId.isNullOrEmpty() && wantDesc.isNullOrEmpty()) return false
        if (!wantText.isNullOrEmpty() && text?.contains(wantText, ignoreCase = true) != true) return false
        if (!wantId.isNullOrEmpty() && id?.contains(wantId, ignoreCase = true) != true) return false
        if (!wantDesc.isNullOrEmpty() && desc?.contains(wantDesc, ignoreCase = true) != true) return false
        return true
    }

    companion object {
        // AccessibilityService takeScreenshot error codes.
        const val ERROR_RATE_LIMIT = 1
        const val ERROR_SECURE_WINDOW = 4

        @Volatile
        var instance: PhoneAccessibilityService? = null
            private set

        fun isRunning(): Boolean = instance != null
    }
}
