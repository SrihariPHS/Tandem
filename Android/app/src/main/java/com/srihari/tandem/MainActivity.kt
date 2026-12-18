package com.srihari.tandem

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import com.google.android.material.button.MaterialButton
import com.google.android.material.card.MaterialCardView
import com.google.android.material.switchmaterial.SwitchMaterial
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout

/**
 * Pairing and control panel. Status first: what the relay connection is doing,
 * whether Tailscale is up, and the permissions the agent needs.
 */
class MainActivity : Activity() {
    private lateinit var settings: SettingsStore
    private lateinit var hostField: TextInputEditText
    private lateinit var portField: TextInputEditText
    private lateinit var tokenField: TextInputEditText
    private lateinit var codeField: TextInputEditText
    private lateinit var autoStartSwitch: SwitchMaterial
    private lateinit var allowUnlockSwitch: SwitchMaterial
    private lateinit var statusDot: View
    private lateinit var statusTitle: TextView
    private lateinit var targetLine: TextView
    private lateinit var transportLine: TextView
    private lateinit var tailscaleButton: MaterialButton
    private lateinit var checklistText: TextView
    private lateinit var grantLogText: TextView
    private lateinit var tailscalePill: TextView
    private lateinit var batteryPill: TextView
    private lateinit var accessibilityPill: TextView
    private lateinit var notificationsPill: TextView
    private lateinit var connectButton: MaterialButton
    private var requestedSession: String? = null
    private lateinit var broadcast: MaterialButton
    private lateinit var computers: MaterialButton
    private lateinit var pairButton: MaterialButton
    private val handler = Handler(Looper.getMainLooper())

