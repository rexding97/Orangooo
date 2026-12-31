package cn.rexding.tuantuan

import android.app.ActivityManager
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.PowerManager
import androidx.core.content.FileProvider
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** 最近 [max] 条。同一件事连着发生只占一条，记次数和最后一次的时间，不然页面一直在动会把有用的挤掉。 */
class LogRing(private val max: Int) {
    private class Item(val at: String, val key: String, var text: String, var last: String, var times: Int)

    private val old = ArrayDeque<String>()
    private val items = ArrayDeque<Item>()

    /** 上次运行留下的，原样放在前面。 */
    fun restore(lines: List<String>) {
        old.addAll(lines.filter { it.isNotBlank() }.takeLast(max))
        trim()
    }

    /** 返回是不是新的一条；并进上一条的算 false。 */
    fun add(at: String, text: String, key: String = text): Boolean {
        val prev = items.lastOrNull()
        if (prev?.key == key) {
            prev.text = text
            prev.last = at
            prev.times++
            return false
        }
        items.addLast(Item(at, key, text, at, 1))
        trim()
        return true
    }

    fun clear() {
        old.clear()
        items.clear()
    }

    fun lines(): List<String> =
        old + items.map { if (it.times == 1) "${it.at} ${it.text}" else "${it.at} ${it.text}（到 ${it.last} 共 ${it.times} 次）" }

    private fun trim() {
        while (old.size + items.size > max) if (old.isNotEmpty()) old.removeFirst() else items.removeFirst()
    }
}

/**
 * 截屏记账的运行记录，给「团子为什么没弹」查原因用。只存在本机，用户自己点了才发得出去。
 *
 * 只记应用包名、窗口、时间和原因。屏幕上的文字、金额、店名、教过的页面标题都不能写进来。
 */
object CaptureLog {
    private const val MAX = 800
    private const val FILE = "capture_log.txt"
    private const val SAVE_AFTER_MS = 300L

    /** 只是次数变了的不急着存，页面一直在动时省得不停写文件。 */
    private const val SAVE_REPEAT_MS = 15_000L

    private val ring = LogRing(MAX)
    private val clock = SimpleDateFormat("MM-dd HH:mm:ss.SSS", Locale.US)
    private val worker = Executors.newSingleThreadScheduledExecutor()
    private var file: File? = null
    private var saving = false
    private var savingLater = false

    @Synchronized
    fun add(context: Context, text: String, key: String = text) {
        open(context)
        val fresh = ring.add(clock.format(Date()), text.take(400), key)
        if (saving || (!fresh && savingLater)) return
        if (fresh) saving = true else savingLater = true
        worker.schedule({ save(fresh) }, if (fresh) SAVE_AFTER_MS else SAVE_REPEAT_MS, TimeUnit.MILLISECONDS)
    }

    /** 马上存：服务要结束了，进程可能跟着没。 */
    fun flush() = save(null)

    /** 橙团的版本和相关设置，每次连上都记一遍：导出时看到的是现在的，不一定是出问题那会儿的。 */
    fun setup(context: Context): String {
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        @Suppress("DEPRECATION")
        val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode else info.versionCode.toLong()
        fun yes(v: Boolean) = if (v) "是" else "否"
        return "橙团 ${info.versionName}（$code），启用 ${yes(AutoBillAccessibilityService.isCaptureEnabled(context))}，" +
            "始终显示 ${yes(AutoBillAccessibilityService.isAlwaysShow(context))}，仅本地 OCR ${yes(AutoBillAccessibilityService.isOcrOnly(context))}，" +
            "${AutoBillAccessibilityService.getAutoHideSeconds(context)} 秒收起，系统截图后问 ${yes(AutoBillAccessibilityService.isWatchingShots(context))}"
    }

    @Synchronized
    fun clear(context: Context) {
        open(context)
        ring.clear()
        file?.delete()
    }

    /** 手机和设置的情况放最前面，后面是一条条记录。 */
    @Synchronized
    fun text(context: Context): String {
        open(context)
        return (head(context) + "" + "—— 记录（越往下越新）——" + ring.lines().ifEmpty { listOf("还没有记录") }).joinToString("\n")
    }

    /** 存成文件，打开系统的分享界面，发给谁由用户选。 */
    fun share(context: Context): Boolean = try {
        val name = "橙团截屏记录-${SimpleDateFormat("MMdd-HHmm", Locale.US).format(Date())}.txt"
        val dir = File(context.cacheDir, "logs").apply { deleteRecursively(); mkdirs() }
        val out = File(dir, name).apply { writeText(text(context)) }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.packages", out)
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_STREAM, uri)
            clipData = ClipData.newUri(context.contentResolver, name, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(send, "发送运行记录").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION))
        true
    } catch (_: Exception) {
        false
    }

    private fun open(context: Context) {
        if (file != null) return
        val f = File(context.filesDir, FILE)
        file = f
        try {
            if (f.exists()) ring.restore(f.readLines())
        } catch (_: Exception) {
        }
    }

    @Synchronized
    private fun save(fresh: Boolean?) {
        if (fresh == true) saving = false
        if (fresh == false) savingLater = false
        val to = file ?: return
        val lines = ring.lines()
        try {
            val tmp = File(to.path + ".tmp")
            tmp.writeText(lines.joinToString("\n"))
            tmp.renameTo(to)
        } catch (_: Exception) {
        }
    }

    private fun head(context: Context): List<String> {
        val state = AutoBillAccessibilityService.accessibilityState(context)
        val diag = AutoBillAccessibilityService.diagnosticsSnapshot(context)
        fun yes(v: Any?) = when (v) { true -> "是"; false -> "否"; else -> "查不出" }
        val saver = try {
            context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName)
        } catch (_: Exception) {
            null
        }
        return listOf(
            "橙团截屏记账运行记录 ${clock.format(Date())}",
            "${setup(context)}，团子 ${AutoBillAccessibilityService.bubbleLook(context)}",
            "手机 ${Build.MANUFACTURER} ${Build.MODEL}，安卓 ${Build.VERSION.RELEASE}（${Build.VERSION.SDK_INT}），${Build.DISPLAY}",
            "无障碍：系统里开着 ${yes(state["enabled"])}，在运行 ${yes(state["connected"])}，被限制 ${yes(state["restricted"])}，旧版也开着 ${yes(state["other"])}",
            "不受电池优化限制 ${yes(saver)}，显示在其他应用上层 ${yes(diag["canDrawOverlays"])}，系统藏了团子 ${yes(diag["overlayHidden"])}",
            "这次运行：事件 ${diag["eventCount"]} 次，弹出 ${diag["shownCount"]} 次，最近错误：${diag["lastError"].toString().ifEmpty { "无" }}",
            "各种消息：${AutoBillAccessibilityService.eventCounts().ifEmpty { "一次都没收到" }}",
        ) + exits(context)
    }

    /** 系统记着的、橙团前几次是怎么被关掉的。有的手机会自己清后台，无障碍跟着断。 */
    private fun exits(context: Context): List<String> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        return try {
            context.getSystemService(ActivityManager::class.java).getHistoricalProcessExitReasons(null, 0, 6).map {
                "上次退出 ${clock.format(Date(it.timestamp))} 原因 ${it.reason} ${it.description.orEmpty().take(80)}"
            }
        } catch (_: Exception) {
            emptyList()
        }
    }
}
