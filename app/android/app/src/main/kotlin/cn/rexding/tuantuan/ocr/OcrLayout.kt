package cn.rexding.tuantuan.ocr

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** 一段文字和它在原图里的位置（像素）。 */
data class OcrBox(
    val left: Int,
    val top: Int,
    val right: Int,
    val bottom: Int,
    val text: String = "",
    val score: Float = 0f,
) {
    val width get() = right - left
    val height get() = bottom - top

    fun scaled(by: Float) = if (by == 1f) this else copy(
        left = (left * by).roundToInt(),
        top = (top * by).roundToInt(),
        right = (right * by).roundToInt(),
        bottom = (bottom * by).roundToInt(),
    )
}

/** 图片像素；不直接依赖 Bitmap，电脑上也能跑同一份代码测准确率。 */
interface OcrPixels {
    val width: Int
    val height: Int

    /** 读一块 ARGB，写到 [out] 开头；[out] 可以比需要的大。 */
    fun read(x: Int, y: Int, w: Int, h: Int, out: IntArray)
}

/** 切段、排版这些和模型无关的部分。 */
object OcrLayout {
    /** 切段找不到空白时，两段重叠的高度。 */
    const val OVERLAP = 200

    /** 超过这么多像素的先缩小再读：原样读进来，5000 万像素的照片要 200 MB，转正时还要再来一份。 */
    private const val SHRINK_PIXELS = 24_000_000L

    /** 缩小后短边至少留这么多，是找字时宽度的两倍，小票上的小字不受影响。长截图短边小，不会被缩。 */
    private const val SHRINK_MIN_SIDE = OcrEngine.DET_WIDTH * 2

    /** 读图时按几分之一缩小，1 是不缩。 */
    fun shrinkBy(width: Int, height: Int): Int {
        var n = 1
        while (width.toLong() * height / (n * n) > SHRINK_PIXELS && min(width, height) / (n * 2) >= SHRINK_MIN_SIDE) n *= 2
        return n
    }

    /**
     * 长图切成几段，返回每段的起止行。优先切在空白处，不会切断字；
     * 往回找 [searchBack] 行还没有空白，就让两段重叠，之后去重。
     */
    fun slice(height: Int, maxHeight: Int, isBlank: (Int) -> Boolean): List<IntRange> {
        val out = mutableListOf<IntRange>()
        var top = 0
        while (height - top > maxHeight) {
            val end = top + maxHeight
            val cut = findGap(end, max(top + maxHeight / 2, end - maxHeight / 3), isBlank)
            if (cut != null) {
                out += top until cut
                top = cut
            } else {
                out += top until end
                top = end - min(OVERLAP, maxHeight / 4)
            }
        }
        out += top until height
        return out
    }

    /** 从下往上找连续 8 行空白，返回它的中间。 */
    private fun findGap(from: Int, to: Int, isBlank: (Int) -> Boolean): Int? {
        var run = 0
        for (y in from - 1 downTo to) {
            run = if (isBlank(y)) run + 1 else 0
            if (run >= 8) return y + 4
        }
        return null
    }

    /** 一行像素基本是同一个颜色（允许缓慢渐变），就当作空白。 */
    fun isFlat(row: IntArray, width: Int = row.size): Boolean {
        val step = max(1, width / 540)
        var prev = row[0]
        var i = step
        while (i < width) {
            val c = row[i]
            val d = abs((c shr 16 and 255) - (prev shr 16 and 255)) +
                abs((c shr 8 and 255) - (prev shr 8 and 255)) + abs((c and 255) - (prev and 255))
            if (d > 24) return false
            prev = c
            i += step
        }
        return true
    }

    /** 去掉重叠区域里重复认到的字，留面积大的（没被切断的那个）。 */
    fun dedupe(boxes: List<OcrBox>): List<OcrBox> {
        val kept = mutableListOf<OcrBox>()
        for (b in boxes.sortedByDescending { it.width * it.height }) {
            val dup = kept.any { k ->
                val w = min(k.right, b.right) - max(k.left, b.left)
                val h = min(k.bottom, b.bottom) - max(k.top, b.top)
                w > 0 && h > 0 && w.toLong() * h > b.width.toLong() * b.height * 0.6
            }
            if (!dup) kept += b
        }
        return kept
    }

    /**
     * 同一水平线上的字拼成一行，从上到下、从左到右排好，这样「实付款」和右边的金额在一行里。
     */
    fun rows(boxes: List<OcrBox>): List<OcrBox> {
        val rows = mutableListOf<MutableList<OcrBox>>()
        for (b in boxes.filter { it.text.isNotBlank() }.sortedBy { it.top + it.bottom }) {
            val row = rows.takeLast(4).lastOrNull { r -> r.all { sameLine(it, b) } }
            if (row != null) row += b else rows += mutableListOf(b)
        }
        return rows.sortedBy { r -> r.minOf { it.top } }.map { r ->
            r.sortBy { it.left }
            OcrBox(
                r.minOf { it.left }, r.minOf { it.top }, r.maxOf { it.right }, r.maxOf { it.bottom },
                r.joinToString(" ") { it.text.trim() },
                r.minOf { it.score },
            )
        }
    }

    /** 上下重叠超过较矮那个的六成，而且左右不重叠。 */
    private fun sameLine(a: OcrBox, b: OcrBox): Boolean {
        val v = min(a.bottom, b.bottom) - max(a.top, b.top)
        val h = min(a.right, b.right) - max(a.left, b.left)
        return v > min(a.height, b.height) * 0.6 && h < min(a.width, b.width) * 0.3
    }
}
