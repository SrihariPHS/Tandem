package com.srihari.tandem

import android.app.*
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.*
import android.util.Base64
import android.view.Surface
import android.view.WindowManager
import android.widget.Toast
import org.json.JSONObject

/** A fresh system grant and a single authenticated relay connection per broadcast. */
class ScreenShare : Service() {
    companion object {
        @Volatile var active = false
            private set
    }

    private var projection: MediaProjection? = null
    private var display: VirtualDisplay? = null
    private var surface: Surface? = null
    private val main = Handler(Looper.getMainLooper())
    private val encoder = HandlerThread("Tandem video")
    private var codec: MediaCodec? = null
    private var destination: ((JSONObject) -> Unit)? = null
    private var config = byteArrayOf()
    private val check = object : Runnable {
        override fun run() {
            if (destination !== RelayClient.screenSink) stopSelf()
            else main.postDelayed(this, 500)
        }
    }

    override fun onBind(intent: Intent?) = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "STOP") { stopSelf(); return START_NOT_STICKY }
        if (active) return START_NOT_STICKY
        val stop = PendingIntent.getService(this, 2, Intent(this, ScreenShare::class.java).setAction("STOP"),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(this, CompanionService.CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_view).setOngoing(true)
            .setContentTitle("Tandem is sharing your screen")
            .setContentText("Sending video to your paired Mac")
            .addAction(Notification.Action.Builder(null, "Stop sharing", stop).build()).build()
        try {
            if (Build.VERSION.SDK_INT >= 29) startForeground(2, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            else startForeground(2, notification)
            val sink = requireNotNull(RelayClient.screenSink)
            require(intent?.getStringExtra("session") == RelayClient.screenSession)
            destination = sink
            @Suppress("DEPRECATION")
            val grant = requireNotNull(intent?.getParcelableExtra<Intent>("grant"))
            val manager = getSystemService(MediaProjectionManager::class.java)
            val capture = requireNotNull(manager.getMediaProjection(Activity.RESULT_OK, grant))
            projection = capture
            capture.registerCallback(object : MediaProjection.Callback() {
                override fun onStop() { stopSelf() }
            }, main)
            val metrics = resources.displayMetrics
            val bounds = if (Build.VERSION.SDK_INT >= 30)
                getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds
                else android.graphics.Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
            val scale = minOf(1.0, 1080.0 / maxOf(bounds.width(),bounds.height()))
            val w = maxOf(16, (bounds.width() * scale / 8).toInt() * 8)
            val h = maxOf(16, (bounds.height() * scale / 8).toInt() * 8)
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, 2500000)
                setInteger(MediaFormat.KEY_FRAME_RATE, 24)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
                if (Build.VERSION.SDK_INT >= 29) setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, 24f)
            }
            encoder.start()
            val c = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            codec = c
            c.setCallback(object : MediaCodec.Callback() {
                override fun onError(c: MediaCodec, e: MediaCodec.CodecException) { stopSelf() }
                override fun onInputBufferAvailable(c: MediaCodec, i: Int) {}
                override fun onOutputFormatChanged(c: MediaCodec, f: MediaFormat) {}
                override fun onOutputBufferAvailable(c: MediaCodec, i: Int, info: MediaCodec.BufferInfo) {
                    try {
                        if (!active || sink !== RelayClient.screenSink || info.size <= 0) return
                        val bytes = ByteArray(info.size)
                        c.getOutputBuffer(i)?.get(bytes) ?: return
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) { config = bytes; return }
                        val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                        val payload = if (key) config + bytes else bytes
                        sink(JSONObject().put("type","screenFrame").put("key",key).put("pts",info.presentationTimeUs)
                            .put("video", Base64.encodeToString(payload,Base64.NO_WRAP)))
                    } catch (_: Exception) { stopSelf() }
                    finally { runCatching { c.releaseOutputBuffer(i,false) } }
                }
            }, Handler(encoder.looper))
            c.configure(format,null,null,MediaCodec.CONFIGURE_FLAG_ENCODE)
            surface = c.createInputSurface()
            active = true
            c.start()
            display = requireNotNull(capture.createVirtualDisplay("Tandem", w, h, metrics.densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, surface, null, main))
            main.post(check)
        } catch (_: Exception) {
            Toast.makeText(this,"Could not share. Check the paired Mac and try again.",Toast.LENGTH_LONG).show()
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        active = false
        main.removeCallbacks(check)
        runCatching { display?.release() }
        runCatching { projection?.stop() }
        runCatching { surface?.release() }
        if (encoder.isAlive) Handler(encoder.looper).post {
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            runCatching { destination?.invoke(JSONObject().put("type","screenEnded")) }
            encoder.quitSafely()
        }
        super.onDestroy()
    }
}
