package com.srihari.tandem

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.IOException
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.Collections
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import java.security.SecureRandom

/**
 * One outbound, challenge-authenticated TCP connection to the Tandem
 * relay. The phone dials out, so it works from any network the phone can
 * reach the relay from - no inbound port, no wireless debugging, no USB.
 *
 * Candidates (LAN, Tailscale, tunnel hostname) are raced in parallel:
 * every address gets the same connect+auth attempt, the first authenticated
 * connection wins and the losers are closed. Failover is silent and does
 * not wait out one dead address at a time.
 */
class RelayClient(
    private val context: Context,
    private val settings: SettingsStore,
    private val dispatcher: CommandDispatcher
) {
    enum class State { STOPPED, NOT_CONFIGURED, CONNECTING, CONNECTED, RETRYING }

    enum class Transport(val label: String) {
        LAN("LAN"), TAILSCALE("Tailscale"), TUNNEL("Tunnel"), UNKNOWN("offline")
    }

    data class Status(
        val state: State,
        val detail: String = "",
        val retrySeconds: Int = 0,
        val host: String = "",
        val port: Int = 0,
        val transport: Transport = Transport.UNKNOWN,
        val connectMs: Long = 0,
        val rttMs: Long = 0,
        val rttAtMs: Long = 0,
        val wakeMs: Long = 0
    ) {
        val summary: String
            get() = when (state) {
                State.CONNECTED -> "Connected"
                State.CONNECTING -> detail.ifEmpty { "Connecting" }
                State.RETRYING -> "Retrying in ${retrySeconds}s" +
                    if (detail.isNotEmpty()) ": $detail" else ""
                State.NOT_CONFIGURED -> "Not configured"
                State.STOPPED -> "Stopped"
            }
    }

    data class Candidate(val host: String, val port: Int, val transport: Transport) {
        val rank: Int get() = when (transport) {
            Transport.LAN -> 0
            Transport.TAILSCALE -> 1
            Transport.TUNNEL -> 2
            Transport.UNKNOWN -> 3
        }
    }

    private data class Attempt(
        val candidate: Candidate,
        val socket: Socket,
        val reader: BufferedReader,
        val writer: BufferedWriter,
        val connectMs: Long,
        val sessionKey: SecretKeySpec,
        val screenSupported: Boolean
    )

    private val generation = GENERATION.incrementAndGet()

    @Volatile
    private var running = false

    @Volatile
    private var socket: Socket? = null

    /** Time this run (re)connected; 0 until it first succeeds. */
    @Volatile
    var connectedAtMs: Long = 0
        private set

    private val commandExecutor = java.util.concurrent.Executors.newCachedThreadPool { runnable ->
        Thread(runnable, "motomirror-command-io").apply { isDaemon = true }
    }

    private val attemptSockets = Collections.synchronizedList(mutableListOf<Socket>())
    private var thread: Thread? = null
    private val waitLock = Object()
    private var retryRequested = false
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var discovered: Pair<String, Int>? = null

    @Volatile private var lastReadAtMs: Long = 0

    @Volatile private var sessionKey: SecretKeySpec? = null
    @Volatile private var activeNetwork: Network? = null

    @Volatile private var liveTransport: Transport = Transport.UNKNOWN
    @Volatile private var liveHost = ""
    @Volatile private var livePort = 0
    @Volatile private var liveConnectMs: Long = 0
    @Volatile private var liveRttMs: Long = 0
    @Volatile private var liveRttAtMs: Long = 0
    @Volatile private var backoffMs: Long = 1_000L
    @Volatile private var serveConnectedOnce: Boolean = false
    @Volatile private var liveWakeMs: Long = 0

    fun start() {
        if (running) return
        running = true
        registerNetworkCallback()
        thread = Thread({ loop() }, "motomirror-relay").also {
            it.isDaemon = true
            it.start()
        }
    }

    fun stop() {
        running = false
        commandExecutor.shutdownNow()
        retryNow()
        closeAllSockets()
        unregisterNetworkCallback()
        if (generation == GENERATION.get()) {
            screenSink = null
            latestStatus = Status(State.STOPPED)
        }
    }

    /** Skip the backoff wait and try again immediately. */
    fun retryNow() {
        synchronized(waitLock) {
            retryRequested = true
            waitLock.notifyAll()
        }
        try {
            socket?.close()
        } catch (_: Exception) {
        }
    }

    private fun closeAllSockets() {
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        synchronized(attemptSockets) {
            attemptSockets.forEach { try { it.close() } catch (_: Exception) {} }
            attemptSockets.clear()
        }
    }

    private fun loop() {
        var backoff = backoffMs
        while (running) {
            val token = settings.token
            if (token.isEmpty()) {
                publish(State.NOT_CONFIGURED, "Enter the relay address and token, or pair with a code")
                pause(3_000, State.NOT_CONFIGURED, "Enter the relay address and token")
                continue
            }
            var candidates = candidateHosts()
            if (candidates.isEmpty()) {
                publish(State.CONNECTING, "Looking for a relay on this network")
                val found = discovered ?: RelayDiscovery.discover(context)?.also { discovered = it }
                if (found != null) candidates = listOf(candidate(found.first, found.second))
            }
            if (candidates.isEmpty()) {
                publish(State.NOT_CONFIGURED, "Enter the relay address and token, or pair with a code")
                pause(3_000, State.NOT_CONFIGURED, "Enter the relay address and token")
                continue
            }
            var lastFailure: String? = null
            var attempt: Attempt? = null
            try {
                attempt = connectRace(candidates, token)
                serve(attempt)
                backoff = 1_000L
                lastFailure = null
            } catch (error: Exception) {
                if (serveConnectedOnce) {
                    backoff = 1_000L
                    serveConnectedOnce = false
                }
                lastFailure = "${error.message ?: error.javaClass.simpleName}"
                // Wi-Fi addresses can change. Discovery only supplies a candidate.
                // The saved phone credential still has to authenticate the Mac.
                if (running && backoff >= 2_000L) {
                    discovered = RelayDiscovery.discover(context, 1800)
                }
            } finally {
                try {
                    attempt?.socket?.close()
                } catch (_: Exception) {
                }
                if (generation == GENERATION.get()) screenSink = null
                socket = null
                connectedAtMs = 0
            }
            if (running && lastFailure != null) {
                // Exponential backoff with jitter, so a fleet of retries does
                // not hammer the relay in lockstep after an outage.
                val waitMs = (backoff * (0.8 + Math.random() * 0.4)).toLong().coerceAtLeast(200)
                val seconds = (waitMs / 1000).toInt()
                publish(State.RETRYING, lastFailure, seconds)
                pause(waitMs, State.RETRYING, lastFailure)
                backoff = (backoff * 2).coerceAtMost(20_000)
            }
        }
        if (generation == GENERATION.get()) latestStatus = Status(State.STOPPED)
    }

    private fun candidate(host: String, port: Int) = Candidate(host, port, classify(host))

    /** LAN private ranges first, then Tailscale CGNAT, then anything else (tunnel/public). */
    private fun classify(host: String): Transport {
        val clean = host.trim().removeSurrounding("[", "]").substringBefore("%")
        if (clean == "localhost") return Transport.LAN
        val parts = clean.split(".")
        if (parts.size == 4 && parts.all { it.toIntOrNull() != null }) {
            val a = parts[0].toInt(); val b = parts[1].toInt()
            if (a == 100 && b in 64..127) return Transport.TAILSCALE
            if (a == 192 && b == 168) return Transport.LAN
            if (a == 10) return Transport.LAN
            if (a == 172 && b in 16..31) return Transport.LAN
            return Transport.TUNNEL
        }
        return Transport.TUNNEL
    }

    /** Relay host may hold several addresses, separated by comma, semicolon or space. */
    private fun candidateHosts(): List<Candidate> {
        val hosts = settings.relayHost
            .split(',', ';', ' ')
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        val list = hosts.map { candidate(it, settings.relayPort) }.toMutableList()
        val found = discovered
        if (found != null && list.none { it.host == found.first && it.port == found.second }) {
            list.add(candidate(found.first, found.second))
        }
        return list.distinct().sortedBy { it.rank }
    }

    /** Races every candidate; the first authenticated connection wins. */
    private fun connectRace(candidates: List<Candidate>, token: String): Attempt {
        val outcomes = LinkedBlockingQueue<Any>()
        val raceDone = java.util.concurrent.atomic.AtomicBoolean(false)
        for (candidate in candidates) {
            Thread({
                try {
                    outcomes.put(attempt(candidate, token, raceDone))
                } catch (error: Exception) {
                    outcomes.put("${error.message ?: error.javaClass.simpleName} (${candidate.host}:${candidate.port})")
                }
            }, "motomirror-connect").apply { isDaemon = true; start() }
        }
        val deadline = System.currentTimeMillis() + 12_000
        var failures = 0
        var firstFailure = ""
        while (running && System.currentTimeMillis() < deadline) {
            val left = deadline - System.currentTimeMillis()
            if (left <= 0) break
            val outcome = outcomes.poll(left, TimeUnit.MILLISECONDS) ?: break
            if (outcome is Attempt) {
                synchronized(attemptSockets) {
                    if (!running) {
                        outcome.socket.close()
                        throw IOException("relay stopped")
                    }
                    socket = outcome.socket
                    attemptSockets.filter { it !== outcome.socket }
                        .forEach { try { it.close() } catch (_: Exception) {} }
                    attemptSockets.clear()
                }
                return outcome
            }
            failures++
            if (firstFailure.isEmpty()) firstFailure = outcome.toString()
            if (failures >= candidates.size) break
        }
        raceDone.set(true)
        closeAllSockets()
        throw IOException(firstFailure.ifEmpty { "all relay addresses failed" })
    }

    private fun attempt(
        candidate: Candidate,
        token: String,
        raceDone: java.util.concurrent.atomic.AtomicBoolean
    ): Attempt {
        if (raceDone.get()) throw IOException("race already won")
        publish(State.CONNECTING, "Connecting to ${candidate.host}:${candidate.port}",
            host = candidate.host, port = candidate.port)
        val started = System.currentTimeMillis()
        val connection = Socket()
        synchronized(attemptSockets) {
            if (!running || raceDone.get()) {
                connection.close()
                throw IOException("relay attempt cancelled")
            }
            attemptSockets.add(connection)
        }
        connection.tcpNoDelay = true
        connection.connect(InetSocketAddress(candidate.host, candidate.port), 3_000)
        connection.soTimeout = 4_000
        val reader = BufferedReader(InputStreamReader(connection.getInputStream()))
        val writer = BufferedWriter(OutputStreamWriter(connection.getOutputStream()))

        val clientNonce = UUID.randomUUID().toString().replace("-", "")
        sendPlain(writer, hello(clientNonce))
        val first = JSONObject(reader.readLine() ?: throw IOException("relay closed the connection"))
        if (first.optString("type") != "challenge") {
            // Unsolicited welcome (or error): never trust a relay that does
            // not answer the challenge with its own proof first.
            throw IOException(first.optString("error", "relay did not issue a challenge"))
        }
        val serverNonce = first.optString("nonce")
        val expectedServerProof = proof(token, clientNonce, "server", serverNonce)
        val relayProof = first.optString("proof")
        val legacyProof = first.optString("proofLegacy")
        val proofOk = (relayProof.isNotEmpty() && constantTimeEquals(relayProof, expectedServerProof)) ||
            (legacyProof.isNotEmpty() && constantTimeEquals(legacyProof, expectedServerProof))
        if (!proofOk) {
            throw IOException("relay authentication failed: bad server proof")
        }
        // Claim the race after verifying the server, before sending phone auth.
        // Two valid routes to one relay must never replace each other's session.
        if (!running || !raceDone.compareAndSet(false, true)) throw IOException("race already won")
        sendPlain(
            writer,
            JSONObject().put("type", "auth").put(
                "proof",
                proof(token, serverNonce, clientNonce, "phone")
            )
        )
        val welcome = JSONObject(reader.readLine() ?: throw IOException("relay closed during auth"))
        if (welcome.optString("type") != "welcome") {
            throw IOException(welcome.optString("error", "relay rejected this phone"))
        }
        if (!running) throw IOException("relay stopped")
        val sessionKey = sessionKey(token, serverNonce, clientNonce)
        return Attempt(
            candidate, connection, reader, writer,
            System.currentTimeMillis() - started, sessionKey, welcome.optBoolean("screenVideo",false)
        )
    }

    private fun serve(connection: Attempt) {
        sessionKey = connection.sessionKey
        socket = connection.socket
        // Probe the connection after 45 seconds without traffic.
        connection.socket.soTimeout = 45_000
        liveTransport = connection.candidate.transport
        liveHost = connection.candidate.host
        livePort = connection.candidate.port
        liveConnectMs = connection.connectMs
        connectedAtMs = System.currentTimeMillis()
        // Push-wake metric: the messaging service stamps pendingWakeAtMs when
        // a push arrives; the delta to a successful connect is the number
        // STATUS.md reports.
        val wakeAt = settings.pendingWakeAtMs
        if (wakeAt > 0) {
            val age = connectedAtMs - wakeAt
            // Stamps older than 2 min are stale (failed/cancelled wake):
            // don't attribute them to this ordinary reconnect.
            liveWakeMs = if (age in 0..120_000) age else 0
            if (liveWakeMs > 0) settings.lastWakeMs = liveWakeMs
            settings.pendingWakeAtMs = 0
        }
        // Successful connect: the loop resets its backoff from this flag
        // (serve() always throws on exit, so post-serve reset was dead code).
        serveConnectedOnce = true
        TandemMessagingService.releasePendingWakeLock()
        publish(State.CONNECTED, "Connected", host = liveHost, port = livePort)
        val reader = connection.reader
        val writer = connection.writer
        if (connection.screenSupported && running && generation == GENERATION.get()) {
            screenSession = java.util.UUID.randomUUID().toString()
            screenSink = { message ->
                check(running && socket === connection.socket && !connection.socket.isClosed)
                send(writer, message)
            }
        }
        // Re-register the push token on every connect: onNewToken may have
        // fired while offline, and hello alone would miss the rotation.
        val pushToken = settings.pushToken
        if (pushToken.isNotEmpty()) {
            send(writer, JSONObject().put("type", "pushToken").put("token", pushToken))
        }
        var missedPings = 0
        while (running) {
            val line = try {
                reader.readLine()
            } catch (_: SocketTimeoutException) {
                send(writer, JSONObject().put("type", "ping").put("ts", System.currentTimeMillis()))
                missedPings++
                // Half-open detection: three unanswered intervals (~135 s)
                // and we declare the socket dead and reconnect elsewhere.
                // (Relay-side staleness bounds this too, at ~150 s.)
                if (missedPings >= 3) throw IOException("dead socket: no answer to 3 pings")
                continue
            } ?: break
            missedPings = 0
            lastReadAtMs = System.currentTimeMillis()
            val message = try {
                decodeLine(line)
            } catch (_: Exception) {
                continue // one malformed line must not kill the session
            }
            when (message.optString("type")) {
                // Async: an unlock waits minutes on a human and must not
                // block the read loop (status/snapshot/ping stay live).
                // Replies carry command ids, so out-of-order is fine; the
                // dispatcher still serializes actual execution.
                "command" -> commandExecutor.execute {
                    // Never let a dying socket kill the process: an uncaught
                    // throw here is a FATAL EXCEPTION on Android.
                    try {
                        if (running && socket === connection.socket && !connection.socket.isClosed) {
                            val response = dispatcher.handle(message)
                            if (socket === connection.socket && running) send(writer, response)
                        }
                    } catch (_: Throwable) {
                    }
                }
                "ping" -> {
                    val pong = JSONObject().put("type", "pong")
                    if (message.has("ts")) pong.put("ts", message.getLong("ts"))
                    send(writer, pong)
                }
                "pong" -> {
                    if (message.has("ts")) {
                        liveRttMs = maxOf(0, System.currentTimeMillis() - message.getLong("ts"))
                        liveRttAtMs = System.currentTimeMillis()
                        publish(State.CONNECTED, "Connected", host = liveHost, port = livePort)
                    }
                }
            }
        }
        throw IOException("relay connection ended")
    }

    private fun hello(clientNonce: String): JSONObject {
        val capabilities = mutableListOf("snapshot", "tap", "longPress", "swipe", "pinch", "type", "key")
        if (PhoneAccessibilityService.isRunning()) {
            capabilities += listOf("click", "scroll", "screenshot", "unlock")
        }
        val message = JSONObject()
            .put("type", "hello")
            .put("role", "phone")
            .put("nonce", clientNonce)
            .put("protocol", 2)
            .put(
                "device",
                JSONObject()
                    .put("model", Build.MODEL)
                    .put("manufacturer", Build.MANUFACTURER)
                    .put("android", Build.VERSION.RELEASE)
                    .put("sdk", Build.VERSION.SDK_INT)
                    .put("accessibility", PhoneAccessibilityService.isRunning())
            )
            .put("capabilities", org.json.JSONArray(capabilities))
        // Push token is NOT sent in hello (plaintext fingerprint leak);
        // serve() re-registers it encrypted right after the handshake.
        return message
    }

    /** HMAC-SHA256 over the fresh server nonce, our nonce, and our role. */
    private fun proof(token: String, serverNonce: String, clientNonce: String, role: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(token.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        val digest = mac.doFinal("$serverNonce:$clientNonce:$role".toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }
    }

    /** Sends one message, encrypted under the session key when set. */
    private fun send(writer: BufferedWriter, message: JSONObject) {
        try {
            val key = sessionKey
            val wire: JSONObject = if (key != null && message.optString("type") != "enc") {
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                val nonce = ByteArray(12).also { SecureRandom().nextBytes(it) }
                cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
                val sealed = cipher.doFinal(message.toString().toByteArray(Charsets.UTF_8))
                val combined = nonce + sealed
                JSONObject()
                    .put("type", "enc")
                    .put("data", android.util.Base64.encodeToString(combined, android.util.Base64.NO_WRAP))
            } else {
                message
            }
            synchronized(writer) {
                writer.write(wire.toString())
                writer.write("\n")
                writer.flush()
            }
        } catch (_: Exception) {
            // Socket is dying; the read loop will notice and reconnect.
            // Swallow here so async command threads never crash the process.
        }
    }

    /** Plaintext send, handshake only (before a session key exists). */
    private fun sendPlain(writer: BufferedWriter, message: JSONObject) {
        synchronized(writer) {
            writer.write(message.toString())
            writer.write("\n")
            writer.flush()
        }
    }

    /** Parses one wire line, decrypting enc frames when keyed. */
    private fun decodeLine(line: String): JSONObject {
        val parsed = JSONObject(line)
        val key = sessionKey ?: return parsed
        if (parsed.optString("type") != "enc") {
            throw IOException("unencrypted frame after session established")
        }
        val combined = android.util.Base64.decode(parsed.optString("data"), android.util.Base64.NO_WRAP)
        require(combined.size > 28) { "encrypted frame too short" }
        val nonce = combined.copyOfRange(0, 12)
        val cipherText = combined.copyOfRange(12, combined.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, nonce))
        return JSONObject(String(cipher.doFinal(cipherText), Charsets.UTF_8))
    }

    private fun sessionKey(token: String, serverNonce: String, clientNonce: String): SecretKeySpec {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(token.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        val bytes = mac.doFinal("session:$serverNonce:$clientNonce".toByteArray(Charsets.UTF_8))
        return SecretKeySpec(bytes, "AES")
    }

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

    /** Waits, but wakes early on retryNow(), and keeps the countdown visible. */
    private fun pause(
        milliseconds: Long,
        state: State,
        detail: String,
        host: String = "",
        port: Int = 0
    ) {
        val deadline = System.currentTimeMillis() + milliseconds
        synchronized(waitLock) {
            while (running && !retryRequested) {
                val left = deadline - System.currentTimeMillis()
                if (left <= 0) break
                publish(state, detail, ((left + 999) / 1000).toInt(), host, port)
                waitLock.wait(minOf(left, 5_000L))
            }
            retryRequested = false
        }
    }

    private fun publish(
        state: State,
        detail: String = "",
        retrySeconds: Int = 0,
        host: String = liveHost,
        port: Int = livePort
    ) {
        if (generation == GENERATION.get()) {
            latestStatus = Status(
                state = state,
                detail = detail,
                retrySeconds = retrySeconds,
                host = if (host.isNotEmpty()) host else liveHost,
                port = if (port != 0) port else livePort,
                transport = when {
                    state == State.CONNECTED -> liveTransport
                    host.isNotEmpty() -> classify(host)
                    else -> liveTransport
                },
                connectMs = liveConnectMs,
                rttMs = liveRttMs,
                rttAtMs = liveRttAtMs,
                wakeMs = liveWakeMs
            )
        }
    }

    private fun registerNetworkCallback() {
        if (networkCallback != null) return
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return
        activeNetwork = try { manager.activeNetwork } catch (_: Exception) { null }
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                // Ignore the initial callback for the network we are already
                // connected on (it would strand long-running commands).
                val previous = activeNetwork
                activeNetwork = network
                if (network == previous) return
                if (latestStatus.state == State.CONNECTED) {
                    // Screen-wake/Wi-Fi ramp also fires onAvailable with a
                    // fresh handle while traffic is flowing fine. Only tear
                    // down if the socket stays silent well past the relay's
                    // 60 s ping cadence (idle-healthy receives a line at
                    // least every ~60 s; 10 s was shorter than that gap).
                    val seenAt = lastReadAtMs
                    Thread {
                        try { Thread.sleep(12_000) } catch (_: InterruptedException) {}
                        val silentFor = System.currentTimeMillis() - lastReadAtMs
                        if (running && latestStatus.state == State.CONNECTED &&
                            lastReadAtMs == seenAt && silentFor > 65_000
                        ) {
                            retryNow()
                        }
                    }.apply { isDaemon = true }.start()
                    return
                }
                retryNow()
            }

            override fun onLost(network: Network) {
                if (network == activeNetwork) activeNetwork = null
                try {
                    socket?.close()
                } catch (_: Exception) {
                }
            }
        }
        try {
            manager.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (_: Exception) {
        }
    }

    private fun unregisterNetworkCallback() {
        val callback = networkCallback ?: return
        networkCallback = null
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        try {
            manager?.unregisterNetworkCallback(callback)
        } catch (_: Exception) {
        }
    }

    companion object {
        @Volatile var screenSink: ((JSONObject) -> Unit)? = null
            private set
        @Volatile var screenSession = ""
            private set
        private val GENERATION = AtomicInteger(0)

        @Volatile
        var latestStatus: Status = Status(State.STOPPED)
            private set

        fun classifyHost(host: String): String = when (
            host.trim().removeSurrounding("[", "]").substringBefore("%")
        ) {
            "localhost" -> Transport.LAN.label
            else -> {
                val parts = host.trim().removeSurrounding("[", "]").substringBefore("%").split(".")
                if (parts.size == 4 && parts.all { it.toIntOrNull() != null }) {
                    val a = parts[0].toInt(); val b = parts[1].toInt()
                    when {
                        a == 100 && b in 64..127 -> Transport.TAILSCALE.label
                        a == 192 && b == 168 -> Transport.LAN.label
                        a == 10 -> Transport.LAN.label
                        a == 172 && b in 16..31 -> Transport.LAN.label
                        else -> Transport.TUNNEL.label
                    }
                } else {
                    Transport.TUNNEL.label
                }
            }
        }
    }
}
