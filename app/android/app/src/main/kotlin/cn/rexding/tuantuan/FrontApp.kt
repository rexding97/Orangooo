package cn.rexding.tuantuan

/** 屏幕上的一个窗口。[pkg] 读不出来时是空的；[app] 是普通应用的窗口；[small] 是没占满屏幕的小窗。 */
class ScreenWindow(val pkg: String?, val app: Boolean, val active: Boolean, val small: Boolean)

object FrontApp {
    /**
     * [pkg] 是不是还在前面。系统说的「当前窗口」是拿着焦点的那个，侧边栏、悬浮窗、小窗也会拿走焦点，
     * 这时下面的应用并没有切走，不能只看 [active]（当前窗口是哪个应用的，空的是正在切换）。
     */
    fun stays(pkg: String, active: String?, own: String, windows: () -> List<ScreenWindow>): Boolean {
        if (active == null || active == pkg) return true
        if (active == own || active == "com.android.systemui") return false
        val all = windows()
        // 前面是占满屏幕的另一个应用（包括桌面），才是真的切走了。
        if (all.any { it.active && it.app && !it.small }) return false
        return all.any { it.app && (it.pkg == null && !it.active || it.pkg == pkg) }
    }
}
