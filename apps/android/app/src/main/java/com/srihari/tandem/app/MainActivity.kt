package com.srihari.tandem.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.Network
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebViewAssetLoader
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import org.json.JSONObject

/**
 * Shows Tandem's interface from files inside the app. The page talks straight to
 * your computers; this shell only adds what a web page cannot do.
 */
class MainActivity : Activity() {
    private lateinit var web: WebView
    private var chosen: ValueCallback<Array<Uri>>? = null

    /** A network change is noticed at once instead of after a timeout. */
    private val network = object : ConnectivityManager.NetworkCallback() {
        private var first = true
        override fun onAvailable(network: Network) {
            if (!first) runOnUiThread { web.evaluateJavascript("dispatchEvent(new Event('online'))", null) }
            first = false
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        @Suppress("DEPRECATION") // Its replacement needs a library this app does without.
        if (Build.VERSION.SDK_INT >= 30) window.setDecorFitsSystemWindows(false) else @Suppress("DEPRECATION") {
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_LAYOUT_STABLE or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
        }
        show(state)
        getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(network)
        if (Build.VERSION.SDK_INT >= 33) onBackInvokedDispatcher.registerOnBackInvokedCallback(0) { back() }
    }

    @SuppressLint("SetJavaScriptEnabled") // Only our own bundled page is ever loaded.
    private fun show(state: Bundle?) {
        web = WebView(this)
        web.setBackgroundColor(getColor(R.color.ground))
        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            mediaPlaybackRequiresUserGesture = false
            allowFileAccess = false
            allowContentAccess = false
            // The page is https; computers on Tailscale have no certificates.
            mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
        }
        val assets = WebViewAssetLoader.AssetsPathHandler(this)
        val files = WebViewAssetLoader.Builder().setDomain(HOST).addPathHandler("/") { assets.handle("web/" + it.ifEmpty { "index.html" }) }.build()
        web.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? =
                files.shouldInterceptRequest(request.url)?.apply { responseHeaders = mapOf("Content-Security-Policy" to POLICY) }

            /** The app never becomes a browser: anything else opens outside. */
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                if (request.url.host == HOST) return false
                if (request.url.scheme == "https" && request.hasGesture()) runCatching { startActivity(Intent(Intent.ACTION_VIEW, request.url)) }
                return true
            }

