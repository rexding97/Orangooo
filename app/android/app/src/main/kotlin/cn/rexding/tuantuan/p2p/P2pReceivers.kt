package cn.rexding.tuantuan.p2p

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** 开机或更新 App 之后恢复后台常驻。系统允许在这两个广播里启动 connectedDevice 前台服务。 */
class P2pBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val prefs = P2pPrefs(context)
        if (!prefs.keepAlive) return
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED -> if (prefs.startOnBoot) P2pService.start(context)
            Intent.ACTION_MY_PACKAGE_REPLACED -> P2pService.start(context)
        }
    }
}

/** 后台心跳闹钟。进程被系统杀掉后闹钟还在，正好借它把服务拉起来。 */
class P2pHeartbeatReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!P2pService.onHeartbeatAlarm() && P2pPrefs(context).keepAlive) P2pService.start(context)
    }
}
