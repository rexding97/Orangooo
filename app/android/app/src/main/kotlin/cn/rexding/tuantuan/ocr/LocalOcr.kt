package cn.rexding.tuantuan.ocr

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.os.Handler
import android.os.Looper
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.max

/** 图片坏了、没下载完，或者格式手机不认识。 */
class UnreadableImage : Exception("无法读取图片")

/** 全 App 共用的本机认字：排队在一条后台线程上跑，闲下来就释放内存。 */
object LocalOcr {
    private const val IDLE_SECONDS = 60L

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "local-ocr").apply { isDaemon = true }
    }
    private var engine: OcrEngine? = null
    private var lastUsed = 0L

    /** 提前认的一张图；除了 [dropped] 都只在主线程读写。 */
    private class Ahead(@Volatile var path: String) {
        @Volatile var dropped = false
        var result: Result<List<OcrBox>>? = null
        var waiting: ((Result<List<OcrBox>>) -> Unit)? = null
    }

    private val ahead = HashMap<String, Ahead>()

    /** 估计马上要认的图先认好，[recognizeFile] 来取时不用再等；不要了用 [forget]。在主线程调用，[ready] 也是。 */
    fun prepare(context: Context, path: String, ready: (List<OcrBox>) -> Unit = {}) {
        if (path in ahead) return
        val a = Ahead(path)
        ahead[path] = a
        submit(context, { r ->
            a.result = r
            a.waiting?.invoke(r)
            r.onSuccess(ready)
        }) { if (a.dropped) error("不用认了") else decode(a.path) }
    }

    /** 提前认的图改了名字；正好撞上没读到的，取的时候会再认一次。 */
    fun moved(from: String, to: String) {
        ahead.remove(from)?.let {
            it.path = to
            ahead[to] = it
        }
    }

    fun forget(path: String) {
        ahead.remove(path)?.dropped = true
    }

    /** 认一个图片文件；在主线程调用，[done] 也在主线程回调。 */
    fun recognizeFile(context: Context, path: String, done: (Result<List<OcrBox>>) -> Unit) {
        val a = ahead.remove(path)
        val ready = a?.result
        when {
            // 提前认的时候没成，再正经认一次。
            a == null || ready?.isFailure == true -> submit(context, done) { decode(path) }
            ready != null -> done(ready)
            else -> a.waiting = done
        }
    }

    /** 认一张内存里的图；认完由这里回收。 */
    fun recognizeBitmap(context: Context, bitmap: Bitmap, done: (Result<List<OcrBox>>) -> Unit) =
        submit(context, done) { Picture(bitmap) }

    /** 给界面和运行记录用的出错原因。 */
    fun reasonOf(e: Throwable) = when (e) {
        is OutOfMemoryError -> "ocr_memory"
        is UnreadableImage -> "ocr_unreadable"
        else -> "ocr_failed"
    }

    /** 图的宽高，只读文件头；读不出来是 0×0。 */
    fun sizeOf(path: String): Pair<Int, Int> {
        val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, o)
        return max(0, o.outWidth) to max(0, o.outHeight)
    }

    /** 读进来的图；[scale] 是原图比它大几倍，认出来的位置要乘回去。 */
    private class Picture(val bitmap: Bitmap, val scale: Float = 1f)

    private fun submit(context: Context, done: (Result<List<OcrBox>>) -> Unit, load: () -> Picture) {
        val app = context.applicationContext
        worker.execute {
            // 图太大内存不够时抛的是 Error，也要告诉调用方，不能让 App 退出。
            val result = runCatching {
                val picture = load()
                val bitmap = picture.bitmap
                try {
                    val e = engine ?: OcrEngine(asset(app, "det"), asset(app, "rec"), threads()).also { engine = it }
                    e.recognize(BitmapPixels(bitmap)).map { it.scaled(picture.scale) }
                } finally {
                    bitmap.recycle()
                }
            }
            // 内存不够时把引擎占的也还回去，重试才有机会成。
            if (result.exceptionOrNull() is OutOfMemoryError) release()
            lastUsed = System.nanoTime()
            worker.schedule(::releaseIfIdle, IDLE_SECONDS, TimeUnit.SECONDS)
            main.post { done(result) }
        }
    }

    private fun releaseIfIdle() {
        if (System.nanoTime() - lastUsed < TimeUnit.SECONDS.toNanos(IDLE_SECONDS)) return
        release()
    }

    private fun release() {
        engine?.close()
        engine = null
    }

    private fun asset(context: Context, name: String) =
        context.assets.open("ocr/$name.onnx").use { it.readBytes() }

    /** 用一半的核，最多 4 个：再多会用到省电小核，反而拖慢。 */
    private fun threads() = (Runtime.getRuntime().availableProcessors() / 2).coerceIn(1, 4)

    /** 要转多少度才是正的。相机照片常常是横着存的，靠方向标记转正；截图没有这个标记。 */
    fun degreesOf(path: String): Float = when (
        runCatching { ExifInterface(path).getAttributeInt(ExifInterface.TAG_ORIENTATION, 0) }.getOrDefault(0)
    ) {
        ExifInterface.ORIENTATION_ROTATE_90 -> 90f
        ExifInterface.ORIENTATION_ROTATE_180 -> 180f
        ExifInterface.ORIENTATION_ROTATE_270 -> 270f
        else -> 0f
    }

    private fun decode(path: String): Picture {
        val (width, height) = sizeOf(path)
        if (width == 0 || height == 0) throw UnreadableImage()
        val options = BitmapFactory.Options().apply { inSampleSize = OcrLayout.shrinkBy(width, height) }
        val bitmap = BitmapFactory.decodeFile(path, options) ?: throw UnreadableImage()
        val scale = width.toFloat() / bitmap.width
        val degrees = degreesOf(path)
        if (degrees == 0f) return Picture(bitmap, scale)
        val turned = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, Matrix().apply { postRotate(degrees) }, true)
        if (turned !== bitmap) bitmap.recycle()
        return Picture(turned, scale)
    }

    private class BitmapPixels(private val bitmap: Bitmap) : OcrPixels {
        override val width get() = bitmap.width
        override val height get() = bitmap.height
        override fun read(x: Int, y: Int, w: Int, h: Int, out: IntArray) = bitmap.getPixels(out, 0, w, x, y, w, h)
    }
}
