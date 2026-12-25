package cn.rexding.tuantuan

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.accessibilityservice.AccessibilityService.TakeScreenshotCallback
import android.accessibilityservice.AccessibilityService.ScreenshotResult
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import cn.rexding.tuantuan.ocr.LocalOcr
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * 截屏记账：
 * - 只在无障碍配置里列出的应用（微信 / 支付宝等）中监听窗口变化；
 * - 页面文字命中「支付成功 / 账单详情」等关键词时，显示一个悬浮的「📸 截屏记账」按钮；
 * - 用户点击按钮才调用 takeScreenshot（Android 11+），可以连续截多张，点对勾后
 *   把图片路径交给 Flutter 在后台识别，不离开正在用的应用；悬浮团子显示进度（[CaptureJob]），
 *   记好了点开才打开 App 确认。
 *
 * 无障碍服务本身不解析、不上传任何屏幕文字，只在本机做关键词匹配。
 */
private data class PageSample(
    val id: Long,
    val at: Long,
    val pkg: String,
    val activity: String,
    val title: String,
    val preview: String,
    val fullText: String,
    val meta: String,
    val anchors: List<String>,
)

private data class TriggerRule(
    val id: Long,
    val at: Long,
    val pkg: String,
    val activity: String,
    val title: String,
    val anchors: List<String>,
)

open class AutoBillAccessibilityService : AccessibilityService() {

