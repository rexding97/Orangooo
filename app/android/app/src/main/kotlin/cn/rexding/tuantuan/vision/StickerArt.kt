package cn.rexding.tuantuan.vision

import android.graphics.Bitmap
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/** 贴纸边框。[edge] 是边的粗细，按贴纸长边的比例算；0 就是不描边。 */
class StickerStyle(val edge: Float, val color: Int, val shadow: Boolean)

/** 把照片和蒙版合成一枚贴纸。蒙版是一张白图，透明度就是保留多少，和转正后的照片对齐、大小可以不同。 */
object StickerArt {
    /** 蒙版的长边，够手指涂抹时描清边缘。 */
    private const val MASK_SIDE = 1024
    private const val STICKER_SIDE = 720

    fun mask(cutout: PhotoCutout, photo: Bitmap): Bitmap {
        val argb = IntArray(cutout.alpha.size) {
            ((cutout.alpha[it] * 255).roundToInt().coerceIn(0, 255) shl 24) or 0xFFFFFF
        }
        val small = Bitmap.createBitmap(argb, cutout.width, cutout.height, Bitmap.Config.ARGB_8888)
        val scale = MASK_SIDE.toFloat() / max(photo.width, photo.height)
        val w = max(1, (photo.width * scale).roundToInt())
        val h = max(1, (photo.height * scale).roundToInt())
        val out = Bitmap.createScaledBitmap(small, w, h, true)
        if (out !== small) small.recycle()
        return out
    }

    /** 什么都没保留时返回 null。 */
    fun draw(photo: Bitmap, mask: Bitmap, style: StickerStyle): Bitmap? {
        val cut = cut(photo, mask) ?: return null
        return frame(cut, style).also { cut.recycle() }
    }

    private fun cut(photo: Bitmap, mask: Bitmap): Bitmap? {
        var left = mask.width
        var top = mask.height
        var right = -1
        var bottom = -1
        val row = IntArray(mask.width)
        for (y in 0 until mask.height) {
            mask.getPixels(row, 0, mask.width, 0, y, mask.width, 1)
            for (x in row.indices) if (row[x] ushr 24 > 25) {
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = y
            }
        }
        if (right < 0) return null
        val sx = photo.width.toFloat() / mask.width
        val sy = photo.height.toFloat() / mask.height
        val w = (right + 1 - left) * sx
        val h = (bottom + 1 - top) * sy
        val scale = min(1f, STICKER_SIDE / max(w, h))
        val out = Bitmap.createBitmap(
            max(1, (w * scale).roundToInt()), max(1, (h * scale).roundToInt()), Bitmap.Config.ARGB_8888,
        )
        fun place(fx: Float, fy: Float) = Matrix().apply {
            setScale(fx * scale, fy * scale)
            postTranslate(-left * sx * scale, -top * sy * scale)
        }
        val paint = Paint(Paint.FILTER_BITMAP_FLAG)
        Canvas(out).run {
            drawBitmap(photo, place(1f, 1f), paint)
            paint.xfermode = PorterDuffXfermode(PorterDuff.Mode.DST_IN)
            drawBitmap(mask, place(sx, sy), paint)
        }
        return out
    }

    /**
     * 描一圈边、垫一点影子，像剪下来贴上去的。
     *
     * 直接画进图里：在界面上用滤镜或染色叠出来，图的四周会有一圈杂点，滚动时也要画很多遍。
     */
    private fun frame(cut: Bitmap, style: StickerStyle): Bitmap {
        val side = max(cut.width, cut.height)
        val edge = side * style.edge
        val soft = side / 60f
        val pad = ceil(edge + soft * 2).toInt()
        val outline = outline(cut, edge, pad, style.color)
        val out = Bitmap.createBitmap(outline.width, outline.height, Bitmap.Config.ARGB_8888)
        Canvas(out).run {
            if (style.shadow) {
                val offset = IntArray(2)
                val blur = Paint().apply { maskFilter = BlurMaskFilter(soft, BlurMaskFilter.Blur.NORMAL) }
                val shadow = outline.extractAlpha(blur, offset)
                drawBitmap(shadow, offset[0].toFloat(), offset[1] + soft * 0.7f, Paint().apply { color = Color.argb(70, 0, 0, 0) })
                shadow.recycle()
            }
            if (edge > 0) drawBitmap(outline, 0f, 0f, null)
            drawBitmap(cut, pad.toFloat(), pad.toFloat(), null)
        }
        outline.recycle()
        return out
    }

    /** 往外一点点胀开，每次胀的不超过已经有的厚度：一次胀到位的话，细枝细柄和粗边之间会空出一道缝。 */
    private fun outline(cut: Bitmap, edge: Float, pad: Int, color: Int): Bitmap {
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply { this.color = color }
        var shape = cut.extractAlpha()
        var out = Bitmap.createBitmap(cut.width + 2 * pad, cut.height + 2 * pad, Bitmap.Config.ARGB_8888)
        Canvas(out).drawBitmap(shape, pad.toFloat(), pad.toFloat(), paint)
        shape.recycle()
        var done = 0f
        var step = 2f
        while (done < edge) {
            val r = min(step, edge - done)
            shape = out.extractAlpha()
            val next = Bitmap.createBitmap(out.width, out.height, Bitmap.Config.ARGB_8888)
            Canvas(next).run {
                drawBitmap(shape, 0f, 0f, paint)
                for (i in 0 until 16) {
                    val a = i * 2 * PI / 16
                    drawBitmap(shape, r * cos(a).toFloat(), r * sin(a).toFloat(), paint)
                }
            }
            shape.recycle()
            out.recycle()
            out = next
            done += r
            step *= 2
        }
        return out
    }
}
