package xyz.block.buzz.mobile

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Answers whether the user asked Android to use less data: Data Saver on a
 * metered network, unless they exempted Buzz, or a Wi-Fi network they marked
 * metered. Android counts all cellular as metered, so cellular alone doesn't
 * count.
 */
internal class DataSaverPlugin(context: Context, messenger: BinaryMessenger) {
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val channel = MethodChannel(messenger, "buzz/data_saver")

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "isOn") result.success(isOn()) else result.notImplemented()
        }
    }

    private fun isOn(): Boolean {
        val manager = connectivity ?: return true
        if (manager.restrictBackgroundStatus ==
            ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED
        ) {
            return manager.isActiveNetworkMetered
        }
        val capabilities = manager.getNetworkCapabilities(manager.activeNetwork) ?: return false
        return !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
            !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
    }

    fun dispose() { channel.setMethodCallHandler(null) }
}
