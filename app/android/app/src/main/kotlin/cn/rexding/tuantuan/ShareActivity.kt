package cn.rexding.tuantuan

import android.app.Activity
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import java.io.File

/**
 * 接收从相册或其他应用分享进来的图片：复制到自己的缓存，再打开 App 走截图记账。
 *
 * 不让 MainActivity 直接接：它和后台服务共用一个 Flutter 引擎，分享会在对方的任务里再开一个界面。
 * 对方给的读取权限只在这个界面活着时有效，所以复制完才关。
 */
class ShareActivity : Activity() {
    companion object {
        private const val DIR = "shared_images"
        private const val MAX_BYTES = 40L * 1024 * 1024
        private const val KEEP_MS = 7L * 24 * 3600 * 1000

        /** 只收别的应用给的内容地址：文件路径和我们自己的内容，可能是想让 App 把私有文件交出来。 */
        fun acceptable(scheme: String?, authority: String?, ownPackage: String): Boolean =
            scheme == "content" && !authority.isNullOrEmpty() &&
                !authority.substringAfterLast('@').startsWith(ownPackage)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val uris = sharedUris().filter { acceptable(it.scheme, it.authority, packageName) }
        if (uris.isEmpty()) return fail()
        Thread {
            val paths = uris.take(AutoBillAccessibilityService.MAX_CAPTURES).mapIndexedNotNull { i, uri -> copy(uri, i) }
            if (paths.isNotEmpty()) AutoBillAccessibilityService.addPendingCapture(this, paths)
            runOnUiThread {
                if (paths.isEmpty()) return@runOnUiThread fail()
                val skipped = uris.size - paths.size
                if (skipped > 0) toast("有 $skipped 张没收到")
                startActivity(
                    Intent(this, MainActivity::class.java).apply {
                        action = MainActivity.ACTION_SCREENSHOT_CAPTURE
                        addFlags(
                            Intent.FLAG_ACTIVITY_NEW_TASK or
                                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                                Intent.FLAG_ACTIVITY_CLEAR_TOP,
                        )
                    },
                )
                finish()
            }
        }.start()
    }

    private fun fail() {
        toast("没收到能用的图片")
        finish()
    }

    private fun toast(text: String) = Toast.makeText(applicationContext, text, Toast.LENGTH_LONG).show()

    @Suppress("DEPRECATION")
    private fun sharedUris(): List<Uri> = try {
        when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty().filterNotNull()
            else -> emptyList()
        }
    } catch (_: Exception) {
        emptyList()
    }

    /** 打不开、太大或不是图片的返回 null。 */
    private fun copy(uri: Uri, index: Int): String? {
        val dir = File(cacheDir, DIR).apply { mkdirs() }
        val old = System.currentTimeMillis() - KEEP_MS
        dir.listFiles()?.filter { it.lastModified() < old }?.forEach { it.delete() }
        val file = File(dir, "share_${System.currentTimeMillis()}_$index")
        return try {
            val input = contentResolver.openInputStream(uri) ?: return null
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
