package cn.rexding.tuantuan.ocr

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OcrLayoutTest {
    private fun box(l: Int, t: Int, r: Int, b: Int, text: String = "字") = OcrBox(l, t, r, b, text, 1f)

    @Test
    fun `短图不切；长图切在空白处，首尾相接`() {
        assertEquals(listOf(0 until 900), OcrLayout.slice(900, 1000) { true })
        // 每 100 行里最后 20 行是空白。
        val s = OcrLayout.slice(5000, 1000) { it % 100 >= 80 }
        assertEquals(0, s.first().first)
        assertEquals(4999, s.last().last)
        s.zipWithNext { a, b ->
            assertEquals(a.last + 1, b.first)
            assertTrue(b.first % 100 >= 80)
        }
        assertTrue(s.all { it.last - it.first < 1000 })
    }

    @Test
    fun `找不到空白就重叠，不漏一行`() {
        val s = OcrLayout.slice(5000, 1000) { false }
        s.zipWithNext { a, b -> assertEquals(OcrLayout.OVERLAP, a.last + 1 - b.first) }
        assertEquals(4999, s.last().last)
    }

    @Test
    fun `重叠处认到两次只留完整的那个`() {
        val whole = box(0, 100, 200, 140)
        assertEquals(listOf(whole), OcrLayout.dedupe(listOf(box(0, 120, 200, 140), whole)))
        assertEquals(2, OcrLayout.dedupe(listOf(whole, box(0, 150, 200, 190))).size)
    }

    @Test
    fun `标签和右边的金额拼成一行，上下两行不拼`() {
        val rows = OcrLayout.rows(
            listOf(
                box(800, 102, 1000, 138, "¥23.50"),
                box(0, 100, 150, 140, "实付款"),
                box(0, 160, 300, 200, "支付方式"),
                box(800, 160, 1000, 200, "微信支付"),
                box(0, 60, 50, 90, " "),
            ),
        )
        assertEquals(listOf("实付款 ¥23.50", "支付方式 微信支付"), rows.map { it.text })
        assertEquals(1000, rows[0].right)
    }

    @Test
    fun `纯色和缓慢渐变算空白，有字不算`() {
        assertTrue(OcrLayout.isFlat(IntArray(1080) { 0xFFFFFF }))
        assertTrue(OcrLayout.isFlat(IntArray(1080) { it / 5 }))
        assertFalse(OcrLayout.isFlat(IntArray(1080) { if (it in 500..520) 0 else 0xFFFFFF }))
    }
}
