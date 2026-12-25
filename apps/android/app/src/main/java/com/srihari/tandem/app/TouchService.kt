package com.srihari.tandem.app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.accessibilityservice.GestureDescription.StrokeDescription
import android.graphics.Path
import android.graphics.PointF
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.KeyEvent
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE
import android.view.inputmethod.EditorInfo

/**
 * Touches the screen for a device its owner has allowed. The owner switches
 * this on in Android's own settings, and can switch it off there. It is never
 * told what is on screen; it only looks for the text box being typed in.
 */
class TouchService : AccessibilityService() {
    private val main = Handler(Looper.getMainLooper())

    override fun onServiceConnected() { current = this; Native.changed() }
    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit
    override fun onInterrupt() = Unit
    override fun onDestroy() { if (current === this) { current = null; Native.changed() } }

    /* One finger. Android takes a touch in pieces: each must finish before the
       next continues it, so movement meanwhile is merged into the newest place. */
    private var stroke: StrokeDescription? = null
    private var at = PointF()
    private var want = PointF()
    private var busy = false
    private var lifted = false
    /** A finger went down while something else was still being drawn: it starts as soon as that ends. */
    private var waiting = false
    private var rolled = PointF()

    private fun place(x: Float, y: Float) = Screen.size(this).let { PointF(x * (it.x - 1), y * (it.y - 1)) }

    fun touch(phase: Int, x: Float, y: Float) { main.post {
        want = place(x, y)
        when (phase) {
            0 -> { stroke = null; lifted = false; at = want; if (busy) waiting = true else begin() }
            2 -> { lifted = true; if (!busy) proceed() }
            else -> if (!busy) proceed()
        }
    } }

    private fun begin() { waiting = false; send(StrokeDescription(Path().apply { moveTo(at.x, at.y) }, 0, 10, true)) }

    private fun proceed() {
        val going = stroke ?: return
        if (want == at && !lifted) return
        val path = Path().apply { moveTo(at.x, at.y); if (want != at) lineTo(want.x, want.y) }
        at = want
        send(going.continueStroke(path, 0, 16, !lifted))
    }

    private fun send(next: StrokeDescription) {
        busy = true
        stroke = next.takeIf { it.willContinue() }
        val done = object : GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) { busy = false; if (waiting) begin() else if (stroke != null) proceed() else roll() }
            // The owner touched the screen, which always wins.
            override fun onCancelled(g: GestureDescription?) { busy = false; stroke = null; waiting = false }
        }
        if (!dispatchGesture(GestureDescription.Builder().addStroke(next).build(), done, main)) { busy = false; stroke = null }
    }

    /** A wheel becomes a short swipe. Turns that arrive during one are added together. */
    fun scroll(x: Float, y: Float, dx: Float, dy: Float) { main.post {
        if (stroke != null) return@post
        want = place(x, y)
        rolled.offset(dx, dy)
        if (!busy) roll()
    } }

    private fun roll() {
        if (rolled.length() < 1f) return
        val (screen, scale) = Screen.size(this) to resources.displayMetrics.density
        val to = PointF((want.x - rolled.x * scale).coerceIn(1f, screen.x - 2f), (want.y - rolled.y * scale).coerceIn(1f, screen.y - 2f))
        rolled = PointF()
        send(StrokeDescription(Path().apply { moveTo(want.x, want.y); lineTo(to.x, to.y) }, 0, 90, false))
    }

    /* Keys and text */

    fun key(code: String) { main.post {
        when (code) {
            "GoBack", "Escape" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "GoHome" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "AppSwitch" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            else -> KEYS[code]?.let(::press)
        }
    } }

    private fun press(key: Int) {
        val typing = if (Build.VERSION.SDK_INT >= 33) inputMethod?.currentInputConnection else null
        if (Build.VERSION.SDK_INT >= 33 && typing != null) {
            val action = (inputMethod?.currentInputEditorInfo?.imeOptions ?: 0) and (EditorInfo.IME_MASK_ACTION or EditorInfo.IME_FLAG_NO_ENTER_ACTION)
            // Enter does what the phone keyboard's own button would: search, send, go.
            if (key == KeyEvent.KEYCODE_ENTER && action in EditorInfo.IME_ACTION_GO..EditorInfo.IME_ACTION_DONE) return typing.performEditorAction(action)
            typing.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, key))
            typing.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, key))
            return
        }
        val field = field() ?: return
        when (key) {
            KeyEvent.KEYCODE_DEL -> edit(field) { text, from, to -> if (from == to) { val start = if (from > 0) text.offsetByCodePoints(from, -1) else 0; text.removeRange(start, to) to start } else text.removeRange(from, to) to from }
            KeyEvent.KEYCODE_ENTER -> if (Build.VERSION.SDK_INT >= 30) field.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        }
    }

    fun text(text: String) { main.post {
        val typing = if (Build.VERSION.SDK_INT >= 33) inputMethod?.currentInputConnection else null
        if (Build.VERSION.SDK_INT >= 33 && typing != null) typing.commitText(text, 1, null)
        else field()?.let { f -> edit(f) { old, from, to -> old.replaceRange(from, to, text) to from + text.length } }
    } }

    private fun field() = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.takeIf { it.isEditable }

    /** Before Android 13 a service can only replace the whole text, then put the cursor back. */
    private fun edit(field: AccessibilityNodeInfo, change: (String, Int, Int) -> Pair<String, Int>) {
        val old = if (field.isShowingHintText) "" else field.text?.toString().orEmpty()
        val from = field.textSelectionStart.let { if (it in 0..old.length) it else old.length }
        val to = field.textSelectionEnd.let { if (it in from..old.length) it else from }
        val (new, cursor) = change(old, from, to)
        field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply { putCharSequence(ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, new) })
        field.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, cursor)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, cursor)
        })
    }

    companion object {
        /** Set only while the owner has this switched on. */
        @Volatile var current: TouchService? = null
            private set
        private val KEYS = mapOf(
            "Backspace" to KeyEvent.KEYCODE_DEL, "Delete" to KeyEvent.KEYCODE_FORWARD_DEL, "Enter" to KeyEvent.KEYCODE_ENTER, "NumpadEnter" to KeyEvent.KEYCODE_ENTER,
            "Tab" to KeyEvent.KEYCODE_TAB, "ArrowLeft" to KeyEvent.KEYCODE_DPAD_LEFT, "ArrowRight" to KeyEvent.KEYCODE_DPAD_RIGHT, "ArrowUp" to KeyEvent.KEYCODE_DPAD_UP,
            "ArrowDown" to KeyEvent.KEYCODE_DPAD_DOWN, "Home" to KeyEvent.KEYCODE_MOVE_HOME, "End" to KeyEvent.KEYCODE_MOVE_END,
        )
    }
}
