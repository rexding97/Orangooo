package cn.rexding.tuantuan

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.ImageDecoder
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.net.Uri
import android.os.Build
import android.os.Process
import android.os.ext.SdkExtensions
import java.io.File

/** 把选中或分享进来的图片复制到自己的缓存；认得出是相册里哪一张的，把编号记在文件名里。 */
object GalleryImages {
    private const val DIR = "shared_images"
    private const val MAX_BYTES = 40L * 1024 * 1024
    private const val KEEP_MS = 7L * 24 * 3600 * 1000
    private const val LOCAL_PICKER = "com.android.providers.media.photopicker"

    /** 系统从安卓 11 起才能由用户确认后把别的应用拍的图移到回收站。 */
    val canTrash get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

    /** 安卓 13 自带选图界面，11 和 12 靠系统更新带上。 */
    val canPick
        get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ||
            (canTrash && SdkExtensions.getExtensionVersion(Build.VERSION_CODES.R) >= 2)

    /**
     * 这个地址指的是本机相册里的哪一张；说不准的（云相册、别的用户、文件地址）返回 null，
     * 宁可不给「移到回收站」，也不能指错。
     */
    fun mediaId(authority: String?, segments: List<String>, userId: Int): Long? {
        val parts = authority.orEmpty().split('@')
        if (parts.last() != "media" || parts.size > 2) return null
        if (parts.size == 2 && parts[0] != "$userId") return null
        val id = when {
            // content://media/external/images/media/123
            segments.size == 4 && segments[0].startsWith("external") &&
                segments[1] == "images" && segments[2] == "media" -> segments[3]
            // content://media/picker/0/com.android.providers.media.photopicker/media/123
            segments.size == 5 && segments[0].startsWith("picker") && segments[1] == "$userId" &&
                segments[2] == LOCAL_PICKER && segments[3] == "media" -> segments[4]
            else -> return null
        }
        return id.toLongOrNull()?.takeIf { it > 0 }
    }

    private fun mediaId(uri: Uri) = mediaId(uri.authority, uri.pathSegments, Process.myUid() / 100_000)

    /**
     * 把 [area]（屏幕坐标）涂成旁边的底色。只管普通截图：长截图是拼起来的，位置对不上。
     * [screen] 是屏幕宽度，有的手机截图会缩小。
     */
    fun cover(file: File, area: Rect, screen: Int) {
        try {
            val size = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, size)
            if (screen <= 0 || size.outHeight > size.outWidth * 5 / 2) return
            val bitmap = BitmapFactory.decodeFile(file.path, BitmapFactory.Options().apply { inMutable = true }) ?: return
            val scale = bitmap.width.toFloat() / screen
            // 连阴影一起盖住。
            val box = RectF(area.left * scale, area.top * scale, area.right * scale, area.bottom * scale).apply { inset(-12 * scale, -12 * scale) }
            val x = (box.left - 4).toInt().coerceIn(0, bitmap.width - 1)
            val y = box.centerY().toInt().coerceIn(0, bitmap.height - 1)
            Canvas(bitmap).drawRect(box, Paint().apply { color = bitmap.getPixel(x, y) })
            val format = if (size.outMimeType == "image/png") Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
            file.outputStream().use { bitmap.compress(format, 92, it) }
            bitmap.recycle()
        } catch (_: Exception) {
        } catch (_: OutOfMemoryError) {
        }
    }

    /** 系统截图替掉了同一页先截的那几张：把它们的编号也写进文件名（`…_s43-42.png`），记好后一起移走。 */
    fun nameWith(name: String, also: Collection<Long>): String =
        if (also.isEmpty()) name else name.replace(Regex("""(_s\d+)(?=\.\w+$)"""), "$1-" + also.joinToString("-"))

    /** [shot] 是系统截图，编号前面写 s，别的写 m。打不开、太大或不是图片的返回 null。 */
    fun copy(context: Context, uri: Uri, index: Int, shot: Boolean = false): String? {
        val dir = File(context.cacheDir, DIR).apply { mkdirs() }
        val old = System.currentTimeMillis() - KEEP_MS
        dir.listFiles()?.filter { it.lastModified() < old }?.forEach { it.delete() }
        val original = if (canTrash) mediaId(uri)?.let { (if (shot) "_s" else "_m") + it }.orEmpty() else ""
        val file = File(dir, "share_${System.currentTimeMillis()}_$index$original")
        return try {
            val input = context.contentResolver.openInputStream(uri) ?: return null
            input.use { from ->
                file.outputStream().use { to ->
                    val buffer = ByteArray(256 * 1024)
                    var total = 0L
                    while (true) {
                        val n = from.read(buffer)
                        if (n < 0) break
                        total += n
                        check(total <= MAX_BYTES)
                        to.write(buffer, 0, n)
                    }
                }
            }
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, bounds)
            val ext = when (bounds.outMimeType) {
                "image/jpeg" -> "jpg"
                "image/png" -> "png"
                "image/webp" -> "webp"
                else -> null
            }
            val out = File(dir, "${file.name}.${ext ?: "jpg"}")
            if (ext != null) {
                check(file.renameTo(out))
            } else {
                // HEIC 之类换成 JPEG，存进账本后别的手机也能打开。
                check(bounds.outWidth > 0 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P)
                val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, _, _ ->
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                }
                out.outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 92, it) }
                bitmap.recycle()
                file.delete()
            }
            out.absolutePath
        } catch (_: Exception) {
            file.delete()
            null
        } catch (_: OutOfMemoryError) {
            file.delete()
            null
        }
    }
}
