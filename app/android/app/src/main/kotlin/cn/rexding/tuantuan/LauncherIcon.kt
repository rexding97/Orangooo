package cn.rexding.tuantuan

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager

/**
 * 桌面图标：每个图标是 AndroidManifest 里的一个入口别名，同一时间只开一个。
 *
 * 默认那个别名叫 `.MainActivity`，是换图标功能之前的入口名：老用户升级后桌面上的图标才不会消失。
 *
 * 关掉打开 App 时用的那个入口，系统会把界面一起关掉，所以先记着，等用户离开 App 再换。
 */
object LauncherIcon {
    private val aliases = linkedMapOf(
        "default" to "MainActivity",
        "night" to "IconNight",
        "line" to "IconLine",
        "book" to "IconBook",
    )

    private fun component(context: Context, icon: String) =
        ComponentName(context.packageName, "cn.rexding.tuantuan.${aliases.getValue(icon)}")

    private var pending: String? = null

    fun current(context: Context): String = pending ?: installed(context)

    private fun installed(context: Context): String =
        aliases.keys.firstOrNull {
            it != "default" && context.packageManager.getComponentEnabledSetting(component(context, it)) ==
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
        } ?: "default"

    fun set(context: Context, icon: String): String {
        if (icon in aliases) pending = icon
        return current(context)
    }

    /** 界面不在前台了，换上选好的图标。 */
    fun apply(context: Context) {
        val icon = pending ?: return
        pending = null
        if (icon == installed(context)) return
        // 先开新的再关旧的，中间不能一个入口都没有。
        for (name in listOf(icon) + (aliases.keys - icon)) {
            val state = when {
                name != icon -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                name == "default" -> PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
                else -> PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            }
            context.packageManager.setComponentEnabledSetting(component(context, name), state, PackageManager.DONT_KILL_APP)
        }
    }
}
