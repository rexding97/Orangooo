package cn.rexding.tuantuan

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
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

    /** 读出 APK 本身的包名和版本，不改当前已经装着的版本。 */
    fun inspect(context: Context, file: File): Map<String, Any>? {
        if (!file.isFile) return null
        return try {
            val pm = context.packageManager
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageArchiveInfo(file.absolutePath, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageArchiveInfo(file.absolutePath, 0)
            } ?: return null
            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                info.versionCode.toLong()
            }
            mapOf(
                "package" to (info.packageName ?: ""),
                "version" to (info.versionName ?: ""),
                "build" to code.toString(),
            )
        } catch (_: Exception) {
            null
        }
    }

    fun installed(context: Context, packageName: String): Boolean {
        if (packageName.isBlank()) return false
        return try {
            val pm = context.packageManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(packageName, 0)
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    fun launch(context: Context, packageName: String): Boolean {
        if (packageName.isBlank()) return false
        return try {
            val intent = context.packageManager.getLaunchIntentForPackage(packageName) ?: return false
            context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun migrationIntent(packageName: String?): Intent = Intent(ACTION_RECEIVE_MIGRATION).apply {
        type = MIGRATION_TYPE
        if (!packageName.isNullOrBlank()) setPackage(packageName)
    }

    /** 手机上有没有能接收迁移包的新版。 */
    fun canReceive(context: Context, packageName: String?): Boolean =
        !packageName.isNullOrBlank() && packageName != context.packageName &&
            migrationIntent(packageName).resolveActivity(context.packageManager) != null

    /** 把迁移包交给新版。里面有账单和用户自己的 AI 密钥，只给登记了这个动作的新版，不走普通分享。 */
    fun sendMigration(context: Context, file: File, packageName: String?): Boolean {
        if (!file.isFile || !canReceive(context, packageName)) return false
        return try {
            val uri = FileProvider.getUriForFile(context, "${context.packageName}.packages", file)
            context.startActivity(
                migrationIntent(packageName).apply {
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newUri(context.contentResolver, "橙团记账迁移备份", uri)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                },
            )
            true
        } catch (_: Exception) {
            false
        }
    }

    const val ACTION_RECEIVE_MIGRATION = "cn.rexding.tuantuan.action.RECEIVE_MIGRATION"
    const val MIGRATION_TYPE = "application/vnd.orangooo.migration+zip"
}
