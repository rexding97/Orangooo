package cn.rexding.tuantuan

import android.Manifest
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.provider.MediaStore
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import kotlin.math.abs
import kotlin.math.roundToInt

/** 用户用手机自带的方式截的一张图，在相册里。 */
class SystemShot(val id: Long, val size: Long) {
    val uri: Uri get() = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
}

/**
 * 留意相册里新出现的截图，普通的和长的都算。[onShot] 在主线程；同一张被系统改写过（接着截成长图）会再来一次。
 *
 * 只看名字和所在的文件夹，不打开图片。
 */
class SystemShots(private val context: Context, private val main: Handler, private val onShot: (SystemShot) -> Unit) {
    private val worker = Executors.newSingleThreadExecutor()
    private val seen = HashMap<Long, Long>()
    private var base = Long.MAX_VALUE
    private val look = Runnable { onWorker(::findNew) }
    private val observer = object : ContentObserver(main) {
        override fun onChange(selfChange: Boolean) {
            main.removeCallbacks(look)
            main.postDelayed(look, SETTLE_MS)
        }
    }

    fun start() {
        onWorker { base = query("", emptyArray(), "${MediaStore.MediaColumns._ID} DESC").firstOrNull()?.first?.id ?: 0L }
        context.contentResolver.registerContentObserver(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, observer)
    }

    fun stop() {
        context.contentResolver.unregisterContentObserver(observer)
        main.removeCallbacks(look)
        worker.shutdown()
    }

    /** 费时间的事排在这里做。 */
    fun onWorker(work: () -> Unit) {
        try {
            worker.execute {
                try {
                    work()
                } catch (_: Exception) {
                    // 权限刚被收回之类：当作没看到。
                }
            }
        } catch (_: RejectedExecutionException) {
        }
    }

    private fun findNew() {
        val since = System.currentTimeMillis() / 1000 - FRESH_SECONDS
        val rows = query(
            "${MediaStore.MediaColumns._ID} > ? AND ${MediaStore.MediaColumns.DATE_ADDED} >= ?",
            arrayOf("$base", "$since"),
            "${MediaStore.MediaColumns._ID} ASC",
        ).filter { (shot, name) -> isShot(name.first, name.second) && seen[shot.id] != shot.size }
        rows.forEach { (shot) -> seen[shot.id] = shot.size }
        // 一下子多出好几张，是从别处导进来的，不是刚截的。
        if (rows.size > MAX_AT_ONCE) return
        main.post { rows.forEach { (shot) -> onShot(shot) } }
    }