            /** Android may reclaim the page's memory; bring it straight back. */
            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                web.destroy()
                show(null)
                return true
            }
        }
        web.webChromeClient = object : WebChromeClient() {
            override fun onShowFileChooser(view: WebView, callback: ValueCallback<Array<Uri>>, params: FileChooserParams): Boolean {
                chosen?.onReceiveValue(null)
                chosen = callback
                @Suppress("DEPRECATION") // The replacement needs a much larger library.
                runCatching { startActivityForResult(params.createIntent(), FILES) }.onFailure { chosen?.onReceiveValue(null); chosen = null }
                return true
            }
        }
        if (WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            WebViewCompat.addWebMessageListener(web, "TandemShell", setOf("https://$HOST")) { _, message, _, main, reply ->
                if (main) message.data?.let { handle(JSONObject(it), reply) }
            }
        }
        web.setOnApplyWindowInsetsListener { _, insets -> covered = insets; tellInsets(); @Suppress("DEPRECATION") if (Build.VERSION.SDK_INT >= 30) WindowInsets.CONSUMED else insets.consumeSystemWindowInsets() }
        setContentView(web)
        if (state == null || web.restoreState(state) == null) web.loadUrl("https://$HOST/index.html")
    }

    private var covered: WindowInsets? = null

    /** The page draws behind the system bars and keyboard, so it has to know how much they cover. */
    @Suppress("DEPRECATION") // Until Android 11 there was no other way to ask.
    private fun tellInsets() {
        val insets = covered ?: return
        val (top, bottom, keyboard) = if (Build.VERSION.SDK_INT >= 30) {
            val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
            Triple(bars.top, bars.bottom, insets.getInsets(WindowInsets.Type.ime()).bottom)
        } else {
            val open = insets.systemWindowInsetBottom > insets.stableInsetBottom
            Triple(insets.systemWindowInsetTop, insets.stableInsetBottom, if (open) insets.systemWindowInsetBottom else 0)
        }
        val css = { px: Int -> px / resources.displayMetrics.density }
        web.evaluateJavascript("dispatchEvent(new CustomEvent('tandem-insets',{detail:{top:${css(top)},bottom:${css(bottom)},keyboard:${css(keyboard)}}}))", null)
    }

    private fun handle(ask: JSONObject, reply: JavaScriptReplyProxy) {
        when (ask.optString("do")) {
            "scan" -> {
                val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).enableAutoZoom().build()
                GmsBarcodeScanning.getClient(this, options).startScan()
                    .addOnSuccessListener { answer(reply, it.rawValue.orEmpty()) }
                    .addOnCanceledListener { answer(reply, "") }
                    .addOnFailureListener { answer(reply, "") }
            }
            "awake" -> if (ask.optBoolean("on")) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            "bars" -> { bars(ask.optBoolean("dark")); tellInsets() }
            "tap" -> web.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            "share" -> answer(reply, runCatching { Native.start(filesDir.resolve("host").path, deviceName(), Phone(applicationContext)) }.getOrDefault(""))
            "updates" -> Updates.settings(this)
            "appInfo" -> startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
            "copy" -> getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Tandem", ask.optString("text")))
        }
    }

    /** Light clock and battery icons over the dark viewer, dark ones over a light page. */
    private fun bars(darkPage: Boolean) {
        val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        val darkIcons = !darkPage && !night
        if (Build.VERSION.SDK_INT >= 30) {
            val both = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
            window.insetsController?.setSystemBarsAppearance(if (darkIcons) both else 0, both)
        } else {
            @Suppress("DEPRECATION")
            val both = View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR or View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = window.decorView.systemUiVisibility.let { if (darkIcons) it or both else it and both.inv() }
        }
    }

    @SuppressLint("RequiresFeature") // Only called for a message that arrived this way.
    private fun answer(reply: JavaScriptReplyProxy, text: String) = reply.postMessage(text)

    private fun deviceName() = Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL

    /** The setup page asked to show the screen. Android puts the question itself, every time. */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.action != SHARE || ShareService.current != null) return
        if (Build.VERSION.SDK_INT >= 33) requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), SHARING)
        else askToShare()
    }

    override fun onRequestPermissionsResult(request: Int, permissions: Array<out String>, results: IntArray) {
        // Either answer is fine: without it Android still marks the status bar.
        if (request == SHARING) askToShare()
    }

    private fun askToShare() {
        val manager = getSystemService(MediaProjectionManager::class.java)
        // The whole phone: offering a single app would only confuse the question.
        val question = if (Build.VERSION.SDK_INT >= 34) manager.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay()) else manager.createScreenCaptureIntent()
        @Suppress("DEPRECATION") // The replacement needs a much larger library.
        startActivityForResult(question, SHARING)
    }

    @Deprecated("The replacement needs a much larger library.")
    override fun onActivityResult(request: Int, result: Int, data: Intent?) {
        if (request == SHARING && result == RESULT_OK && data != null) {
            startForegroundService(Intent(this, ShareService::class.java).putExtra(ShareService.CONSENT, data))
        }
        if (request != FILES) return
        chosen?.onReceiveValue(WebChromeClient.FileChooserParams.parseResult(result, data))
        chosen = null
    }

    private fun back() {
        if (web.canGoBack()) web.goBack() else moveTaskToBack(true)
    }

    @Deprecated("Used before Android 13.")
    @SuppressLint("GestureBackNavigation")
    override fun onBackPressed() = back()

    override fun onSaveInstanceState(out: Bundle) {
        super.onSaveInstanceState(out)
        web.saveState(out)
    }

    /** Sharing runs in its own service, so out of sight the page can stop and save the battery. */
    override fun onResume() {
        super.onResume()
        Updates.schedule(this)
    }

    override fun onStop() {
        super.onStop()
        Updates.visible = false
        web.onPause()
        web.pauseTimers()
    }

    override fun onStart() {
        super.onStart()
        Updates.visible = true
        web.resumeTimers()
        web.onResume()
    }

    override fun onDestroy() {
        getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(network)
        web.destroy()
        super.onDestroy()
    }

    companion object {
        const val SHARE = "com.srihari.tandem.app.SHARE"
        /** ".invalid" can never be a real website. */
        private const val HOST = "app.tandem.invalid"
        private const val FILES = 1
        private const val SHARING = 2
        private const val POLICY = "default-src 'self'; connect-src http://*:48800 ws://*:48800; img-src 'self' data: blob:; media-src blob:; style-src 'self' 'unsafe-inline'; base-uri 'none'"
    }
}
