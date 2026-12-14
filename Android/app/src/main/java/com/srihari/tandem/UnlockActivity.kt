package com.srihari.tandem

import android.app.Activity
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Color
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

/**
 * Consent-based unlock, in two steps the user controls:
 *
 *  1. An explicit prompt — "Agent requests access" with Allow (once, or for
 *     a limited grant window) / Deny. Nothing proceeds without a tap, unless
 *     a still-valid grant from an earlier tap is active.
 *  2. The system credential prompt (createConfirmDeviceCredentialIntent, or
 *     requestDismissKeyguard for a non-secure lock). The user authenticates
 *     to Android itself; this app only learns OK/cancelled, never the PIN,
 *     password or pattern, and stores no credential.
 *
 * Every step is written to ConsentStore's audit log and reported back to
 * the waiting command via UnlockManager as unlocked / denied / timeout.
 */
class UnlockActivity : Activity() {
    private lateinit var consent: ConsentStore
    private lateinit var statusText: TextView
    private val handler = Handler(Looper.getMainLooper())
    private var credentialRequested = false
    private var finished = false
    private var timeoutRunnable: Runnable? = null

    private val userPresentReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != Intent.ACTION_USER_PRESENT) return
            Log.i(TAG, "ACTION_USER_PRESENT")
            consent.record("unlocked", "device unlocked (user present)")
            UnlockManager.complete(UnlockManager.Result(UnlockManager.Outcome.UNLOCKED, "unlocked on device"))
            finishOnce()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        window.addFlags(
            WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
        )
        consent = ConsentStore(this)

        val reason = intent.getStringExtra(EXTRA_REASON) ?: "Tandem agent"
        val grantMinutes = intent.getIntExtra(EXTRA_GRANT_MINUTES, 30).coerceIn(1, 30)
        val timeoutSeconds = intent.getIntExtra(EXTRA_TIMEOUT_SECONDS, 120).coerceIn(10, 600)
        val consentAlreadyGranted = intent.getBooleanExtra(EXTRA_CONSENT_GRANTED, false)

        setContentView(buildUI(reason, grantMinutes, consentAlreadyGranted))

        try {
            registerReceiver(userPresentReceiver, IntentFilter(Intent.ACTION_USER_PRESENT))
        } catch (error: Exception) {
            Log.w(TAG, "could not register USER_PRESENT receiver", error)
        }

        val timeout = Runnable {
            if (!finished) {
                consent.record("timeout", "no response within ${timeoutSeconds}s")
                UnlockManager.complete(
                    UnlockManager.Result(UnlockManager.Outcome.TIMEOUT, "no response within ${timeoutSeconds}s")
                )
                finishOnce()
            }
        }
        timeoutRunnable = timeout
        handler.postDelayed(timeout, timeoutSeconds * 1000L)

        if (consentAlreadyGranted) {
            proceedToCredential()
        }
    }

    private fun buildUI(reason: String, grantMinutes: Int, consentAlreadyGranted: Boolean): LinearLayout {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(28), dp(56), dp(28), dp(28))
            setBackgroundColor(Color.parseColor("#111318"))
        }
        statusText = TextView(this).apply {
            text = if (consentAlreadyGranted) {
                "Your earlier grant is still active.\nConfirm your screen lock to continue."
            } else {
                "Agent requests access\n\n$reason wants to unlock this phone. " +
                    "You will confirm with your own fingerprint, face or PIN — " +
                    "the agent never sees it."
            }
            textSize = 18f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            setPadding(0, 0, 0, dp(28))
        }
        column.addView(statusText)

        if (!consentAlreadyGranted) {
            column.addView(bigButton("Allow for $grantMinutes minutes") {
                consent.setGrant(grantMinutes)
                consent.record("granted", "allow for $grantMinutes min", grantMinutes)
                proceedToCredential()
            })
            column.addView(bigButton("Allow once") {
                consent.record("granted", "allow once")
                proceedToCredential()
            })
            column.addView(bigButton("Deny") {
                consent.record("denied", "user tapped Deny")
                UnlockManager.complete(
                    UnlockManager.Result(UnlockManager.Outcome.DENIED, "user denied the unlock request")
                )
                finishOnce()
            })
        }
        return column
    }

    private fun bigButton(label: String, action: () -> Unit): Button =
        Button(this).apply {
            text = label
            textSize = 17f
            minimumHeight = dp(56)
            setPadding(0, dp(12), 0, dp(12))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = dp(12) }
            setOnClickListener { action() }
        }

    private fun proceedToCredential() {
        if (credentialRequested || finished) return
        credentialRequested = true
        val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        Log.i(TAG, "credential step locked=${keyguard.isKeyguardLocked} secure=${keyguard.isDeviceSecure}")
        if (!keyguard.isKeyguardLocked) {
            consent.record("unlocked", "device already unlocked at credential step")
            UnlockManager.complete(UnlockManager.Result(UnlockManager.Outcome.UNLOCKED, "already unlocked"))
            finishOnce()
            return
        }
        statusText.text = "Confirm your screen lock to continue."
        if (keyguard.isDeviceSecure) {
            val confirm = keyguard.createConfirmDeviceCredentialIntent(
                "Unlock Tandem",
                "Confirm your screen lock so your agent can continue."
            )
            if (confirm != null) {
                startActivityForResult(confirm, REQUEST_CONFIRM)
                return
            }
        }
        keyguard.requestDismissKeyguard(
            this,
            object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    consent.record("unlocked", "non-secure keyguard dismissed")
                    UnlockManager.complete(UnlockManager.Result(UnlockManager.Outcome.UNLOCKED, "keyguard dismissed"))
                    finishOnce()
                }

                override fun onDismissError() {
                    consent.record("denied", "keyguard dismiss error")
                    UnlockManager.complete(
                        UnlockManager.Result(UnlockManager.Outcome.DENIED, "keyguard dismiss error")
                    )
                    finishOnce()
                }

                override fun onDismissCancelled() {
                    consent.record("denied", "credential entry cancelled")
                    UnlockManager.complete(
                        UnlockManager.Result(UnlockManager.Outcome.DENIED, "credential entry cancelled")
                    )
                    finishOnce()
                }
            }
        )
    }

    @Deprecated("The confirm-credential intent is result-based by design.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_CONFIRM) return
        if (resultCode == RESULT_OK) {
            consent.record("unlocked", "system credential confirmed")
            UnlockManager.complete(UnlockManager.Result(UnlockManager.Outcome.UNLOCKED, "credential confirmed"))
        } else {
            consent.record("denied", "credential entry cancelled")
            UnlockManager.complete(
                UnlockManager.Result(UnlockManager.Outcome.DENIED, "credential entry cancelled")
            )
        }
        finishOnce()
    }

    override fun onBackPressed() {
        if (!credentialRequested) {
            consent.record("denied", "dismissed by user")
            UnlockManager.complete(
                UnlockManager.Result(UnlockManager.Outcome.DENIED, "dismissed by user")
            )
        }
        finishOnce()
    }

    private fun finishOnce() {
        if (finished) return
        finished = true
        finish()
    }

    override fun onDestroy() {
        timeoutRunnable?.let { handler.removeCallbacks(it) }
        try {
            unregisterReceiver(userPresentReceiver)
        } catch (_: Exception) {
        }
        // If the system kills this activity with no outcome, fail closed so
        // the waiting command never hangs until its deadline.
        if (!finished) {
            consent.record("denied", "unlock prompt closed abnormally")
            UnlockManager.complete(
                UnlockManager.Result(UnlockManager.Outcome.DENIED, "unlock prompt closed")
            )
        }
        super.onDestroy()
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    companion object {
        private const val TAG = "TandemUnlock"
        private const val REQUEST_CONFIRM = 42
        const val EXTRA_REASON = "reason"
        const val EXTRA_GRANT_MINUTES = "grantMinutes"
        const val EXTRA_TIMEOUT_SECONDS = "timeoutSeconds"
        const val EXTRA_CONSENT_GRANTED = "consentGranted"
    }
}
