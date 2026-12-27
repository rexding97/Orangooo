package cn.rexding.tuantuan.ocr

import java.util.zip.GZIPInputStream
import org.junit.Assert.assertEquals
import org.junit.Test

class OcrRecoveryTest {
    @Test
    fun interruptedReadDoesNotPolluteNextBill(): Unit = testEngine().use { engine ->
        val bill = RawImage(
            GZIPInputStream(javaClass.getResourceAsStream("/fake_bill.raw.gz")!!).use { it.readBytes() },
        )
        val interrupted = object : OcrPixels by bill {
            override fun read(x: Int, y: Int, w: Int, h: Int, out: IntArray) {
                error("interrupted read")
            }
        }
        repeat(3) {
            val failure = runCatching { engine.recognize(interrupted) }.exceptionOrNull()
            assertEquals("interrupted read", failure?.message)
            val rows = engine.recognize(bill)
            assertEquals(8, rows.size)
            assertEquals(1, rows.count { it.text == "实付款 ¥15.85" })
        }
    }
}
