package com.srihari.tandem.app

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.PowerManager
import android.provider.Settings
import androidx.annotation.Keep
import java.nio.ByteBuffer

/** The same host every computer runs, built for Android. See apps/android/native. */
object Native {
    init { System.loadLibrary("tandem") }

    /** Starts it once, and returns the key that lets this phone's own page change settings. */
    external fun start(folder: String, name: String, phone: Phone): String
    /** Say so whenever a permission or the shape of the screen changes. */
    external fun changed()
    external fun disconnect()
    external fun viewers(): String
    /** Copies the picture before it returns. */
    external fun frame(rgba: ByteBuffer, stride: Int, width: Int, height: Int)
}

/** What the host asks of this phone. Called from its own threads. */
@Keep
class Phone(private val app: Context) {
    fun capture(edge: Int, fps: Int) { ShareService.current?.draw(edge, fps) }
    fun screenAllowed() = ShareService.current != null
    fun askScreen() = open(Intent(app, MainActivity::class.java).setAction(MainActivity.SHARE))
    fun touchAllowed() = TouchService.current != null
    fun askTouch() = open(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
    // The same encoders WebRTC is willing to use.
    fun encodesH264() = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.any { it.isEncoder && it.isHardwareAccelerated && MediaFormat.MIMETYPE_VIDEO_AVC in it.supportedTypes }
    fun size(): Long = Screen.size(app).let { (it.x.toLong() shl 32) or it.y.toLong() }
    fun touch(phase: Int, x: Float, y: Float) { TouchService.current?.touch(phase, x, y) }
    fun scroll(x: Float, y: Float, dx: Float, dy: Float) { TouchService.current?.scroll(x, y, dx, dy) }
    fun key(code: String) { TouchService.current?.key(code) }
    fun text(text: String) { TouchService.current?.text(text) }
    fun copy(text: String) = app.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Tandem", text))

    private val lock by lazy {
        // Nothing else keeps a screen on, or turns it on, from outside a window.
        @Suppress("DEPRECATION")
        app.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP, "tandem:viewing")
    }

    @SuppressLint("Wakelock", "WakelockTimeout") // Held exactly as long as someone is looking.
    fun awake(on: Boolean) {
        if (on) lock.acquire() else if (lock.isHeld) lock.release()
        ShareService.current?.announce()
    }

    private fun open(intent: Intent) = app.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}
