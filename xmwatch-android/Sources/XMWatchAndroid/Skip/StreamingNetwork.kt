package xmwatch.android

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities

// Sample the default route at playback preparation, including VPN transports.
// Metered Wi-Fi is still Wi-Fi. Unknown routes keep the non-cellular choice.
object StreamingNetwork {
    fun isCellular(context: Context): Boolean {
        val manager = context.getSystemService(ConnectivityManager::class.java) ?: return false
        val network = manager.activeNetwork ?: return false
        val caps = manager.getNetworkCapabilities(network) ?: return false
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }
}
