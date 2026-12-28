package cn.rexding.tuantuan

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest

private const val OLD = "cn.rexding.tuantuan"
private const val NEW = "cn.rexding.orangooo"
private const val AUTHORITY = "$OLD.handoff"
private const val SOURCE_CERT = "2f1523d3b4ad5388420f51f8f23f12e1015fa2297f06a47d4facf3c429317c50"
private const val RECEIVER_CERT = "69a11f1c32f3cc74e58c59ac1b9d6828cffdf717a217859eb258acd7c41c3b7c"

@Suppress("DEPRECATION")
private fun Context.verifyPackage(name: String) {
    val cert = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        packageManager.getPackageInfo(name, PackageManager.GET_SIGNING_CERTIFICATES)
            .signingInfo?.apkContentsSigners
    } else {
        packageManager.getPackageInfo(name, PackageManager.GET_SIGNATURES).signatures
    }?.singleOrNull() ?: throw SecurityException()
    val expected = when (name) {
        OLD -> SOURCE_CERT
        NEW -> RECEIVER_CERT
        else -> throw SecurityException()
    }
    if (MessageDigest.getInstance("SHA-256").digest(cert.toByteArray()).hex() != expected) {
        throw SecurityException()
    }
    if (name == NEW && packageManager.getApplicationInfo(NEW, PackageManager.GET_META_DATA)
            .metaData?.getInt("cn.rexding.orangooo.HANDOFF_VERSION") != 2) {
        throw PackageManager.NameNotFoundException()
    }
}

private fun syncDirectory(dir: File) {
    val fd = Os.open(dir.path, OsConstants.O_RDONLY, 0)
    try {
        Os.fsync(fd)
    } finally {
        Os.close(fd)
    }
}

private object Source {
    private var instance: HandoffJournal? = null

    @Synchronized
    fun journal(context: Context): HandoffJournal {
        check(context.packageName == OLD)
        return instance ?: HandoffJournal(context.noBackupFilesDir, ::syncDirectory).also { instance = it }
    }

    fun status(context: Context): Bundle {
        val value = journal(context).read()
        return Bundle().apply {
            putString("phase", value?.phase ?: "idle")
            putString("session", value?.session.orEmpty())
            putString("digest", value?.digest.orEmpty())
            putLong("bytes", value?.bytes ?: 0L)
        }
    }
}

/** 仅旧包过渡版声明。不接受路径或文件名，外部只可读取用户确认过的快照、查询和提交。 */
class HandoffProvider : ContentProvider() {
    override fun onCreate() = context?.packageName == OLD

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        val app = checkNotNull(context)
        val uid = Binder.getCallingUid()
        if (callingPackage != NEW || app.packageManager.getPackagesForUid(uid)?.singleOrNull() != NEW) {
            throw SecurityException()
        }
        app.verifyPackage(NEW)
        app.verifyPackage(OLD)
        if (method == "status") return Source.status(app)
        val args = requireNotNull(extras)
        val session = requireNotNull(args.getString("session"))
        val digest = requireNotNull(args.getString("digest"))
        val target = requireNotNull(args.getString("target"))
        val journal = Source.journal(app)
        val reply = Bundle()
        when (method) {
            "receive" -> journal.open(session, digest, target) { file ->
                reply.putLong("bytes", file.length())
                reply.putParcelable("fd", ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY))
            }
            "commit" -> journal.commit(session, digest, target)
            else -> throw IllegalArgumentException()
        }
        return reply
    }

    override fun getType(uri: Uri): String? = null
    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                       selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?) = 0
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0
}

/** 使用 Flutter 串行后台队列，不依赖 Activity。 */
internal class HandoffChannel(private val app: Context, messenger: BinaryMessenger) {
    init {
        MethodChannel(
            messenger, "orangooo/handoff", io.flutter.plugin.common.StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).setMethodCallHandler { call, result ->
            try {
                result.success(handle(call))
            } catch (_: PackageManager.NameNotFoundException) {
                result.error("unavailable", "请先安装配套版本", null)
            } catch (_: SecurityException) {
                result.error("identity", "应用身份不符，无法交接", null)
            } catch (e: Exception) {
                if (e.message == "space") result.error("space", "手机剩余空间不足", null)
                else result.error("handoff", "无法完成交接，请检查两端状态后重试", null)
            }
        }
    }

    private fun MethodCall.field(key: String) = requireNotNull(argument<String>(key))

    private fun MethodCall.privateFile(): File {
        val file = File(field("path")).canonicalFile
        val dir = File(app.filesDir.canonicalFile, "handoff")
        require(file.path.startsWith(dir.path + File.separator))
        return file
    }

    @Suppress("DEPRECATION")
    private fun request(method: String, call: MethodCall): Bundle {
        check(app.packageName == NEW)
        app.verifyPackage(OLD)
        val authority = app.packageManager.resolveContentProvider(AUTHORITY, 0)
        if (authority == null) throw PackageManager.NameNotFoundException()
        if (authority.packageName != OLD) throw SecurityException()
        val args = Bundle()
        if (method != "status") {
            for (key in listOf("session", "digest", "target")) args.putString(key, call.field(key))
        }
        return checkNotNull(app.contentResolver.call(Uri.parse("content://$AUTHORITY"), method, null, args))
    }

    @Suppress("DEPRECATION")
    private fun handle(call: MethodCall): Any? {
        val source = app.packageName == OLD
        if (call.method == "role") return if (source) "source" else "target"
        app.verifyPackage(app.packageName)
        when (call.method) {
            "status" -> {
                val status = if (source) Source.status(app) else request("status", call)
                return mapOf(
                    "phase" to status.getString("phase"),
                    "session" to status.getString("session"),
                    "digest" to status.getString("digest"),
                    "bytes" to status.getLong("bytes"),
                )
            }
            "publish" -> {
                app.verifyPackage(NEW)
                Source.journal(app).publish(call.field("session"), call.field("digest"), call.privateFile())
            }
            "cancel" -> Source.journal(app).cancel(call.field("session"))
            "receive" -> {
                val destination = call.privateFile()
                val reply = request("receive", call)
                val fd = checkNotNull(reply.getParcelable<ParcelFileDescriptor>("fd"))
                ParcelFileDescriptor.AutoCloseInputStream(fd).use {
                    copySnapshot(it, destination, call.field("digest"), reply.getLong("bytes"), ::syncDirectory)
                }
            }
            "commit" -> request("commit", call)
            "openOld", "openNew" -> {
                val target = if (call.method == "openOld") OLD else NEW
                check(target != app.packageName)
                app.verifyPackage(target)
                check(PackageUpdate.launch(app, target))
            }
            else -> throw IllegalArgumentException()
        }
        return null
    }
}
