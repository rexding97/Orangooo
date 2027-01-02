package cn.rexding.tuantuan.vision

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.os.Handler
import android.os.Looper
import android.util.Log
import cn.rexding.tuantuan.ocr.LocalOcr
import cn.rexding.tuantuan.ocr.UnreadableImage
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.max

/** 照片里要保留的部分：[alpha] 按行排，0 到 1，横竖都铺满整张照片。 */
class PhotoCutout(val width: Int, val height: Int, val alpha: FloatArray)

/** 一张照片看出来的内容。没把握的是 null；不适合做贴纸或抠不干净时 [cutout] 是 null。 */
class PhotoInsight(val group: String?, val name: String?, val cutout: PhotoCutout?)

/** 看一张照片。只在一条后台线程上用。 */
interface PhotoAnalyzer : AutoCloseable {
    fun analyze(photo: Bitmap): PhotoInsight

    /** 用户点名要做贴纸：不管是什么、抠得干不干净都给，找不到主体才是 null。 */
    fun cutout(photo: Bitmap): PhotoCutout?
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

    /** 贴纸的画法或存的文件变了就加一，缓存里的旧结果据此作废。 */
    private const val LOOK = 2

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

    /**
     * 看一个图片文件。适合做贴纸时，蒙版存成 [maskPath]，画好的贴纸存成 [stickerPath]（都是 PNG）。
     * 这几个方法都在主线程调用，[done] 也在主线程回调。
     */
    fun analyze(
        context: Context, path: String, maskPath: String, stickerPath: String, style: StickerStyle,
        done: (Result<Map<String, Any?>>) -> Unit,
    ) = onPhoto(path, done) { photo ->
        val insight = analyzer(context).analyze(photo)
        insight.cutout?.let {
            val mask = StickerArt.mask(it, photo)
            save(StickerArt.draw(photo, mask, style) ?: error("蒙版是空的"), File(stickerPath))
            save(mask, File(maskPath))
        }
        mapOf("group" to insight.group, "name" to insight.name, "sticker" to (insight.cutout != null))
    }

    /** 不看分类，直接抠主体，蒙版存成 [maskPath]。找不到主体返回 false。 */
    fun cutout(context: Context, path: String, maskPath: String, done: (Result<Boolean>) -> Unit) =
        onPhoto(path, done) { photo ->
            val found = analyzer(context).cutout(photo)
            if (found != null) save(StickerArt.mask(found, photo), File(maskPath))
            found != null
        }

    /** 按蒙版和边框画贴纸，存成 [stickerPath]。蒙版里什么都没留返回 false。 */
    fun draw(path: String, maskPath: String, stickerPath: String, style: StickerStyle, done: (Result<Boolean>) -> Unit) =
        onPhoto(path, done) { photo ->
            val mask = BitmapFactory.decodeFile(maskPath) ?: throw UnreadableImage()
            val sticker = StickerArt.draw(photo, mask, style)
            mask.recycle()
            if (sticker != null) save(sticker, File(stickerPath))
            sticker != null
        }

    private fun <T> onPhoto(path: String, done: (Result<T>) -> Unit, work: (Bitmap) -> T) = worker.execute {
        // 内存不够时抛的是 Error，也要告诉调用方，不能让 App 退出。
        val result = runCatching {
            val photo = decode(path)
            try {
                work(photo)
            } finally {
                photo.recycle()
            }
        }
        result.onFailure { Log.w("LocalVision", it) }
        if (result.exceptionOrNull() is OutOfMemoryError) release()
        lastUsed = System.nanoTime()
        worker.schedule(::releaseIfIdle, IDLE_SECONDS, TimeUnit.SECONDS)
        main.post { done(result) }
    }

    private fun analyzer(context: Context): PhotoAnalyzer = analyzer
        ?: (factory ?: error("没有识别组件")).open(context.applicationContext).also { analyzer = it }

    private fun releaseIfIdle() {
        if (System.nanoTime() - lastUsed >= TimeUnit.SECONDS.toNanos(IDLE_SECONDS)) release()
    }

    private fun release() {
        analyzer?.close()
        analyzer = null
    }

    /** 先写到旁边再改名，写到一半被杀不会留下半张图。存完就回收 [image]，之后不能再用。 */
    private fun save(image: Bitmap, target: File) {
        target.parentFile?.mkdirs()
        val part = File("${target.path}.tmp")
        part.outputStream().use { check(image.compress(Bitmap.CompressFormat.PNG, 100, it)) { "贴纸没存下来" } }
        check(part.renameTo(target)) { "贴纸没存下来" }
        image.recycle()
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
