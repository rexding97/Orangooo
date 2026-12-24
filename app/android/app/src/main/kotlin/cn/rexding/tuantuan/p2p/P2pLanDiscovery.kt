package cn.rexding.tuantuan.p2p

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import java.net.Inet4Address
import java.net.InetAddress

/**
 * 同一 Wi-Fi 里互相发现。广播内容只有每次启动更换的随机标识和端口，
 * 看不出是谁、是什么账本。
 *
 * 系统在自己的线程里回调，这里全部转到主线程，状态只在主线程读写。
 */
internal class P2pLanDiscovery(
    private val context: Context,
    private val main: Handler,
    private val onEvent: (Map<String, Any>) -> Unit,
) {
    companion object {
        private const val SERVICE_TYPE = "_mikanoo._tcp"
        private const val MAX_QUEUE = 64
    }

    private val manager = context.getSystemService(Context.NSD_SERVICE) as? NsdManager
    private var registration: NsdManager.RegistrationListener? = null
    private var discovery: NsdManager.DiscoveryListener? = null
    private var multicast: WifiManager.MulticastLock? = null
    private var ownName = ""

    /** 每次启动加一，用来丢掉上一轮迟到的回调。 */
    private var round = 0
    private val queue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    /** 系统没有这个功能时返回 false。 */
    fun start(id: String, port: Int): Boolean {
        val nsd = manager ?: return false
        stop()
        val current = ++round
        ownName = id
        acquireMulticast()
        val info = NsdServiceInfo().apply {
            serviceName = id
            serviceType = SERVICE_TYPE
            setPort(port)
        }
        val register = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {
                // 重名时系统会改名，以实际的为准，免得把自己当成别人。
                val name = info.serviceName ?: return
                main.post { if (round == current) ownName = name }
            }

            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) = Unit
            override fun onServiceUnregistered(info: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) = Unit
        }
        val discover = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(type: String) = Unit
            override fun onDiscoveryStopped(type: String) = Unit
            override fun onStopDiscoveryFailed(type: String, errorCode: Int) = Unit

            override fun onStartDiscoveryFailed(type: String, errorCode: Int) {
                // 没启动成功的不能再去停止，否则会抛异常。
                main.post { if (round == current) discovery = null }
            }

            override fun onServiceFound(info: NsdServiceInfo) {
                main.post {
                    if (round != current || info.serviceName == ownName) return@post
                    if (queue.size < MAX_QUEUE) queue.addLast(info)
                    resolveNext(nsd, current)
                }
            }

            override fun onServiceLost(info: NsdServiceInfo) {
                val name = info.serviceName ?: return
                main.post {
                    if (round != current) return@post
                    queue.removeAll { it.serviceName == name }
                    onEvent(mapOf("type" to "lan_lost", "id" to name))
                }
            }
        }
        return try {
            nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, register)
            registration = register
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discover)
            discovery = discover
            true
        } catch (_: RuntimeException) {
            stop()
            false
        }
    }

    fun stop() {
        round++
        queue.clear()
        resolving = false
        val nsd = manager
        registration?.let { quietly { nsd?.unregisterService(it) } }
        registration = null
        discovery?.let { quietly { nsd?.stopServiceDiscovery(it) } }
        discovery = null
        multicast?.let { quietly { if (it.isHeld) it.release() } }
        multicast = null
    }

    /** 监听器可能已被系统注销，此时停止会抛异常，忽略即可。 */
    private inline fun quietly(action: () -> Unit) {
        try {
            action()
        } catch (_: RuntimeException) {
        }
    }

    /** 不少机型默认丢弃组播包，发现期间要先占住这个锁。 */
    private fun acquireMulticast() {
        quietly {
            val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            multicast = wifi?.createMulticastLock("chengtuan-p2p")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }
    }

    /** 旧系统同一时刻只能解析一个，排队逐个来。 */
    private fun resolveNext(nsd: NsdManager, current: Int) {
        if (resolving || round != current) return
        val info = queue.removeFirstOrNull() ?: return
        resolving = true
        val listener = object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) = finish(null)
            override fun onServiceResolved(info: NsdServiceInfo) = finish(info)

            private fun finish(resolved: NsdServiceInfo?) {
                main.post {
                    if (round != current) return@post
                    resolving = false
                    resolved?.let(::report)
                    resolveNext(nsd, current)
                }
            }
        }
        try {
            @Suppress("DEPRECATION")
            nsd.resolveService(info, listener)
        } catch (_: RuntimeException) {
            resolving = false
        }
    }

    private fun report(info: NsdServiceInfo) {
        val hosts = addressesOf(info).filterIsInstance<Inet4Address>().mapNotNull { it.hostAddress }
        val name = info.serviceName ?: return
        if (hosts.isEmpty()) return
        onEvent(mapOf("type" to "lan_found", "id" to name, "hosts" to hosts, "port" to info.port))
    }

    private fun addressesOf(info: NsdServiceInfo): List<InetAddress> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return info.hostAddresses
        @Suppress("DEPRECATION")
        return listOfNotNull(info.host)
    }
}
