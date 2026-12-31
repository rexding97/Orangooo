package cn.rexding.tuantuan.ocr

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * PP-OCRv6 中文识别：先在缩小的图上找字，再回原图裁字来认。只用 CPU，图片不出手机。
 *
 * 只按水平文字处理：来源是手机截图。不是线程安全的，调用方排队使用。
 */
class OcrEngine(
    det: ByteArray,
    rec: ByteArray,
    threads: Int = 4,
    private val sliceHeight: Int = DET_MAX_HEIGHT,
    arena: Boolean = true,
) : AutoCloseable {
    private val env = OrtEnvironment.getEnvironment()
    private val options = OrtSession.SessionOptions().apply {
        setIntraOpNumThreads(threads)
        setInterOpNumThreads(1)
        // 尺寸每次都不一样，按形状预排没有用；但要用固定内存池：零散申请的大块内存，
        // 有的手机系统迟迟不收，会攒到几百 MB。引擎关掉时整池归还。
        setMemoryPatternOptimization(false)
        setCPUArenaAllocator(arena)
    }
    private val detSession = env.createSession(det, options)
    private val recSession = env.createSession(rec, options)

    /** 0 是「没有字」，最后一个是空格，中间是模型自带的字表。 */
    private val chars: List<String> =
        listOf("") + recSession.metadata.customMetadata.getValue("character").split("\n") + " "

    // 模型的输入输出反复用同几块内存。每行字都新开的话，一张图要申请上百 MB，全等系统回收，
    // 内存大的手机会攒到几百 MB。
    private var source = IntArray(0)
    private val scaler = OcrScaler()
    private var pixels = FloatArray(0)
    private var prob = FloatArray(0)
    private var stack = IntArray(0)
    private var inBuffer = direct(0)
    private var outBuffer = direct(0)

    private fun direct(n: Int): FloatBuffer =
        ByteBuffer.allocateDirect(n * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()

    private fun read(image: OcrPixels, x: Int, y: Int, w: Int, h: Int): IntArray {
        if (source.size < w * h) source = IntArray(w * h)
        image.read(x, y, w, h, source)
        return source
    }

    /** 至少 [n] 个数的空白输入。 */
    private fun blank(n: Int): FloatArray {
        if (pixels.size < n) pixels = FloatArray(n) else pixels.fill(0f, 0, n)
        return pixels
    }

    /** 用 [pixels] 里的图跑一遍模型，结果在返回的缓冲里，下次调用就被覆盖。 */
    private fun run(session: OrtSession, w: Int, h: Int, outShape: LongArray): FloatBuffer {
        val n = 3 * w * h
        if (inBuffer.capacity() < n) inBuffer = direct(n)
        inBuffer.clear()
        inBuffer.put(pixels, 0, n).flip()
        val m = outShape.fold(1L) { a, b -> a * b }.toInt()
        if (outBuffer.capacity() < m) outBuffer = direct(m)
        outBuffer.clear().limit(m)
        OnnxTensor.createTensor(env, inBuffer, longArrayOf(1, 3, h.toLong(), w.toLong())).use { x ->
            OnnxTensor.createTensor(env, outBuffer, outShape).use { y ->
                session.run(mapOf("x" to x), mapOf(OUTPUT to y)).close()
            }
        }
        outBuffer.rewind()
        return outBuffer
    }

    override fun close() {
        recSession.close()
        detSession.close()
        options.close()
    }

    /** 认出图里的字，每个元素是一整行。[detWidth] 是找字时图片缩到的宽度。 */
    fun recognize(image: OcrPixels, detWidth: Int = DET_WIDTH): List<OcrBox> {
        val scale = min(1f, detWidth.toFloat() / min(image.width, image.height))
        val maxHeight = max((sliceHeight / scale).toInt(), 64)
        val boxes = mutableListOf<OcrBox>()
        val slices = OcrLayout.slice(image.height, maxHeight) { y ->
            OcrLayout.isFlat(read(image, 0, y, image.width, 1), image.width)
        }
        for (range in slices) {
            for (b in detect(image, range.first, range.last - range.first + 1, scale)) {
                boxes += b
            }
        }
        return OcrLayout.rows(OcrLayout.dedupe(boxes).mapNotNull { read(image, it) })
    }

    private fun detect(image: OcrPixels, top: Int, height: Int, scale: Float): List<OcrBox> {
        val w = max(32, (image.width * scale / 32).roundToInt() * 32)
        val h = max(32, (height * scale / 32).roundToInt() * 32)
        scaler.resize(image, 0, top, image.width, height, w, h, blank(3 * w * h), w)
        if (prob.size < w * h) {
            prob = FloatArray(w * h)
            stack = IntArray(w * h)
        }
        run(detSession, w, h, longArrayOf(1, 1, h.toLong(), w.toLong())).get(prob, 0, w * h)
        val sx = image.width.toFloat() / w
        val sy = height.toFloat() / h
        return textBoxes(prob, w, h, stack).map { b ->
            OcrBox(
                (b[0] * sx).toInt().coerceIn(0, image.width - 1),
                top + (b[1] * sy).toInt().coerceIn(0, height - 1),
                ceil(b[2] * sx).toInt().coerceIn(1, image.width),
                top + ceil(b[3] * sy).toInt().coerceIn(1, height),
            )
        }.filter { it.width > 3 && it.height > 3 }
    }

    private fun read(image: OcrPixels, box: OcrBox): OcrBox? {
        val h = REC_HEIGHT
        val textWidth = ceil(h * box.width.toFloat() / box.height).toInt().coerceIn(1, REC_MAX_WIDTH)
        // 宽度取 8 的倍数，模型每 8 个像素给出一个字的位置。
        val w = (max(textWidth, REC_MIN_WIDTH) + 7) / 8 * 8
        scaler.resize(image, box.left, box.top, box.width, box.height, textWidth, h, blank(3 * w * h), w)
        val steps = w / 8
        val out = run(recSession, w, h, longArrayOf(1, steps.toLong(), chars.size.toLong()))
        val (text, score) = decode(out, steps, chars.size)
        return if (text.isBlank() || score < MIN_SCORE) null else box.copy(text = text, score = score)
    }

    private var row = FloatArray(0)

    /** 每个位置取最可能的字，去掉连续重复和空位。 */
    private fun decode(p: FloatBuffer, steps: Int, classes: Int): Pair<String, Float> {
        if (row.size != classes) row = FloatArray(classes)
        val text = StringBuilder()
        var sum = 0f
        var n = 0
        var last = 0
        repeat(steps) {
            p.get(row)
            var best = 0
            for (i in 1 until classes) if (row[i] > row[best]) best = i
            if (best != 0 && best != last) {
                text.append(chars.getOrElse(best) { "" })
                sum += row[best]
                n++
            }
            last = best
        }
        return text.toString().replace('￥', '¥') to (if (n == 0) 0f else sum / n)
    }

    companion object {
        /** 样本实测：736 会偶尔丢数字，再大几乎没有好处只会更慢。 */
        const val DET_WIDTH = 960
        private const val OUTPUT = "fetch_name_0"
        /** 每次最多看这么高：峰值内存随它走，1600 时要多用一倍，认得也没有更准。 */
        private const val DET_MAX_HEIGHT = 640
        private const val REC_HEIGHT = 48
        private const val REC_MIN_WIDTH = 320
        private const val REC_MAX_WIDTH = 3200
        private const val MIN_SCORE = 0.5f
        private const val PIXEL_THRESHOLD = 0.3f
        private const val BOX_THRESHOLD = 0.5f
        private const val UNCLIP = 1.6f

        /** 把「这里有字」的概率图变成一个个框（左、上、右、下）；看过的点会在 [prob] 里清零。 */
        internal fun textBoxes(prob: FloatArray, w: Int, h: Int, stack: IntArray): List<FloatArray> {
            val out = mutableListOf<FloatArray>()
            for (start in 0 until w * h) {
                if (prob[start] <= PIXEL_THRESHOLD) continue
                var size = 0
                stack[size++] = start
                var sum = prob[start].toDouble()
                prob[start] = 0f
                var l = w
                var t = h
                var r = 0
                var b = 0
                var n = 0
                while (size > 0) {
                    val i = stack[--size]
                    val x = i % w
                    val y = i / w
                    l = min(l, x); r = max(r, x); t = min(t, y); b = max(b, y)
                    n++
                    for (ny in max(0, y - 1)..min(h - 1, y + 1)) {
                        for (nx in max(0, x - 1)..min(w - 1, x + 1)) {
                            val j = ny * w + nx
                            if (prob[j] > PIXEL_THRESHOLD) {
                                sum += prob[j]
                                prob[j] = 0f
                                stack[size++] = j
                            }
                        }
                    }
                }
                val bw = r - l + 1f
                val bh = b - t + 1f
                if (min(bw, bh) < 3 || sum / n < BOX_THRESHOLD) continue
                // 模型给出的是字的中间部分，按比例往外扩回整个字。
                val d = bw * bh * UNCLIP / (2 * (bw + bh))
                out += floatArrayOf(l - d, t - d, r + 1 + d, b + 1 + d)
            }
            return out
        }
    }
}

/**
 * 双线性缩放，按 BGR、-1 到 1 写进模型输入。
 *
 * 一次只读用得上的两行：整块读出来的话，6000 像素宽的照片一次要一百多 MB，超过手机给一个应用的上限。
 */
internal class OcrScaler {
    private var upper = IntArray(0)
    private var lower = IntArray(0)

    /** 把 [image] 里从 ([left], [top]) 开始的 [sw]×[sh] 缩放到 [dw]×[dh]；每行总宽 [stride]，右边留空。 */
    fun resize(image: OcrPixels, left: Int, top: Int, sw: Int, sh: Int, dw: Int, dh: Int, a: FloatArray, stride: Int) {
        if (upper.size < sw) {
            upper = IntArray(sw)
            lower = IntArray(sw)
        }
        val x0 = IntArray(dw)
        val x1 = IntArray(dw)
        val fx = FloatArray(dw)
        for (x in 0 until dw) {
            val v = ((x + 0.5f) * sw / dw - 0.5f).coerceIn(0f, sw - 1f)
            x0[x] = v.toInt()
            x1[x] = min(x0[x] + 1, sw - 1)
            fx[x] = v - x0[x]
        }
        val plane = stride * dh
        var upperAt = -1
        var lowerAt = -1
        for (y in 0 until dh) {
            val v = ((y + 0.5f) * sh / dh - 0.5f).coerceIn(0f, sh - 1f)
            val y0 = v.toInt()
            val y1 = min(y0 + 1, sh - 1)
            val fy = v - y0
            if (y0 != upperAt) {
                if (y0 == lowerAt) {
                    // 放大时上一次的下面一行就是这次的上面一行。
                    upper = lower.also { lower = upper }
                    lowerAt = -1
                } else {
                    image.read(left, top + y0, sw, 1, upper)
                }
                upperAt = y0
            }
            if (y1 != lowerAt) {
                image.read(left, top + y1, sw, 1, lower)
                lowerAt = y1
            }
            for (x in 0 until dw) {
                val c00 = upper[x0[x]]
                val c01 = upper[x1[x]]
                val c10 = lower[x0[x]]
                val c11 = lower[x1[x]]
                val f = fx[x]
                for (c in 0 until 3) {
                    val s = c * 8
                    val t = (c00 shr s and 255) * (1 - f) + (c01 shr s and 255) * f
                    val b = (c10 shr s and 255) * (1 - f) + (c11 shr s and 255) * f
                    a[c * plane + y * stride + x] = (t * (1 - fy) + b * fy) / 127.5f - 1f
                }
            }
        }
    }
}