    private fun query(where: String, args: Array<String>, order: String): List<Pair<SystemShot, Pair<String, String>>> {
        val columns = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.RELATIVE_PATH,
            MediaStore.MediaColumns.DISPLAY_NAME,
        )
        return context.contentResolver.query(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI, columns, where.ifEmpty { null }, args.takeIf { it.isNotEmpty() }, order,
        )?.use { c ->
            buildList {
                while (c.moveToNext() && size < 50) {
                    add(SystemShot(c.getLong(0), c.getLong(1)) to (c.getString(2).orEmpty() to c.getString(3).orEmpty()))
                }
            }
        }.orEmpty()
    }

    companion object {
        private const val SETTLE_MS = 350L
        private const val FRESH_SECONDS = 120L
        private const val MAX_AT_ONCE = 3

        private val folder = Regex("(^|/)(screen_?shots?|screen_?captures?|截屏|截图|屏幕截图)(/|$)", RegexOption.IGNORE_CASE)
        private val named = Regex("^(screen_?shot|截屏|截图|屏幕截图).*", RegexOption.IGNORE_CASE)
        private val albums = Regex("^(DCIM|Pictures)(/|$)", RegexOption.IGNORE_CASE)

        /** 各家的截图都放在专门的文件夹里；少数只在名字上写着。下载来的、聊天里存的不算。 */
        fun isShot(path: String, name: String) =
            folder.containsMatchIn(path) || (albums.containsMatchIn(path) && named.matches(name))

        /** 截图时的预览、长截图的界面。它们在前面时，用户还没截完。 */
        private val shotUi = Regex("screen_?shot|screen_?capture|smartshot|smartcapture|longshot|screenrecorder", RegexOption.IGNORE_CASE)

        fun isShotUi(pkg: String) = pkg == "com.android.systemui" || shotUi.containsMatchIn(pkg)

        /** 窗口的名字或应用一看就是截图用的；状态栏也是 systemui，所以不能只看它。 */
        fun isShotWindow(pkg: String, title: String) = shotUi.containsMatchIn(pkg) || shotUi.containsMatchIn(title)

        /** 各家截图界面的应用：它们一出现就知道正在截。 */
        val uiPackages = setOf(
            "com.miui.screenshot", // 小米
            "com.oplus.screenshot", "com.coloros.screenshot", // OPPO、一加
            "com.vivo.smartshot", // vivo
            "com.samsung.android.app.smartcapture", // 三星
        )

        val permissions: Array<String>
            get() = when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE ->
                    arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> arrayOf(Manifest.permission.READ_MEDIA_IMAGES)
                else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
            }

        /** 还在相册里的那几张；有的手机截成长图后会自己删掉原来那张。没给全部照片权限时看不出来，原样返回。 */
        fun existing(context: Context, ids: List<Long>): List<Long> {
            if (access(context) != "all") return ids
            return try {
                context.contentResolver.query(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI, arrayOf(MediaStore.MediaColumns._ID),
                    "${MediaStore.MediaColumns._ID} IN (${ids.joinToString(",")})", null, null,
                )?.use { c -> buildSet { while (c.moveToNext()) add(c.getLong(0)) } }?.let { found -> ids.filter { it in found } } ?: ids
            } catch (_: Exception) {
                ids
            }
        }

        /** all 能看到新截图；some 是只给了选中的几张，看不到新的；none 没给。 */
        fun access(context: Context): String {
            val given = permissions.map { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
            return if (given.first()) "all" else if (given.last()) "some" else "none"
        }
    }
}

/** 新存下的一张截图怎么放：[drop] 是被它替掉的那几张；[into] 不为空时它自己不要了，算进那一张里。 */
class ShotVerdict(val drop: Set<Long>, val into: Long?)

/** 缩小成灰度的一张截图，用来认「这张长图里包含了刚才那张」。 */
class ShotPrint(val rows: Array<IntArray>) {
    /** [other] 中间那一段画面，在这张图里也有。 */
    fun covers(other: ShotPrint): Boolean = (gap(other) ?: return false) <= MAX_DIFF

    /**
     * [other] 中间那一段和这张图里最像的地方差多少，越小越像，[MAX_DIFF] 以内才算有。
     * [other] 不比这张短、或者那一段是空白的，比不了，返回 null。
     */
    fun gap(other: ShotPrint): Double? {
        if (rows.size <= other.rows.size) return null
        val band = other.rows.size / 5
        if (band < 8) return null
        // 空白多的一段到处都对得上，挑花样最多的。
        val start = (other.rows.size / 5..other.rows.size * 3 / 5 step maxOf(1, band / 2)).maxByOrNull { other.detail(it, band) } ?: return null
        if (other.detail(start, band) < MIN_DETAIL) return null
        return (0..rows.size - band).minOf { at -> differs(other, start, at, band) }
    }

    /** 是不是没动过的一整屏。屏幕是 [width]×[height]；有的手机截图会缩小，所以只比长宽的比例。 */
    fun fills(width: Int, height: Int): Boolean =
        width > 0 && abs(rows.size - (height.toFloat() * WIDTH / width).roundToInt()) <= 1

