package cn.rexding.tuantuan

/** 认系统设置里的无障碍名单。不碰安卓的类，方便单独测。 */
object AccessibilityNames {
    /** 系统存的是 `包名/类名:包名/类名`，类名可以省掉包名只写 `.类名`。认不出的跳过。 */
    fun parse(flat: String): List<Pair<String, String>> = flat.split(':').mapNotNull { one ->
        val at = one.indexOf('/')
        if (at <= 0 || at + 1 >= one.length) return@mapNotNull null
        val pkg = one.substring(0, at)
        val cls = one.substring(at + 1)
        pkg to if (cls.startsWith(".")) pkg + cls else cls
    }

    /** 开着的里面有没有别的安装包带的同一个服务：换包名前的旧版和新版在系统里名字一样。 */
    fun otherEdition(on: List<Pair<String, String>>, myPackage: String, serviceClass: String): Boolean =
        on.any { (pkg, cls) -> cls == serviceClass && pkg != myPackage }

    /**
     * 系统记的「受限制的设置」：0 是放行了；2 是限制着；1 是限制着、用户已经碰过一次壁，这时应用信息里才有放行的入口。
     * 3 是系统没单独记，各版本算法不一样，说不准。
     */
    fun restricted(mode: Int): Boolean? = when (mode) {
        0 -> false
        1, 2 -> true
        else -> null
    }
}
