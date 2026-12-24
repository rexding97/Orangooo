package cn.rexding.tuantuan

import android.app.Application
import androidx.annotation.MainThread
import cn.rexding.tuantuan.p2p.P2pChannels
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * 持有全进程唯一的 Flutter 引擎。
 *
 * 界面和后台服务都从这里取，谁先用谁触发创建。只有一个 Dart 实例，
 * 才不会出现前台、后台两边同时打开同一个数据库。
 */
class ChengtuanApplication : Application() {
    private var engine: FlutterEngine? = null

    lateinit var channels: AppChannels
        private set
    lateinit var p2p: P2pChannels
        private set

    /** 用到才创建：无障碍服务单独拉起进程时，不必把整个 App 跑起来。 */
    @MainThread
    fun engine(): FlutterEngine {
        engine?.let { return it }
        // 这个构造方法会自动注册全部插件；没有界面也能用。
        val created = FlutterEngine(this)
        val messenger = created.dartExecutor.binaryMessenger
        channels = AppChannels(this, messenger)
        p2p = P2pChannels(this, messenger)
        engine = created
        created.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        return created
    }
}
