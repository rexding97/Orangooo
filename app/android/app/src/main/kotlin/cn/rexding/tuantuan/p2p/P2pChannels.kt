package cn.rexding.tuantuan.p2p

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Application
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/** 设备直连用到的原生功能，对应 Dart 侧的 P2pPlatform。跟着引擎走，没有界面也能用。 */
class P2pChannels(private val app: Application, messenger: BinaryMessenger) {
    companion object {
        private const val METHODS = "cn.rexding.chengtuan/p2p"
        private const val EVENTS = "cn.rexding.chengtuan/p2p_events"
        private const val REQUEST_NOTIFICATION = 4310
    }

    private val main = Handler(Looper.getMainLooper())
    private val prefs = P2pPrefs(app)
    private val network = P2pNetworkWatcher(app, main) { send(it + ("type" to "network")) }
    private val lan = P2pLanDiscovery(app, main) { send(it) }
    private var events: EventChannel.EventSink? = null
    private var activity: Activity? = null
    private var pendingPermission: MethodChannel.Result? = null

    init {
        EventChannel(messenger, EVENTS).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
                events = sink
                network.start()
            }

            override fun onCancel(arguments: Any?) {
                events = null
                network.stop()
            }
        })
        MethodChannel(messenger, METHODS).setMethodCallHandler { call, result ->
            when (call.method) {
                "networkState" -> result.success(network.current())
                "setKeepAlive" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    prefs.save(enabled, call.argument<Boolean>("startOnBoot") == true)
                    if (enabled) {
                        result.success(P2pService.start(app))
                    } else {
                        P2pService.stop(app)
                        result.success(false)
                    }
                }
                "setStatus" -> {
                    (call.arguments as? String)?.let(P2pService::setStatus)
                    result.success(null)
                }
                "notificationAllowed" -> result.success(notificationAllowed())
                "requestNotification" -> requestNotification(result)
                "batteryUnrestricted" -> result.success(batteryUnrestricted())
                "openBatterySettings" -> {
                    openBatterySettings()
                    result.success(null)
                }
                "openAutoStartSettings" -> {
                    openAutoStartSettings()
                    result.success(null)
                }
                "deviceModel" -> result.success(Build.MODEL)
                "startLan" -> {
                    val id = call.argument<String>("id")
                    val port = call.argument<Int>("port")
                    if (id.isNullOrEmpty() || port == null) {
                        result.error("bad_args", "参数不正确", null)
                    } else {
                        result.success(lan.start(id, port))
                    }
                }
                "stopLan" -> {
                    lan.stop()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun attach(host: Activity) {
        activity = host
    }

    fun detach(host: Activity) {
        if (activity !== host) return
        activity = null
        if (host.isFinishing) cancelPending()
    }

    fun cancelPending() {
        pendingPermission?.success(notificationAllowed())
        pendingPermission = null
    }

    fun sendHeartbeat() = send(mapOf("type" to "heartbeat"))

    /** 只在主线程调用。 */
    private fun send(event: Map<String, Any>) {
        events?.success(event)
    }

    // ---- 通知 ----

    private fun notificationAllowed(): Boolean =
        (app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .areNotificationsEnabled()

    private fun requestNotification(result: MethodChannel.Result) {
        if (notificationAllowed()) {
            result.success(true)
            return
        }
        val host = activity
        val permission = Manifest.permission.POST_NOTIFICATIONS
        // 拒绝过两次后系统不再弹窗，此时只能去设置页打开。
        val canAsk = host != null &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            host.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED &&
            (!prefs.askedNotification || host.shouldShowRequestPermissionRationale(permission))
        if (!canAsk) {
            openNotificationSettings()
            result.success(false)
            return
        }
        cancelPending()
        pendingPermission = result
        prefs.markAskedNotification()
        host.requestPermissions(arrayOf(permission), REQUEST_NOTIFICATION)
    }

    fun onRequestPermissionsResult(requestCode: Int) {
        if (requestCode == REQUEST_NOTIFICATION) cancelPending()
    }

    private fun openNotificationSettings() {
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, app.packageName)
        } else {
            appDetails()
        }
        if (!open(intent)) open(appDetails())
    }

    // ---- 省电与自启动 ----

    private fun batteryUnrestricted(): Boolean =
        (app.getSystemService(Context.POWER_SERVICE) as PowerManager)
            .isIgnoringBatteryOptimizations(app.packageName)

    /** App 不上架应用商店；后台联网是用户主动开启的功能，直接请求加入白名单最省事。 */
    @SuppressLint("BatteryLife")
    private fun openBatterySettings() {
        val request = Intent(
            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.parse("package:${app.packageName}"),
        )
        // 已经在白名单里时上面的页面不会显示，改开列表页让用户能看到状态。
        if (!batteryUnrestricted() && open(request)) return
        if (!open(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))) open(appDetails())
    }

    /** 各家系统的自启动管理页没有公开入口，逐个尝试，都没有就打开应用详情页。 */
    private fun openAutoStartSettings() {
        val pages = listOf(
            "com.miui.securitycenter" to
                "com.miui.permcenter.autostart.AutoStartManagementActivity",
            "com.huawei.systemmanager" to
                "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            "com.hihonor.systemmanager" to
                "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            "com.coloros.safecenter" to
                "com.coloros.safecenter.permission.startup.StartupAppListActivity",
            "com.oplus.safecenter" to
                "com.oplus.safecenter.permission.startup.StartupAppListActivity",
            "com.vivo.permissionmanager" to
                "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
        )
        for ((pkg, page) in pages) {
            if (open(Intent().setComponent(ComponentName(pkg, page)))) return
        }
        open(appDetails())
    }

    private fun appDetails() = Intent(
        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        Uri.parse("package:${app.packageName}"),
    )

    private fun open(intent: Intent): Boolean = try {
        app.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    }
}
