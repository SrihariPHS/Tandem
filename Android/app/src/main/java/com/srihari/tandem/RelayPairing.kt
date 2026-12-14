package com.srihari.tandem

import android.content.Context
import android.util.Base64
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.InetSocketAddress
import java.net.Socket
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

/**
 * Redeems a one-time pairing code for the relay-issued phone token.
 *
 * Authenticated + encrypted enrollment: the relay first proves knowledge
 * of the code (HMAC over a PBKDF2-stretched code key), the phone verifies
 * that proof *before* sending anything, and both the code and the issued
 * token travel inside AES-GCM under a key derived from the code and the
 * handshake transcript. A rogue mDNS responder without the code can
 * neither prove itself nor harvest the token.
 */
object RelayPairing {
    data class Paired(val host: String, val port: Int, val token: String)

    fun pair(host: String, port: Int, code: String, timeoutMs: Int = 8_000): String? {
        return try {
            Socket().use { socket ->
                socket.tcpNoDelay = true
                socket.connect(InetSocketAddress(host, port), 5_000)
                socket.soTimeout = timeoutMs
                val writer = BufferedWriter(OutputStreamWriter(socket.getOutputStream()))
                val reader = BufferedReader(InputStreamReader(socket.getInputStream()))

                fun sendPlain(message: JSONObject) {
                    writer.write(message.toString())
                    writer.write("\n")
                    writer.flush()
                }
                fun readJson(): JSONObject? = reader.readLine()?.let { JSONObject(it) }

                val clientNonce = ByteArray(16).also { SecureRandom().nextBytes(it) }
                    .joinToString("") { "%02x".format(it) }
                sendPlain(JSONObject().put("type", "pairHello").put("nonce", clientNonce))
                val challenge = readJson() ?: return null
                if (challenge.optString("type") != "pairChallenge") return null
                val serverNonce = challenge.optString("nonce")
                if (serverNonce.isEmpty()) return null

                val derived = derivedKey(code, clientNonce, serverNonce)
                val expectedProof = hmacHex(derived, "pair-relay-proof")
                val relayProof = challenge.optString("proof")
                if (relayProof.isEmpty() || !constantTimeEquals(relayProof, expectedProof)) {
                    return null // unverified relay: send nothing
                }
                val sessionKey = SecretKeySpec(
                    mac(derived, "pair-session".toByteArray(Charsets.UTF_8)), "AES"
                )
                val codeData = seal(
                    JSONObject().put("code", code).toString().toByteArray(Charsets.UTF_8),
                    sessionKey
                )
                sendPlain(JSONObject().put("type", "pair").put("data", codeData))

                val reply = readJson() ?: return null
                if (reply.optString("type") != "paired") return null
                val plain = open(reply.optString("data"), sessionKey) ?: return null
                JSONObject(String(plain, Charsets.UTF_8))
                    .optString("token").takeIf { it.isNotEmpty() }
            }
        } catch (_: Exception) {
            null
        }
    }

    /** Finds the relay over Bonjour, then redeems the code. */
    fun discoverAndPair(context: Context, code: String): Paired? {
        val found = RelayDiscovery.discover(context) ?: return null
        val token = pair(found.first, found.second, code) ?: return null
        return Paired(found.first, found.second, token)
    }

    // MARK: - Crypto (mirrors CompanionAuth on the Mac, byte for byte)

    private fun derivedKey(code: String, clientNonce: String, serverNonce: String): ByteArray {
        val spec = PBEKeySpec(
            code.toCharArray(),
            "$clientNonce:$serverNonce".toByteArray(Charsets.UTF_8),
            200_000,
            256
        )
        return SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
            .generateSecret(spec).encoded
    }

    private fun mac(key: ByteArray, message: ByteArray): ByteArray {
        val hmac = Mac.getInstance("HmacSHA256")
        hmac.init(SecretKeySpec(key, "HmacSHA256"))
        return hmac.doFinal(message)
    }

    private fun hmacHex(key: ByteArray, message: String): String =
        mac(key, message.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }

    private fun constantTimeEquals(a: String, b: String): Boolean {
        val ab = a.toByteArray(Charsets.UTF_8)
        val bb = b.toByteArray(Charsets.UTF_8)
        var diff = ab.size xor bb.size
        val n = maxOf(ab.size, bb.size)
        for (i in 0 until n) {
            val x = if (i < ab.size) ab[i].toInt() else 0
            val y = if (i < bb.size) bb[i].toInt() else 0
            diff = diff or (x xor y)
        }
        return diff == 0
    }

    private fun seal(plain: ByteArray, key: SecretKeySpec): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        return Base64.encodeToString(cipher.iv + cipher.doFinal(plain), Base64.NO_WRAP)
    }

    private fun open(encoded: String, key: SecretKeySpec): ByteArray? = try {
        val combined = Base64.decode(encoded, Base64.NO_WRAP)
        if (combined.size <= 28) {
            null
        } else {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, combined.copyOfRange(0, 12)))
            cipher.doFinal(combined.copyOfRange(12, combined.size))
        }
    } catch (_: Exception) {
        null
    }
}