    private val refresh = object : Runnable {
        override fun run() {
            render()
            handler.postDelayed(this, 1_000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        settings = SettingsStore(this)
        setContentView(buildUI())
        hostField.setText(settings.relayHost)
        portField.setText(settings.relayPort.toString())
        tokenField.setText(settings.token)
        autoStartSwitch.isChecked = settings.autoStart
        allowUnlockSwitch.isChecked = settings.allowUnlock
        autoStartSwitch.setOnCheckedChangeListener { _, enabled -> settings.autoStart = enabled }
        if (settings.isConfigured() && settings.wantsConnection && !CompanionService.running) startRelay()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode,resultCode,data)
        if (requestCode != 42 || resultCode != RESULT_OK || data == null) return
        if (RelayClient.screenSink == null || requestedSession != RelayClient.screenSession) {
            toast("Reconnect the paired Mac before sharing")
            return
        }
        startForegroundService(Intent(this,ScreenShare::class.java)
            .putExtra("grant",data).putExtra("session",requestedSession))
    }

    override fun onResume() {
        super.onResume()
        handler.post(refresh)
    }

    override fun onPause() {
        super.onPause()
        handler.removeCallbacks(refresh)
    }

    // MARK: - UI

    private fun MaterialButton.softButton() {
        backgroundTintList = android.content.res.ColorStateList.valueOf(getColor(R.color.soft))
        setTextColor(getColor(R.color.action))
        strokeWidth = 0
        cornerRadius = dp(22)
        minimumHeight = dp(52)
    }

    private fun buildUI(): View {
        val column = LinearLayout(this).apply {
            clipToPadding = false
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(20), dp(20), dp(28))
        }
        column.addView(TextView(this).apply {
            text = "Tandem"
            textSize = 28f
            letterSpacing = -0.03f
            setTypeface(typeface, android.graphics.Typeface.BOLD)
            setPadding(dp(4), dp(8), 0, dp(16))
        })
        val (macCard, actions) = card()
        actions.apply {
            orientation = LinearLayout.VERTICAL
            gravity = android.view.Gravity.CENTER_HORIZONTAL
            setPadding(dp(18), dp(8), dp(18), dp(14))
        }
        // Separate bounds keep the phone clear of the laptop at every width.
        val devices = LinearLayout(this).apply {
            gravity = Gravity.CENTER_HORIZONTAL or Gravity.BOTTOM
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, 0, dp(28), 0)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            fun device(image: Int, weight: Float, height: Int) {
                addView(android.widget.ImageView(this@MainActivity).apply {
                    setImageResource(image)
                    scaleType = android.widget.ImageView.ScaleType.FIT_END
                }, LinearLayout.LayoutParams(0, dp(height), weight))
            }
            device(R.drawable.tandem_laptop, 3.65f, 166)
            device(R.drawable.tandem_phone, 1f, 112)
        }
        actions.addView(devices, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(170)))
        actions.addView(TextView(this).apply {
            gravity = Gravity.CENTER
            text = "View your Mac"
            textSize = 22f
            letterSpacing = -0.025f
            setTypeface(typeface, android.graphics.Typeface.BOLD)
            setPadding(0, dp(12), 0, dp(8))
        })
        actions.addView(TextView(this).apply {
            gravity = android.view.Gravity.CENTER
            text = "Turn on “Share this Mac” in Tandem on your computer."
            textSize = 15f
            setPadding(0, 0, 0, dp(12))
        })
        actions.addView(MaterialButton(this).apply {
            text = "Connect to Mac"
            minimumHeight = dp(52)
            cornerRadius = dp(23)
            setPadding(dp(28), dp(10), dp(28), dp(10))
            setOnClickListener {
                startActivity(Intent(this@MainActivity, com.srihari.tandem.viewer.ViewerActivity::class.java))
            }
        })

        broadcast = MaterialButton(this).apply {
            softButton()
            setOnClickListener {
                if (ScreenShare.active) {
                    stopService(Intent(this@MainActivity, ScreenShare::class.java))
                } else {
                    requestedSession = RelayClient.screenSession
                    val manager = getSystemService(android.media.projection.MediaProjectionManager::class.java)
                    startActivityForResult(manager.createScreenCaptureIntent(), 42)
                }
            }
        }
        // Opens the Tandem web app on the paired Mac: see and control every computer from the phone.
        computers = MaterialButton(this).apply {
            text = "All devices"
            softButton()
            setOnClickListener {
                val host = RelayClient.latestStatus.host
                startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse("http://${if (':' in host) "[$host]" else host}:48480/")))
            }
        }
        actions.addView(computers)
        column.addView(statusCard())
        val pairing = pairCard()
        pairing.visibility = if (settings.isConfigured()) View.GONE else View.VISIBLE
        column.addView(pairing)
        val advanced = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            addView(connectionCard())
            addView(permissionsCard())
            addView(grantCard())
        }
        column.addView(MaterialButton(this, null, com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
            text = "Connection settings"
            softButton()
            setOnClickListener {
                val opening = advanced.visibility == View.GONE
                advanced.visibility = if (opening) View.VISIBLE else View.GONE
                pairing.visibility = if (opening || !settings.isConfigured()) View.VISIBLE else View.GONE
                text = if (opening) "Close settings" else "Connection settings"
            }
        })
        column.addView(advanced)
        macCard.layoutParams = (macCard.layoutParams as LinearLayout.LayoutParams).apply { topMargin = dp(14) }
        column.addView(macCard)
        return ScrollView(this).apply { fitsSystemWindows = true; addView(column) }
    }

    private fun card(title: String? = null): Pair<MaterialCardView, LinearLayout> {
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(20), dp(20), dp(20))
        }
        val card = MaterialCardView(this).apply {
            radius = dp(32).toFloat()
            cardElevation = dp(5).toFloat()
            setCardBackgroundColor(getColor(R.color.panel))
            strokeWidth = dp(1)
            strokeColor = 0x246F66AD
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = dp(12) }
            addView(content)
        }
        if (title != null) {
            content.addView(TextView(this).apply {
                text = title
                textSize = 21f
            setTypeface(typeface, android.graphics.Typeface.BOLD)
                setTypeface(typeface, android.graphics.Typeface.BOLD)
                setPadding(0, 0, 0, dp(10))
            })
        }
        return card to content
    }

    private fun statusCard(): View {
        val (card, content) = card()
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        statusDot = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(dp(12), dp(12)).apply { marginEnd = dp(10) }
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(0xFFEF4444.toInt())
            }
        }
        statusTitle = TextView(this).apply {
            text = "Connecting…"
            textSize = 21f
            setTypeface(typeface, android.graphics.Typeface.BOLD)
        }
        row.addView(statusDot)
        row.addView(statusTitle)
        content.addView(row)
        targetLine = TextView(this).apply {
            text = "Target -"
            textSize = 14f
            setPadding(0, dp(8), 0, dp(4))
        }
        content.addView(targetLine)
        transportLine = TextView(this).apply {
            text = "Transport -"
            textSize = 14f
            setPadding(0, 0, 0, dp(10))
        }
        content.addView(transportLine)

        val pills = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        tailscalePill = pill("Tailscale off") { openTailscale() }
        batteryPill = pill("Battery -") {
            startActivity(
                Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName")
                )
            )
        }
        pills.addView(tailscalePill)
        pills.addView(batteryPill)
        pills.visibility = View.GONE
        content.addView(pills)
        val pills2 = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(6), 0, 0)
        }
        accessibilityPill = pill("Accessibility off") {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }
        notificationsPill = pill("Notifications off") {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }
        pills2.addView(accessibilityPill)
        pills2.addView(notificationsPill)
        pills2.visibility = View.GONE
        content.addView(pills2)

        tailscaleButton = MaterialButton(this).apply {
            text = "Open Tailscale"
            minimumHeight = dp(56)
            cornerRadius = dp(24)
            setOnClickListener {
                if (!PhoneAccessibilityService.isRunning()) startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                else openTailscale()
            }
        }
        content.addView(tailscaleButton)

        connectButton = MaterialButton(this).apply {
            text = "Connect"
            softButton()
            setOnClickListener {
                if (CompanionService.running) {
                    settings.wantsConnection = false
                    stopService(Intent(this@MainActivity, CompanionService::class.java))
                } else {
                    if (!settings.isConfigured()) { toast("Pair with your Mac first"); return@setOnClickListener }
                    startRelay()
                }
            }
        }
        content.addView(broadcast)
        content.addView(connectButton)
        return card
    }

    private fun pairCard(): View {
        val (card, content) = card("Pair with a Mac")
        content.addView(TextView(this).apply {
            text = "Choose Agent access in Tandem on your Mac. Start the relay and enter its six digits here on the same network."
            textSize = 14f
            setPadding(0, 0, 0, dp(8))
        })
        val layout = TextInputLayout(this).apply {
            hint = "Pairing code"
            boxBackgroundMode = TextInputLayout.BOX_BACKGROUND_OUTLINE
        }
        codeField = TextInputEditText(this).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            textSize = 15f
        }
        layout.addView(codeField)
        content.addView(layout)
        pairButton = MaterialButton(this).apply {
            text = "Pair with code"
            setOnClickListener { pair() }
        }
        content.addView(pairButton)
        return card
    }

    private fun connectionCard(): View {
        val (card, content) = card("Relay")
        hostField = textField(
            content, "Relay host",
            "192.168.1.20, 100.x.y.z (one or more, comma separated)",
            InputType.TYPE_CLASS_TEXT
        )
        portField = textField(content, "Relay port", "8765", InputType.TYPE_CLASS_NUMBER)
        tokenField = textField(content, "Pairing token", "token", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
        autoStartSwitch = SwitchMaterial(this).apply { text = "Reconnect after reboot" }
        content.addView(autoStartSwitch)
        allowUnlockSwitch = SwitchMaterial(this).apply {
            text = "Allow agents to request unlock"
            isChecked = false
        }
        content.addView(allowUnlockSwitch)
        content.addView(MaterialButton(this).apply {
            text = "Save and connect"
            setOnClickListener {
                if (!save()) return@setOnClickListener
                startRelay()
                toast("Saved")
            }
        })
        return card
    }

    private fun permissionsCard(): View {
        val (card, content) = card("Permissions the agent needs")
        checklistText = TextView(this).apply {
            textSize = 14f
            setPadding(0, 0, 0, dp(10))
        }
        content.addView(checklistText)
        content.addView(permissionButton("Accessibility service", {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }))
        content.addView(permissionButton("Notification access", {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }))
        content.addView(permissionButton("Ignore battery optimization", {
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:$packageName")
                    )
                )
            } catch (_: Exception) {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            }
        }))
        return card
    }

    private fun grantCard(): View {
        val (card, content) = card("Unlock consent log")
        content.addView(TextView(this).apply {
            text = "Every unlock request, grant, denial and expiry. A grant only skips the Allow tap — the system lock prompt still happens every time."
            textSize = 14f
            setPadding(0, 0, 0, dp(8))
        })
        grantLogText = TextView(this).apply {
            textSize = 12f
            text = "No unlock requests yet."
        }
        content.addView(grantLogText)
        content.addView(MaterialButton(this).apply {
            text = "Revoke unlock grant"
            setPadding(0, dp(8), 0, 0)
            setOnClickListener {
                val store = ConsentStore(this@MainActivity)
                store.grantUntilMs = 0
                store.grantMinutes = 0
                store.record("revoked", "grant revoked by user in app")
                toast("Unlock grant revoked")
            }
        })
        return card
    }

    private fun textField(
        parent: LinearLayout,
        hint: String,
        placeholder: String,
        type: Int
    ): TextInputEditText {
        val layout = TextInputLayout(this).apply {
            this.hint = hint
            boxBackgroundMode = TextInputLayout.BOX_BACKGROUND_OUTLINE
            setPadding(0, dp(6), 0, 0)
        }
        val field = TextInputEditText(this).apply {
            inputType = type
            this.hint = placeholder
            textSize = 15f
        }
        layout.addView(field)
        parent.addView(layout)
        return field
    }

    private fun permissionButton(label: String, action: () -> Unit): MaterialButton =
        MaterialButton(this, null, com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
            text = label
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            setOnClickListener { action() }
        }

    private fun pill(label: String, action: () -> Unit): TextView =
        TextView(this).apply {
            text = label
            textSize = 12f
            setPadding(dp(10), dp(5), dp(10), dp(5))
            background = GradientDrawable().apply {
                cornerRadius = dp(30).toFloat()
                setColor(0xFFEEF2F6.toInt())
            }
            setOnClickListener { action() }
            setTextColor(0xFF1F2937.toInt())
        }.also {
            it.layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { marginEnd = dp(8) }
        }

    // MARK: - State

    private fun render() {
        broadcast.visibility = if (ScreenShare.active || RelayClient.screenSink != null) View.VISIBLE else View.GONE
        broadcast.text = if (ScreenShare.active) "Stop sharing" else "Share phone screen with Mac"
        val status = RelayClient.latestStatus
        val reachable = status.state == RelayClient.State.CONNECTED && status.host.isNotEmpty() &&
            status.host != "127.0.0.1" && status.host != "localhost" && status.host != "::1"
        computers.visibility = if (reachable) View.VISIBLE else View.GONE
        statusTitle.text = when (status.state) {
            RelayClient.State.CONNECTED -> "Connected to Mac"
            RelayClient.State.CONNECTING, RelayClient.State.RETRYING -> "Looking for your Mac…"
            else -> if (settings.isConfigured()) "Phone access off" else "Pair your Mac"
        }
        statusDot.background = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(
                when (status.state) {
                    RelayClient.State.CONNECTED -> 0xFF22C55E.toInt()
                    RelayClient.State.CONNECTING, RelayClient.State.RETRYING -> 0xFFF59E0B.toInt()
                    else -> 0xFFEF4444.toInt()
                }
            )
        }
        val control = PhoneAccessibilityService.isRunning()
        targetLine.text = when {
            !control -> "Allow phone control once in Accessibility to enable taps and typing."
            reachable -> "Phone control is on. Your Mac reconnects automatically."
            CompanionService.running -> "Keep Tandem open on your Mac."
            else -> "Connect to allow access from your paired Mac."
        }
        transportLine.visibility = if (reachable) View.VISIBLE else View.GONE
        transportLine.text = status.transport.label + if (status.rttMs > 0) " · ${status.rttMs} ms" else ""

        val tailscale = TailscaleNetwork.read(this)
        tailscalePill.text = tailscale.summary
        tailscaleButton.visibility = if (!control || (!reachable && !tailscale.connected)) View.VISIBLE else View.GONE
        tailscaleButton.text = if (!control) "Allow phone control" else "Open Tailscale"
        accessibilityPill.text =
            if (PhoneAccessibilityService.isRunning()) "Accessibility on" else "Accessibility off"
        notificationsPill.text =
            if (PhoneNotificationListener.instance != null) "Notifications on" else "Notifications off"
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        batteryPill.text =
            if (power.isIgnoringBatteryOptimizations(packageName)) "Battery unrestricted"
            else "Battery optimized"
        connectButton.visibility = if (settings.isConfigured()) View.VISIBLE else View.GONE
        connectButton.text = if (CompanionService.running) "Disconnect" else "Connect"

        fun mark(ok: Boolean) = if (ok) "✓" else "✗"
        checklistText.text = listOf(
            "${mark(PhoneAccessibilityService.isRunning())} Accessibility service (control + UI tree)",
            "${mark(PhoneAccessibilityService.isRunning())} Screen capture (accessibility screenshot)",
            "${mark(PhoneNotificationListener.instance != null)} Notification access",
            "${mark(power.isIgnoringBatteryOptimizations(packageName))} Battery optimization exempt",
            "${mark(settings.pushToken.isNotEmpty())} Push wake (FCM token registered)"
        ).joinToString("\n")

        val grantLines = ConsentStore(this).recentLines(8)
        grantLogText.text = if (grantLines.isEmpty()) "No unlock requests yet." else grantLines.joinToString("\n")
    }

    // MARK: - Actions

    private fun pair() {
        val code = codeField.text?.toString()?.trim().orEmpty()
        if (code.length < 6) {
            toast("Enter the 6-digit pairing code")
            return
        }
        pairButton.isEnabled = false
        pairButton.text = "Pairing…"
        Thread {
            val host = hostField.text?.toString()?.trim().orEmpty()
            val port = portField.text?.toString()?.toIntOrNull() ?: settings.relayPort
            val paired = if (host.isNotEmpty()) {
                RelayPairing.pair(host, port, code)?.let { RelayPairing.Paired(host, port, it) }
            } else {
                RelayPairing.discoverAndPair(this, code)
            }
            runOnUiThread {
                pairButton.isEnabled = true
                pairButton.text = "Pair with code"
                if (paired == null) {
                    toast("Could not pair. Is the relay running on this network?")
                } else {
                    hostField.setText(paired.host)
                    portField.setText(paired.port.toString())
                    tokenField.setText(paired.token)
                    if (!save()) return@runOnUiThread
                    codeField.text?.clear()
                    startRelay()
                    codeField.setText("")
                    toast("Paired with ${paired.host}")
                }
            }
        }.start()
    }

    private fun save(): Boolean {
        settings.relayHost = hostField.text?.toString().orEmpty()
        settings.relayPort = portField.text?.toString()?.toIntOrNull() ?: 8765
        val token = tokenField.text?.toString().orEmpty().trim()
        settings.token = token
        if (settings.token != token) {
            toast("Could not save the token securely. Please try again.")
            return false
        }
        settings.autoStart = autoStartSwitch.isChecked
        settings.allowUnlock = allowUnlockSwitch.isChecked
        settings.wantsConnection = true
        return true
    }

    private fun startRelay() {
        if (!settings.isConfigured()) { toast("Pair with your Mac first"); return }
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }

        settings.wantsConnection = true
        val intent = Intent(this, CompanionService::class.java)
        if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
    }

    private fun openTailscale() {
        val intent = packageManager.getLaunchIntentForPackage("com.tailscale.ipn")
        if (intent != null) startActivity(intent) else toast("Tailscale is not installed")
    }

    private fun toast(text: String) {
        Toast.makeText(this, text, Toast.LENGTH_SHORT).show()
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()
}
