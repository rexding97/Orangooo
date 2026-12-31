package cn.rexding.tuantuan

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FrontAppTest {
    private val wx = "com.tencent.mm"
    private fun stays(active: String?, vararg windows: ScreenWindow) =
        FrontApp.stays(wx, active, "cn.rexding.orangooo") { windows.toList() }

    private fun app(pkg: String?, active: Boolean = false, small: Boolean = false) = ScreenWindow(pkg, true, active, small)
    private fun floating(pkg: String) = ScreenWindow(pkg, false, true, true)

    @Test
    fun `当前窗口就是它或正在切换`() {
        assertTrue(stays(wx))
        assertTrue(stays(null))
    }

    @Test
    fun `悬浮窗或小窗拿着焦点时，下面的应用没有切走`() {
        assertTrue(stays("com.example.sidebar", floating("com.example.sidebar"), app(wx)))
        assertTrue(stays("com.example.sidebar", floating("com.example.sidebar"), app(null)))
        assertTrue(stays("com.example.chat", app("com.example.chat", active = true, small = true), app(wx)))
    }

    @Test
    fun `真的切到别处就不算`() {
        assertFalse(stays("com.example.home", app("com.example.home", active = true), app(wx)))
        assertFalse(stays("com.example.sidebar", floating("com.example.sidebar"), app("com.example.home")))
        assertFalse(stays("com.android.systemui", app(wx)))
        assertFalse(stays("cn.rexding.orangooo", app(wx)))
        assertFalse(stays("com.example.sidebar"))
    }
}
