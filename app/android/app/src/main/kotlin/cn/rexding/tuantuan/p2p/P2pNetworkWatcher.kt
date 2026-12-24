package cn.rexding.tuantuan.p2p

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler

/** 监听默认网络。换了网络、断网、计费属性变化时通知一次；信号强弱变化不通知。 */
internal class P2pNetworkWatcher(
    context: Context,
    private val main: Handler,
    private val onChange: (Map<String, Any>) -> Unit,
) {
    private data class Snapshot(
        val network: Network?,
        val connected: Boolean,
        val wifi: Boolean,
        val metered: Boolean,
    ) {
        fun toMap(): Map<String, Any> =
            mapOf("connected" to connected, "wifi" to wifi, "metered" to metered)
    }

    private val manager =
        context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var last: Snapshot? = null

    fun current(): Map<String, Any> {
        val network = manager.activeNetwork
        return snapshot(network, network?.let(manager::getNetworkCapabilities)).toMap()
    }

    private fun snapshot(network: Network?, caps: NetworkCapabilities?) = Snapshot(
        network = network,
        connected = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true ||
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true,
        wifi = caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true ||
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true,
        metered = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) != true,
    )

    fun start() {
        if (callback != null) return
        val created = object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) =
                report(snapshot(network, caps))

            override fun onLost(network: Network) = report(snapshot(null, null))
        }
        try {
            manager.registerDefaultNetworkCallback(created)
            callback = created
        } catch (_: RuntimeException) {
            // 系统限制每个应用的回调数量；拿不到通知时，靠回到前台和定时同步兜底。
        }
    }

    fun stop() {
        callback?.let(manager::unregisterNetworkCallback)
        callback = null
        last = null
    }

    /** 系统在自己的线程里回调，转到主线程再处理。 */
    private fun report(next: Snapshot) {
        main.post {
            if (callback == null || next == last) return@post
            last = next
            onChange(next.toMap())
        }
    }
}
