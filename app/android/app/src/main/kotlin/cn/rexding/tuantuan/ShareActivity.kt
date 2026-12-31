package cn.rexding.tuantuan

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.Toast

/**
 * 接收从相册或其他应用分享进来的图片：复制到自己的缓存，再打开 App 走截图记账，核对完回到分享过来的那个应用。
 *
 * 不让 LedgerActivity 直接接：它和后台服务共用一个 Flutter 引擎，分享会在对方的任务里再开一个界面。
 * 对方给的读取权限只在这个界面活着时有效，所以复制完才关。
 */
class ShareActivity : Activity() {
    companion object {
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
            val paths = uris.take(AutoBillAccessibilityService.MAX_CAPTURES).mapIndexedNotNull { i, uri ->
                GalleryImages.copy(this, uri, i)
            }
            if (paths.isNotEmpty()) AutoBillAccessibilityService.addPendingCapture(this, paths)
            runOnUiThread {
                if (paths.isEmpty()) return@runOnUiThread fail()
                val skipped = uris.size - paths.size
                if (skipped > 0) toast("有 $skipped 张没收到")
                AutoBillAccessibilityService.openForShare()
                startActivity(
                    Intent(this, LedgerActivity::class.java).apply {
                        action = LedgerActivity.ACTION_SCREENSHOT_CAPTURE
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
}