    /** 两张是同一屏：一样高，画面只差一点（压缩方式不同，或者团子那一小块被涂过）。 */
    fun same(other: ShotPrint): Boolean {
        if (abs(rows.size - other.rows.size) > 2) return false
        val height = minOf(rows.size, other.rows.size)
        if (height == 0) return false
        var sum = 0L
        for (y in 0 until height) for (x in 0 until WIDTH) sum += abs(rows[y][x] - other.rows[y][x])
        return sum.toDouble() / (height * WIDTH) < SAME_DIFF
    }

    private fun detail(start: Int, band: Int): Double {
        var sum = 0L
        for (y in start until start + band) for (x in 1 until WIDTH) sum += abs(rows[y][x] - rows[y][x - 1])
        return sum.toDouble() / (band * (WIDTH - 1))
    }

    /** 平均差多少，占这一段花样的几成；两张图来自不同的压缩，不会完全一样。 */
    private fun differs(o: ShotPrint, from: Int, at: Int, band: Int): Double {
        val limit = o.detail(from, band) * band * WIDTH * MAX_DIFF
        var sum = 0L
        for (i in 0 until band) {
            for (x in 0 until WIDTH) sum += abs(o.rows[from + i][x] - rows[at + i][x])
            if (sum > limit) return Double.MAX_VALUE
        }
        return sum / (o.detail(from, band) * band * WIDTH)
    }

    companion object {
        const val WIDTH = 96
        private const val MIN_DETAIL = 1.0
        private const val MAX_DIFF = 0.6

        /** 每个点平均差多少（0 到 255）以内算同一屏。换了一页的差得远，十几以上。 */
        private const val SAME_DIFF = 5.0

        /**
         * 相册里新存下一张 [new]，先前摆着的是 [old]（相册编号到画面）。同一屏的以用户最后存下的那张为准：
         *
         * - 接着截成了长图：替掉它盖住的每一张。
         * - 裁过的（先前某一张里的一段，又不是一整屏）：替掉它出自的那一张；像的不止一张时只算最像的，
         *   版式一样的另一笔账单不能跟着丢。
         * - 正好一整屏、先前的长图里已经有了：新的这张不要，算进那张长图里。
         */
        fun settle(new: ShotPrint, old: Map<Long, ShotPrint>, screenWidth: Int, screenHeight: Int): ShotVerdict {
            val shorter = old.filterValues { new.covers(it) }.keys
            if (shorter.isNotEmpty()) return ShotVerdict(shorter, null)
            val from = old.mapNotNull { (id, print) -> print.gap(new)?.takeIf { it <= MAX_DIFF }?.let { id to it } }
                .minWithOrNull(compareBy<Pair<Long, Double>> { it.second }.thenByDescending { it.first })?.first
                ?: return ShotVerdict(emptySet(), null)
            return if (new.fills(screenWidth, screenHeight)) ShotVerdict(emptySet(), from) else ShotVerdict(setOf(from), null)
        }

        fun of(file: File): ShotPrint? = try {
            val size = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, size)
            val small = BitmapFactory.decodeFile(
                file.path,
                BitmapFactory.Options().apply { inSampleSize = Integer.highestOneBit((size.outWidth / WIDTH / 2).coerceAtLeast(1)) },
            )!!
            val h = (size.outHeight.toFloat() * WIDTH / size.outWidth).roundToInt()
            val scaled = Bitmap.createScaledBitmap(small, WIDTH, h, true)
            val pixels = IntArray(WIDTH * h).also { scaled.getPixels(it, 0, WIDTH, 0, 0, WIDTH, h) }
            if (scaled !== small) small.recycle()
            scaled.recycle()
            ShotPrint(Array(h) { y -> IntArray(WIDTH) { x -> pixels[y * WIDTH + x].let { ((it shr 16 and 255) * 3 + (it shr 8 and 255) * 6 + (it and 255)) / 10 } } })
        } catch (_: Exception) {
            null
        } catch (_: OutOfMemoryError) {
            null
        }
    }
}
