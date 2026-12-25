package cn.rexding.tuantuan

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File

/** 和别的插件的 FileProvider 分开，免得清单合并时冲突。 */
class PackageFileProvider : FileProvider()

/** 把下载好的新版本交给系统安装。签名不一样的安装包，系统会拒绝。 */
object PackageUpdate {
    fun allowed(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O || context.packageManager.canRequestPackageInstalls()

    /** 返回值和 Dart 的 InstallStart 对应。 */
    fun install(context: Context, file: File): String {
        if (!file.isFile) return "failed"
        return try {
            if (!allowed(context)) {
                context.startActivity(
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${context.packageName}"))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                "needsPermission"
            } else {
                val uri = FileProvider.getUriForFile(context, "${context.packageName}.packages", file)
                context.startActivity(
                    Intent(Intent.ACTION_VIEW)
                        .setDataAndType(uri, "application/vnd.android.package-archive")
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION),
                )
                "started"
            }
        } catch (_: Exception) {
            "failed"
        }
    }
}
