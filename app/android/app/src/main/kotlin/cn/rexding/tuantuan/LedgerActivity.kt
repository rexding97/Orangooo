package cn.rexding.tuantuan

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/** 只负责显示界面；引擎和原生功能都归 [ChengtuanApplication]，关掉界面后继续运行。 */
class LedgerActivity : FlutterActivity() {
    companion object {
        const val ACTION_SCREENSHOT_CAPTURE = "cn.rexding.chengtuan.ACTION_SCREENSHOT_CAPTURE"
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
        }
        preferHighestRefreshRate()
    }

    override fun onStart() {
        super.onStart()
        AutoBillAccessibilityService.setAppVisible(true)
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
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action == ACTION_SCREENSHOT_CAPTURE) host.channels.notifyCaptureReady()
    }
}