    companion object {
        const val PREFS_NAME = "auto_bill"
        const val KEY_ENABLED = "enabled"
        const val KEY_OCR_ONLY = "ocr_only"
        const val KEY_ALWAYS_SHOW = "always_show"
        const val KEY_AUTO_HIDE_SECONDS = "auto_hide_seconds"
        const val KEY_POS_X = "pos_x_frac"
        const val KEY_POS_Y = "pos_y_frac"
        const val KEY_SAMPLING_ENABLED = "sampling_enabled"
        const val DEFAULT_AUTO_HIDE_SECONDS = 15
        const val KEY_BUBBLE_DP = "bubble_dp"
        const val KEY_BUBBLE_OPACITY = "bubble_opacity"
        const val DEFAULT_BUBBLE_DP = 52
        // 与 App 默认主题（cream-strawberry）保持一致的配色。
        val THEME_PRIMARY = 0xFFFF8A80.toInt()
        val THEME_PRIMARY_SOFT = 0xFFFFE1DC.toInt()
        val THEME_ON_PRIMARY = 0xFF3A2B28.toInt()
        val THEME_TEXT = 0xFF4A3F3A.toInt()
        val THEME_TEXT2 = 0xFF6E5F57.toInt()
        val THEME_OK = 0xFF3E9B6E.toInt()
        val THEME_BORDER = 0xFFF3E4D8.toInt()
        val THEME_SURFACE2 = 0xFFFFF1E6.toInt()
        const val OCR_MAX_TEXT_LENGTH = 40
        const val OCR_CACHE_TTL_MS = 2500L
        const val OCR_SETTLE_MS = 250L
        const val OCR_RETRY_DELAY_MS = 350L
        /** 藏起团子到截图之间留的时间，够画完两三帧。 */
        private const val HIDE_BEFORE_CAPTURE_MS = 80L
        const val OCR_MIN_INTERVAL_MS = 800L
        const val OCR_SHORT_TEXT = 20
        const val OCR_UNSETTLED_MIN_LEN = 100
        const val OCR_MAX_RETRIES = 4
        const val OCR_MAX_WIDTH = 900
        const val PENDING_FILE = "pending_screenshot_capture.json"
        const val SAMPLES_FILE = "page_samples.json"
        const val RULES_FILE = "trigger_rules.json"
        const val MAX_SAMPLES = 30
        const val MAX_RULES = 50
        const val MAX_CAPTURES = 30
        const val CACHE_DIR = "screenshot_bills"

        /** 结果先是一条带字的，这么久没点就收成小图标。 */
        const val JOB_PILL_MS = 10_000L

        /** 这么久没消息，就当 App 那边出了问题，让用户点开看。 */
        const val JOB_TIMEOUT_MS = 180_000L

        @Volatile
        var instance: AutoBillAccessibilityService? = null

        // 下面三个只在主线程用。
        /** 有点过对勾、等 App 在后台取走的截图。 */
        private var submitted = false

        /** 用户点开的是哪一次，App 打开后取走。 */
        private var openTicket: String? = null
        private var appVisible = false

        fun isCaptureSubmitted(): Boolean = submitted

        /** 后台处理不了（要登录、要同意）：截图留着，等 App 打开后由首页接着处理。 */
        fun releaseSubmitted() {
            submitted = false
        }

        fun takeOpenTicket(): String? = openTicket.also { openTicket = null }

        /** App 自己在前台时有自己的提示，不再叠一个悬浮的。 */
        fun setAppVisible(visible: Boolean) {
            appVisible = visible
            instance?.onAppVisibleChanged()
        }

        // 最近一次事件/检测结果（只在内存里，不存屏幕文字，供设置页诊断用）。
        @Volatile private var diagLastEventAt = 0L
        @Volatile private var diagLastPackage = ""
        @Volatile private var diagLastEventType = ""
        @Volatile private var diagEventCount = 0
        @Volatile private var diagTextLength = 0
        @Volatile private var diagRootNull = false
        @Volatile private var diagMatchedKeyword = ""
        @Volatile private var diagHasMoney = false
        @Volatile private var diagShown = false
        @Volatile private var diagLastError = ""
        @Volatile private var diagOcrCount = 0
        @Volatile private var diagOcrLastDelayMs = 0L
        @Volatile private var diagOcrLastShotMs = 0L
        @Volatile private var diagOcrLastPrepMs = 0L
        @Volatile private var diagOcrLastRecognizeMs = 0L
        @Volatile private var diagOcrLastEvalMs = 0L
        @Volatile private var diagOcrLastTotalMs = 0L
        @Volatile private var diagOcrLastTextLength = 0
        @Volatile private var diagOcrLastMatched = ""
        @Volatile private var diagOcrLastHasMoney = false
        @Volatile private var diagOcrLastError = ""

        fun isAlwaysShow(context: Context): Boolean {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            return prefs.getBoolean(KEY_ALWAYS_SHOW, false)
        }

        fun setAlwaysShow(context: Context, alwaysShow: Boolean) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_ALWAYS_SHOW, alwaysShow)
                .apply()
            instance?.onSettingsChanged()
        }

        fun getAutoHideSeconds(context: Context): Int {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            return prefs.getInt(KEY_AUTO_HIDE_SECONDS, DEFAULT_AUTO_HIDE_SECONDS).coerceIn(0, 300)
        }

        fun setAutoHideSeconds(context: Context, seconds: Int) {
            val normalized = seconds.coerceIn(0, 300)
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putInt(KEY_AUTO_HIDE_SECONDS, normalized)
                .apply()
            instance?.onSettingsChanged()
        }

        /** 悬浮团子的样子：大小（dp）、不透明度（%）、中心点在屏幕上的位置（%，没动过就没有）。 */
        fun bubbleLook(context: Context): Map<String, Int> {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            return buildMap {
                put("size", prefs.getInt(KEY_BUBBLE_DP, DEFAULT_BUBBLE_DP).coerceIn(36, 72))
                put("opacity", prefs.getInt(KEY_BUBBLE_OPACITY, 100).coerceIn(30, 100))
                if (prefs.contains(KEY_POS_X) && prefs.contains(KEY_POS_Y)) {
                    put("x", (prefs.getFloat(KEY_POS_X, 0f) * 100).roundToInt())
                    put("y", (prefs.getFloat(KEY_POS_Y, 0f) * 100).roundToInt())
                }
            }
        }

        /** [look] 和 [bubbleLook] 同一个写法，没写位置就回到默认位置。 */
        fun setBubbleLook(context: Context, look: Map<*, *>) {
            fun number(key: String) = (look[key] as? Number)?.toInt()
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit().apply {
                putInt(KEY_BUBBLE_DP, (number("size") ?: DEFAULT_BUBBLE_DP).coerceIn(36, 72))
                putInt(KEY_BUBBLE_OPACITY, (number("opacity") ?: 100).coerceIn(30, 100))
                val x = number("x")
                val y = number("y")
                if (x == null || y == null) {
                    remove(KEY_POS_X)
                    remove(KEY_POS_Y)
                } else {
                    putFloat(KEY_POS_X, x.coerceIn(0, 100) / 100f)
                    putFloat(KEY_POS_Y, y.coerceIn(0, 100) / 100f)
                }
            }.apply()
            instance?.onBubbleLookChanged()
        }

        fun diagnosticsSnapshot(context: Context): Map<String, Any> {
            return mapOf(
                "serviceConnected" to (instance != null),
                "captureEnabled" to isCaptureEnabled(context),
                "alwaysShow" to isAlwaysShow(context),
                "autoHideSeconds" to getAutoHideSeconds(context),
                "lastEventAt" to diagLastEventAt,
                "lastPackage" to diagLastPackage,
                "lastEventType" to diagLastEventType,
                "eventCount" to diagEventCount,
                "textLength" to diagTextLength,
                "rootNull" to diagRootNull,
                "matchedKeyword" to diagMatchedKeyword,
                "hasMoney" to diagHasMoney,
                "shown" to diagShown,
                "overlayShowing" to (instance?.overlayView != null),
                "lastError" to diagLastError,
                "ocrCount" to diagOcrCount,
                "ocrLastDelayMs" to diagOcrLastDelayMs,
                "ocrLastShotMs" to diagOcrLastShotMs,
                "ocrLastPrepMs" to diagOcrLastPrepMs,
                "ocrLastRecognizeMs" to diagOcrLastRecognizeMs,
                "ocrLastEvalMs" to diagOcrLastEvalMs,
                "ocrLastTotalMs" to diagOcrLastTotalMs,
                "ocrLastTextLength" to diagOcrLastTextLength,
                "ocrLastMatched" to diagOcrLastMatched,
                "ocrLastHasMoney" to diagOcrLastHasMoney,
                "ocrLastError" to diagOcrLastError,
            )
        }

        fun isSamplingEnabled(context: Context): Boolean {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            return prefs.getBoolean(KEY_SAMPLING_ENABLED, false)
        }

        fun setSamplingEnabled(context: Context, enabled: Boolean) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_SAMPLING_ENABLED, enabled)
                .apply()
            instance?.onSamplingChanged()
        }

        private val GENERIC_ANCHOR_WORDS = setOf(
            "确定", "取消", "返回", "完成", "更多", "查看", "复制", "分享", "保存", "关闭", "删除",
            "编辑", "下一步", "上一步", "首页", "我的", "设置", "搜索", "客服", "消息", "发现",
            "刷新", "提交", "确认", "好的", "帮助", "详情", "账单", "订单", "商品", "服务",
            "支付", "付款", "收款", "转账", "备注", "标签", "分类", "记录", "全部", "筛选",
            "管理", "添加", "选择", "请输入", "加载中", "已发货", "待付款", "加入购物车",
        )

        private fun extractAnchors(text: String): List<String> {
            val white = Regex("\\s+")
            val hasDigits = Regex("[0-9¥￥%]")
            val out = LinkedHashSet<String>()
            for (raw in text.split('\n')) {
                val line = raw.replace(white, "")
                if (line.length !in 2..12) continue
                if (hasDigits.containsMatchIn(line)) continue
                if (line in GENERIC_ANCHOR_WORDS) continue
                out.add(line)
            }
            // 短词被更长的词包含时只保留更长的，避免「详情」和「账单详情」重复计数。
            val list = out.toList()
            val filtered = list.filter { a -> list.none { b -> b != a && b.contains(a) } }
            return filtered.take(8)
        }

        private fun sampleTitle(anchors: List<String>, text: String): String {
            if (anchors.isNotEmpty()) return anchors.first()
            val first = text.split('\n').map { it.trim() }.firstOrNull { it.isNotEmpty() } ?: "未命名页面"
            return if (first.length > 14) first.take(14) else first
        }

        private fun buildPreview(text: String): String {
            val lines = text.split('\n').map { it.trim() }.filter { it.isNotEmpty() }.take(6)
            val joined = lines.joinToString(" · ")
            return if (joined.length > 240) joined.take(240) else joined
        }

        private fun readJsonArray(context: Context, name: String): JSONArray {
            val file = File(context.filesDir, name)
            if (!file.exists()) return JSONArray()
            return try {
                JSONArray(file.readText())
            } catch (_: Exception) {
                JSONArray()
            }
        }

        private fun writeJsonArray(context: Context, name: String, arr: JSONArray) {
            try {
                File(context.filesDir, name).writeText(arr.toString())
            } catch (_: Exception) {
            }
        }

        private fun anchorsFromJson(obj: JSONObject): List<String> {
            val arr = obj.optJSONArray("anchors") ?: return emptyList()
            val out = mutableListOf<String>()
            for (i in 0 until arr.length()) {
                val v = arr.optString(i, "")
                if (v.isNotEmpty()) out.add(v)
            }
            return out
        }

        private fun loadSamples(context: Context): List<PageSample> {
            val arr = readJsonArray(context, SAMPLES_FILE)
            val out = mutableListOf<PageSample>()
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                out.add(
                    PageSample(
                        id = o.optLong("id"),
                        at = o.optLong("at", o.optLong("id")),
                        pkg = o.optString("pkg"),
                        activity = o.optString("activity"),
                        title = o.optString("title", "未命名页面"),
                        preview = o.optString("preview"),
                        fullText = o.optString("full_text"),
                        meta = o.optString("meta"),
                        anchors = anchorsFromJson(o),
                    ),
                )
            }
            return out
        }

        private fun loadRules(context: Context): List<TriggerRule> {
            val arr = readJsonArray(context, RULES_FILE)
            val out = mutableListOf<TriggerRule>()
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                out.add(
                    TriggerRule(
                        id = o.optLong("id"),
                        at = o.optLong("at", o.optLong("id")),
                        pkg = o.optString("pkg"),
                        activity = o.optString("activity"),
                        title = o.optString("title", "触发页"),
                        anchors = anchorsFromJson(o),
                    ),
                )
            }
            return out
        }

        private fun saveRules(context: Context, rules: List<TriggerRule>) {
            val arr = JSONArray()
            for (r in rules.take(MAX_RULES)) {
                val anchors = JSONArray()
                for (a in r.anchors) anchors.put(a)
                arr.put(
                    JSONObject()
                        .put("id", r.id)
                        .put("at", r.at)
                        .put("pkg", r.pkg)
                        .put("activity", r.activity)
                        .put("title", r.title)
                        .put("anchors", anchors),
                )
            }
            writeJsonArray(context, RULES_FILE, arr)
        }

        private fun signature(pkg: String, activity: String, anchors: List<String>): String {
            return pkg + "|" + activity + "|" + anchors.joinToString(",")
        }

        fun getPageSamplesForUi(context: Context): List<Map<String, Any>> {
            val rules = loadRules(context)
            val ruleSigs = rules.map { signature(it.pkg, it.activity, it.anchors) }.toSet()
            return loadSamples(context).map { s ->
                mapOf(
                    "id" to s.id,
                    "at" to s.at,
                    "pkg" to s.pkg,
                    "activity" to s.activity,
                    "title" to s.title,
                    "preview" to s.preview,
                    "fullText" to s.fullText,
                    "meta" to s.meta,
                    "anchors" to s.anchors,
                    "inRules" to ruleSigs.contains(signature(s.pkg, s.activity, s.anchors)),
                )
            }
        }

        fun clearPageSamples(context: Context) {
            try {
                File(context.filesDir, SAMPLES_FILE).delete()
            } catch (_: Exception) {
            }
        }

        fun getTriggerRulesForUi(context: Context): List<Map<String, Any>> {
            return loadRules(context).map { r ->
                mapOf(
                    "id" to r.id,
                    "at" to r.at,
                    "pkg" to r.pkg,
                    "title" to r.title,
                    "anchors" to r.anchors,
                )
            }
        }

        fun addTriggerRuleFromSample(context: Context, sampleId: Long): List<Map<String, Any>> {
            val sample = loadSamples(context).firstOrNull { it.id == sampleId }
                ?: return getTriggerRulesForUi(context)
            val rules = loadRules(context).toMutableList()
            val sig = signature(sample.pkg, sample.activity, sample.anchors)
            if (rules.none { signature(it.pkg, it.activity, it.anchors) == sig }) {
                val now = System.currentTimeMillis()
                rules.add(
                    0,
                    TriggerRule(
                        id = now,
                        at = now,
                        pkg = sample.pkg,
                        activity = sample.activity,
                        title = sample.title,
                        anchors = sample.anchors,
                    ),
                )
                saveRules(context, rules)
            }
            return getTriggerRulesForUi(context)
        }

        fun removeTriggerRule(context: Context, ruleId: Long): List<Map<String, Any>> {
            val rules = loadRules(context).filter { it.id != ruleId }
            saveRules(context, rules)
            return getTriggerRulesForUi(context)
        }

        private fun matchCustomTrigger(
            context: Context,
            pkg: String,
            activity: String,
            compact: String,
        ): String? {
            val rules = loadRules(context)
            for (rule in rules) {
                if (rule.pkg != pkg) continue
                val anchors = rule.anchors
                    .map { it.replace(Regex("\\s+"), "") }
                    .filter { it.isNotEmpty() }
                if (anchors.isNotEmpty()) {
                    val need = minOf(2, anchors.size)
                    var hit = 0
                    for (a in anchors) {
                        if (compact.contains(a)) hit++
                    }
                    if (hit >= need) return rule.title
                } else if (rule.activity.isNotEmpty() && rule.activity == activity) {
                    return rule.title
                }
            }
            return null
        }

        private fun recordPageSample(
            context: Context,
            pkg: String,
            activity: String,
            text: String,
            meta: String,
        ) {
            val anchors = extractAnchors(text)
            val title = sampleTitle(anchors, text)
            val preview = buildPreview(text)
            val fullText = if (text.length > 6000) text.take(6000) else text
            val id = System.currentTimeMillis()
            val sig = signature(pkg, activity, anchors)
            val old = loadSamples(context)
            val kept = old.filter { item ->
                if (signature(item.pkg, item.activity, item.anchors) == sig) {
                    false
                } else if (anchors.isNotEmpty() && item.pkg == pkg && item.activity == activity && item.anchors.isEmpty()) {
                    // 之前只有标题的空样本，被带完整文字的样本替换掉。
                    false
                } else {
                    true
                }
            }
            val samples = mutableListOf(PageSample(id, id, pkg, activity, title, preview, fullText, meta, anchors))
            samples.addAll(kept.take(MAX_SAMPLES - 1))
            val arr = JSONArray()
            for (s in samples) {
                val a = JSONArray()
                for (x in s.anchors) a.put(x)
                arr.put(
                    JSONObject()
                        .put("id", s.id)
                        .put("at", s.at)
                        .put("pkg", s.pkg)
                        .put("activity", s.activity)
                        .put("title", s.title)
                        .put("preview", s.preview)
                        .put("full_text", s.fullText)
                        .put("meta", s.meta)
                        .put("anchors", a),
                )
            }
            writeJsonArray(context, SAMPLES_FILE, arr)
        }

        private fun mergeTexts(base: String, extra: String): String {
            if (extra.isBlank()) return base
            val seen = LinkedHashSet<String>()
            val out = StringBuilder()
            for (raw in (base + "\n" + extra).split('\n')) {
                val line = raw.trim()
                if (line.isEmpty()) continue
                if (seen.add(line)) out.append(line).append('\n')
            }
            return out.toString()
        }

        private fun eventTypeName(eventType: Int): String {
            return when (eventType) {
                AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> "窗口切换"
                AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED -> "页面内容变化"
                AccessibilityEvent.TYPE_WINDOWS_CHANGED -> "窗口列表变化"
                else -> "其他($eventType)"
            }
        }

        /** 无障碍服务是否已在系统设置里开启。 */
        fun isAccessibilityEnabled(context: Context): Boolean {
            val enabled = try {
                Settings.Secure.getInt(context.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, 0) == 1
            } catch (_: Exception) {
                false
            }
            if (!enabled) return false
            val services = try {
                Settings.Secure.getString(context.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
            } catch (_: Exception) {
                null
            } ?: return false
            val expected = ComponentName(context, AutoBillAccessibilityService::class.java)
            val splitter = TextUtils.SimpleStringSplitter(':')
            splitter.setString(services)
            while (splitter.hasNext()) {
                val name = splitter.next()
                val cn = ComponentName.unflattenFromString(name) ?: continue
                if (cn == expected) return true
            }
            return false
        }

        fun isCaptureEnabled(context: Context): Boolean {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            // 默认关闭：由用户在设置页明确开启后才开始监听支持的应用。
            return prefs.getBoolean(KEY_ENABLED, false)
        }

        fun setCaptureEnabled(context: Context, enabled: Boolean) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_ENABLED, enabled)
                .apply()
            instance?.onEnabledChanged()
        }

        /**
         * 是否「仅用本地 OCR」识别页面：默认关闭，即文字优先、OCR 兜底
         * （页面文字能读到时更快，WebView 读不到时自动用本机 OCR）。
         * 开启后不读取页面节点文字，只接收支持应用的窗口事件，
         * 用无障碍截屏 + 本机 OCR 判断账单页面。
         */
        fun isOcrOnly(context: Context): Boolean {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            return prefs.getBoolean(KEY_OCR_ONLY, false)
        }

        fun setOcrOnly(context: Context, enabled: Boolean) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_OCR_ONLY, enabled)
                .apply()
            instance?.onOcrModeChanged()
        }

        /** 读取并清空待处理的截屏文件列表（不存在或已失效的路径会被过滤掉）。 */
        /** 从其他应用分享进来的图片和悬浮截屏走同一条路；还有没取走的就接在后面。 */
        @Synchronized
        fun addPendingCapture(context: Context, paths: List<String>) {
            val all = JSONArray()
            for (p in consumePendingCapture(context) + paths) all.put(p)
            File(context.filesDir, PENDING_FILE).writeText(all.toString())
        }

        @Synchronized
        fun consumePendingCapture(context: Context): List<String> {
            submitted = false
            val file = File(context.filesDir, PENDING_FILE)
            if (!file.exists()) return emptyList()
            val text = try {
                file.readText()
            } catch (_: Exception) {
                ""
            }
            try {
                file.delete()
            } catch (_: Exception) {
            }
            if (text.isBlank()) return emptyList()
            val paths = mutableListOf<String>()
            try {
                val arr = JSONArray(text)
                for (i in 0 until arr.length()) {
                    val p = arr.optString(i, "")
                    if (p.isNotEmpty() && File(p).exists()) paths.add(p)
                }
            } catch (_: Exception) {
            }
            return paths
        }

        private val SUPPORTED_PACKAGES = setOf(
            "com.tencent.mm", // 微信
            "com.eg.android.AlipayGphone", // 支付宝
            "com.unionpay", // 云闪付
            "com.sankuai.meituan", // 美团
            "com.sankuai.meituan.takeoutnew", // 美团外卖
            "com.dianping.v1", // 大众点评
            "me.ele", // 饿了么
            "com.xunmeng.pinduoduo", // 拼多多
            "com.taobao.taobao", // 淘宝
            "com.tmall.wireless", // 天猫
            "com.jingdong.app.mall", // 京东
            "com.taobao.idlefish", // 闲鱼
            "com.wudaokou.hippo", // 盒马
            "com.ss.android.ugc.aweme", // 抖音
            "com.smile.gifmaker", // 快手
            "com.xingin.xhs", // 小红书
            "com.huawei.wallet", // 华为钱包
            "com.icbc", // 工商银行
            "cmb.pb", // 招商银行
            "com.android.bankabc", // 农业银行
            "com.chinamworld.main", // 建设银行
            "com.chinamworld.bocmbci", // 中国银行
            "com.bankcomm.Bankcomm", // 交通银行
        )

        private val BILL_KEYWORDS = listOf(
            "支付成功", "付款成功", "交易成功", "付款完成", "支付完成", "扣款成功", "扣费成功",
            "支付凭证", "付款凭证", "账单详情", "交易详情", "付款详情", "支付详情", "订单详情", "退款详情",
            "退款成功", "收款成功", "交易单号", "商户单号", "商家订单号", "支付结果", "付款结果",
            "订单编号", "实付金额", "已支付", "向商家付款", "实付款", "实付", "订单金额", "商品总价",
            "账单", "交易记录", "收支明细", "消费记录", "付款码", "收银台", "待付款",
            "订单信息", "确认收货", "查看物流", "原账单", "账单分类",
            "转账单号", "转账说明", "转账时间", "收款时间", "转账详情", "微信转账",
            "已存入零钱", "已收款", "待收款", "收款到账",
            "付款金额", "支付方式", "支付时间", "红包详情", "微信红包", "已领取",
        )

        private val AMOUNT_REGEX = Regex("[¥￥]|\\d+\\.\\d{2}|金额|元|合计")
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var overlayView: View? = null
    private var overlayParams: WindowManager.LayoutParams? = null
    private val captures = mutableListOf<File>()
    private var job: CaptureJob? = null
    private var jobRunnable: Runnable? = null

    /** 正在截图或正在记，悬浮团子不能自动消失，也不用再判断页面。 */
    private val busy: Boolean
        get() = captures.isNotEmpty() || job != null
    private var captureInFlight = false
    private var lastCaptureAt = 0L
    private var lastEvaluateAt = 0L
    private var lastOverlayErrorToastAt = 0L
    private var evaluateRunnable: Runnable? = null
    private var autoHideRunnable: Runnable? = null
    private var overlayDragged = false
    private var overlayShowsPanel = false
    private var idleOverlayX: Int? = null
    private var idleOverlayY: Int? = null
    private var suppressUntilPageChange = false
    private var currentPageActivity = ""
    private var sampleRunnable: Runnable? = null
    private var pendingSamplePkg = ""
    private var pendingSampleActivity = ""
    private var pendingSampleEventText = ""
    private var lastPollKey = ""
    private var lastCollectNodes = 0
    private var lastCollectMaxDepth = 0
    private var lastWindowCount = 0
    private var lastWindowTitles = ""
    private var ocrInFlight = false
    private var lastOcrRequestAt = 0L
    private var ocrScheduleRunnable: Runnable? = null
    private var ocrFirstRun = true
    private var ocrRetryCount = 0
    private var ocrCachedActivity = ""
    private var ocrCachedText = ""
    private var ocrCachedAt = 0L
    private val samplingPoll = object : Runnable {
        override fun run() {
            try {
                if (isSamplingEnabled(this@AutoBillAccessibilityService) && !isOcrOnly(this@AutoBillAccessibilityService)) {
                    val root = try {
                        rootInActiveWindow
                    } catch (_: Exception) {
                        null
                    }
                    val pkg = root?.packageName?.toString()
                    if (pkg != null && pkg in SUPPORTED_PACKAGES) {
                        val text = readPageText(pkg)
                        val key = pkg + "|" + text.hashCode()
                        if (key != lastPollKey) {
                            lastPollKey = key
                            scheduleSample(pkg, currentPageActivity, "", 700)
                        }
                    } else {
                        lastPollKey = ""
                    }
                }
            } catch (_: Exception) {
            } finally {
                if (isSamplingEnabled(this@AutoBillAccessibilityService)) {
                    mainHandler.postDelayed(this, 1500L)
                }
            }
        }
    }

    private val windowManager: WindowManager
        get() = getSystemService(Context.WINDOW_SERVICE) as WindowManager

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        ensureWebAccessibilityInfo()
        cleanupOldCaptures()
        if (isSamplingEnabled(this) && !isOcrOnly(this)) {
            mainHandler.removeCallbacks(samplingPoll)
            mainHandler.postDelayed(samplingPoll, 600L)
        }
    }

    /**
     * 无障碍服务运行时配置：
     * - 文字优先模式（默认）：打开页面节点/窗口文字读取（WebView 拿不到节点时仍由 OCR 兜底）；
     * - 仅 OCR 模式：不请求读取 WebView 节点，只接收窗口变化事件并用本机 OCR。
     * 两种模式都不请求 FLAG_REQUEST_ENHANCED_WEB_ACCESSIBILITY，避免依赖第三方 App 的 WebView 节点。
     */
    private fun ensureWebAccessibilityInfo() {
        try {
            val info = serviceInfo ?: return
            val ocrOnly = isOcrOnly(this)
            val requiredFlags = if (ocrOnly) {
                AccessibilityServiceInfo.DEFAULT or
                    AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS
            } else {
                AccessibilityServiceInfo.DEFAULT or
                    AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS or
                    AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS or
                    AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS
            }
            val requiredEvents = AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED or
                AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED or
                AccessibilityEvent.TYPE_WINDOWS_CHANGED
            if (info.flags != requiredFlags ||
                info.eventTypes != requiredEvents ||
                info.notificationTimeout != 100L
            ) {
                info.flags = requiredFlags
                info.eventTypes = requiredEvents
                info.notificationTimeout = 100L
                serviceInfo = info
            }
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        autoHideRunnable = null
        evaluateRunnable = null
        sampleRunnable = null
        ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
        ocrScheduleRunnable = null
        ocrInFlight = false
        hideOverlay()
        instance = null
        super.onDestroy()
    }

    override fun onInterrupt() {
        // 不需要处理。
    }

    fun onEnabledChanged() {
        onSettingsChanged()
    }

    fun onSettingsChanged() {
        if (!isCaptureEnabled(this)) {
            clearCaptures()
            setJob(null)
            hideOverlay()
            return
        }
        if (!isAlwaysShow(this) && !busy && overlayView != null) {
            hideOverlay()
            return
        }
        if (overlayView != null && !busy) {
            scheduleAutoHide()
        }
    }

    /** 正显示着就马上换成新的样子；正在截图确认时不打断。 */
    fun onBubbleLookChanged() {
        if (overlayView == null || busy) return
        hideOverlay()
        showOverlay()
    }

    /** 没在拖动、没在截图时的不透明度。 */
    private fun idleAlpha(): Float =
        if (busy) 1f else bubbleLook(this).getValue("opacity") / 100f

    fun onSamplingChanged() {
        mainHandler.removeCallbacks(samplingPoll)
        if (!isSamplingEnabled(this)) {
            sampleRunnable?.let { mainHandler.removeCallbacks(it) }
            sampleRunnable = null
        } else if (!isOcrOnly(this)) {
            lastPollKey = ""
            mainHandler.postDelayed(samplingPoll, 600L)
        }
    }

    fun onOcrModeChanged() {
        ocrCachedActivity = ""
        ocrCachedText = ""
        ocrCachedAt = 0L
        ocrRetryCount = 0
        lastOcrRequestAt = 0L
        suppressUntilPageChange = false
        ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
        ocrScheduleRunnable = null
        ensureWebAccessibilityInfo()
        onSamplingChanged()
        if (isCaptureEnabled(this) && !isAlwaysShow(this) && !busy) {
            hideOverlay()
        }
    }

    private fun cancelAutoHide() {
        autoHideRunnable?.let { mainHandler.removeCallbacks(it) }
        autoHideRunnable = null
    }

    /// 空闲悬浮条按配置的无操作时长自动收起；开始截屏（已截到图）后不再自动消失。
    private fun scheduleAutoHide() {
        cancelAutoHide()
        if (busy || overlayView == null) return
        val seconds = getAutoHideSeconds(this)
        if (seconds <= 0) return
        val runnable = Runnable {
            autoHideRunnable = null
            if (!busy && overlayView != null && isCaptureEnabled(this)) {
                suppressUntilPageChange = true
                hideOverlay()
            }
        }
        autoHideRunnable = runnable
        mainHandler.postDelayed(runnable, seconds * 1000L)
    }

    private fun resetAutoHideFromTouch() {
        if (!busy) scheduleAutoHide()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        try {
            handleAccessibilityEvent(event)
        } catch (e: Exception) {
            diagLastError = "处理事件异常：${e.javaClass.simpleName} ${e.message ?: ""}".take(180)
        }
    }

    private fun handleAccessibilityEvent(event: AccessibilityEvent) {
        if (!isCaptureEnabled(this)) {
            if (overlayView != null) hideOverlay()
            return
        }
        val pkg = event.packageName?.toString() ?: return
        if (pkg !in SUPPORTED_PACKAGES) return

        // 记录最近一次事件（只记包名/类型/长度，不存屏幕文字）。
        if (pkg != diagLastPackage) {
            suppressUntilPageChange = false
            currentPageActivity = ""
        }
        diagLastEventAt = System.currentTimeMillis()
        diagLastPackage = pkg
        diagLastEventType = eventTypeName(event.eventType)
        diagEventCount++

        // 已经开始截屏、或上一次还在记，悬浮条保持现在的样子，跨页面、跨应用都在。
        if (busy) return

        if (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            suppressUntilPageChange = false
            currentPageActivity = event.className?.toString() ?: ""
            pendingSampleEventText = ""
            ocrCachedActivity = ""
            ocrCachedText = ""
            ocrCachedAt = 0L
            ocrRetryCount = 0
            lastOcrRequestAt = 0L
            ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
            ocrScheduleRunnable = null
        }

        // 采样模式：在支持的 App 里悄悄记录最近打开的页面（只存本机），供用户挑选触发页。
        if (isSamplingEnabled(this)) {
            val eventText = try {
                val parts = mutableListOf<String>()
                event.text?.forEach { t -> if (t.toString().isNotBlank()) parts.add(t.toString()) }
                event.contentDescription?.toString()?.takeIf { it.isNotBlank() }?.let { parts.add(it) }
                parts.joinToString("\n")
            } catch (_: Exception) {
                ""
            }
            scheduleSample(pkg, currentPageActivity, eventText)
        }

        // 「始终显示」模式不读页面文字，进入支持的应用就显示悬浮按钮（默认关闭，可在设置里打开）。
        if (isAlwaysShow(this)) {
            diagRootNull = false
            diagTextLength = 0
            diagMatchedKeyword = "（始终显示）"
            diagHasMoney = false
            if (suppressUntilPageChange) return
            diagShown = true
            showOverlay()
            return
        }

        // 悬浮条已经在屏幕上：不用再重复读页面、跑 OCR 了。
        // 悬浮条按「自动收起」或「截屏确认 / 取消」结束后，才重新开始判断。
        if (overlayView != null) {
            diagShown = true
            return
        }

        when (event.eventType) {
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                lastEvaluateAt = System.currentTimeMillis()
                evaluatePage(pkg)
            }
            AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED,
            AccessibilityEvent.TYPE_WINDOWS_CHANGED,
            AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED,
            AccessibilityEvent.TYPE_VIEW_CLICKED,
            AccessibilityEvent.TYPE_VIEW_LONG_CLICKED,
            AccessibilityEvent.TYPE_VIEW_FOCUSED,
            AccessibilityEvent.TYPE_VIEW_SCROLLED,
            AccessibilityEvent.TYPE_VIEW_SELECTED,
            AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED -> {
                val now = System.currentTimeMillis()
                if (now - lastEvaluateAt >= 600) {
                    lastEvaluateAt = now
                    evaluatePage(pkg)
                } else {
                    scheduleEvaluate(pkg)
                }
            }
        }
    }

    private fun scheduleEvaluate(pkg: String) {
        evaluateRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            evaluateRunnable = null
            if (!isCaptureEnabled(this) || busy) return@Runnable
            lastEvaluateAt = System.currentTimeMillis()
            evaluatePage(pkg)
        }
        evaluateRunnable = runnable
        mainHandler.postDelayed(runnable, 600)
    }

    private fun readPageText(pkg: String, deep: Boolean = false): String {
        val maxNodes = if (deep) 3000 else 1000
        val maxDepth = if (deep) 45 else 25
        val maxChars = if (deep) 12000 else 7000
        lastCollectNodes = 0
        lastCollectMaxDepth = 0
        lastWindowCount = 0
        val root = try {
            rootInActiveWindow
        } catch (_: Exception) {
            null
        }
        diagRootNull = root == null
        val sb = StringBuilder()
        if (root != null) {
            val rootPkg = try {
                root.packageName?.toString()
            } catch (_: Exception) {
                null
            }
            if (rootPkg == null || rootPkg == pkg) {
                sb.append(collectText(root, maxNodes, maxDepth, maxChars))
            }
        }
        // 活动窗口的文字可能不全（WebView / 多窗口 / 弹窗），再遍历所有交互窗口补齐，并收集窗口标题。
        lastWindowTitles = ""
        val titles = LinkedHashSet<String>()
        try {
            val windowRoots = windows
            lastWindowCount = windowRoots.size
            for (window in windowRoots) {
                val r = window.root ?: continue
                val rPkg = try {
                    r.packageName?.toString()
                } catch (_: Exception) {
                    null
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    try {
                        val title = window.title?.toString()
                        if (!title.isNullOrBlank()) titles.add(title)
                    } catch (_: Exception) {
                    }
                }
                if (rPkg == pkg || rPkg == null) {
                    sb.append('\n').append(collectText(r, maxNodes, maxDepth, maxChars))
                }
            }
        } catch (_: Exception) {
        }
        lastWindowTitles = titles.joinToString(" / ")
        if (lastWindowTitles.isNotEmpty()) {
            sb.append('\n').append(lastWindowTitles).append('\n')
        }
        // 按行去重，保留原顺序。
        val seen = LinkedHashSet<String>()
        val out = StringBuilder()
        for (raw in sb.toString().split('\n')) {
            val line = raw.trim()
            if (line.isEmpty()) continue
            if (seen.add(line)) out.append(line).append('\n')
        }
        return out.toString()
    }

    private fun evaluatePage(pkg: String) {
        // 悬浮条已经弹出（或已截到图）时不再重复判断；已排队的延迟任务也在这一步拦下。
        if (overlayView != null || busy) return
        val evalStartedAt = android.os.SystemClock.uptimeMillis()
        val activity = currentPageActivity

        if (isOcrOnly(this)) {
            // OCR 模式：不读取页面节点文字，只靠本地截屏 OCR 判断账单页面。
            val now = android.os.SystemClock.uptimeMillis()
            val cacheAge = if (ocrCachedAt > 0L) now - ocrCachedAt else Long.MAX_VALUE
            val cacheFresh = ocrCachedActivity == activity &&
                ocrCachedText.isNotEmpty() &&
                cacheAge < OCR_CACHE_TTL_MS
            if (cacheFresh) {
                evaluateText(pkg, activity, ocrCachedText)
                return
            }
            if (suppressUntilPageChange) return
            val delay = if (ocrCachedActivity == activity && ocrCachedText.isNotEmpty()) {
                (OCR_CACHE_TTL_MS - cacheAge).coerceAtLeast(OCR_SETTLE_MS)
            } else {
                OCR_SETTLE_MS
            }
            scheduleOcr(pkg, activity, "", evalStartedAt, delay)
            return
        }

        var text = readPageText(pkg)
        // WebView 的 DOM 树很深，浅层读不到文字时再用更大的遍历上限试一次。
        if (text.length < 40) {
            val deepText = readPageText(pkg, deep = true)
            if (deepText.length > text.length) text = deepText
        }
        val cacheAge = if (ocrCachedAt > 0L) {
            android.os.SystemClock.uptimeMillis() - ocrCachedAt
        } else {
            Long.MAX_VALUE
        }
        val cacheFresh = ocrCachedActivity == activity &&
            ocrCachedText.isNotEmpty() &&
            cacheAge < OCR_CACHE_TTL_MS
        if (text.length < OCR_MAX_TEXT_LENGTH && cacheFresh) {
            text = mergeTexts(text, ocrCachedText)
        }
        val show = evaluateText(pkg, activity, text)
        if (!show && text.length < OCR_MAX_TEXT_LENGTH && !suppressUntilPageChange && !cacheFresh) {
            // 页面节点文字不足时，用本机离线 OCR 兜底识别屏幕文字。
            scheduleOcr(pkg, activity, text, evalStartedAt, OCR_SETTLE_MS)
        }
    }

    private fun scheduleOcr(pkg: String, activity: String, baseText: String, evalStartedAt: Long, delayMs: Long) {
        ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            ocrScheduleRunnable = null
            if (!isCaptureEnabled(this) || busy || ocrInFlight) return@Runnable
            // 悬浮条已弹出就不再兜底 OCR，避免重复截屏识别。
            if (overlayView != null) return@Runnable
            if (!isOcrOnly(this)) {
                val activePkg = try {
                    rootInActiveWindow?.packageName?.toString()
                } catch (_: Exception) {
                    null
                }
                if (activePkg != null && activePkg != pkg) return@Runnable
            }
            requestOcr(pkg, activity, baseText, evalStartedAt)
        }
        ocrScheduleRunnable = runnable
        mainHandler.postDelayed(runnable, delayMs)
    }

    private fun requestOcr(pkg: String, activity: String, baseText: String, evalStartedAt: Long): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
        if (ocrInFlight) return false
        val now = android.os.SystemClock.uptimeMillis()
        if (now - lastOcrRequestAt < OCR_MIN_INTERVAL_MS) return false
        ocrInFlight = true
        lastOcrRequestAt = now
        val requestAt = now
        try {
            takeScreenshot(
                android.view.Display.DEFAULT_DISPLAY,
                mainExecutor,
                object : TakeScreenshotCallback {
                    override fun onSuccess(screenshot: ScreenshotResult) {
                        val shotAt = android.os.SystemClock.uptimeMillis()
                        var bitmap: Bitmap? = null
                        try {
                            val buffer = screenshot.hardwareBuffer
                            val hardware = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
                            bitmap = hardware?.copy(Bitmap.Config.ARGB_8888, false)
                            buffer.close()
                        } catch (_: Exception) {
                            bitmap = null
                        }
                        if (bitmap == null || isBlockedScreen(bitmap)) {
                            bitmap?.recycle()
                            finishOcrFallback(pkg, activity, baseText, "", requestAt, shotAt, shotAt, 0L, evalStartedAt, "截图失败或被禁止")
                            return
                        }
                        val src = bitmap
                        val prepStart = android.os.SystemClock.uptimeMillis()
                        val scaled = try {
                            if (src.width > OCR_MAX_WIDTH) {
                                val h = (src.height.toFloat() * OCR_MAX_WIDTH / src.width).toInt().coerceAtLeast(1)
                                Bitmap.createScaledBitmap(src, OCR_MAX_WIDTH, h, true).also { if (it !== src) src.recycle() }
                            } else {
                                src
                            }
                        } catch (_: Exception) {
                            src
                        }
                        val prepAt = android.os.SystemClock.uptimeMillis()
                        LocalOcr.recognizeBitmap(this@AutoBillAccessibilityService, scaled) { r ->
                            val doneAt = android.os.SystemClock.uptimeMillis()
                            val text = r.getOrNull()?.joinToString("\n") { it.text } ?: ""
                            val error = r.exceptionOrNull()?.let { "OCR 异常：${it.javaClass.simpleName}" } ?: ""
                            finishOcrFallback(pkg, activity, baseText, text, requestAt, shotAt, prepAt, doneAt, evalStartedAt, error)
                        }
                    }

                    override fun onFailure(errorCode: Int) {
                        val at = android.os.SystemClock.uptimeMillis()
                        finishOcrFallback(pkg, activity, baseText, "", requestAt, at, at, at, evalStartedAt, "takeScreenshot 失败 $errorCode")
                    }
                },
            )
            return true
        } catch (e: Exception) {
            ocrInFlight = false
            diagOcrLastError = "requestOcr 异常：${e.javaClass.simpleName}"
            return false
        }
    }

    private fun finishOcrFallback(
        pkg: String,
        activity: String,
        baseText: String,
        ocrText: String,
        requestAt: Long,
        shotAt: Long,
        prepAt: Long,
        doneAt: Long,
        evalStartedAt: Long,
        error: String,
    ) {
        ocrInFlight = false
        if (!isOcrOnly(this)) {
            val activePkg = try {
                rootInActiveWindow?.packageName?.toString()
            } catch (_: Exception) {
                null
            }
            if (activePkg != null && activePkg != pkg) return
        }
        if (currentPageActivity.isNotEmpty() && activity.isNotEmpty() && currentPageActivity != activity) return
        val isFirst = ocrFirstRun
        ocrFirstRun = false
        val trimmedOcr = ocrText.trim()
        val ocrCompact = trimmedOcr.replace(Regex("\\s+"), "")
        val ocrKeyword = BILL_KEYWORDS.firstOrNull { ocrCompact.contains(it) } ?: ""
        val ocrHasMoney = AMOUNT_REGEX.containsMatchIn(ocrCompact)
        val merged = mergeTexts(baseText, trimmedOcr)
        val mergedCompact = merged.replace(Regex("\\s+"), "")
        val mergedKeyword = BILL_KEYWORDS.firstOrNull { mergedCompact.contains(it) } ?: ""
        val mergedHasMoney = AMOUNT_REGEX.containsMatchIn(mergedCompact)
        val matched = mergedKeyword.isNotEmpty() && mergedHasMoney
        // 页面刚切换时截图可能只拍到过场/加载画面（文字很少且不含关键词+金额），
        // 这种结果不算数，隔一小段再拍；内容较多但不匹配账单的页面直接缓存，避免反复 OCR。
        val settled = trimmedOcr.isNotEmpty() && (matched || trimmedOcr.length >= OCR_UNSETTLED_MIN_LEN)
        if (!settled) {
            val tooShort = trimmedOcr.isNotEmpty() && trimmedOcr.length < OCR_SHORT_TEXT
            val canRetry = error.isEmpty() && activity == currentPageActivity && ocrRetryCount < OCR_MAX_RETRIES
            diagOcrCount++
            diagOcrLastError = error.ifEmpty {
                if (canRetry) "页面未加载完，稍后重试" else if (tooShort) "识别到文字过短" else "未识别到账单信息"
            }
            diagOcrLastMatched = ocrKeyword
            diagOcrLastHasMoney = ocrHasMoney
            diagOcrLastTextLength = trimmedOcr.length
            diagOcrLastDelayMs = shotAt - requestAt
            diagOcrLastShotMs = shotAt - requestAt
            diagOcrLastPrepMs = prepAt - shotAt
            diagOcrLastRecognizeMs = doneAt - prepAt
            diagOcrLastEvalMs = 0L
            diagOcrLastTotalMs = android.os.SystemClock.uptimeMillis() - evalStartedAt
            if (canRetry) {
                ocrRetryCount++
                lastOcrRequestAt = 0L
                ocrCachedActivity = ""
                ocrCachedText = ""
                ocrCachedAt = 0L
                scheduleOcr(pkg, activity, baseText, evalStartedAt, OCR_RETRY_DELAY_MS + (ocrRetryCount - 1) * 150L)
                return
            }
            // 重试用完或出错：缓存这个结果，页面不变就不再反复 OCR。
            ocrCachedActivity = activity
            ocrCachedText = trimmedOcr
            ocrCachedAt = android.os.SystemClock.uptimeMillis()
            ocrRetryCount = 0
            if (isSamplingEnabled(this)) {
                val meta = "本机OCR未识别到账单 · 原文字 ${baseText.length} 字"
                recordPageSample(this, pkg, activity, mergeTexts(baseText, trimmedOcr), meta)
            }
            return
        }
        ocrCachedActivity = activity
        ocrCachedText = trimmedOcr
        ocrCachedAt = android.os.SystemClock.uptimeMillis()
        ocrRetryCount = 0
        val evalStart = android.os.SystemClock.uptimeMillis()
        val show = evaluateText(pkg, activity, merged)
        val evalAt = android.os.SystemClock.uptimeMillis()
        if (settled) {
            diagOcrCount++
            diagOcrLastError = ""
            diagOcrLastMatched = ocrKeyword
            diagOcrLastHasMoney = ocrHasMoney
            diagOcrLastDelayMs = shotAt - requestAt
            diagOcrLastShotMs = shotAt - requestAt
            diagOcrLastPrepMs = prepAt - shotAt
            diagOcrLastRecognizeMs = doneAt - prepAt
            diagOcrLastEvalMs = evalAt - evalStart
            diagOcrLastTotalMs = evalAt - evalStartedAt
            diagOcrLastTextLength = trimmedOcr.length
        }
        if (isSamplingEnabled(this)) {
            val meta = "本机离线OCR · ${merged.length} 字"
            recordPageSample(this, pkg, activity, merged, meta)
        }
        return
    }

    private fun evaluateText(pkg: String, activity: String, text: String): Boolean {
        diagTextLength = maxOf(diagTextLength, text.length)
        val compact = text.replace(Regex("\\s+"), "")
        val customTitle = matchCustomTrigger(this, pkg, activity, compact)
        val keyword = when {
            customTitle != null -> "自定义：$customTitle"
            else -> BILL_KEYWORDS.firstOrNull { compact.contains(it) } ?: ""
        }
        val hasMoney = AMOUNT_REGEX.containsMatchIn(compact)
        diagMatchedKeyword = keyword
        diagHasMoney = hasMoney
        val show = customTitle != null || (keyword.isNotEmpty() && hasMoney)
        diagShown = show && !suppressUntilPageChange
        if (show) {
            // 自动隐藏后停留在同一页面内容刷新时不再反复弹出，换页/换应用后恢复。
            if (!suppressUntilPageChange) showOverlay()
        } else {
            // 已经显示出来的悬浮条换页面不消失，只在自动隐藏/截屏确认后收起。
            suppressUntilPageChange = false
        }
        return show
    }

    private fun scheduleSample(
        pkg: String,
        activity: String,
        eventText: String,
        delayMs: Long = 800L,
    ) {
        pendingSamplePkg = pkg
        pendingSampleActivity = activity
        if (eventText.isNotBlank()) {
            pendingSampleEventText = mergeTexts(pendingSampleEventText, eventText)
        }
        sampleRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            sampleRunnable = null
            if (!isSamplingEnabled(this)) return@Runnable
            val pkgNow = pendingSamplePkg
            val activePkg = try {
                rootInActiveWindow?.packageName?.toString()
            } catch (_: Exception) {
                null
            }
            if (activePkg != null && activePkg != pkgNow) return@Runnable
            val ocrOnly = isOcrOnly(this)
            val text = if (ocrOnly) "" else readPageText(pkgNow, deep = true)
            val titles = if (ocrOnly || lastWindowTitles.isEmpty()) "" else " · 标题：$lastWindowTitles"
            val meta = if (ocrOnly) {
                "OCR 模式 · 不读取页面节点"
            } else {
                "节点 $lastCollectNodes · 最深 $lastCollectMaxDepth 层 · 窗口 $lastWindowCount$titles"
            }
            val merged = mergeTexts(text, pendingSampleEventText)
            pendingSampleEventText = ""
            if (merged.length < 12) {
                if (ocrInFlight) return@Runnable
                if (requestOcr(pkgNow, pendingSampleActivity, merged, android.os.SystemClock.uptimeMillis())) {
                    // OCR 完成后 finishOcrFallback 会记录页面（成功则带完整文字）。
                    return@Runnable
                }
            }
            // 采集所有信息：即使没读到文字也记录这条页面（方便用户查看为什么没内容）。
            recordPageSample(this, pkgNow, pendingSampleActivity, merged, meta)
        }
        sampleRunnable = runnable
        mainHandler.postDelayed(runnable, delayMs)
    }

    private fun collectText(
        root: AccessibilityNodeInfo,
        maxNodes: Int = 1000,
        maxDepthLimit: Int = 25,
        maxChars: Int = 7000,
    ): String {
        val sb = StringBuilder()
        // 用深度优先并放宽节点/深度上限，WebView 的 DOM 树很深，BFS 容易在浅层就达到节点上限。
        val stack = ArrayDeque<Pair<AccessibilityNodeInfo, Int>>()
        stack.addLast(root to 0)
        var visited = 0
        while (stack.isNotEmpty() && visited < maxNodes && sb.length < maxChars) {
            val (node, depth) = stack.removeLast()
            visited++
            if (depth > lastCollectMaxDepth) lastCollectMaxDepth = depth
            try {
                node.text?.toString()?.takeIf { it.isNotBlank() }?.let { sb.append(it).append('\n') }
                node.contentDescription?.toString()?.takeIf { it.isNotBlank() }?.let { sb.append(it).append('\n') }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    try {
                        node.hintText?.toString()?.takeIf { it.isNotBlank() }?.let { sb.append(it).append('\n') }
                    } catch (_: Exception) {
                    }
                }
                if (depth < maxDepthLimit) {
                    val count = node.childCount.coerceAtMost(80)
                    for (i in count - 1 downTo 0) {
                        val child = try {
                            node.getChild(i)
                        } catch (_: Exception) {
                            null
                        } ?: continue
                        stack.addLast(child to depth + 1)
                    }
                }
            } catch (_: Exception) {
            }
        }
        lastCollectNodes += visited
        return sb.toString()
    }

    // ---------------------------------------------------------------------------
    // 悬浮条
    // ---------------------------------------------------------------------------

    private fun overlayType(): Int {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP_MR1) {
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun pillBackground(
        color: Int,
        radiusDp: Int = 999,
        strokeColor: Int? = null,
        strokeWidthDp: Int = 1,
    ): GradientDrawable {
        return GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
            if (strokeColor != null) setStroke(dp(strokeWidthDp), strokeColor)
        }
    }

    private fun showOverlay() {
        if (overlayView != null) return
        if (overlayParams == null) {
            overlayParams = WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                overlayType(),
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.TOP or Gravity.START
                x = resources.displayMetrics.widthPixels
                y = (resources.displayMetrics.heightPixels * 0.38f).toInt()
            }
        }
        overlayDragged = false
        overlayShowsPanel = showsPanel
        idleOverlayX = null
        idleOverlayY = null
        addOverlayView(buildOverlayView())
        scheduleAutoHide()
    }

    /** 用户上次拖动到的位置（按屏幕比例保存的悬浮球中心点）。 */
    private fun savedOverlayPosition(): Pair<Float, Float>? {
        val prefs = getSharedPreferences(PREFS_NAME, MODE_PRIVATE)
        if (!prefs.contains(KEY_POS_X) || !prefs.contains(KEY_POS_Y)) return null
        val fx = prefs.getFloat(KEY_POS_X, -1f)
        val fy = prefs.getFloat(KEY_POS_Y, -1f)
        if (fx < 0f || fy < 0f) return null
        return fx to fy
    }

    private fun saveOverlayPosition(params: WindowManager.LayoutParams) {
        val dm = resources.displayMetrics
        if (dm.widthPixels <= 0 || dm.heightPixels <= 0) return
        val w = overlayView?.width ?: 0
        val h = overlayView?.height ?: 0
        val centerX = (params.x + w / 2f) / dm.widthPixels
        val centerY = (params.y + h / 2f) / dm.heightPixels
        getSharedPreferences(PREFS_NAME, MODE_PRIVATE)
            .edit()
            .putFloat(KEY_POS_X, centerX.coerceIn(0f, 1f))
            .putFloat(KEY_POS_Y, centerY.coerceIn(0f, 1f))
            .apply()
    }

    private fun addOverlayView(view: View, keepPosition: Boolean = false) {
        val params = overlayParams ?: return
        try {
            windowManager.addView(view, params)
            overlayView = view
            diagLastError = ""
            view.post {
                val dm = resources.displayMetrics
                if (!keepPosition && !overlayDragged) {
                    val saved = savedOverlayPosition()
                    if (saved != null) {
                        params.x = (saved.first * dm.widthPixels - view.width / 2f).toInt()
                        params.y = (saved.second * dm.heightPixels - view.height / 2f).toInt()
                    } else {
                        // 没保存过位置时默认贴在屏幕右侧、约 38% 高度。
                        params.x = (dm.widthPixels - view.width - dp(8)).coerceAtLeast(0)
                        params.y = (dm.heightPixels * 0.38f).toInt()
                    }
                }
                clampOverlayPosition(params)
                try {
                    windowManager.updateViewLayout(view, params)
                } catch (_: Exception) {
                }
                if (!overlayShowsPanel) {
                    idleOverlayX = params.x
                    idleOverlayY = params.y
                }
            }
        } catch (e: Exception) {
            overlayView = null
            diagShown = false
            diagLastError = "悬浮按钮显示失败：${e.javaClass.simpleName} ${e.message ?: ""}".take(180)
            val now = System.currentTimeMillis()
            if (now - lastOverlayErrorToastAt > 5000) {
                lastOverlayErrorToastAt = now
                toast("悬浮按钮显示失败，请检查“显示在其他应用上层”权限")
            }
        }
    }

    private fun renderOverlay() {
        val old = overlayView ?: return
        val params = overlayParams ?: return
        val showingPanel = showsPanel
        if (!overlayShowsPanel && showingPanel) {
            // 进入截屏确认面板前记住悬浮球的位置，取消时放回原处。
            idleOverlayX = params.x
            idleOverlayY = params.y
        }
        try {
            windowManager.removeView(old)
        } catch (_: Exception) {
        }
        overlayView = null
        overlayShowsPanel = showingPanel
        if (!showingPanel) {
            val idleX = idleOverlayX
            val idleY = idleOverlayY
            if (idleX != null && idleY != null) {
                params.x = idleX
                params.y = idleY
                addOverlayView(buildOverlayView(), keepPosition = true)
            } else {
                addOverlayView(buildOverlayView())
            }
        } else {
            addOverlayView(buildOverlayView())
        }
        if (busy) cancelAutoHide() else scheduleAutoHide()
    }

    private fun hideOverlay() {
        cancelAutoHide()
        overlayDragged = false
        overlayShowsPanel = false
        idleOverlayX = null
        idleOverlayY = null
        val view = overlayView ?: return
        try {
            windowManager.removeView(view)
        } catch (_: Exception) {
        }
        overlayView = null
    }

    private fun clampOverlayPosition(params: WindowManager.LayoutParams) {
        val dm = resources.displayMetrics
        val w = overlayView?.width ?: dp(120)
        val h = overlayView?.height ?: dp(48)
        params.x = params.x.coerceIn(0, (dm.widthPixels - w).coerceAtLeast(0))
        params.y = params.y.coerceIn(0, (dm.heightPixels - h - dp(24)).coerceAtLeast(0))
    }

    /** 现在显示的是一长条，不是团子；只有团子的位置才记下来。 */
    private val showsPanel: Boolean
        get() = captures.isNotEmpty() || job?.expanded == true

    private fun buildOverlayView(): View {
        val current = job
        return when {
            captures.isNotEmpty() -> buildCapturePanel()
            current == null -> buildIdlePill()
            current.expanded -> buildJobPill(current)
            else -> buildJobBubble(current)
        }
    }

    private fun dumpling(sizeDp: Int) = ImageView(this).apply {
        setImageResource(R.drawable.ic_tuji)
        scaleType = ImageView.ScaleType.FIT_CENTER
        layoutParams = FrameLayout.LayoutParams(dp(sizeDp), dp(sizeDp), Gravity.CENTER)
    }

    private fun jobBadge(current: CaptureJob): JobBadge {
        val ok = current.state == CaptureJob.State.READY
        return JobBadge(this, ok, if (ok) THEME_OK else THEME_PRIMARY, if (ok) Color.WHITE else THEME_ON_PRIMARY)
    }

    /** 收缩后的小团子：正在记时外面一圈在转，有结果后右下角带标记。 */
    private fun buildJobBubble(current: CaptureJob): View {
        val size = bubbleLook(this).getValue("size").coerceAtLeast(40)
        val working = current.state == CaptureJob.State.WORKING
        val bubble = FrameLayout(this).apply {
            minimumWidth = dp(size)
            minimumHeight = dp(size)
            background = pillBackground(Color.WHITE)
            elevation = dp(6).toFloat()
            contentDescription = if (working) "正在记账" else "${current.title}，点开确认"
        }
        bubble.addView(dumpling((size * 0.68f).roundToInt()))
        if (working) {
            val ring = WorkingRing(this, dp(3).toFloat(), THEME_PRIMARY_SOFT, THEME_PRIMARY)
            bubble.addView(ring, FrameLayout.LayoutParams(dp(size), dp(size), Gravity.CENTER))
        } else {
            val badge = (size * 0.38f).roundToInt()
            bubble.addView(jobBadge(current), FrameLayout.LayoutParams(dp(badge), dp(badge), Gravity.BOTTOM or Gravity.END))
        }
        attachDrag(bubble, clickable = true) { if (working) toast("正在记，好了提醒你") else openJob() }
        popIn(bubble)
        return bubble
    }

    /** 有结果时的一长条：点哪里都是打开，叉是先不管。 */
    private fun buildJobPill(current: CaptureJob): View {
        val pill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(8), dp(6), dp(4), dp(6))
            background = pillBackground(Color.WHITE, 24, THEME_BORDER)
            elevation = dp(6).toFloat()
            contentDescription = "${current.title}，点开确认"
        }
        val icon = FrameLayout(this).apply {
            addView(dumpling(32))
            addView(jobBadge(current), FrameLayout.LayoutParams(dp(15), dp(15), Gravity.BOTTOM or Gravity.END))
        }
        pill.addView(icon, LinearLayout.LayoutParams(dp(38), dp(36)))
        val texts = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(8), 0, dp(4), 0)
        }
        texts.addView(TextView(this).apply {
            text = current.title
            textSize = 13.5f
            maxWidth = dp(190)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(THEME_TEXT)
            typeface = android.graphics.Typeface.DEFAULT_BOLD
        })
        texts.addView(TextView(this).apply {
            text = if (current.state == CaptureJob.State.READY) "点开确认" else "点开看看"
            textSize = 11.5f
            setTextColor(THEME_TEXT2)
        })
        pill.addView(texts)
        pill.addView(TextView(this).apply {
            text = "✕"
            textSize = 13f
            gravity = Gravity.CENTER
            setTextColor(THEME_TEXT2)
            contentDescription = "先不确认"
            setOnClickListener { dismissJob() }
        }, LinearLayout.LayoutParams(dp(36), dp(40)))
        attachDrag(pill, clickable = true) { openJob() }
        popIn(pill)
        return pill
    }

    private fun popIn(view: View) {
        view.scaleX = 0.6f
        view.scaleY = 0.6f
        view.animate().scaleX(1f).scaleY(1f).setDuration(260).setInterpolator(OvershootInterpolator(1.6f)).start()
    }

    private fun setJob(next: CaptureJob?) {
        jobRunnable?.let { mainHandler.removeCallbacks(it) }
        jobRunnable = null
        job = next
        if (next == null) return
        val (after, change) = when {
            next.state == CaptureJob.State.WORKING ->
                JOB_TIMEOUT_MS to CaptureJob(CaptureJob.State.ATTENTION, "这次还没记好", next.ticket)
            next.expanded -> JOB_PILL_MS to next.collapsed()
            else -> return
        }
        val runnable = Runnable {
            setJob(change)
            showJob()
        }
        jobRunnable = runnable
        mainHandler.postDelayed(runnable, after)
    }

    private fun showJob() {
        if (appVisible) hideOverlay() else if (overlayView == null) showOverlay() else renderOverlay()
    }

    /** App 那边告诉悬浮团子识别到哪一步了；空的是这次不用管了。 */
    fun onJobReport(next: CaptureJob?) {
        // 用户已经点了「先不确认」：结果在 App 的待核对里。
        val current = job ?: return
        if (next == null) {
            setJob(null)
            return hideOverlay()
        }
        if (next.state == CaptureJob.State.WORKING) {
            // 样子不变，只是重新计时，并记下是哪一笔。
            if (current.state == CaptureJob.State.WORKING) setJob(next)
            return
        }
        // App 开着时，它自己会提示。
        setJob(if (appVisible) null else next)
        showJob()
    }

    private fun onAppVisibleChanged() {
        val current = job
        if (current == null) {
            // 团子是给别的应用用的，不盖在自己上面。
            if (appVisible && captures.isEmpty()) hideOverlay()
            return
        }
        if (current.state != CaptureJob.State.WORKING) setJob(null)
        if (appVisible) hideOverlay() else if (job != null) showJob()
    }

    private fun openJob() {
        val current = job ?: return
        openTicket = current.ticket
        setJob(null)
        hideOverlay()
        openLedger()
    }

    private fun dismissJob() {
        setJob(null)
        suppressUntilPageChange = true
        hideOverlay()
        toast("先留着了，在橙团记账首页可以接着确认")
    }

    private fun buildIdlePill(): View {
        val look = bubbleLook(this)
        val bubble = ImageView(this).apply {
            // 和首页「图记」按钮同一个团子（由 assets/brand/tuji.svg 导出）。
            setImageResource(R.drawable.ic_tuji)
            scaleType = ImageView.ScaleType.FIT_CENTER
            adjustViewBounds = true
            maxWidth = dp(look.getValue("size"))
            maxHeight = dp(look.getValue("size"))
            alpha = idleAlpha()
            setPadding(dp(2), dp(2), dp(2), dp(2))
            background = pillBackground(Color.WHITE)
            elevation = dp(6).toFloat()
            contentDescription = "图记：截屏记账"
        }
        attachDrag(bubble, clickable = true) { captureScreen() }
        return bubble
    }

    private fun buildCapturePanel(): View {
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(6), dp(5), dp(6), dp(5))
            background = pillBackground(Color.WHITE, 20, THEME_BORDER)
            elevation = dp(6).toFloat()
        }

        // 最新一张截图的缩略图，同时作为拖动把手。
        val latest = captures.lastOrNull()
        val thumb = ImageView(this).apply {
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40))
            scaleType = ImageView.ScaleType.CENTER_CROP
            background = pillBackground(THEME_SURFACE2, 10)
            clipToOutline = true
            latest?.let { setImageBitmap(loadThumbnail(it)) }
        }
        attachDrag(thumb, clickable = false, onClick = null)
        panel.addView(thumb)

        val count = TextView(this).apply {
            text = "已截 ${captures.size} 张"
            textSize = 12f
            setTextColor(THEME_TEXT)
            typeface = android.graphics.Typeface.DEFAULT_BOLD
            setPadding(dp(6), dp(4), dp(4), dp(4))
        }
        attachDrag(count, clickable = false, onClick = null)
        panel.addView(count)

        // 继续截：相机图标。
        val again = ImageView(this).apply {
            setImageResource(R.drawable.ic_screenshot_capture)
            setColorFilter(THEME_ON_PRIMARY)
            scaleType = ImageView.ScaleType.FIT_CENTER
            setPadding(dp(8), dp(8), dp(8), dp(8))
            background = pillBackground(THEME_PRIMARY_SOFT)
            contentDescription = "继续截屏"
            setOnClickListener { captureScreen() }
        }
        panel.addView(again, LinearLayout.LayoutParams(dp(32), dp(32)).apply {
            marginStart = dp(4)
        })

        // 确定：对勾图标。
        val confirm = ImageView(this).apply {
            setImageResource(R.drawable.ic_check)
            setColorFilter(THEME_ON_PRIMARY)
            scaleType = ImageView.ScaleType.FIT_CENTER
            setPadding(dp(7), dp(7), dp(7), dp(7))
            background = pillBackground(THEME_PRIMARY)
            contentDescription = "记这一笔"
            setOnClickListener { confirmCaptures() }
        }
        panel.addView(confirm, LinearLayout.LayoutParams(dp(32), dp(32)).apply {
            marginStart = dp(4)
        })

        val cancel = TextView(this).apply {
            text = "✕"
            textSize = 13f
            setTextColor(THEME_TEXT2)
            setPadding(dp(7), dp(5), dp(5), dp(5))
            setOnClickListener { cancelCaptures() }
        }
        panel.addView(cancel)
        return panel
    }

    private fun loadThumbnail(file: File): Bitmap? {
        return try {
            val opts = BitmapFactory.Options().apply { inSampleSize = 8 }
            BitmapFactory.decodeFile(file.absolutePath, opts)
        } catch (_: Exception) {
            null
        }
    }

    private fun attachDrag(view: View, clickable: Boolean, onClick: (() -> Unit)?) {
        val slop = ViewConfiguration.get(this).scaledTouchSlop
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var moved = false
        var inHideZone = false
        var hideHintShown = false
        view.setOnTouchListener { _, ev ->
            val params = overlayParams ?: return@setOnTouchListener false
            val hideZoneTop = resources.displayMetrics.heightPixels - dp(96)
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = ev.rawX
                    downY = ev.rawY
                    startX = params.x
                    startY = params.y
                    moved = false
                    inHideZone = false
                    hideHintShown = false
                    overlayView?.alpha = 1f
                    resetAutoHideFromTouch()
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.rawX - downX
                    val dy = ev.rawY - downY
                    if (!moved && (abs(dx) > slop || abs(dy) > slop)) moved = true
                    if (moved) {
                        overlayDragged = true
                        params.x = (startX + dx).toInt()
                        params.y = (startY + dy).toInt()
                        clampOverlayPosition(params)
                        val nowInHideZone = captures.isEmpty() && !overlayShowsPanel && ev.rawY >= hideZoneTop
                        if (nowInHideZone != inHideZone) {
                            inHideZone = nowInHideZone
                            overlayView?.alpha = if (inHideZone) 0.4f else 1f
                            if (inHideZone && !hideHintShown) {
                                hideHintShown = true
                                toast("松手隐藏悬浮球")
                            }
                        }
                        overlayView?.let {
                            try {
                                windowManager.updateViewLayout(it, params)
                            } catch (_: Exception) {
                            }
                        }
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    overlayView?.alpha = idleAlpha()
                    if (inHideZone) {
                        // 还在记的，藏起来也接着记，好了再出来。
                        if (job != null && job?.state != CaptureJob.State.WORKING) {
                            dismissJob()
                            return@setOnTouchListener true
                        }
                        suppressUntilPageChange = true
                        hideOverlay()
                        toast(if (job == null) "已隐藏悬浮球，换页后会重新出现" else "先藏起来，记好了提醒你")
                        return@setOnTouchListener true
                    }
                    if (!moved && clickable) onClick?.invoke()
                    if (moved && !overlayShowsPanel) {
                        saveOverlayPosition(params)
                        idleOverlayX = params.x
                        idleOverlayY = params.y
                    }
                    resetAutoHideFromTouch()
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    overlayView?.alpha = idleAlpha()
                    resetAutoHideFromTouch()
                    true
                }
                else -> false
            }
        }
    }

    // ---------------------------------------------------------------------------
    // 截屏 / 确认 / 取消
    // ---------------------------------------------------------------------------

    private fun captureScreen() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            toast("截屏记账需要 Android 11 或更高版本")
            return
        }
        if (captureInFlight) return
        val now = System.currentTimeMillis()
        if (now - lastCaptureAt < 600) {
            toast("刚截过一张，稍等一下再截")
            return
        }
        if (captures.size >= MAX_CAPTURES) {
            toast("最多截 $MAX_CAPTURES 张，先点「确定」上传吧")
            return
        }
        captureInFlight = true
        lastCaptureAt = now
        cancelAutoHide()
        // 团子会挡住下面的字，先藏起来；等这一帧真的画完再截。
        overlayView?.visibility = View.INVISIBLE
        mainHandler.postDelayed(::takeCapture, HIDE_BEFORE_CAPTURE_MS)
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private fun takeCapture() {
        try {
            takeScreenshot(
                android.view.Display.DEFAULT_DISPLAY,
                mainExecutor,
                object : TakeScreenshotCallback {
                    override fun onSuccess(screenshot: ScreenshotResult) {
                        captureInFlight = false
                        overlayView?.visibility = View.VISIBLE
                        var bitmap: Bitmap? = null
                        try {
                            val buffer = screenshot.hardwareBuffer
                            val hardware = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
                            bitmap = hardware?.copy(Bitmap.Config.ARGB_8888, false)
                            buffer.close()
                        } catch (_: Exception) {
                            bitmap = null
                        }
                        if (bitmap == null) {
                            toast("截屏失败，请重试")
                            scheduleAutoHide()
                            return
                        }
                        if (isBlockedScreen(bitmap)) {
                            toast("当前页面禁止截屏（如支付密码页），请换到账单页面再截")
                            scheduleAutoHide()
                            return
                        }
                        val file = saveCapture(bitmap)
                        if (file == null) {
                            toast("保存截图失败，请重试")
                            scheduleAutoHide()
                            return
                        }
                        captures.add(file)
                        // 面板上写着张数，不再弹提示：提示会被拍进下一张。
                        renderOverlay()
                        // 点对勾之前这一两秒先把字认好。
                        LocalOcr.prepare(this@AutoBillAccessibilityService, file.absolutePath)
                    }

                    override fun onFailure(errorCode: Int) {
                        captureInFlight = false
                        overlayView?.visibility = View.VISIBLE
                        if (errorCode == AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT) {
                            toast("截屏太频繁，稍等一下再试")
                        } else {
                            toast("截屏失败（错误码 $errorCode）")
                        }
                        scheduleAutoHide()
                    }
                },
            )
        } catch (_: Exception) {
            captureInFlight = false
            overlayView?.visibility = View.VISIBLE
            toast("截屏失败，请重试")
            scheduleAutoHide()
        }
    }

    /** FLAG_SECURE 页面截出来是全黑（或全透明），提示用户换页。 */
    private fun isBlockedScreen(bitmap: Bitmap): Boolean {
        val stepX = (bitmap.width / 12).coerceAtLeast(1)
        val stepY = (bitmap.height / 12).coerceAtLeast(1)
        var sawPixel = false
        var y = stepY / 2
        while (y < bitmap.height) {
            var x = stepX / 2
            while (x < bitmap.width) {
                val pixel = bitmap.getPixel(x, y)
                sawPixel = true
                if (pixel != Color.BLACK && pixel != Color.TRANSPARENT) return false
                x += stepX
            }
            y += stepY
        }
        return sawPixel
    }

    private fun saveCapture(bitmap: Bitmap): File? {
        return try {
            val dir = File(cacheDir, CACHE_DIR)
            if (!dir.exists()) dir.mkdirs()
            val file = File(dir, "cap_${System.currentTimeMillis()}.jpg")
            FileOutputStream(file).use { out ->
                bitmap.compress(Bitmap.CompressFormat.JPEG, 88, out)
            }
            file
        } catch (_: Exception) {
            null
        }
    }

    /** 对勾：交给 App 在后台识别，人留在现在的应用里。 */
    private fun confirmCaptures() {
        if (captures.isEmpty()) return
        try {
            addPendingCapture(this, captures.map { it.absolutePath })
        } catch (_: Exception) {
            toast("保存截屏列表失败，请重试")
            return
        }
        captures.clear()
        suppressUntilPageChange = false
        submitted = true
        setJob(CaptureJob(CaptureJob.State.WORKING))
        showJob()
        toast("正在记，好了提醒你")
        // 让团子先收起来，再启动 App 的引擎；没启动过时要占住主线程一小会儿。
        mainHandler.postDelayed({ handOver() }, 300L)
    }

    private fun handOver() {
        try {
            val app = application as ChengtuanApplication
            app.engine()
            app.channels.notifyCaptureSubmitted()
        } catch (_: Exception) {
            setJob(CaptureJob(CaptureJob.State.ATTENTION, "后台没启动起来"))
            showJob()
        }
    }

    private fun openLedger() {
        try {
            val intent = Intent(this, LedgerActivity::class.java).apply {
                action = LedgerActivity.ACTION_SCREENSHOT_CAPTURE
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP,
                )
            }
            startActivity(intent)
        } catch (_: Exception) {
            toast("打开橙团记账失败，请手动切回应用")
        }
    }

    private fun cancelCaptures() {
        clearCaptures()
        suppressUntilPageChange = false
        renderOverlay()
    }

    private fun clearCaptures() {
        for (file in captures) {
            LocalOcr.forget(file.absolutePath)
            try {
                file.delete()
            } catch (_: Exception) {
            }
        }
        captures.clear()
    }

    private fun cleanupOldCaptures() {
        try {
            val dir = File(cacheDir, CACHE_DIR)
            if (!dir.exists()) return
            val cutoff = System.currentTimeMillis() - 24L * 60 * 60 * 1000
            dir.listFiles()?.forEach { f ->
                if (f.isFile && f.lastModified() < cutoff) {
                    try {
                        f.delete()
                    } catch (_: Exception) {
                    }
                }
            }
        } catch (_: Exception) {
        }
    }

    private fun toast(message: String) {
        try {
            Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
        } catch (_: Exception) {
        }
    }
}
