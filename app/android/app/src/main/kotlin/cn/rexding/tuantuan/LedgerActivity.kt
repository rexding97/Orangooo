package cn.rexding.tuantuan

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.widget.Toast
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/** 只负责显示界面；引擎和原生功能都归 [ChengtuanApplication]，关掉界面后继续运行。 */
class LedgerActivity : FlutterActivity() {
    companion object {
        const val ACTION_SCREENSHOT_CAPTURE = "cn.rexding.chengtuan.ACTION_SCREENSHOT_CAPTURE"

        /** 从下拉开关来的，但截屏记账还没打开。 */
        const val EXTRA_CAPTURE_OFF = "capture_off"

        /** 从下拉开关来的，开着截屏记账但无障碍服务没在运行。 */
        const val EXTRA_CAPTURE_STOPPED = "capture_stopped"

        /** 独立包名的新版叫旧版打开迁移页。 */
        const val ACTION_START_MIGRATION = "cn.rexding.tuantuan.action.START_MIGRATION"
    }

    private val host: ChengtuanApplication
        get() = application as ChengtuanApplication

    /** 引擎由外部提供时，FlutterActivity 销毁界面不会销毁引擎，也不会重跑 Dart 入口。 */
    override fun provideFlutterEngine(context: Context): FlutterEngine = host.engine()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 全新打开的界面不会再收到上一个界面的选择结果。
        if (savedInstanceState == null) {
            host.channels.cancelPending()
            host.p2p.cancelPending()
            noteMigration(intent)
        }
        preferHighestRefreshRate()
    }

    override fun onStart() {
        super.onStart()
        AutoBillAccessibilityService.setAppVisible(true)
    }

    /** 界面到了前台再提示：没给通知权限时，后台弹的会被系统拦掉。 */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus) return
        val message = when {
            intent.getBooleanExtra(EXTRA_CAPTURE_STOPPED, false) -> "截屏记账被系统关掉了，到「我的 › 截屏记账」里重新打开无障碍"
            intent.getBooleanExtra(EXTRA_CAPTURE_OFF, false) -> "先在「我的 › 截屏记账」里打开"
            else -> return
        }
        intent.removeExtra(EXTRA_CAPTURE_STOPPED)
        intent.removeExtra(EXTRA_CAPTURE_OFF)
        Toast.makeText(this, message, Toast.LENGTH_LONG).show()
    }

    override fun onStop() {
        super.onStop()
        AutoBillAccessibilityService.setAppVisible(false)
        LauncherIcon.apply(this)
    }

    /**
     * 不少厂商系统默认把第三方 App 限在 60Hz；分辨率不变的前提下请求屏幕支持的最高刷新率，
     * 滑动和切页更顺。只是偏好设置，省电模式等情况下系统仍可以降下来。
     */
    private fun preferHighestRefreshRate() {
        @Suppress("DEPRECATION")
        val screen = windowManager.defaultDisplay ?: return
        val current = screen.mode
        val best = screen.supportedModes
            .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight }
            .maxByOrNull { it.refreshRate } ?: return
        window.attributes = window.attributes.apply { preferredDisplayModeId = best.modeId }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        host.channels.attach(this)
        host.p2p.attach(this)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        host.channels.detach(this)
        host.p2p.detach(this)
        super.cleanUpFlutterEngine(flutterEngine)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        host.channels.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        host.p2p.onRequestPermissionsResult(requestCode)
        host.channels.onRequestPermissionsResult(requestCode)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action == ACTION_SCREENSHOT_CAPTURE) host.channels.notifyCaptureReady()
        noteMigration(intent)
    }

    /** 先记下，界面到前台后 Dart 来取。从最近任务里重新打开时，系统会把旧的动作再发一遍，不算。 */
    private fun noteMigration(intent: Intent) {
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        when (intent.action) {
            ACTION_START_MIGRATION -> host.channels.migrationRequested = true
            PackageUpdate.ACTION_RECEIVE_MIGRATION -> {
                if (packageName != "cn.rexding.orangooo" || intent.type != PackageUpdate.MIGRATION_TYPE) return
                @Suppress("DEPRECATION")
                val uri = intent.getParcelableExtra<android.net.Uri>(Intent.EXTRA_STREAM) ?: return
                if (uri.scheme != "content" || uri.authority != "cn.rexding.tuantuan.packages" ||
                    uri.pathSegments.firstOrNull() != "migration") return
                host.channels.incomingMigration = uri
            }
        }
    }
}
