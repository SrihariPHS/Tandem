package com.srihari.tandem.app
import android.app.Activity
import android.content.Context
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.os.*
import android.util.Log
import android.view.*
object Native { fun changed() = Unit }
@Suppress("DEPRECATION")
object Screen { fun size(c: Context) = Point().also { c.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(it) } }
/** Counts the taps, scrolls and cancelled touches that really arrive while the service is asked for each scenario many times. */
class Main : Activity() {
    private var downs = 0; private var ups = 0; private var cancels = 0; private var moved = 0; private var from = Pair(0f, 0f); private var far = false
    private val h = Handler(Looper.getMainLooper())
    override fun onCreate(b: Bundle?) { super.onCreate(b)
        setContentView(object : View(this) { override fun onTouchEvent(e: MotionEvent): Boolean { when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { downs++; from = e.rawX to e.rawY; far = false }
            MotionEvent.ACTION_MOVE -> if (Math.hypot((e.rawX - from.first).toDouble(), (e.rawY - from.second).toDouble()) > 24) far = true
            MotionEvent.ACTION_UP -> if (far) moved++ else ups++
            MotionEvent.ACTION_CANCEL -> cancels++ }; return true } })
        h.postDelayed({ go() }, 3000) }
    private fun go() { val t = TouchService.current ?: return run { Log.i("TAPPROBE", "service not on yet"); h.postDelayed({ go() }, 1000) }
        fun tap(x: Float = .5f, y: Float = .5f) { t.touch(0, x, y); t.touch(2, x, y) }
        val all = listOf<Pair<String, () -> Unit>>(
            "one tap: want 1 tap" to { tap() },
            "two taps at once: want 2 taps" to { tap(); tap() },
            "three taps at once: want 3 taps" to { tap(); tap(); tap() },
            "two taps 60 ms apart: want 2 taps" to { tap(); h.postDelayed({ tap() }, 60) },
            "tap during a scroll: want 1 scroll, 1 tap" to { t.scroll(.5f, .5f, 0f, 120f); h.postDelayed({ tap(.3f, .7f) }, 30) },
            "two taps during a scroll: want 1 scroll, 2 taps" to { t.scroll(.5f, .5f, 0f, 120f); h.postDelayed({ tap(.3f, .7f); tap(.3f, .7f) }, 30) },
            "tap then scroll elsewhere: want 1 tap, 1 scroll" to { tap(.3f, .7f); h.postDelayed({ t.scroll(.6f, .4f, 0f, 120f) }, 150) },
            "drag: want 1 scroll" to { t.touch(0, .3f, .3f); for (i in 1..10) h.postDelayed({ t.touch(1, .3f, .3f + i * .03f) }, i * 12L); h.postDelayed({ t.touch(2, .3f, .6f) }, 150) })
        fun run(i: Int, n: Int) { if (i == all.size) return run { Log.i("TAPPROBE", "DONE") }
            if (n == 0) { downs = 0; ups = 0; cancels = 0; moved = 0 }
            if (n == 20) { Log.i("TAPPROBE", "20x ${all[i].first} | taps $ups scrolls $moved cancelled $cancels"); return run(i + 1, 0) }
            all[i].second(); h.postDelayed({ run(i, n + 1) }, 700) }
        run(0, 0) }
}
