package cn.rexding.tuantuan.ocr

import java.io.File
import java.nio.ByteBuffer
import org.junit.Assume.assumeTrue
import org.junit.Test

/** 宽、高各 4 字节，后面是 ARGB；测试环境没有图片解码，先由外面转好。 */
class RawImage(bytes: ByteArray) : OcrPixels {
    private val buffer = ByteBuffer.wrap(bytes)
    override val width = buffer.getInt()
    override val height = buffer.getInt()
    private val pixels = IntArray(width * height).also { buffer.asIntBuffer().get(it) }

    override fun read(x: Int, y: Int, w: Int, h: Int, out: IntArray) {
        for (r in 0 until h) pixels.copyInto(out, r * w, (y + r) * width + x, (y + r) * width + x + w)
    }
}

fun testEngine(): OcrEngine {
    val dir = File("src/main/assets/ocr")
    return OcrEngine(File(dir, "det.onnx").readBytes(), File(dir, "rec.onnx").readBytes())
}

/** 在电脑上用自己的截图测准确率，平时不跑：OCR_SAMPLES=放 .raw 的目录，结果写在每张图旁边的 .txt。 */
class OcrSamplesTest {
    @Test
    fun samples() {
        val dir = System.getenv("OCR_SAMPLES").orEmpty()
        assumeTrue(dir.isNotEmpty())
        val widths = System.getenv("OCR_DET_WIDTHS").orEmpty().ifEmpty { "${OcrEngine.DET_WIDTH}" }.split(",").map { it.toInt() }
        val files = File(dir).listFiles { f -> f.extension == "raw" }!!.sorted()
        testEngine().use { engine ->
            for (w in widths) {
                var ms = 0L
                for (f in files) {
                    val image = RawImage(f.readBytes())
                    val start = System.nanoTime()
                    val rows = engine.recognize(image, w)
                    ms += (System.nanoTime() - start) / 1_000_000
                    File(dir, "${f.nameWithoutExtension}.$w.txt")
                        .writeText(rows.joinToString("\n") { "${it.left},${it.top},${it.right},${it.bottom}\t${it.text}" })
                }
                File(dir, "time.$w").writeText("${files.size} 张，平均 ${ms / files.size} ms")
            }
        }
    }
}
