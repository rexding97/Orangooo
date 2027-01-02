package cn.rexding.tuantuan.vision

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.os.Handler
import android.os.Looper
import cn.rexding.tuantuan.ocr.LocalOcr
import cn.rexding.tuantuan.ocr.UnreadableImage
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.sin

/** 一张照片看出来的内容。没把握的是 null；[sticker] 是去掉背景的主体，用完由 [LocalVision] 回收。 */
class PhotoInsight(val group: String?, val name: String?, val sticker: Bitmap?)

/** 看一张照片。只在一条后台线程上用。 */
interface PhotoAnalyzer : AutoCloseable {
    fun analyze(photo: Bitmap): PhotoInsight
}

/** 识别组件的入口，要有无参构造。 */
interface PhotoAnalyzerFactory {
    /** 结果会变时就要换一个，存下来的旧结果据此作废。 */
    val version: String

    fun open(context: Context): PhotoAnalyzer
}

/**
 * 本机看照片：分类和去背景，图片不出手机。
 *
 * 识别组件不在这个仓库里，打包时用 ORANGOOO_VISION_DIR 接进来。没有它时 [version] 是 null，时光照常显示原照片。
 */
object LocalVision {
    private const val COMPONENT = "cn.rexding.tuantuan.vision.OfficialPhotoAnalyzers"
    private const val IDLE_SECONDS = 60L

    /** 白边和影子的画法变了就加一，存下来的旧贴纸据此作废。 */
    private const val LOOK = 1

    /** 读图时最长边至少留这么多，贴纸放大看也清楚。 */
    private const val MIN_SIDE = 1024

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "local-vision").apply { isDaemon = true }
    }
    private val factory: PhotoAnalyzerFactory? by lazy {
        try {
            Class.forName(COMPONENT).getDeclaredConstructor().newInstance() as PhotoAnalyzerFactory
        } catch (_: ClassNotFoundException) {
            null
        }
    }
    private var analyzer: PhotoAnalyzer? = null
    private var lastUsed = 0L

    val version: String? get() = factory?.let { "${it.version}-$LOOK" }

    /** 看一个图片文件，有贴纸就存成 [stickerPath]（PNG）。在主线程调用，[done] 也在主线程回调。 */
    fun analyze(context: Context, path: String, stickerPath: String, done: (Result<Map<String, Any?>>) -> Unit) {
        val app = context.applicationContext
        val factory = factory ?: return done(Result.failure(IllegalStateException("没有识别组件")))
        worker.execute {
            // 内存不够时抛的是 Error，也要告诉调用方，不能让 App 退出。
            val result = runCatching {
                val photo = decode(path)
                try {
                    val insight = (analyzer ?: factory.open(app).also { analyzer = it }).analyze(photo)
                    insight.sticker?.let {
                        val framed = frame(it)
                        it.recycle()
                        save(framed, File(stickerPath))
                        framed.recycle()
                    }
                    mapOf("group" to insight.group, "name" to insight.name, "sticker" to (insight.sticker != null))
                } finally {
                    photo.recycle()
                }
            }
            if (result.exceptionOrNull() is OutOfMemoryError) release()
            lastUsed = System.nanoTime()
            worker.schedule(::releaseIfIdle, IDLE_SECONDS, TimeUnit.SECONDS)
            main.post { done(result) }
        }
    }

    private fun releaseIfIdle() {
        if (System.nanoTime() - lastUsed >= TimeUnit.SECONDS.toNanos(IDLE_SECONDS)) release()
    }

    private fun release() {
        analyzer?.close()
        analyzer = null
    }

    /**
     * 描一圈白边、垫一点影子，像剪下来贴上去的。
     *
     * 直接画进图里：在界面上用滤镜或染色叠出来，图的四周会有一圈杂点，滚动时也要画很多遍。
     */
    private fun frame(sticker: Bitmap): Bitmap {
        val edge = max(sticker.width, sticker.height) / 60f
        val pad = ceil(edge * 3).toInt()
        val shape = sticker.extractAlpha()
        val outline = Bitmap.createBitmap(sticker.width + 2 * pad, sticker.height + 2 * pad, Bitmap.Config.ARGB_8888)
        val white = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
        Canvas(outline).run {
            for (i in 0 until 24) {
                val a = i * 2 * PI / 24
                drawBitmap(shape, pad + edge * cos(a).toFloat(), pad + edge * sin(a).toFloat(), white)
            }
        }
        shape.recycle()
        val offset = IntArray(2)
        val blur = Paint().apply { maskFilter = BlurMaskFilter(edge, BlurMaskFilter.Blur.NORMAL) }
        val shadow = outline.extractAlpha(blur, offset)
        val out = Bitmap.createBitmap(outline.width, outline.height, Bitmap.Config.ARGB_8888)
        Canvas(out).run {
            drawBitmap(shadow, offset[0].toFloat(), offset[1] + edge * 0.7f, Paint().apply { color = Color.argb(70, 0, 0, 0) })
            drawBitmap(outline, 0f, 0f, null)
            drawBitmap(sticker, pad.toFloat(), pad.toFloat(), null)
        }
        shadow.recycle()
        outline.recycle()
        return out
    }

    /** 先写到旁边再改名，写到一半被杀不会留下半张图。 */
    private fun save(sticker: Bitmap, target: File) {
        target.parentFile?.mkdirs()
        val part = File("${target.path}.tmp")
        part.outputStream().use { check(sticker.compress(Bitmap.CompressFormat.PNG, 100, it)) { "贴纸没存下来" } }
        check(part.renameTo(target)) { "贴纸没存下来" }
    }

    private fun decode(path: String): Bitmap {
        val (width, height) = LocalOcr.sizeOf(path)
        if (width == 0 || height == 0) throw UnreadableImage()
        var sample = 1
        while (max(width, height) / (sample * 2) >= MIN_SIDE) sample *= 2
        val bitmap = BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample })
            ?: throw UnreadableImage()
        val degrees = LocalOcr.degreesOf(path)
        if (degrees == 0f) return bitmap
        val turned = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, Matrix().apply { postRotate(degrees) }, true)
        if (turned !== bitmap) bitmap.recycle()
        return turned
    }
}
