package com.srihari.tandem.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.PixelFormat
import android.graphics.Point
import android.graphics.drawable.Icon
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.view.Display

object Screen {
    /** The whole screen as it is held now, including the parts behind system bars. */
    fun size(context: Context): Point {
        val display = context.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY)
        @Suppress("DEPRECATION") // The replacement answers for a window, and a service has none.
        return Point().also(display::getRealSize)
    }
}

/**
 * Holds Android's permission to show the screen, for as long as it is being
 * shared. Android shows this notification throughout, and so does the status
 * bar; either one stops it. Nothing is drawn while nobody is looking.
 */
class ShareService : Service() {
    private val thread = HandlerThread("tandem-capture").apply { start() }
    private val worker = Handler(thread.looper)
    private var projection: MediaProjection? = null
    private var display: VirtualDisplay? = null
    private var reader: ImageReader? = null
    private var edge = 0
    private var gap = 0L
    private var due = 0L
    private var waiting = false

    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, id: Int): Int {
        val consent = intent?.let { if (Build.VERSION.SDK_INT >= 33) it.getParcelableExtra(CONSENT, Intent::class.java) else @Suppress("DEPRECATION") it.getParcelableExtra(CONSENT) }
        if (intent?.action == STOP || consent == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        startForeground(NOTICE, notice(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        if (projection != null) return START_NOT_STICKY
        projection = getSystemService(MediaProjectionManager::class.java).getMediaProjection(RESULT_OK, consent)?.apply {
            // Android itself can end this, for example from the status bar.
            registerCallback(object : MediaProjection.Callback() { override fun onStop() = stopSelf() }, worker)
        }
        if (projection == null) stopSelf() else {
            current = this
            Native.changed()
        }
        return START_NOT_STICKY
    }

    /** `edge` is the longest side worth drawing; 0 rests. */
    fun draw(edge: Int, fps: Int) { worker.post { this.edge = edge; gap = if (fps > 0) 1000L / fps else 0; apply() } }

    private fun apply() {
        val projection = projection ?: return
        if (edge == 0) {
            display?.surface = null
            reader?.close()
            reader = null
            return
        }
        val full = Screen.size(this)
        val scale = minOf(1f, edge.toFloat() / maxOf(full.x, full.y))
        val (w, h) = listOf(full.x, full.y).map { maxOf(2, (it * scale).toInt() and 1.inv()) }
        if (reader?.width == w && reader?.height == h) return
        val old = reader
        val next = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 3).apply { setOnImageAvailableListener({ paced() }, worker) }
        reader = next
        val density = resources.displayMetrics.densityDpi
        // Android allows one drawing per consent, so it is reshaped, never replaced.
        display?.apply { surface = null; resize(w, h, density); surface = next.surface }
            ?: run { display = projection.createVirtualDisplay("Tandem", w, h, density, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, next.surface, null, worker) }
        old?.close()
    }

    /** No faster than asked, yet the last picture of a movement always goes out. */
    private fun paced() {
        val wait = due - SystemClock.uptimeMillis()
        if (wait <= 1) return take()
        if (!waiting) { waiting = true; worker.postDelayed({ waiting = false; take() }, wait) }
    }

    private fun take() {
        val image = reader?.acquireLatestImage() ?: return
        due = SystemClock.uptimeMillis() + gap
        image.use { Native.frame(it.planes[0].buffer, it.planes[0].rowStride, it.width, it.height) }
    }

    override fun onConfigurationChanged(new: Configuration) { worker.post(::apply); Native.changed() }

    /** Someone started or stopped looking. */
    fun announce() { worker.postDelayed({ if (current === this) getSystemService(NotificationManager::class.java).notify(NOTICE, notice()) }, 300) }

    private fun notice(): Notification {
        getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel(CHANNEL, getString(R.string.sharing_channel), NotificationManager.IMPORTANCE_LOW))
        val names = if (current == null) "" else Native.viewers()
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 1, Intent(this, ShareService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.notice)
            .setContentTitle(if (names.isEmpty()) getString(R.string.sharing_ready) else getString(R.string.sharing_seen, names))
            .setContentText(getString(if (names.isEmpty()) R.string.sharing_nobody else R.string.sharing_stop_hint))
            .setContentIntent(open).setOngoing(true)
            .addAction(Notification.Action.Builder(Icon.createWithResource(this, R.drawable.notice), getString(R.string.sharing_stop), stop).build())
            .apply { if (Build.VERSION.SDK_INT >= 31) setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE) }
            .build()
    }

    override fun onDestroy() {
        if (current === this) {
            current = null
            Native.disconnect()
            Native.changed()
        }
        worker.post {
            display?.release()
            reader?.close()
            projection?.stop()
            projection = null
            thread.quitSafely()
        }
    }

    companion object {
        /** Set only while Android lets Tandem show the screen. */
        @Volatile var current: ShareService? = null
            private set
        const val CONSENT = "consent"
        private const val STOP = "stop"
        private const val CHANNEL = "sharing"
        private const val NOTICE = 1
        private const val RESULT_OK = android.app.Activity.RESULT_OK
    }
}
