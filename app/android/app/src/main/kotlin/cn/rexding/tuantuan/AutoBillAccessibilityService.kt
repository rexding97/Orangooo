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
import cn.rexding.tuantuan.ocr.OcrBox
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * 截屏记账：
 * - 只在无障碍配置里列出的应用（微信 / 支付宝等）中监听窗口变化；
 * - 页面像一笔账单时（[BillPage]），或者用户教过「这类页面要弹」时（[PageRules]），显示悬浮团子；
 *   没弹出来的页面可以下拉快捷开关里点「截屏记账」（[CaptureTileService]）；
 * - 用户点击按钮才调用 takeScreenshot（Android 11+），可以连续截多张，点对勾后
 *   把图片路径交给 Flutter 在后台识别，不离开正在用的应用；悬浮团子显示进度（[CaptureJob]），
 *   记好了点开才打开 App 确认。
 *
 * 屏幕文字只在本机判断，不上传。
 */
/** 看过的一页，只在内存里。[expected] 是这一页本来就会自己弹，或者用户说过不弹。 */
private class SeenPage(
    val pkg: String,
    val activity: String,
    val rows: List<String>,
    kind: BillPage.Kind,
    val expected: Boolean,
    private val windowTitle: String,
) {
    val id = PageId.of(pkg, activity, rows, kind)

    /** 窗口标题多半是应用名，每一页都有，不能用来认页面。 */
    val labels by lazy { BillPage.labels(rows - BillPage.clean(listOf(windowTitle)).toSet()) }

    /** 换了一笔，但还是同一种页面。 */
    fun alike(o: SeenPage) = pkg == o.pkg && (id.same(o.id) || BillPage.shared(labels, o.labels).isNotEmpty())
}

/** 在别的应用上面问一句，不答就自己收起来。 */
private class Question(val pkg: String, val title: String, val yes: String, val no: String, val answer: (Boolean) -> Unit)

open class AutoBillAccessibilityService : AccessibilityService() {

    companion object {
        const val PREFS_NAME = "auto_bill"
        const val KEY_ENABLED = "enabled"
        const val KEY_OCR_ONLY = "ocr_only"
        const val KEY_ALWAYS_SHOW = "always_show"
        const val KEY_AUTO_HIDE_SECONDS = "auto_hide_seconds"
        const val KEY_POS_X = "pos_x_frac"
        const val KEY_POS_Y = "pos_y_frac"
        const val DEFAULT_AUTO_HIDE_SECONDS = 15
        const val KEY_BUBBLE_DP = "bubble_dp"
        const val KEY_BUBBLE_OPACITY = "bubble_opacity"
        const val DEFAULT_BUBBLE_DP = 52
        const val KEY_WATCH_SHOTS = "watch_shots"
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

        /** 平时零点几秒就有。 */
        private const val SHOT_TIMEOUT_MS = 1_500L
        private const val SHOT_LOST = -1
        const val OCR_MIN_INTERVAL_MS = 800L
        const val OCR_SHORT_TEXT = 20
        const val OCR_UNSETTLED_MIN_LEN = 100
        const val OCR_MAX_RETRIES = 4
        const val OCR_MAX_WIDTH = 900
        const val PENDING_FILE = "pending_screenshot_capture.json"
        const val MAX_CAPTURES = 30
        const val CACHE_DIR = "screenshot_bills"

        /** 结果先是一条带字的，这么久没点就收成小图标。 */
        const val JOB_PILL_MS = 10_000L

        /** 能直接点「记下」的卡片要看清楚再点，多留一会儿。 */
        const val JOB_CARD_MS = 15_000L

        /** 卡片刚弹出来，这时翻了页也先不换成能截图的团子，不然正要点就没了。 */
        private const val CARD_HOLD_MS = 8_000L

        /** 刚弹出来的一瞬间手指可能正在点下面的应用，这时的点击不算。 */
        private const val CARD_GUARD_MS = 500L

        /** 结果至少让人看清这么久，再让位给下一单。 */
        private const val NEXT_BILL_MS = 2_500L

        /** 这么久没消息，就当 App 那边出了问题，让用户点开看。 */
        const val JOB_TIMEOUT_MS = 180_000L

        /** 没理它自己收起来的，过一会儿再打开还会弹。 */
        private const val REST_MS = 2 * 60_000L

        /** 拖走了、记过了的那一笔，这么久不再弹。 */
        private const val DONE_MS = 30 * 60_000L

        /** 系统截完图等这么久再问：可能还要接着截成长图。 */
        private const val SHOT_ASK_MS = 2_000L

        /** 自己截完这么久以内，系统截图又来了同一屏的，算同一张。 */
        private const val OWN_TWIN_MS = 5_000L
        private const val SHOT_RETRY_MS = 500L
        private const val SHOT_GIVE_UP_MS = 3 * 60_000L

        /** 用户设成不自动收起时，系统截图问的这一句也不能一直挂着。 */
        private const val SHOT_STAY_MS = 30_000L

        /** 系统截图时团子至少藏这么久；截图界面还开着就接着藏。只看得到窗口、不确定是不是在用的，最多等这么久。 */
        private const val CURTAIN_MS = 2_000L
        private const val CURTAIN_CHECK_MS = 300L
        private const val SHOT_WINDOW_MS = 60_000L

        /** 问一句以后等多久。 */
        private const val QUESTION_MS = 12_000L

        /** 截完图多久内记好，才问「这类页面以后要不要弹」。 */
        private const val LEARN_MS = 10 * 60_000L
        private const val LEAVE_CHECK_MS = 500L

        /** 系统消息晚到这么久才算迟到，记下来。 */
        private const val LATE_MS = 1_500L
        private const val HINT_TITLE = "团子提示"
        private const val SYSTEM_UI = "com.android.systemui"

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

        /** 图片是从别的应用分享进来的：没有识别任务（编号是空的），App 取走图片，核对完同样送回刚才的应用。 */
        fun openForShare() {
            openTicket = ""
        }

        /** 用户在悬浮卡片上点了「记下」的是哪一次，App 在后台取走。 */
        private var confirmTicket: String? = null

        fun takeConfirmTicket(): String? = confirmTicket.also { confirmTicket = null }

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

        /** 团子上次弹出来的时间、一共弹过几次，和最近一次该弹没弹的原因（弹出来就清掉）。 */
        @Volatile private var diagShownAt = 0L
        @Volatile private var diagShownCount = 0
        @Volatile private var diagSkipped = ""

        /** 系统把无障碍的悬浮窗藏掉了。只在内存里，重新连上以后再看一次。 */
        @Volatile private var overlayHidden = false

        /** 每个应用每种消息各来了几次：只有内容变化、没有窗口切换的手机，收起以后就不会再弹。只在主线程写。 */
        private val diagEvents = java.util.concurrent.ConcurrentHashMap<String, Int>()

        fun eventCounts(): String = diagEvents.entries.sortedByDescending { it.value }.take(12).joinToString("；") { "${it.key} ${it.value}" }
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
            tell("改「始终显示」") { it.onSettingsChanged() }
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
            tell("改自动收起的时间") { it.onSettingsChanged() }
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
            tell("改团子的样子") { it.onBubbleLookChanged() }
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
                "shownAt" to diagShownAt,
                "shownCount" to diagShownCount,
                "skipped" to diagSkipped,
                "overlayHidden" to overlayHidden,
                "canDrawOverlays" to Settings.canDrawOverlays(context),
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

        /** 用户打开了「系统截图后问我」。相册权限被收回时还是开着，只是不起作用。 */
        fun isWatchingShots(context: Context): Boolean =
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).getBoolean(KEY_WATCH_SHOTS, false)

