package cn.rexding.tuantuan

import org.junit.Assert.assertEquals
import org.junit.Test

class LogRingTest {
    @Test
    fun `连着重复的合成一条，换了别的再另起`() {
        val ring = LogRing(10)
        ring.add("1", "没弹")
        ring.add("2", "没弹")
        ring.add("3", "认字 20 字", "认字")
        ring.add("4", "认字 21 字", "认字")
        ring.add("5", "没弹")
        assertEquals(listOf("1 没弹（到 2 共 2 次）", "3 认字 21 字（到 4 共 2 次）", "5 没弹"), ring.lines())
    }

    @Test
    fun `只留最近的，先丢上次运行留下的`() {
        val ring = LogRing(3)
        ring.restore(listOf("a", "b", "", "c", "d"))
        assertEquals(listOf("b", "c", "d"), ring.lines())
        ring.add("1", "x")
        ring.add("2", "y")
        assertEquals(listOf("d", "1 x", "2 y"), ring.lines())
        ring.add("3", "z")
        ring.add("4", "w")
        assertEquals(listOf("2 y", "3 z", "4 w"), ring.lines())
        ring.clear()
        assertEquals(emptyList<String>(), ring.lines())
    }
}
