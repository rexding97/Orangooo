package cn.rexding.tuantuan.ocr

import java.util.zip.GZIPInputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class OcrEngineTest {
    /** 画出来的假账单，没有真实信息。 */
    private val bill = RawImage(
        GZIPInputStream(javaClass.getResourceAsStream("/fake_bill.raw.gz")!!).use { it.readBytes() },
    )

    @Test
    fun `假账单每个数都认对，标签和金额在同一行`(): Unit = testEngine().use { engine ->
        assertEquals(
            listOf(
                "订单详情", "示例咖啡旗舰店", "生椰拿铁大杯 ¥19.90", "商品总价 ¥19.90",
                "平台优惠 -¥4.05", "实付款 ¥15.85", "支付方式 微信支付", "下单时间 2026-12-01 08:30:15",
            ),
            engine.recognize(bill).map { it.text },
        )
    }

    @Test
    fun `长图切段后结果和位置都对`(): Unit = testEngine().use { engine ->
        val times = 4
        val long = object : OcrPixels {
            override val width = bill.width
            override val height = bill.height * times
            override fun read(x: Int, y: Int, w: Int, h: Int, out: IntArray) {
                val row = IntArray(w)
                for (r in 0 until h) {
                    bill.read(x, (y + r) % bill.height, w, 1, row)
                    row.copyInto(out, r * w)
                }
            }
        }
        val one = engine.recognize(bill)
        val rows = engine.recognize(long)
        assertEquals((1..times).flatMap { one.map { r -> r.text } }, rows.map { it.text })
        val paid = rows.filter { it.text.startsWith("实付款") }
        paid.zipWithNext { a, b -> assertTrue(kotlin.math.abs(b.top - a.top - bill.height) < 12) }
    }

    @Test
    fun `五千万像素的图一次只读一行，不会一口气要上百 MB`(): Unit = testEngine().use { engine ->
        var most = 0
        val by = 6120 / bill.width + 1
        val big = object : OcrPixels {
            override val width = bill.width * by
            override val height = bill.height * by
            private val row = IntArray(bill.width)
            override fun read(x: Int, y: Int, w: Int, h: Int, out: IntArray) {
                most = maxOf(most, w * h)
                for (r in 0 until h) {
                    bill.read(0, (y + r) / by, bill.width, 1, row)
                    for (i in 0 until w) out[r * w + i] = row[(x + i) / by]
                }
            }
        }
        assertEquals(1, engine.recognize(big).count { it.text == "实付款 ¥15.85" })
        assertTrue("$most", most <= big.width)
    }

    /** 1.29 起的 ONNX Runtime 自带联网统计，和「认字不联网」的承诺冲突。 */
    @Test
    fun `认字库不带联网统计`() {
        for (name in listOf("ai.onnxruntime.TelemetryInitializer", "ai.onnxruntime.telemetry.HttpClient")) {
            assertTrue(name, runCatching { Class.forName(name, false, javaClass.classLoader) }.isFailure)
        }
    }

    @Test
    fun `空白图和很小的图不出错`(): Unit = testEngine().use { engine ->
        for ((w, h) in listOf(1080 to 2400, 10 to 10, 3000 to 40)) {
            val blank = object : OcrPixels {
                override val width = w
                override val height = h
                override fun read(x: Int, y: Int, w: Int, h: Int, out: IntArray) = out.fill(-1)
            }
            assertTrue(engine.recognize(blank).isEmpty())
        }
    }
}
