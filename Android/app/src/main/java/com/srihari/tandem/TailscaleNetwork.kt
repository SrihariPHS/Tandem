package com.srihari.tandem

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.NetworkInterface

data class TailscaleInfo(
    val vpnActive: Boolean,
    val tailscaleAddress: String?
) {
    val connected: Boolean get() = tailscaleAddress != null
    val summary: String
        get() = when {
            tailscaleAddress != null -> "Tailscale on · $tailscaleAddress"
            vpnActive -> "VPN on · no Tailscale address"
            else -> "Tailscale off"
        }
}

/** Read-only view of the Tailscale interface on this phone. */
object TailscaleNetwork {
    fun read(context: Context): TailscaleInfo {
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val vpnActive = try {
            val network = manager?.activeNetwork
            val capabilities = network?.let { manager.getNetworkCapabilities(it) }
            capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        } catch (_: Exception) {
            false
        }
        var address: String? = null
        try {
            for (networkInterface in NetworkInterface.getNetworkInterfaces()) {
                if (!networkInterface.isUp) continue
                for (inetAddress in networkInterface.inetAddresses) {
                    val host = inetAddress.hostAddress ?: continue
                    if (isTailscaleAddress(host)) address = host.substringBefore('%')
                }
            }
        } catch (_: Exception) {
        }
        return TailscaleInfo(vpnActive, address)
    }

    fun isTailscaleAddress(address: String): Boolean {
        val parts = address.substringBefore('%').split(".")
        if (parts.size != 4) return false
        val first = parts[0].toIntOrNull() ?: return false
        val second = parts[1].toIntOrNull() ?: return false
        return first == 100 && second in 64..127
    }
}
