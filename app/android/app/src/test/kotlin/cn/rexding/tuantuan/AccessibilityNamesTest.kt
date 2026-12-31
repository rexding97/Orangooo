package cn.rexding.tuantuan

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AccessibilityNamesTest {
    private val service = "cn.rexding.tuantuan.AutoBillAccessibilityService"
    private val newOne = "cn.rexding.orangooo/$service"
    private val oldOne = "cn.rexding.tuantuan/$service"

    @Test
    fun readsTheListTheSystemKeeps() {
        assertEquals(
            listOf("cn.rexding.orangooo" to service, "com.example.reader" to "com.example.reader.Talk"),
            AccessibilityNames.parse("$newOne:com.example.reader/.Talk"),
        )
    }

    @Test
    fun skipsWhatItCannotRead() {
        assertEquals(emptyList<Pair<String, String>>(), AccessibilityNames.parse(""))
        assertEquals(listOf("a.b" to "a.b.C"), AccessibilityNames.parse("x:/y:z/:a.b/.C"))
    }

    /** 换包名后新旧两个橙团并排装着，系统的无障碍名单里两个名字一样。 */
    @Test
    fun noticesTheOldEditionIsTheOneSwitchedOn() {
        fun other(flat: String, me: String) = AccessibilityNames.otherEdition(AccessibilityNames.parse(flat), me, service)
        assertTrue(other(oldOne, "cn.rexding.orangooo"))
        assertTrue(other("$oldOne:$newOne", "cn.rexding.orangooo"))
        assertFalse(other(newOne, "cn.rexding.orangooo"))
        assertFalse(other("com.example.reader/.Talk", "cn.rexding.orangooo"))
        // 旧版自己看：开着的是新版，也算开错了。
        assertTrue(other(newOne, "cn.rexding.tuantuan"))
    }

    @Test
    fun onlyCallsItRestrictedWhenTheSystemSaysSo() {
        assertEquals(false, AccessibilityNames.restricted(0))
        assertEquals(true, AccessibilityNames.restricted(1))
        assertEquals(true, AccessibilityNames.restricted(2))
        assertNull(AccessibilityNames.restricted(3))
        assertNull(AccessibilityNames.restricted(99))
    }
}
