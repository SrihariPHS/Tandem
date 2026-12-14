package com.srihari.tandem

import android.content.Context
import android.util.Log
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class SettingsStore(context: Context) {
    private val prefs: SharedPreferences =
        context.getSharedPreferences("companion", Context.MODE_PRIVATE)

    var relayHost: String
        get() = prefs.getString("relayHost", "") ?: ""
        set(value) { prefs.edit().putString("relayHost", value.trim()).apply() }

    var relayPort: Int
        get() = prefs.getInt("relayPort", 8765)
        set(value) { prefs.edit().putInt("relayPort", value).apply() }

    var token: String
        get() = SecureStore.read(prefs, "token")
        set(value) { SecureStore.write(prefs, "token", value.trim()) }

    var autoStart: Boolean
        get() = prefs.getBoolean("autoStart", false)
        set(value) { prefs.edit().putBoolean("autoStart", value).apply() }

    /// Consent gate: agents may only ask the lock screen to come up when this is on.
    var allowUnlock: Boolean
        get() = prefs.getBoolean("allowUnlock", false)
        set(value) { prefs.edit().putBoolean("allowUnlock", value).apply() }

    /// False after the user presses Disconnect, so the activity does not reconnect behind their back.
    var wantsConnection: Boolean
        get() = prefs.getBoolean("wantsConnection", false)
        set(value) { prefs.edit().putBoolean("wantsConnection", value).apply() }

    /// FCM registration token, empty until Firebase is configured on the phone.
    var pushToken: String
        get() = SecureStore.read(prefs, "pushToken")
        set(value) { SecureStore.write(prefs, "pushToken", value.trim()) }

    /// Wall-clock time the last wake push arrived; RelayClient turns the
    /// successful reconnect into a push-to-connected measurement.
    var pendingWakeAtMs: Long
        get() = prefs.getLong("pendingWakeAtMs", 0)
        set(value) { prefs.edit().putLong("pendingWakeAtMs", value).apply() }

    var lastWakeMs: Long
        get() = prefs.getLong("lastWakeMs", 0)
        set(value) { prefs.edit().putLong("lastWakeMs", value).apply() }

    /// A token is enough to start: the relay host can be discovered over Bonjour.
    fun isConfigured(): Boolean = token.isNotEmpty()
}

/**
 * Keystore-backed AES-GCM encryption for the pairing/push tokens at rest.
 * Values are stored as "v1:" + base64(nonce||ciphertext).
 */
private object SecureStore {
    private const val ALIAS = "tandem-token-key"
    private const val PREFIX = "v1:"

    fun read(prefs: SharedPreferences, key: String): String {
        val stored = prefs.getString(key, "") ?: return ""
        if (stored.isEmpty()) return ""
        if (!stored.startsWith(PREFIX)) return ""
        return try {
            val combined = Base64.decode(stored.removePrefix(PREFIX), Base64.NO_WRAP)
            val nonce = combined.copyOfRange(0, 12)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, nonce))
            String(cipher.doFinal(combined.copyOfRange(12, combined.size)), Charsets.UTF_8)
        } catch (error: Exception) {
            // Keystore evicted/reset: treat as missing rather than crash.
            ""
        }
    }

    fun write(prefs: SharedPreferences, key: String, value: String) {
        if (value.isEmpty()) {
            prefs.edit().putString(key, "").apply()
            return
        }
        val stored = try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, secretKey())
            val sealed = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
            PREFIX + Base64.encodeToString(cipher.iv + sealed, Base64.NO_WRAP)
        } catch (error: Exception) {
            Log.e("TandemStore", "Cannot encrypt credentials", error)
            return
        }
        prefs.edit().putString(key, stored).apply()
    }

    private fun secretKey(): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (keyStore.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(
                ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return generator.generateKey()
    }
}