        fun setWatchingShots(context: Context, on: Boolean) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit().putBoolean(KEY_WATCH_SHOTS, on).apply()
            tell("改「系统截图后问我」") { it.watchShots() }
        }

        fun autoShowManualPage(context: Context, id: Long): Boolean =
            ManualPages.autoShow(context, id).also { if (it) instance?.configure() }

        /** 采样模式已经去掉：以前存下的页面文字和开关一起清掉。 */
        fun dropPageSamples(context: Context) {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            if (prefs.contains("sampling_enabled")) prefs.edit().remove("sampling_enabled").apply()
            File(context.filesDir, "page_samples.json").delete()
        }

        fun getTriggerRulesForUi(context: Context): List<Map<String, Any>> = PageRules.forUi(context)

        fun removeTriggerRule(context: Context, ruleId: Long): List<Map<String, Any>> {
            PageRules.remove(context, ruleId)
            return getTriggerRulesForUi(context)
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

        /** 系统设置里开着的无障碍服务。 */
        private fun enabledServices(context: Context): List<ComponentName> {
            val enabled = try {
                Settings.Secure.getInt(context.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, 0) == 1
            } catch (_: Exception) {
                false
            }
            if (!enabled) return emptyList()
            val services = try {
                Settings.Secure.getString(context.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
            } catch (_: Exception) {
                null
            } ?: return emptyList()
            return AccessibilityNames.parse(services).map { (pkg, cls) -> ComponentName(pkg, cls) }
        }

        /** 无障碍服务是否已在系统设置里开启。开着不等于在运行，见 [accessibilityState]。 */
        fun isAccessibilityEnabled(context: Context): Boolean =
            ComponentName(context, AutoBillAccessibilityService::class.java) in enabledServices(context)

        /**
         * 无障碍现在到底是什么情况，设置页照着它说该怎么办：
         * - enabled：系统设置里开着；
         * - connected：服务真的在运行。开着却没在运行，多半是后台被系统清掉了，要关掉再开一次；
         * - other：开着的是另一个橙团（换包名前的旧版），两个在系统里名字一样，容易开错；
         * - restricted：这个安装包被系统当成侧载应用，要先解除限制才开得了；查不出来就没有这一项。
         * - chosen：应用里的「启用截屏记账」有没有动过。换了安装包以后它是全新的、默认关着，
         *   只在系统里开了无障碍的话团子不会弹，要提醒用户还差这一步。
         */
        fun accessibilityState(context: Context): Map<String, Any> = buildMap {
            val on = enabledServices(context)
            val mine = AutoBillAccessibilityService::class.java.name
            put("enabled", ComponentName(context, AutoBillAccessibilityService::class.java) in on)
            put("connected", instance != null)
            put("other", AccessibilityNames.otherEdition(on.map { it.packageName to it.className }, context.packageName, mine))
            restrictedSettings(context)?.let { put("restricted", it) }
            put("chosen", captureChosen(context))
            put("maker", Build.MANUFACTURER.orEmpty().lowercase())
        }

        /** 安卓 13 起，侧载的应用开无障碍之前要用户先在应用信息里放行。只读自己的状态，查不出来返回 null。 */
        private fun restrictedSettings(context: Context): Boolean? {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return false
            return try {
                val ops = context.getSystemService(android.app.AppOpsManager::class.java)
                val mode = ops.unsafeCheckOpNoThrow("android:access_restricted_settings", android.os.Process.myUid(), context.packageName)
                AccessibilityNames.restricted(mode)
            } catch (_: Exception) {
                null
            }
        }

        /** 设置已经存下了；正在运行的服务照着改时出了岔子，不算没设成，记下来给设置页的诊断看。 */
        private fun tell(what: String, change: (AutoBillAccessibilityService) -> Unit) {
            val service = instance ?: return
            service.log("设置：$what")
            try {
                change(service)
            } catch (e: Exception) {
                diagLastError = "$what：${e.javaClass.simpleName} ${e.message ?: ""}".take(180)
                service.log("出错：$what ${e.javaClass.simpleName}")
            }
        }

        /** 用户在应用里动过「启用截屏记账」没有；没动过和关掉了不一样。 */
        private fun captureChosen(context: Context): Boolean =
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).contains(KEY_ENABLED)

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
            tell(if (enabled) "启用截屏记账" else "停用截屏记账") { it.onEnabledChanged() }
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
            tell("改页面识别方式") { it.onOcrModeChanged() }
        }

        /** 从其他应用分享进来的图片和悬浮截屏走同一条路；还有没取走的就另算一组，各记各的。 */
        @Synchronized
        fun addPendingCapture(context: Context, paths: List<String>) {
            val all = JSONArray()
            for (group in consumePendingCapture(context) + listOf(paths)) all.put(JSONArray(group))
            File(context.filesDir, PENDING_FILE).writeText(all.toString())
        }

        /** 读取并清空待处理的截屏，每次点对勾、每次分享是一组（文件已经没了的路径过滤掉）。 */
        @Synchronized
        fun consumePendingCapture(context: Context): List<List<String>> {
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
            fun paths(arr: JSONArray) =
                (0 until arr.length()).map { arr.optString(it, "") }.filter { it.isNotEmpty() && File(it).exists() }
            return try {
                val arr = JSONArray(text)
                // 旧版本存的是一层路径，整个算一组。
                val groups = if (arr.optJSONArray(0) == null) listOf(arr)
                else (0 until arr.length()).mapNotNull { arr.optJSONArray(it) }
                groups.map(::paths).filter { it.isNotEmpty() }
            } catch (_: Exception) {
                emptyList()
            }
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
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var overlayView: View? = null
    private var overlayParams: WindowManager.LayoutParams? = null
    private val captures = mutableListOf<File>()
    private var job: CaptureJob? = null
    private var jobRunnable: Runnable? = null

    /** 给下一单让了位、还没点开看的结果。能截图的团子收起来以后换回它，不然就什么都不剩了。 */
    private var waiting: CaptureJob? = null
    private var resultAt = 0L

    /** 正在截图、正在记，或者有结果没看，悬浮团子不能自动消失。 */
    private val busy: Boolean
        get() = (captures.isNotEmpty() && !offered) || job != null

    /** 团子在忙或已经弹出来了，不用再判断页面。记好了的结果不算：翻到下一单时让位，它已经在 App 的待核对里。 */
    private val holding: Boolean
        get() = job.let { if (it == null) overlayView != null else !it.settled || justReported } || captures.isNotEmpty()

    private val justReported: Boolean
        get() = job?.expanded == true && android.os.SystemClock.uptimeMillis() - resultAt < holdMs(job)

    private fun holdMs(current: CaptureJob?) = if (current?.brief?.confirm == true) CARD_HOLD_MS else NEXT_BILL_MS
    private var captureInFlight = false

    private var shots: SystemShots? = null

    /** 现在这几张都是系统截的，用户还没理：不理就自己收起来。 */
    private var offered = false

    /** 系统正在截图，团子先藏着：从什么时候开始、至少到什么时候。0 是没藏。 */
    private var curtainFrom = 0L
    private var curtainUntil = 0L

    /** 藏之前团子占着哪一块：头一张已经把它拍进去了，要涂掉。只用一次。 */
    private var curtained: android.graphics.Rect? = null

    /** 截图界面关了就放回来；不管怎样都有个上限，不能一直藏着。 */
    private val curtainCheck = object : Runnable {
        override fun run() {
            val now = android.os.SystemClock.uptimeMillis()
            if (now - curtainFrom < SHOT_GIVE_UP_MS && (now < curtainUntil || shotUiUp(curtainFrom))) {
                mainHandler.postDelayed(this, CURTAIN_CHECK_MS)
                return
            }
            liftCurtain()
        }
    }

    /** 正等着确认的系统截图，和已经处理过、不用再问的。 */
    private val shotFiles = HashMap<Long, ShotFile>()
    private val doneShots = HashSet<Long>()

    /** [also] 是同一页先截的、被这张替掉的那几张。 */
    private class ShotFile(val file: File, val print: ShotPrint?, val also: MutableSet<Long> = sortedSetOf())
    private var lastCaptureAt = 0L

    /// 自己刚截的那一张和截的时间：系统截图前后脚也来了同一屏时，只留一张。
    private var lastOwnCapture: File? = null
    private var lastOwnCaptureAt = 0L
    private var lastEvaluateAt = 0L
    private var lastOverlayErrorToastAt = 0L
    private var evaluateRunnable: Runnable? = null
    private var autoHideRunnable: Runnable? = null
    private var overlayDragged = false
    private var overlayShowsPanel = false
    private var idleOverlayX: Int? = null
    private var idleOverlayY: Int? = null

    /** 切换窗口之前不再弹、也不再截图认字。「始终显示」和认字的页面用；读得到文字的页面看 [resting]。 */
    private var suppressUntilPageChange = false
    private val resting = RestingPages()

    /** 最近判断过的一页，和团子是在哪一页弹出来的。 */
    private var lastPage: SeenPage? = null
    private var shownPage: SeenPage? = null
    private var shownPkg = ""
    private var question: Question? = null

    /** 从下拉开关里截的：叉掉以后不留团子。 */
    private var byTile = false

    /** 手动截的、本来不会弹的一页，和截图的时间；记好了问一句以后要不要弹。 */
    private var toLearn: Pair<SeenPage, Long>? = null

    /** 手动截的这几页，点了对勾才记下来。 */
    private val manual = mutableListOf<ManualPages.Entry>()
    private var hintView: View? = null
    private val hideHintRunnable = Runnable { hideHint() }
    private val capturedPages = mutableListOf<SeenPage>()
    private var currentPageActivity = ""
    private var lastWindowTitles = ""
    private var ocrInFlight = false
    private var lastOcrRequestAt = 0L
    private var ocrScheduleRunnable: Runnable? = null
    private var ocrFirstRun = true
    private var ocrRetryCount = 0
    private val ocrPace = OcrPace()
    private var lastEventAt = 0L
    private var ocrCachedActivity = ""
    private var ocrCachedText = ""
    private var ocrCachedAt = 0L

    /** 平时用无障碍的悬浮窗，不用另外给权限，付款页上也看得见；被系统藏掉的手机上才换成普通悬浮窗。 */
    private val usesAppOverlay: Boolean
        get() = overlayHidden && Settings.canDrawOverlays(this)

    /** 普通悬浮窗不能带着无障碍的凭证加，所以从应用那边拿。 */
    private val windowManager: WindowManager
        get() = (if (usesAppOverlay) applicationContext else this).getSystemService(Context.WINDOW_SERVICE) as WindowManager

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        overlayHidden = false
        log("无障碍连上了，${CaptureLog.setup(this)}")
        configure()
        logGranted()
        // 重新连接时，上次的悬浮窗已经被系统收走了，这里不清掉会以为还显示着。
        hideOverlay()
        hideHint()
        liftCurtain()
        if (job != null || captures.isNotEmpty()) showJob()
        cleanupOldCaptures()
        watchShots()
        // 只在系统里开了无障碍、应用里的开关还没动过：团子不会弹，当场说一声，不然用户以为都开好了。
        if (!captureChosen(this)) toast("还差一步：打开橙团记账，在「我的 › 截屏记账」里启用")
    }

    /**
     * 无障碍服务运行时配置：
     * - 文字优先模式（默认）：打开页面节点/窗口文字读取（WebView 拿不到节点时仍由 OCR 兜底）；
     * - 仅 OCR 模式：不请求读取 WebView 节点，只接收窗口变化事件并用本机 OCR。
     * 只让系统送来要看的应用的消息，别的应用不经过这里，也不多耗它们的电。
     * 安卓 11 上这份名单只能加、不能清空，所以离开应用不靠别的应用的消息，靠 [watchLeaving]。
     * 两种模式都不请求 FLAG_REQUEST_ENHANCED_WEB_ACCESSIBILITY，避免依赖第三方 App 的 WebView 节点。
     */
    private fun configure() {
        try {
            val info = serviceInfo ?: return
            val ocrOnly = isOcrOnly(this)
            // 仅 OCR 模式也要能知道前台是哪个应用（只看是谁，不读它的内容），不然离开了收不起来。
            val requiredFlags = AccessibilityServiceInfo.DEFAULT or
                AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS or
                AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS or
                (if (ocrOnly) 0 else AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS)
            val requiredEvents = AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED or
                AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED or
                AccessibilityEvent.TYPE_WINDOWS_CHANGED
            val packages = (SUPPORTED_PACKAGES + SystemShots.uiPackages + PageRules.packages(this)).sorted().toTypedArray()
            if (!packages.contentEquals(info.packageNames) ||
                info.flags != requiredFlags ||
                info.eventTypes != requiredEvents ||
                info.notificationTimeout != 100L
            ) {
                info.packageNames = packages
                info.flags = requiredFlags
                info.eventTypes = requiredEvents
                info.notificationTimeout = 100L
                serviceInfo = info
            }
        } catch (e: Exception) {
            log("出错：配置无障碍 ${e.javaClass.simpleName}")
        }
    }

    /** 设下去的不一定都生效，记系统实际给的。 */
    private fun logGranted() {
        val info = try {
            serviceInfo
        } catch (_: Exception) {
            null
        } ?: return log("读不到无障碍配置")
        val can = info.capabilities
        fun yes(bit: Int) = if (can and bit != 0) "能" else "不能"
        log(
            "系统给的：${yes(AccessibilityServiceInfo.CAPABILITY_CAN_RETRIEVE_WINDOW_CONTENT)}读窗口，" +
                "${yes(AccessibilityServiceInfo.CAPABILITY_CAN_TAKE_SCREENSHOT)}截屏，标志 ${info.flags}，消息种类 ${info.eventTypes}，" +
                "留意 ${info.packageNames?.size ?: "全部"} 个应用，含微信 ${info.packageNames?.contains("com.tencent.mm") ?: true}",
        )
    }

    override fun onUnbind(intent: Intent?): Boolean {
        log("系统断开了无障碍")
        CaptureLog.flush()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        log("无障碍服务结束")
        CaptureLog.flush()
        mainHandler.removeCallbacksAndMessages(null)
        autoHideRunnable = null
        evaluateRunnable = null
        ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
        ocrScheduleRunnable = null
        ocrInFlight = false
        shots?.stop()
        shots = null
        hideOverlay()
        hideHint()
        // 重新连接时，新的可能已经先接上了。
        if (instance === this) instance = null
        super.onDestroy()
    }

    /** 记到 [CaptureLog]。不能带屏幕上的文字。 */
    private fun log(text: String, key: String = text) = CaptureLog.add(this, text, key)

    /** 页面一直在动时每秒会来好几次，窗口只在原因变了时读一遍。 */
    private fun skip(why: String) {
        if (diagSkipped != why) skippedWindows = windowsBrief()
        diagSkipped = why
        log("没弹：$why。当时的窗口：$skippedWindows", "没弹：$why")
    }
    private var skippedWindows = ""

    /** 现在屏幕上有哪些窗口，只有包名、种类和大小。 */
    private fun windowsBrief(): String = try {
        windows.joinToString("；") {
            val at = android.graphics.Rect().also(it::getBoundsInScreen)
            "${it.root?.packageName ?: "读不出"} 种类${it.type}${if (it.isActive) " 当前" else ""} ${at.width()}x${at.height()}"
        }
    } catch (e: Exception) {
        "读不到窗口 ${e.javaClass.simpleName}"
    }

    /**
     * 弹出以后看看是不是真的摆在屏幕上：加成功了不等于看得见。有的手机按应用把无障碍的悬浮窗藏掉，
     * 不报错，自己看也是显示着，只有系统的窗口列表里没有。连着两次都没有，就换一种悬浮窗，见 [onOverlayHidden]。
     */
    private fun checkVisible(view: View) {
        var missed = 0
        for (after in longArrayOf(500L, 1_200L, 2_500L)) mainHandler.postDelayed({
            if (view !== overlayView) return@postDelayed
            val at = IntArray(2).also(view::getLocationOnScreen)
            val dm = resources.displayMetrics
            val shown = view.isAttachedToWindow && view.isShown && view.windowVisibility == View.VISIBLE
            val all = try {
                windows
            } catch (_: Exception) {
                emptyList()
            }
            // 另一种悬浮窗在列表里和别家的分不开，只能按大小找。
            val listed = all.any {
                if (!usesAppOverlay) {
                    it.type == android.view.accessibility.AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY && it.title?.toString() != HINT_TITLE
                } else {
                    val r = android.graphics.Rect().also(it::getBoundsInScreen)
                    r.width() == view.width && r.height() == view.height
                }
            }
            log(
                "团子弹出 ${after}ms 后：自己看${if (shown) "显示着" else "没显示"}，系统窗口里${if (listed) "有" else "没有"}，" +
                    "位置 ${at[0]},${at[1]} 大小 ${view.width}x${view.height} 透明度 ${view.alpha} 缩放 ${view.scaleX} 屏幕 ${dm.widthPixels}x${dm.heightPixels}" +
                    if (shown && listed) "" else "。窗口：${windowsBrief()}",
            )
            if (usesAppOverlay || !shown || all.isEmpty()) return@postDelayed
            if (listed) {
                overlayHidden = false
            } else if (++missed == 2) {
                onOverlayHidden()
            }
        }, after)
    }

    /** 无障碍的悬浮窗被系统藏了：有「显示在其他应用上层」就换成普通悬浮窗，没有就告诉用户去开。 */
    private fun onOverlayHidden() {
        overlayHidden = true
        val allowed = Settings.canDrawOverlays(this)
        log("系统把团子藏起来了，显示在其他应用上层 ${if (allowed) "已允许，换一种悬浮窗" else "没允许"}")
        if (allowed) return renderOverlay()
        if (toldHidden) return
        toldHidden = true
        // 自己画的小字也是无障碍悬浮窗，一样会被藏，只能用系统的。
        Toast.makeText(this, "手机把团子藏起来了，打开橙团记账的「截屏记账」设置看怎么开", Toast.LENGTH_LONG).show()
    }
    private var toldHidden = false

    override fun onInterrupt() {
        // 不需要处理。
    }

    fun onEnabledChanged() {
        onSettingsChanged()
    }

    fun onSettingsChanged() {
        watchShots()
        if (!isCaptureEnabled(this)) {
            clearCaptures()
            setJob(null)
            waiting = null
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
        if (overlayView == null || busy || question != null) return
        hideOverlay()
        showOverlay()
    }

    /** 没在拖动、没在截图时的不透明度。 */
    private fun idleAlpha(): Float =
        if (busy || captures.isNotEmpty()) 1f else bubbleLook(this).getValue("opacity") / 100f

    fun onOcrModeChanged() {
        ocrCachedActivity = ""
        ocrCachedText = ""
        ocrCachedAt = 0L
        ocrRetryCount = 0
        ocrPace.reset()
        lastOcrRequestAt = 0L
        suppressUntilPageChange = false
        ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
        ocrScheduleRunnable = null
        configure()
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
        val idle = getAutoHideSeconds(this) * 1000L
        val after = if (question != null) QUESTION_MS else if (offered && idle <= 0) SHOT_STAY_MS else idle
        if (after <= 0) return
        val runnable = Runnable {
            autoHideRunnable = null
            if (offered) {
                rest(capturedPages, REST_MS)
                clearCaptures()
                return@Runnable putAway()
            }
            if (!busy && overlayView != null) {
                // 弹着的时候翻到了新的一单，从现在重新算。
                val next = if (question == null) currentPage() else null
                val shown = shownPage
                if (next != null && shown != null && next.expected && !next.id.same(shown.id) &&
                    !resting.covers(next.id, System.currentTimeMillis()) &&
                    PageRules.find(this, next.pkg, next.activity, next.rows)?.mute != true
                ) {
                    shownPage = next
                    return@Runnable scheduleAutoHide()
                }
                if (question == null) rest(listOfNotNull(shownPage), REST_MS)
                putAway("没人理，到时间了")
            }
        }
        autoHideRunnable = runnable
        mainHandler.postDelayed(runnable, after)
    }

    /** 这几页先不自己弹了。没有单号、分不清是不是同一笔的，只歇一小会儿。 */
    private fun rest(pages: List<SeenPage>, ms: Long) {
        suppressUntilPageChange = true
        for (p in pages) resting.add(p.id, if (p.id.exact) ms else REST_MS, System.currentTimeMillis())
    }

    private fun activePackage(): String? = try {
        rootInActiveWindow?.packageName?.toString()
    } catch (_: Exception) {
        null
    }

    /** [pkg] 还在前面：悬浮窗、小窗拿走焦点不算切走，见 [FrontApp]。 */
    private fun stillFront(pkg: String, active: String? = activePackage()): Boolean = FrontApp.stays(pkg, active, packageName) {
        val screen = resources.displayMetrics
        try {
            windows.filterNot { Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && it.isInPictureInPictureMode }.map {
                val at = android.graphics.Rect().also(it::getBoundsInScreen)
                ScreenWindow(
                    it.root?.packageName?.toString(),
                    app = it.type == android.view.accessibility.AccessibilityWindowInfo.TYPE_APPLICATION,
                    active = it.isActive,
                    small = at.width() < screen.widthPixels * 0.9f || at.height() < screen.heightPixels * 0.7f,
                )
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun watched(pkg: String) = pkg in SUPPORTED_PACKAGES || PageRules.watches(this, pkg)

    /** 团子显示着的时候，隔一会儿看看是不是已经离开了那个应用，离开了就收起来。 */
    private val watchLeaving = object : Runnable {
        override fun run() {
            if (overlayView == null || busy) return
            val pkg = activePackage()
            val always = pkg != null && isAlwaysShow(this@AutoBillAccessibilityService) && pkg in SUPPORTED_PACKAGES
            // 空的是正在切换；下拉通知栏不算离开；自己的界面由 onAppVisibleChanged 管。
            val stays = offered || curtainFrom != 0L || pkg == null || pkg == SYSTEM_UI || pkg == packageName ||
                stillFront(question?.pkg ?: shownPkg, pkg) || (always && question == null)
            if (stays) {
                mainHandler.postDelayed(this, LEAVE_CHECK_MS)
                return
            }
            resting.left()
            putAway("离开了 $shownPkg，前面是 $pkg")
            // 切到了另一个支付应用：那边的消息刚才没理，补看一次。
            if (!always && watched(pkg!!)) scheduleEvaluate(pkg)
        }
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
            log("出错：处理事件 ${e.javaClass.simpleName} ${e.stackTrace.firstOrNull() ?: ""}")
        }
    }

    private fun handleAccessibilityEvent(event: AccessibilityEvent) {
        if (!isCaptureEnabled(this)) {
            if (overlayView != null) hideOverlay("截屏记账没启用")
            return
        }
        val pkg = event.packageName?.toString()
        if (pkg in SystemShots.uiPackages) {
            // 系统截的图已经摆出来了：预览小窗还在动也不再藏。真进了长截图、编辑界面（它成了当前窗口）才藏。
            if (offered && activePackage()?.let(SystemShots::isShotUi) != true) return
            return drawCurtain()
        }
        if (pkg == null || !watched(pkg)) return

        // 记录最近一次事件（只记包名/类型/长度，不存屏幕文字）。
        if (pkg != diagLastPackage) {
            suppressUntilPageChange = false
            currentPageActivity = ""
            log("开始收到 $pkg 的消息")
        }
        lastEventAt = android.os.SystemClock.uptimeMillis()
        diagLastEventAt = System.currentTimeMillis()
        diagLastPackage = pkg
        diagLastEventType = eventTypeName(event.eventType)
        diagEventCount++
        diagEvents.merge("$pkg $diagLastEventType", 1, Int::plus)
        val late = lastEventAt - event.eventTime
        if (event.eventTime > 0 && late > LATE_MS) log("消息迟到 ${late}ms，橙团可能被系统暂停过或手机很卡", "消息迟到")

        // 已经开始截屏、或上一次还在记，悬浮条保持现在的样子，跨页面、跨应用都在。
        if (busy && holding) {
            if (overlayView == null) log("没弹：上一笔还没完（${captures.size} 张待确认，${job?.state ?: "没有识别任务"}）")
            return
        }

        if (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            suppressUntilPageChange = false
            currentPageActivity = event.className?.toString() ?: ""
            log("切换窗口 $pkg ${currentPageActivity.removePrefix(pkg)}")
            ocrCachedActivity = ""
            ocrCachedText = ""
            ocrCachedAt = 0L
            ocrRetryCount = 0
            ocrPace.reset()
            lastOcrRequestAt = 0L
            ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
            ocrScheduleRunnable = null
        }

        // 「始终显示」模式不读页面文字，进入支持的应用就显示悬浮按钮（默认关闭，可在设置里打开）。
        if (isAlwaysShow(this) && pkg in SUPPORTED_PACKAGES) {
            diagRootNull = false
            diagTextLength = 0
            diagMatchedKeyword = "（始终显示）"
            diagHasMoney = false
            if (holding) {
                if (overlayView == null) log("没弹：还有 ${captures.size} 张待确认，${job?.state ?: "没有识别任务"}")
                return
            }
            if (suppressUntilPageChange) {
                skip("刚收起，换个页面再弹")
                return
            }
            // 已经切走的应用还会发来几条消息，别又弹出来。
            val active = activePackage()
            if (!stillFront(pkg, active)) {
                skip("前面是别的窗口（$active）")
                return
            }
            diagShown = true
            shownPage = null
            shownPkg = pkg
            showIdle()
            return
        }

        // 悬浮条已经在屏幕上：不用再重复读页面、跑 OCR 了。
        // 悬浮条按「自动收起」或「截屏确认 / 取消」结束后，才重新开始判断。
        if (holding) {
            diagShown = question == null
            return
        }

        when (event.eventType) {
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                lastEvaluateAt = System.currentTimeMillis()
                evaluatePage(pkg)
                // 切换动画里读到的可能还是上一页；内容不变的页面之后不会再有消息，所以稳定下来再看一次。
                if (!holding && !isOcrOnly(this)) scheduleEvaluate(pkg)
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
            if (!isCaptureEnabled(this) || holding) return@Runnable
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
        if (holding) return
        val evalStartedAt = android.os.SystemClock.uptimeMillis()
        val activity = currentPageActivity

        if (isOcrOnly(this)) {
            // OCR 模式：不读取页面节点文字，只靠本地截屏 OCR 判断账单页面。
            val now = android.os.SystemClock.uptimeMillis()
            val cacheAge = if (ocrCachedAt > 0L) now - ocrCachedAt else Long.MAX_VALUE
            val cacheFresh = ocrCachedActivity == activity &&
                ocrCachedText.isNotEmpty() &&
                cacheAge < OCR_CACHE_TTL_MS
            if (cacheFresh && evaluateText(pkg, activity, ocrCachedText)) return
            if (suppressUntilPageChange) return log("没认字：刚收起，换个页面再看")
            scheduleOcr(pkg, activity, "", evalStartedAt, ocrPace.wait(now).coerceAtLeast(OCR_SETTLE_MS))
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
        if (!show && text.length < OCR_MAX_TEXT_LENGTH && !suppressUntilPageChange) {
            // 页面节点文字不足时，用本机离线 OCR 兜底识别屏幕文字；最后一次变化也要看到，所以没到时间先排着。
            scheduleOcr(pkg, activity, text, evalStartedAt, ocrPace.wait(evalStartedAt).coerceAtLeast(OCR_SETTLE_MS))
        }
    }

    /** 这次没认出账单。截图以后页面又动过的，到时间再看一次，不然最后停下来的样子就漏了。 */
    private fun missedOcr(pkg: String, activity: String, baseText: String, requestAt: Long) {
        val now = android.os.SystemClock.uptimeMillis()
        ocrPace.missed(now)
        if (lastEventAt > requestAt && !suppressUntilPageChange) scheduleOcr(pkg, activity, baseText, now, ocrPace.wait(now))
    }

    private fun scheduleOcr(pkg: String, activity: String, baseText: String, evalStartedAt: Long, delayMs: Long) {
        ocrScheduleRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            ocrScheduleRunnable = null
            // 悬浮条已弹出就不再兜底 OCR，避免重复截屏识别；结果上写着金额和店名，也别认成账单。
            if (ocrInFlight) {
                log("没认字：上一次还没认完")
                return@Runnable
            }
            if (!isCaptureEnabled(this) || holding || job?.expanded == true) return@Runnable
            if (!isOcrOnly(this) && !stillFront(pkg)) {
                log("没认字：已经不在 $pkg 了")
                return@Runnable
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
        if (now - lastOcrRequestAt < OCR_MIN_INTERVAL_MS) {
            log("没认字：离上一次太近")
            return false
        }
        ocrInFlight = true
        lastOcrRequestAt = now
        val requestAt = now
        try {
            shoot(
                object : TakeScreenshotCallback {
                    override fun onSuccess(screenshot: ScreenshotResult) {
                        val shotAt = android.os.SystemClock.uptimeMillis()
                        val bitmap = copyScreenshot(screenshot)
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
                        // 没回话的和页面没加载完一样，过一会儿再截。
                        val error = if (errorCode == SHOT_LOST) "" else "takeScreenshot 失败 $errorCode"
                        finishOcrFallback(pkg, activity, baseText, "", requestAt, at, at, at, evalStartedAt, error)
                    }
                },
            )
            return true
        } catch (e: Exception) {
            ocrInFlight = false
            diagOcrLastError = "requestOcr 异常：${e.javaClass.simpleName}"
            log("出错：截图认字 ${e.javaClass.simpleName}")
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
        if (instance !== this) return
        ocrInFlight = false
        if (!isOcrOnly(this)) {
            if (!stillFront(pkg)) return log("认完字时已经不在 $pkg 了")
        }
        if (currentPageActivity.isNotEmpty() && activity.isNotEmpty() && currentPageActivity != activity) return log("认完字时已经换了窗口，这次不算")
        val isFirst = ocrFirstRun
        ocrFirstRun = false
        val trimmedOcr = ocrText.trim()
        log(
            "认字 $pkg：${trimmedOcr.length} 字，截图 ${shotAt - requestAt}ms，认字 ${(doneAt - prepAt).coerceAtLeast(0)}ms${if (error.isEmpty()) "" else "，$error"}",
            "认字 $pkg $error",
        )
        val merged = mergeTexts(baseText, trimmedOcr)
        val verdict = BillPage.judge(merged)
        val matched = verdict.isBill || PageRules.find(this, pkg, activity, BillPage.clean(merged.split('\n'))) != null
        // 页面刚切换时截图可能只拍到过场/加载画面（文字很少，也不像账单），
        // 这种结果不算数，隔一小段再拍；内容较多但不匹配账单的页面直接缓存，避免反复 OCR。
        val settled = trimmedOcr.isNotEmpty() && (matched || trimmedOcr.length >= OCR_UNSETTLED_MIN_LEN)
        if (!settled) {
            val tooShort = trimmedOcr.isNotEmpty() && trimmedOcr.length < OCR_SHORT_TEXT
            val canRetry = error.isEmpty() && activity == currentPageActivity && ocrPace.fresh && ocrRetryCount < OCR_MAX_RETRIES
            diagOcrCount++
            diagOcrLastError = error.ifEmpty {
                if (canRetry) "页面未加载完，稍后重试" else if (tooShort) "识别到文字过短" else "未识别到账单信息"
            }
            diagOcrLastMatched = verdict.reason
            diagOcrLastHasMoney = verdict.hasAmount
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
            // 重试用完或出错：缓存这个结果，隔得越来越久再看。
            missedOcr(pkg, activity, baseText, requestAt)
            ocrCachedActivity = activity
            ocrCachedText = trimmedOcr
            ocrCachedAt = android.os.SystemClock.uptimeMillis()
            ocrRetryCount = 0
            return
        }
        ocrCachedActivity = activity
        ocrCachedText = trimmedOcr
        ocrCachedAt = android.os.SystemClock.uptimeMillis()
        ocrRetryCount = 0
        val evalStart = android.os.SystemClock.uptimeMillis()
        val show = evaluateText(pkg, activity, merged)
        if (!show) missedOcr(pkg, activity, baseText, requestAt)
        val evalAt = android.os.SystemClock.uptimeMillis()
        if (settled) {
            diagOcrCount++
            diagOcrLastError = ""
            diagOcrLastMatched = verdict.reason
            diagOcrLastHasMoney = verdict.hasAmount
            diagOcrLastDelayMs = shotAt - requestAt
            diagOcrLastShotMs = shotAt - requestAt
            diagOcrLastPrepMs = prepAt - shotAt
            diagOcrLastRecognizeMs = doneAt - prepAt
            diagOcrLastEvalMs = evalAt - evalStart
            diagOcrLastTotalMs = evalAt - evalStartedAt
            diagOcrLastTextLength = trimmedOcr.length
        }
        return
    }

    private fun look(pkg: String, activity: String, text: String): Triple<SeenPage, TriggerRule?, BillPage.Verdict> {
        val rows = BillPage.clean(text.split('\n'))
        val rule = PageRules.find(this, pkg, activity, rows)
        val verdict = BillPage.judge(rows)
        val expected = rule != null || (pkg in SUPPORTED_PACKAGES && (verdict.isBill || isAlwaysShow(this)))
        return Triple(SeenPage(pkg, activity, rows, verdict.kind, expected, lastWindowTitles), rule, verdict)
    }

    /** 现在屏幕上是哪一页。读不到文字的页面，窗口没换过就还是刚才认过的那页。 */
    private fun currentPage(): SeenPage? {
        val pkg = activePackage() ?: diagLastPackage
        if (!isOcrOnly(this)) {
            val text = readPageText(pkg)
            if (text.length >= OCR_MAX_TEXT_LENGTH) return look(pkg, currentPageActivity, text).first
        }
        return lastPage?.takeIf { it.pkg == pkg && it.activity == currentPageActivity }
    }

    private fun evaluateText(pkg: String, activity: String, text: String): Boolean {
        diagTextLength = maxOf(diagTextLength, text.length)
        val (page, rule, verdict) = look(pkg, activity, text)
        lastPage = page
        diagMatchedKeyword = when {
            rule == null -> verdict.reason
            rule.mute -> "不弹：${rule.title}"
            else -> "自定义：${rule.title}"
        }
        diagHasMoney = verdict.hasAmount
        val show = if (rule != null) !rule.mute else page.expected
        val rests = resting.covers(page.id, System.currentTimeMillis())
        diagShown = show && !rests
        val end = when {
            rule?.mute == true -> "不弹，用户说过这类不弹"
            !show -> "不弹，不像账单"
            rests -> "不弹，这一页刚收起或拖走过"
            rule != null -> "该弹，用户教过"
            else -> "该弹"
        }
        log("看了一页 $pkg：${text.length} 字，${verdict.reason.ifEmpty { "没认出账单" }}，$end", "看了一页 $pkg $end")
        if (show && !rests) {
            shownPage = page
            shownPkg = pkg
            showIdle()
        } else if (!show && text.length >= OCR_MAX_TEXT_LENGTH) {
            // 已经显示出来的悬浮条换页面不消失，只在自动隐藏/截屏确认后收起。
            suppressUntilPageChange = false
        }
        return show
    }

    private fun collectText(
        root: AccessibilityNodeInfo,
        maxNodes: Int = 1000,
        maxDepthLimit: Int = 25,
        maxChars: Int = 7000,
    ): String {
        val sb = StringBuilder()
        // 滚出屏幕的、藏在别的标签页里的不算；有的页面不标是否可见，看得见的太少时就全都要。
        val visible = StringBuilder()
        fun add(text: CharSequence?, shown: Boolean) {
            if (text.isNullOrBlank()) return
            sb.append(text).append('\n')
            if (shown) visible.append(text).append('\n')
        }
        // 用深度优先并放宽节点/深度上限，WebView 的 DOM 树很深，BFS 容易在浅层就达到节点上限。
        val stack = ArrayDeque<Pair<AccessibilityNodeInfo, Int>>()
        stack.addLast(root to 0)
        var visited = 0
        while (stack.isNotEmpty() && visited < maxNodes && sb.length < maxChars) {
            val (node, depth) = stack.removeLast()
            visited++
            try {
                val shown = node.isVisibleToUser
                add(node.text, shown)
                add(node.contentDescription, shown)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    try {
                        add(node.hintText, shown)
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
        return (if (visible.length >= OCR_MAX_TEXT_LENGTH) visible else sb).toString()
    }

    // ---------------------------------------------------------------------------
    // 悬浮条
    // ---------------------------------------------------------------------------

    private fun overlayType(): Int {
        return if (usesAppOverlay && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP_MR1) {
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
            // 系统会把这次连接的凭证写进去；重新连接过的话，旧凭证会被拒绝，团子就再也弹不出来。
            params.token = null
            params.type = overlayType()
            if (curtainFrom != 0L) view.visibility = View.INVISIBLE
            windowManager.addView(view, params)
            overlayView = view
            mainHandler.removeCallbacks(watchLeaving)
            mainHandler.postDelayed(watchLeaving, LEAVE_CHECK_MS)
            diagLastError = ""
            diagShownAt = System.currentTimeMillis()
            diagShownCount++
            diagSkipped = if (curtainFrom != 0L) "系统正在截图，先藏着" else ""
            log("弹出（$shownPkg，${if (usesAppOverlay) "普通悬浮窗，" else ""}${job?.state ?: if (captures.isEmpty()) "空闲" else "${captures.size} 张待确认"}${if (curtainFrom != 0L) "，系统在截图先藏着" else ""}）")
            checkVisible(view)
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
            log("出错：$diagLastError")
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

    private fun hideOverlay(why: String = "换样子或流程结束") {
        if (overlayView != null) log("收起：$why")
        cancelAutoHide()
        question = null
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
        get() = captures.isNotEmpty() || job?.expanded == true || (job == null && question != null)

    private fun buildOverlayView(): View {
        val current = job
        return when {
            captures.isNotEmpty() -> buildCapturePanel()
            current == null -> question?.let(::buildQuestion) ?: buildIdlePill()
            current.expanded -> current.brief?.let { buildJobCard(current, it) } ?: buildJobPill(current)
            else -> buildJobBubble(current)
        }
    }

    private fun dumpling(sizeDp: Int) = ImageView(this).apply {
        setImageResource(R.drawable.ic_tuji)
        scaleType = ImageView.ScaleType.FIT_CENTER
        layoutParams = FrameLayout.LayoutParams(dp(sizeDp), dp(sizeDp), Gravity.CENTER)
    }

    private fun jobBadge(current: CaptureJob): JobBadge {
        val ok = current.state == CaptureJob.State.READY && current.brief?.hint.isNullOrEmpty()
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
            contentDescription = if (working) "正在记账" else "${current.title}，点开核对"
        }
        bubble.addView(dumpling((size * 0.68f).roundToInt()))
        if (working) {
            val ring = WorkingRing(this, dp(3).toFloat(), THEME_PRIMARY_SOFT, THEME_PRIMARY)
            bubble.addView(ring, FrameLayout.LayoutParams(dp(size), dp(size), Gravity.CENTER))
        } else {
            val badge = (size * 0.38f).roundToInt()
            bubble.addView(jobBadge(current), FrameLayout.LayoutParams(dp(badge), dp(badge), Gravity.BOTTOM or Gravity.END))
        }
        attachDrag(bubble, clickable = true) { if (working) toast("正在记，好了提醒你") else if (current.brief != null) reopenJob() else openJob() }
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

    /** 认好的内容摆出来：核对没错点「记下」就入账，点别处打开 App 改，叉是先不管。 */
    private fun buildJobCard(current: CaptureJob, brief: CaptureJob.Brief): View {
        val shownAt = android.os.SystemClock.uptimeMillis()
        val width = dp(264).coerceAtMost(resources.displayMetrics.widthPixels - dp(24))
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(8), dp(12), dp(12))
            background = pillBackground(Color.WHITE, 20, THEME_BORDER)
            elevation = dp(6).toFloat()
            // 不在外面再包一层：阴影要由悬浮窗最外面的这个来画，不然会被切掉。
            minimumWidth = width
        }
        fun line(text: String, size: Float, color: Int, lines: Int) = TextView(this).apply {
            this.text = text
            textSize = size
            maxLines = lines
            maxWidth = width - dp(24)
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(color)
        }
        val head = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val icon = FrameLayout(this).apply {
            addView(dumpling(32))
            addView(jobBadge(current), FrameLayout.LayoutParams(dp(15), dp(15), Gravity.BOTTOM or Gravity.END))
        }
        head.addView(icon, LinearLayout.LayoutParams(dp(38), dp(36)))
        head.addView(line(current.title, 15f, THEME_TEXT, 2).apply {
            setPadding(dp(8), 0, 0, 0)
            maxWidth = width - dp(24 + 38 + 32)
            typeface = android.graphics.Typeface.DEFAULT_BOLD
        }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        head.addView(TextView(this).apply {
            text = "✕"
            textSize = 14f
            gravity = Gravity.CENTER
            setTextColor(THEME_TEXT2)
            contentDescription = "先不记，留在橙团记账里"
            setOnClickListener { dismissJob() }
        }, LinearLayout.LayoutParams(dp(40), dp(40)).apply { marginEnd = -dp(8) })
        card.addView(head)
        for (text in brief.lines) {
            card.addView(line(text, 12.5f, THEME_TEXT2, 2).apply { setPadding(dp(2), dp(3), 0, 0) })
        }
        if (brief.hint.isNotEmpty()) {
            card.addView(line(brief.hint, 12.5f, THEME_TEXT, 2).apply {
                setPadding(dp(2), dp(5), 0, 0)
                typeface = android.graphics.Typeface.DEFAULT_BOLD
            })
        }
        val buttons = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        fun button(label: String, main: Boolean, onTap: () -> Unit) = TextView(this).apply {
            text = label
            textSize = 13.5f
            gravity = Gravity.CENTER
            minHeight = dp(42)
            setTextColor(THEME_ON_PRIMARY)
            background = pillBackground(if (main) THEME_PRIMARY else THEME_SURFACE2)
            setOnClickListener { if (android.os.SystemClock.uptimeMillis() - shownAt >= CARD_GUARD_MS) onTap() }
        }
        val each = { LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f) }
        buttons.addView(button("点开核对", !brief.confirm, ::openJob), each())
        if (brief.confirm) {
            buttons.addView(button("✓ 记下", true, ::confirmJob).apply {
                contentDescription = "记下，${current.title}"
            }, each().apply { marginStart = dp(8) })
        }
        card.addView(buttons, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(10) })
        attachDrag(card, clickable = true) { openJob() }
        popIn(card)
        return card
    }

    private fun ask(q: Question) {
        question = q
        showOrRender()
    }

    private fun buildQuestion(q: Question): View {
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(10), dp(12), dp(12))
            background = pillBackground(Color.WHITE, 20, THEME_BORDER)
            elevation = dp(6).toFloat()
        }
        val head = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        head.addView(dumpling(32), LinearLayout.LayoutParams(dp(32), dp(32)))
        head.addView(TextView(this).apply {
            text = q.title
            textSize = 14f
            setPadding(dp(8), 0, dp(4), 0)
            setTextColor(THEME_TEXT)
            typeface = android.graphics.Typeface.DEFAULT_BOLD
        })
        attachDrag(head, clickable = false, onClick = null)
        card.addView(head)
        val buttons = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        fun button(label: String, yes: Boolean) = TextView(this).apply {
            text = label
            textSize = 13.5f
            gravity = Gravity.CENTER
            minHeight = dp(40)
            minWidth = dp(96)
            setPadding(dp(16), 0, dp(16), 0)
            setTextColor(THEME_ON_PRIMARY)
            background = pillBackground(if (yes) THEME_PRIMARY else THEME_SURFACE2)
            setOnClickListener {
                hideOverlay()
                q.answer(yes)
            }
        }
        val each = { LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f) }
        buttons.addView(button(q.no, false), each())
        buttons.addView(button(q.yes, true), each().apply { marginStart = dp(8) })
        card.addView(buttons, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = dp(10) })
        popIn(card)
        return card
    }

    private fun popIn(view: View) {
        view.scaleX = 0.6f
        view.scaleY = 0.6f
        view.animate().scaleX(1f).scaleY(1f).setDuration(260).setInterpolator(OvershootInterpolator(1.6f)).start()
    }

    private fun setJob(next: CaptureJob?) {
        jobRunnable?.let { mainHandler.removeCallbacks(it) }
        jobRunnable = null
        if (job?.state != next?.state) log("识别进度：${next?.state ?: "没有任务"}")
        job = next
        if (next == null) return
        val (after, change) = when {
            next.state == CaptureJob.State.WORKING ->
                JOB_TIMEOUT_MS to CaptureJob(CaptureJob.State.ATTENTION, "这次还没记好", next.ticket)
            next.expanded -> (if (next.brief == null) JOB_PILL_MS else JOB_CARD_MS) to next.collapsed()
            else -> return
        }
        val runnable = Runnable {
            setJob(change)
            showJob()
            lookForNext()
        }
        jobRunnable = runnable
        mainHandler.postDelayed(runnable, after)
    }

    /** 换成能截图的团子；上一笔的结果还在的话让位。 */
    private fun showIdle() {
        if (holding) return
        stepAside()
        showOrRender()
    }

    private fun stepAside() {
        waiting = job?.collapsed() ?: waiting
        setJob(null)
    }

    /** 收起能截图的团子；有让过位的结果就换回它。 */
    private fun putAway(why: String = "流程结束") {
        hideOverlay(why)
        val last = waiting ?: return
        waiting = null
        if (appVisible) return
        setJob(last)
        showJob()
    }

    private fun showOrRender() = if (overlayView == null) showOverlay() else renderOverlay()

    private fun showJob() {
        if (appVisible) hideOverlay("打开了橙团") else showOrRender()
    }

    /** App 那边告诉悬浮团子识别到哪一步了；空的是这次不用管了。 */
    fun onJobReport(next: CaptureJob?) {
        // 用户已经点了「先不确认」：结果在 App 的待核对里。
        val current = job ?: return
        if (next == null) {
            setJob(null)
            return putAway()
        }
        if (next.state == CaptureJob.State.WORKING) {
            // 样子不变，只是重新计时，并记下是哪一笔。
            if (current.state == CaptureJob.State.WORKING) setJob(next)
            return
        }
        // 点开看到的是所有待核对的，让过位的不用再单独留着。App 开着时，它自己会提示。
        waiting = null
        resultAt = android.os.SystemClock.uptimeMillis()
        setJob(if (appVisible) null else next)
        showJob()
        mainHandler.postDelayed(::lookForNext, holdMs(next) + 50L)
    }

    /** 卡片收成小图标以后又点开。 */
    private fun reopenJob() {
        val current = job ?: return
        resultAt = android.os.SystemClock.uptimeMillis()
        setJob(current.reopened())
        showJob()
        mainHandler.postDelayed(::lookForNext, holdMs(current) + 50L)
    }

    /** 点了「记下」：先转圈，App 在后台记好了再说；只有它真的记进去了才算数。 */
    private fun confirmJob() {
        val current = job ?: return
        if (current.brief?.confirm != true) return
        confirmTicket = current.ticket
        setJob(CaptureJob(CaptureJob.State.WORKING, ticket = current.ticket))
        showJob()
        try {
            val app = application as ChengtuanApplication
            app.engine()
            app.channels.notifyCaptureConfirmed()
        } catch (_: Exception) {
            confirmTicket = null
            onNotConfirmed(CaptureJob(CaptureJob.State.ATTENTION, "没记成，点开看看", current.ticket))
        }
    }

    fun onConfirmed(ticket: String, message: String) {
        toast(message)
        // 这时可能已经在记下一笔了，团子归它。
        if (job?.ticket != ticket) return
        setJob(null)
        putAway()
        onSavedAndReturned()
    }

    fun onNotConfirmed(next: CaptureJob) {
        if (job?.ticket == next.ticket) onJobReport(next)
    }

    /** 记的时候可能已经翻到下一单了，那时没理页面的消息，补看一次。 */
    private fun lookForNext() {
        if (job == null || holding) return
        val pkg = activePackage() ?: return
        if (watched(pkg)) scheduleEvaluate(pkg)
    }

    private fun onAppVisibleChanged() {
        if (appVisible) waiting = null
        if (appVisible && offered) clearCaptures()
        val current = job
        if (current == null) {
            // 团子是给别的应用用的，不盖在自己上面。
            if (appVisible && captures.isEmpty()) hideOverlay("打开了橙团")
            return
        }
        if (current.state != CaptureJob.State.WORKING) setJob(null)
        if (appVisible) hideOverlay("打开了橙团") else if (job != null) showJob()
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
        hideOverlay()
        toast("先留着了，在橙团记账首页可以接着确认")
    }

    /** 用户把团子拖走了：这一笔先不弹；同一类页面第二次拖走，就问以后还弹不弹。 */
    private fun dismissIdle() {
        val shown = shownPage
        val now = currentPage()
        waiting = null
        rest(listOfNotNull(shown, now), DONE_MS)
        hideOverlay("用户拖走了")
        if (shown == null) return toast("已隐藏悬浮球，换页后会重新出现")
        // 已经翻到别的页面才拖走的，说明不了刚才那类页面该不该弹。
        val labels = if (now != null && now.alike(shown)) PageRules.dismissed(this, shown.pkg, shown.labels) else emptySet()
        if (labels.isEmpty()) return toast("这一页先不弹了")
        ask(Question(shown.pkg, "这类页面以后不弹了？", "不弹了", "照常弹") { yes ->
            PageRules.answered(this, shown.pkg, labels, keep = !yes)
            if (yes) {
                PageRules.add(this, TriggerRule.mute(System.currentTimeMillis(), shown.pkg, shown.activity, labels), shown.rows)
                toast("好，以后不弹了，想改回来去截屏记账的设置里")
            }
        })
    }

    /** 记好了、回到刚才的应用。那一页本来不会弹的话，问一句以后要不要弹。 */
    fun onSavedAndReturned(tries: Int = 0) {
        val (page, at) = toLearn ?: return
        if (busy || tries > 6 || System.currentTimeMillis() - at > LEARN_MS) {
            toLearn = null
            return
        }
        if (appVisible || activePackage() != page.pkg) {
            mainHandler.postDelayed({ onSavedAndReturned(tries + 1) }, 400L)
            return
        }
        toLearn = null
        ask(Question(page.pkg, "下次到这类页面自动弹出？", "自动弹", "不用") { yes ->
            if (yes) {
                PageRules.add(this, TriggerRule.show(System.currentTimeMillis(), page.pkg, page.activity, page.labels), page.rows)
                configure()
                toast("好，下次到这类页面会弹出来")
            } else {
                PageRules.decline(this, page.pkg, page.labels)
            }
        })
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
        attachDrag(bubble, clickable = true) {
            byTile = false
            captureScreen()
        }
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
                        if (job == null) {
                            dismissIdle()
                        } else {
                            hideOverlay()
                            toast("先藏起来，记好了提醒你")
                        }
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

    /** 下拉快捷开关里点的。等通知栏收完再截，不然截到的是通知栏。 */
    fun captureFromTile() {
        if (job?.state == CaptureJob.State.WORKING) return toast("上一笔还在记，稍等")
        if (job != null) {
            stepAside()
            hideOverlay()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            performGlobalAction(GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE)
        } else {
            @Suppress("DEPRECATION")
            sendBroadcast(Intent(Intent.ACTION_CLOSE_SYSTEM_DIALOGS))
        }
        captureWhenShadeCloses(0)
    }

    private fun captureWhenShadeCloses(tries: Int) {
        val closed = tries > 0 && activePackage().let { it != null && it != SYSTEM_UI }
        mainHandler.postDelayed({
            when {
                !closed && tries < 15 -> captureWhenShadeCloses(tries + 1)
                appVisible -> toast("到要记的那一页再点")
                else -> {
                    if (question != null) hideOverlay()
                    byTile = captures.isEmpty() && overlayView == null
                    captureScreen()
                }
            }
        }, if (closed) 350L else 120L)
    }

    /** 下拉开关截的这一页；读不到文字的，返回一个等认完字再用的。 */
    private fun learnFrom(file: File): ((List<OcrBox>) -> Unit)? {
        val pkg = activePackage() ?: return null
        if (pkg == SYSTEM_UI || pkg == packageName || pkg == homePackage()) return null
        val activity = if (pkg == diagLastPackage) currentPageActivity else ""
        val text = if (isOcrOnly(this)) "" else readPageText(pkg)
        if (text.length < OCR_MAX_TEXT_LENGTH) return { boxes -> note(file, look(pkg, activity, boxes.joinToString("\n") { it.text }).first, "tile") }
        note(file, look(pkg, activity, text).first, "tile")
        return null
    }

    /** 记下手动截的是哪种页面；本来不会弹的，记好了问一句以后要不要弹。 */
    private fun note(file: File, page: SeenPage, how: String) {
        // 认字要一会儿，这期间可能已经叉掉了。
        if (file !in captures && job == null) return
        val now = System.currentTimeMillis()
        val entry = ManualPages.Entry(
            now, now, page.pkg, page.activity, BillPage.heading(page.rows), page.labels.take(40).toSet(), how,
            bill = page.pkg in SUPPORTED_PACKAGES && BillPage.judge(page.rows).isBill,
        )
        if (file in captures) manual.add(entry) else ManualPages.record(this, entry)
        if (toLearn == null && !page.expected && page.labels.size >= 3 && !PageRules.declined(this, page.pkg, page.labels)) toLearn = page to now
    }

    // ---------------------------------------------------------------------------
    // 系统截图
    // ---------------------------------------------------------------------------

    /** 按现在的开关和权限，开始或停止留意相册里的新截图。 */
    fun watchShots() {
        val on = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && isWatchingShots(this) && isCaptureEnabled(this) && SystemShots.access(this) == "all"
        if (on == (shots != null)) return
        shots?.stop()
        shots = if (on) SystemShots(this, mainHandler, ::onSystemShot).also { it.start() } else null
    }

    /** 截图时前面是哪个应用；截图自己的预览不算。 */
    private fun frontPackage(): String? = try {
        windows.filter { it.type == android.view.accessibility.AccessibilityWindowInfo.TYPE_APPLICATION }
            .sortedByDescending { it.layer }
            .firstNotNullOfOrNull { w -> w.root?.packageName?.toString()?.takeUnless(SystemShots::isShotUi) }
    } catch (_: Exception) {
        null
    } ?: activePackage()?.takeUnless(SystemShots::isShotUi)

    private fun onSystemShot(shot: SystemShot) {
        val watcher = shots ?: return
        if (shot.id in doneShots || appVisible) return
        val pkg = frontPackage().orEmpty()
        if (pkg == packageName) return
        val activity = if (pkg == diagLastPackage) currentPageActivity else ""
        // 等一会儿再问时可能已经翻页了，所以现在就看清是哪一页；最后没问的话这些字就丢掉。
        val text = if (isOcrOnly(this) || pkg.isEmpty()) "" else readPageText(pkg)
        // 接着可能要截长图，团子先藏起来，别一屏一屏地拍进去。
        val bubble = bubbleOnScreen()
        // 团子正摆在这一页上，或者正在一张张截：用户就是来记账的。相册里这张一拿到就摆出来当第一张，
        // 不等系统的预览消失，也不用再点团子另截一张。
        val quick = captures.isNotEmpty() || (bubble != null && job == null && question == null)
        // 手快的时候系统截图和点团子前后脚：自己已经截到同一屏了，系统这张就不要了。
        val own = lastOwnCapture?.takeIf {
            it in captures && android.os.SystemClock.uptimeMillis() - lastOwnCaptureAt < OWN_TWIN_MS
        }
        drawCurtain()
        curtained = null
        val screen = resources.displayMetrics.widthPixels
        val earlier = shotFiles.keys.filter { it != shot.id }
        watcher.onWorker {
            val path = GalleryImages.copy(this, shot.uri, 0, shot = true) ?: return@onWorker
            if (bubble != null) GalleryImages.cover(File(path), bubble, screen)
            val ready = ShotFile(File(path), ShotPrint.of(File(path)))
            val twin = own != null && ready.print != null && ShotPrint.of(own)?.same(ready.print) == true
            // 先前那几张里相册已经没有的：用户裁完、编辑完存成了新的这张，原来那张被手机删了（或者是用户自己删的）。
            val gone = if (earlier.isEmpty()) emptySet() else earlier.toSet() - SystemShots.existing(this, earlier).toSet()
            mainHandler.post {
                if (twin && own in captures) {
                    doneShots.add(shot.id)
                    discard(ready)
                    liftCurtain()
                } else {
                    sortShot(shot, ready, pkg, activity, text, quick, gone)
                }
            }
        }
    }

    /** 团子现在占着屏幕上哪一块。系统截图时没法先藏起来，会被拍进去，上面的金额店名不能当成账单。 */
    private fun bubbleOnScreen(): android.graphics.Rect? {
        curtained?.let { return it }
        val view = overlayView?.takeIf { it.isAttachedToWindow && it.visibility == View.VISIBLE } ?: return null
        val at = IntArray(2).also(view::getLocationOnScreen)
        return android.graphics.Rect(at[0], at[1], at[0] + view.width, at[1] + view.height)
    }

    /**
     * 系统在截图：先把团子藏起来。安卓不会在截之前告诉别的应用，所以头一张里还是会有它（[GalleryImages.cover] 涂掉），
     * 能避开的是接着截的长图。用户自己正点着团子截的时候不管。
     */
    private fun drawCurtain() {
        val now = android.os.SystemClock.uptimeMillis()
        curtainUntil = now + CURTAIN_MS
        if (curtainFrom != 0L || captureInFlight) return
        curtained = bubbleOnScreen()
        curtainFrom = now
        log("手机在截图，团子先藏起来")
        hideHint()
        overlayView?.visibility = View.INVISIBLE
        mainHandler.removeCallbacks(curtainCheck)
        mainHandler.postDelayed(curtainCheck, CURTAIN_CHECK_MS)
    }

    private fun liftCurtain() {
        mainHandler.removeCallbacks(curtainCheck)
        if (curtainFrom != 0L) log("截完了，团子放回来")
        curtainFrom = 0L
        curtained = null
        if (!captureInFlight) overlayView?.visibility = View.VISIBLE
    }

    /** 截图的预览或长截图的界面还开着，[since] 是从什么时候开始等的。 */
    private fun shotUiUp(since: Long): Boolean {
        if (activePackage()?.let(SystemShots::isShotUi) == true) return true
        if (android.os.SystemClock.uptimeMillis() - since > SHOT_WINDOW_MS) return false
        return try {
            windows.any { SystemShots.isShotWindow(it.root?.packageName?.toString().orEmpty(), it.title?.toString().orEmpty()) }
        } catch (_: Exception) {
            false
        }
    }

    /** 支付类应用里截的都问；别的应用先在本机认一遍字，像账单才问。 */
    private fun sortShot(shot: SystemShot, ready: ShotFile, pkg: String, activity: String, text: String, quick: Boolean, gone: Set<Long>) {
        val askAt = android.os.SystemClock.uptimeMillis()
        val ask = watched(pkg)
        fun page(boxes: List<OcrBox>?): SeenPage? {
            val best = if (text.length >= OCR_MAX_TEXT_LENGTH) text else boxes?.joinToString("\n") { it.text } ?: return null
            return look(pkg, activity, best).first
        }
        if (ask) offerSoon(shot, ready, page(null), askAt, quick, gone)
        LocalOcr.prepare(this, ready.file.path) { boxes ->
            when {
                ask -> if (text.length < OCR_MAX_TEXT_LENGTH) page(boxes)?.let { note(ready.file, it, "shot") }
                BillPage.judge(boxes.map { it.text }).isBill -> offerSoon(shot, ready, page(boxes), askAt, quick, gone)
                else -> discard(ready)
            }
        }
    }

    private fun discard(shot: ShotFile) {
        LocalOcr.forget(shot.file.path)
        shot.file.delete()
    }

    /**
     * [quick]：用户摆明了是来记账的（团子正在这一页上），图拿到就摆出来。
     * 其余情况等一会儿再问，系统的截图界面还开着就接着等：可能还要接着截成长图。
     */
    private fun offerSoon(
        shot: SystemShot, ready: ShotFile, page: SeenPage?, since: Long, quick: Boolean, gone: Set<Long>, again: Boolean = false,
    ) {
        val waited = android.os.SystemClock.uptimeMillis() - since
        val delay = when {
            again -> SHOT_RETRY_MS
            quick -> 0L
            else -> (SHOT_ASK_MS - waited).coerceAtLeast(0L)
        }
        mainHandler.postDelayed({
            when {
                shots == null || appVisible || waited > SHOT_GIVE_UP_MS || shot.id in doneShots -> discard(ready)
                // 自己正在截、上一笔还在记：等一等。不赶时间的，长截图的界面开着也等。
                captureInFlight || job?.state == CaptureJob.State.WORKING || (!quick && shotUiUp(since)) ->
                    offerSoon(shot, ready, page, since, quick, gone, again = true)
                else -> offer(shot, ready, page, gone)
            }
        }, delay)
    }

    /**
     * 弹出和点团子截图一样的那一条。同一屏的以用户最后存在相册里的那张为准（[ShotPrint.settle]）：
     * 接着截成了长图、截完又裁过或编辑过，都换成新的这张；[gone] 是先前摆着、相册里已经没有了的，也让给它。
     */
    private fun offer(shot: SystemShot, ready: ShotFile, page: SeenPage?, gone: Set<Long>) {
        val others = buildMap { for ((id, old) in shotFiles) if (id != shot.id && old.print != null) put(id, old.print) }
        val (width, height) = screenSize()
        val verdict = ready.print?.let { ShotPrint.settle(it, others, width, height) }
        val drop = verdict?.drop.orEmpty() + gone
        val covered = shotFiles.filterKeys { it == shot.id || it in drop }
        if (covered.isEmpty()) {
            val longer = verdict?.into?.let(shotFiles::get)
            if (longer != null) {
                longer.also.add(shot.id)
                return discard(ready)
            }
        }
        if (captures.size - covered.size >= MAX_CAPTURES) return discard(ready)
        if (captures.isEmpty()) {
            offered = true
            toLearn = null
            // 叉掉以后回到原来的样子：本来有能截图的团子才留着它。
            byTile = overlayView == null || job != null || question != null
            if (question != null) hideOverlay()
            if (job != null) stepAside()
        }
        for ((id, old) in covered) {
            captures.remove(old.file)
            shotFiles.remove(id)
            ready.also.addAll(old.also)
            if (id != shot.id) {
                doneShots.add(id)
                ready.also.add(id)
            }
            discard(old)
        }
        captures.add(ready.file)
        shotFiles[shot.id] = ready
        if (page != null) {
            capturedPages.add(page)
            if (covered.isEmpty()) note(ready.file, page, "shot")
        }
        // 让用户知道用的是相册里他最后存的那张，不是另截的。
        if (covered.isNotEmpty()) toast("换成你刚存的这张了")
        liftCurtain()
        showOrRender()
    }

    /** 整块屏幕有多大，状态栏和导航栏也算：系统截的一张就是这么大。 */
    private fun screenSize(): Pair<Int, Int> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        windowManager.maximumWindowMetrics.bounds.let { it.width() to it.height() }
    } else {
        resources.displayMetrics.let { it.widthPixels to it.heightPixels }
    }

    private fun homePackage(): String? = packageManager.resolveActivity(
        Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME),
        0,
    )?.activityInfo?.packageName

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
            toast("最多截 $MAX_CAPTURES 张，先点对勾记下来吧")
            return
        }
        captureInFlight = true
        lastCaptureAt = now
        log("开始截图，已有 ${captures.size} 张")
        cancelAutoHide()
        hideHint()
        // 团子会挡住下面的字，先藏起来；等这一帧真的画完再截。
        overlayView?.visibility = View.INVISIBLE
        mainHandler.postDelayed({ takeCapture() }, HIDE_BEFORE_CAPTURE_MS)
    }

    private fun captureEnded() {
        captureInFlight = false
        if (curtainFrom == 0L) overlayView?.visibility = View.VISIBLE
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private fun copyScreenshot(screenshot: ScreenshotResult): Bitmap? = try {
        copyAndClose(screenshot.hardwareBuffer) { buffer ->
            val hardware = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
            try {
                hardware?.copy(Bitmap.Config.ARGB_8888, false)
            } finally {
                hardware?.recycle()
            }
        }
    } catch (_: Exception) {
        null
    }

    /**
     * 截一张。系统偶尔截了却不回话（日志里是 ScreenCaptureListenerWrapper consumer not alive），
     * 等不到就按 [SHOT_LOST] 算失败，不然会一直等下去。
     */
    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private fun shoot(callback: TakeScreenshotCallback) {
        var answered = false
        val lost = Runnable {
            answered = true
            if (instance === this) callback.onFailure(SHOT_LOST)
        }
        mainHandler.postDelayed(lost, SHOT_TIMEOUT_MS)
        try {
            takeScreenshot(
                android.view.Display.DEFAULT_DISPLAY,
                mainExecutor,
                object : TakeScreenshotCallback {
                    override fun onSuccess(screenshot: ScreenshotResult) {
                        if (answered || instance !== this@AutoBillAccessibilityService) return screenshot.hardwareBuffer.close()
                        answered = true
                        mainHandler.removeCallbacks(lost)
                        callback.onSuccess(screenshot)
                    }

                    override fun onFailure(errorCode: Int) {
                        if (answered || instance !== this@AutoBillAccessibilityService) return
                        answered = true
                        mainHandler.removeCallbacks(lost)
                        callback.onFailure(errorCode)
                    }
                },
            )
        } catch (e: Exception) {
            mainHandler.removeCallbacks(lost)
            throw e
        }
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private fun takeCapture(again: Boolean = true) {
        try {
            shoot(
                object : TakeScreenshotCallback {
                    override fun onSuccess(screenshot: ScreenshotResult) {
                        captureEnded()
                        val bitmap = copyScreenshot(screenshot)
                        if (bitmap == null) {
                            toast("截屏失败，请重试")
                            scheduleAutoHide()
                            return
                        }
                        val file = try {
                            if (isBlockedScreen(bitmap)) {
                                toast("当前页面禁止截屏（如支付密码页），请换到账单页面再截")
                                scheduleAutoHide()
                                return
                            }
                            saveCapture(bitmap)
                        } finally {
                            bitmap.recycle()
                        }
                        if (file == null) {
                            toast("保存截图失败，请重试")
                            scheduleAutoHide()
                            return
                        }
                        val first = captures.isEmpty()
                        // 记过的这一页不用再弹。
                        currentPage()?.let { capturedPages.add(it) }
                        captures.add(file)
                        lastOwnCapture = file
                        lastOwnCaptureAt = android.os.SystemClock.uptimeMillis()
                        offered = false
                        // 面板上写着张数，不再弹提示：提示会被拍进下一张。
                        showOrRender()
                        if (first) toLearn = null
                        val learn = if (first && byTile) learnFrom(file) else null
                        // 点对勾之前这一两秒先把字认好。
                        LocalOcr.prepare(this@AutoBillAccessibilityService, file.absolutePath) { learn?.invoke(it) }
                    }

                    override fun onFailure(errorCode: Int) {
                        if (errorCode == SHOT_LOST && again) return takeCapture(again = false)
                        captureEnded()
                        if (errorCode == AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT) {
                            toast("截屏太频繁，稍等一下再试")
                        } else {
                            toast(if (errorCode == SHOT_LOST) "截屏失败，请重试" else "截屏失败（错误码 $errorCode）")
                        }
                        scheduleAutoHide()
                    }
                },
            )
        } catch (_: Exception) {
            captureEnded()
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
        captures.replaceAll(::named)
        try {
            addPendingCapture(this, captures.map { it.absolutePath })
        } catch (_: Exception) {
            toast("保存截屏列表失败，请重试")
            return
        }
        captures.clear()
        forgetShots()
        rest(capturedPages, DONE_MS)
        capturedPages.clear()
        manual.forEach { ManualPages.record(this, it) }
        manual.clear()
        submitted = true
        setJob(CaptureJob(CaptureJob.State.WORKING))
        showJob()
        toast("正在记，好了提醒你")
        // 让团子先收起来，再启动 App 的引擎；没启动过时要占住主线程一小会儿。
        mainHandler.postDelayed({ handOver() }, 300L)
    }

    /** 替掉了别的截图的，把那几张的编号也写进文件名。改不了名就照旧，只是少移走那几张。 */
    private fun named(file: File): File {
        val also = shotFiles.values.firstOrNull { it.file == file }?.also.orEmpty()
        val to = File(file.parentFile, GalleryImages.nameWith(file.name, also))
        if (to == file || !file.renameTo(to)) return file
        LocalOcr.moved(file.absolutePath, to.absolutePath)
        return to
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
        if (byTile) putAway() else renderOverlay()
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
        forgetShots()
        capturedPages.clear()
        manual.clear()
        toLearn = null
    }

    private fun forgetShots() {
        offered = false
        doneShots.addAll(shotFiles.keys)
        shotFiles.values.forEach { doneShots.addAll(it.also) }
        shotFiles.clear()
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

    /**
     * 屏幕下方的一句小字。没给通知权限时，系统不让后台的应用弹自带的小字提示，所以自己画；
     * 画不出来再试系统的。
     */
    private fun toast(message: String) {
        hideHint()
        val view = TextView(this).apply {
            text = message
            textSize = 13.5f
            maxWidth = dp(300)
            setTextColor(Color.WHITE)
            setPadding(dp(16), dp(10), dp(16), dp(10))
            background = pillBackground(THEME_TEXT, 20)
        }
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            overlayType(),
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            y = dp(120)
            title = HINT_TITLE
        }
        try {
            windowManager.addView(view, params)
        } catch (_: Exception) {
            Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
            return
        }
        hintView = view
        mainHandler.postDelayed(hideHintRunnable, if (message.length > 14) 3200L else 2000L)
    }

    private fun hideHint() {
        mainHandler.removeCallbacks(hideHintRunnable)
        val view = hintView ?: return
        hintView = null
        try {
            windowManager.removeView(view)
        } catch (_: Exception) {
        }
    }
}
