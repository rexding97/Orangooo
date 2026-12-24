package cn.rexding.tuantuan.p2p

import android.content.Context
import android.content.SharedPreferences

/** 开机启动时 Dart 还没运行，所以这两个开关在原生侧另存一份。 */
internal class P2pPrefs(context: Context) {
    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences("p2p_service", Context.MODE_PRIVATE)

    val keepAlive: Boolean get() = prefs.getBoolean("keep_alive", false)
    val startOnBoot: Boolean get() = prefs.getBoolean("start_on_boot", false)
    val askedNotification: Boolean get() = prefs.getBoolean("asked_notification", false)

    fun save(keepAlive: Boolean, startOnBoot: Boolean) {
        prefs.edit()
            .putBoolean("keep_alive", keepAlive)
            .putBoolean("start_on_boot", startOnBoot)
            .apply()
    }

    fun markAskedNotification() {
        prefs.edit().putBoolean("asked_notification", true).apply()
    }
}
