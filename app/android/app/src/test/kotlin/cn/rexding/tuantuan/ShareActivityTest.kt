package cn.rexding.tuantuan

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ShareActivityTest {
    private fun ok(scheme: String?, authority: String?) =
        ShareActivity.acceptable(scheme, authority, "cn.rexding.tuantuan")

    @Test
    fun `别的应用给的图片可以收`() {
        assertTrue(ok("content", "media"))
        assertTrue(ok("content", "com.tencent.mm.external.fileprovider"))
        assertTrue(ok("content", "10@media"))
    }

    @Test
    fun `不替别人读自己的私有文件`() {
        assertFalse(ok("file", ""))
        assertFalse(ok("file", null))
        assertFalse(ok(null, null))
        assertFalse(ok("content", null))
        assertFalse(ok("content", "cn.rexding.tuantuan.flutter.image_provider"))
        assertFalse(ok("content", "0@cn.rexding.tuantuan.flutter.image_provider"))
        assertFalse(ok("http", "example.com"))
    }
}
