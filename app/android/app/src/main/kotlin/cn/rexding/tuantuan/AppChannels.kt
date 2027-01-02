package cn.rexding.tuantuan

import android.app.Activity
import android.app.Application
import android.content.ContentUris
import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import cn.rexding.tuantuan.ocr.LocalOcr
import cn.rexding.tuantuan.vision.LocalVision
import cn.rexding.tuantuan.vision.StickerStyle
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 给 Flutter 用的原生功能：截屏记账设置、本机 OCR、应用信息、文件选择与保存。
 *
 * 跟着引擎走，不跟着界面走：界面关掉后 Dart 还在运行（后台同步、AI 识别），
 * 这些功能不能随界面一起失效。只有选文件、存文件必须有界面。
 */
class AppChannels(private val app: Application, messenger: BinaryMessenger) {
    companion object {
        private const val CHANNEL = "cn.rexding.chengtuan/screenshot_capture"
        private const val OCR_CHANNEL = "cn.rexding.chengtuan/ocr"
        private const val VISION_CHANNEL = "cn.rexding.chengtuan/vision"
        private const val FILE_CHANNEL = "cn.rexding.chengtuan/file_picker"
        private const val INFO_CHANNEL = "cn.rexding.chengtuan/app_info"
        private const val COPY_BUFFER = 256 * 1024
        private const val REQUEST_PICK_IMPORT = 4301
        private const val REQUEST_SAVE_FILE = 4302
        private const val REQUEST_PICK_BACKUP = 4303
        private const val REQUEST_PICK_GALLERY = 4304
        private const val REQUEST_TRASH = 4305
        private const val REQUEST_PHOTOS = 4306
        private const val REQUEST_MANAGE_MEDIA = 4307
    }

    private val main = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, CHANNEL)
    private var activity: Activity? = null
    /** 新版叫过迁移页、还没打开。 */
    var migrationRequested = false
    var incomingMigration: Uri? = null

    private var pendingPhotos: MethodChannel.Result? = null
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingSaveResult: MethodChannel.Result? = null
    private var pendingSaveSourcePath: String? = null

    init {
        HandoffChannel(app, messenger)
        AutoBillAccessibilityService.dropPageSamples(app)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "isAccessibilityEnabled" ->
                    result.success(AutoBillAccessibilityService.isAccessibilityEnabled(app))
                "getAccessibilityState" ->
                    result.success(AutoBillAccessibilityService.accessibilityState(app))
                "openAppDetailsSettings" -> {
                    try {
                        app.startActivity(
                            Intent(
                                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.parse("package:${app.packageName}"),
                            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("open_failed", e.message, null)
                    }
                }
                "openOverlaySettings" -> result.success(
                    try {
                        app.startActivity(
                            Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${app.packageName}"))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        true
                    } catch (_: Exception) {
                        false
                    },
                )
                "openAccessibilitySettings" -> {
                    try {
                        app.startActivity(
                            Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("open_failed", e.message, null)
                    }
                }
                "isCaptureEnabled" ->
                    result.success(AutoBillAccessibilityService.isCaptureEnabled(app))
                "setCaptureEnabled" -> {
                    val enabled = call.arguments as? Boolean ?: true
                    AutoBillAccessibilityService.setCaptureEnabled(app, enabled)
                    result.success(enabled)
                }
                "isOcrOnly" ->
                    result.success(AutoBillAccessibilityService.isOcrOnly(app))
                "setOcrOnly" -> {
                    val enabled = call.arguments as? Boolean ?: true
                    AutoBillAccessibilityService.setOcrOnly(app, enabled)
                    result.success(enabled)
                }
                "isAlwaysShow" ->
                    result.success(AutoBillAccessibilityService.isAlwaysShow(app))
                "setAlwaysShow" -> {
                    val alwaysShow = call.arguments as? Boolean ?: false
                    AutoBillAccessibilityService.setAlwaysShow(app, alwaysShow)
                    result.success(alwaysShow)
                }
                "getAutoHideSeconds" ->
                    result.success(AutoBillAccessibilityService.getAutoHideSeconds(app))
                "setAutoHideSeconds" -> {
                    val seconds = (call.arguments as? Number)?.toInt() ?: 15
                    AutoBillAccessibilityService.setAutoHideSeconds(app, seconds)
                    result.success(AutoBillAccessibilityService.getAutoHideSeconds(app))
                }
                "getBubbleLook" ->
                    result.success(AutoBillAccessibilityService.bubbleLook(app))
                "setBubbleLook" -> {
                    AutoBillAccessibilityService.setBubbleLook(app, call.arguments as? Map<*, *> ?: emptyMap<Any, Any>())
                    result.success(AutoBillAccessibilityService.bubbleLook(app))
                }
                "getCaptureDiagnostics" ->
                    result.success(AutoBillAccessibilityService.diagnosticsSnapshot(app))
                "getCaptureLog" -> result.success(CaptureLog.text(app))
                "shareCaptureLog" -> result.success(CaptureLog.share(app))
                "clearCaptureLog" -> {
                    CaptureLog.clear(app)
                    result.success(null)
                }
                "getTriggerRules" ->
                    result.success(AutoBillAccessibilityService.getTriggerRulesForUi(app))
                "removeTriggerRule" -> {
                    val id = (call.arguments as? Number)?.toLong() ?: 0L
                    result.success(AutoBillAccessibilityService.removeTriggerRule(app, id))
                }
                "getShotWatch" -> result.success(shotWatch())
                "setShotWatch" -> {
                    val on = call.arguments as? Boolean ?: false
                    val host = activity
                    if (!on || SystemShots.access(app) == "all" || host == null) {
                        AutoBillAccessibilityService.setWatchingShots(app, on && SystemShots.access(app) == "all")
                        result.success(shotWatch())
                    } else {
                        pendingPhotos?.success(shotWatch())
                        pendingPhotos = result
                        host.requestPermissions(SystemShots.permissions, REQUEST_PHOTOS)
                    }
                }
                "getManualPages" -> result.success(ManualPages.forUi(app))
                "autoShowManualPage" -> {
                    val done = AutoBillAccessibilityService.autoShowManualPage(app, (call.arguments as? Number)?.toLong() ?: 0L)
                    result.success(done)
                }
                "clearManualPages" -> {
                    ManualPages.clear(app)
                    result.success(null)
                }
                "consumePendingCapture" ->
                    result.success(AutoBillAccessibilityService.consumePendingCapture(app))
                "isCaptureSubmitted" ->
                    result.success(AutoBillAccessibilityService.isCaptureSubmitted())
                "reportCapture" -> {
                    val title = call.argument<String>("title").orEmpty()
                    val ticket = call.argument<String>("ticket").orEmpty()
                    val next = CaptureJob.State.of(call.argument<String>("state"))?.let { CaptureJob(it, title, ticket, brief = briefOf(call)) }
                    if (next?.state == CaptureJob.State.ATTENTION) AutoBillAccessibilityService.releaseSubmitted()
                    AutoBillAccessibilityService.instance?.onJobReport(next)
                    result.success(null)
                }
                "takeConfirmCapture" -> result.success(AutoBillAccessibilityService.takeConfirmTicket())
                "answerConfirm" -> {
                    val ticket = call.argument<String>("ticket").orEmpty()
                    val title = call.argument<String>("title").orEmpty()
                    val service = AutoBillAccessibilityService.instance
                    if (call.argument<Boolean>("saved") == true) {
                        service?.onConfirmed(ticket, title)
                    } else {
                        val brief = briefOf(call)
                        val state = if (brief == null) CaptureJob.State.ATTENTION else CaptureJob.State.READY
                        service?.onNotConfirmed(CaptureJob(state, title, ticket, brief = brief))
                    }
                    result.success(null)
                }
                "takeOpenCapture" -> result.success(AutoBillAccessibilityService.takeOpenTicket())
                "returnToPreviousApp" -> {
                    val saved = call.arguments as? String
                    if (saved != null) android.widget.Toast.makeText(app, saved, android.widget.Toast.LENGTH_SHORT).show()
                    val back = activity?.moveTaskToBack(true) ?: false
                    if (back && saved != null) AutoBillAccessibilityService.instance?.onSavedAndReturned()
                    result.success(back)
                }
                "isCaptureTileAdded" -> result.success(CaptureTileService.isAdded(app))
                "addCaptureTile" -> CaptureTileService.requestAdd(app, activity) { result.success(it) }
                "isScreenshotSupported" ->
                    result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.R)
                else -> result.notImplemented()
            }
        }
        // 本地 OCR：供 AI 识图先认出文字，图片不出手机。每行带上在图里的位置。
        val ocrChannel = MethodChannel(messenger, OCR_CHANNEL)
        ocrChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "recognizeText" -> {
                    val path = call.arguments as? String
                    if (path.isNullOrBlank()) {
                        result.error("bad_path", "图片路径为空", null)
                        return@setMethodCallHandler
                    }
                    LocalOcr.recognizeFile(app, path) { r ->
                        r.onSuccess { rows ->
                            result.success(
                                rows.map { mapOf("text" to it.text, "box" to listOf(it.left, it.top, it.right, it.bottom)) },
                            )
                        }.onFailure { e ->
                            val reason = LocalOcr.reasonOf(e)
                            val (w, h) = LocalOcr.sizeOf(path)
                            CaptureLog.add(app, "认图出错：$reason，图 $w×$h，${e.javaClass.simpleName}")
                            result.error(reason, e.message ?: "OCR 失败", null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(messenger, VISION_CHANNEL).setMethodCallHandler { call, result ->
            fun path(name: String) = requireNotNull(call.argument<String>(name)?.takeIf { it.isNotBlank() }) { name }
            fun style() = StickerStyle(
                edge = call.argument<Double>("edge")!!.toFloat(),
                color = call.argument<Number>("color")!!.toInt(),
                shadow = call.argument<Boolean>("shadow")!!,
            )
            fun <T> reply(r: Result<T>) {
                r.onSuccess(result::success).onFailure { e ->
                    result.error("vision_failed", "${e.javaClass.simpleName}: ${e.message}", null)
                }
            }
            try {
                when (call.method) {
                    "version" -> result.success(LocalVision.version)
                    "analyze" -> LocalVision.analyze(app, path("path"), path("mask"), path("sticker"), style(), ::reply)
                    "cutout" -> LocalVision.cutout(app, path("path"), path("mask"), ::reply)
                    "draw" -> LocalVision.draw(path("path"), path("mask"), path("sticker"), style(), ::reply)
                    else -> result.notImplemented()
                }
            } catch (e: RuntimeException) {
                result.error("bad_args", e.message, null)
            }
        }
        MethodChannel(messenger, INFO_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppInfo" -> {
                    val info = app.packageManager.getPackageInfo(app.packageName, 0)
                    @Suppress("DEPRECATION")
                    val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode else info.versionCode.toLong()
                    result.success(
                        mapOf(
                            "version" to (info.versionName ?: ""),
                            "build" to code.toString(),
                            "package" to app.packageName,
                        ),
                    )
                }
                "getLauncherIcon" -> result.success(LauncherIcon.current(app))
                "setLauncherIcon" -> result.success(LauncherIcon.set(app, call.arguments as? String ?: ""))
                "getTrialDevice" -> result.success(trialDevice())
                "canInstall" -> result.success(PackageUpdate.allowed(app))
                "installPackage" -> result.success(PackageUpdate.install(app, File(call.arguments as? String ?: "")))
                "inspectPackage" -> result.success(
                    PackageUpdate.inspect(app, File(call.arguments as? String ?: "")),
                )
                "isPackageInstalled" -> result.success(PackageUpdate.installed(app, call.arguments as? String ?: ""))
                "openPackage" -> result.success(PackageUpdate.launch(app, call.arguments as? String ?: ""))
                "openLegacyMigration" -> {
                    val opened = try {
                        app.startActivity(Intent(LedgerActivity.ACTION_START_MIGRATION)
                            .setPackage("cn.rexding.tuantuan").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        true
                    } catch (_: Exception) {
                        false
                    }
                    result.success(opened)
                }
                "hasIncomingMigration" -> result.success(incomingMigration != null)
                "takeIncomingMigration" -> {
                    val uri = incomingMigration
                    incomingMigration = null
                    if (uri == null) result.success(null) else copyToCache(uri, "legacy-import", result)
                }
                "takeMigrationRequest" -> {
                    result.success(migrationRequested)
                    migrationRequested = false
                }
                "canReceiveMigration" -> result.success(PackageUpdate.canReceive(app, call.arguments as? String))
                "sendMigration" -> {
                    val args = call.arguments as? Map<*, *>
                    val path = args?.get("path") as? String ?: ""
                    result.success(PackageUpdate.sendMigration(app, File(path), args?.get("package") as? String))
                }
                // 网盘备份只在不计流量的网络（Wi-Fi）下传图片。
                "isUnmeteredNetwork" -> {
                    val cm = app.getSystemService(android.content.Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
                    result.success(!cm.isActiveNetworkMetered)
                }
                "openUrl" -> {
                    val uri = (call.arguments as? String)?.let(Uri::parse)
                    if (uri?.scheme != "https") {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    try {
                        app.startActivity(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        result.success(true)
                    } catch (e: android.content.ActivityNotFoundException) {
                        result.success(false)
                    }
                }
                "saveImageToAlbum" -> {
                    val name = call.argument<String>("name")
                    val bytes = call.argument<ByteArray>("bytes")
                    // Android 10 起存自己的图片不需要权限；更早的系统让用户截屏，不为此多要一个存储权限。
                    if (name == null || bytes == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                        result.success(false)
                    } else {
                        inBackground(result, "保存图片失败") { saveJpegToAlbum(name, bytes) }
                    }
                }
                else -> result.notImplemented()
            }
        }
        val fileChannel = MethodChannel(messenger, FILE_CHANNEL)
        fileChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                // 格式太杂（zip / xls / csv / 没有类型的），让用户什么都能选，读的时候再判断。
                "pickImportFile" -> launchPicker(result, REQUEST_PICK_IMPORT, arrayOf("*/*"))
                "pickGalleryImages" -> pickGalleryImages(result, (call.arguments as? Number)?.toInt() ?: 1)
                "canTrashOriginals" -> result.success(GalleryImages.canTrash)
                "getSilentTrash" -> result.success(silentTrash())
                "askSilentTrash" -> if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
                    result.success(silentTrash())
                } else {
                    launch(result, "打不开系统设置") {
                        val ask = Intent(android.provider.Settings.ACTION_REQUEST_MANAGE_MEDIA, Uri.parse("package:${app.packageName}"))
                        @Suppress("DEPRECATION")
                        it.startActivityForResult(ask, REQUEST_MANAGE_MEDIA)
                    }
                }
                "trashOriginals" -> {
                    val ids = (call.arguments as? List<*>).orEmpty().mapNotNull { (it as? Number)?.toLong() }
                    if (ids.isEmpty() || Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
                        result.success(false)
                    } else {
                        val left = SystemShots.existing(app, ids)
                        if (left.isEmpty()) result.success(true) else trashOriginals(result, left)
                    }
                }
                "decodeLegacyText" -> {
                    val bytes = call.arguments as? ByteArray
                    result.success(bytes?.let { String(it, java.nio.charset.Charset.forName("GB18030")) })
                }
                "pickBackupFile" -> launchPicker(
                    result,
                    REQUEST_PICK_BACKUP,
                    arrayOf("*/*"),
                )
                "saveFileFromPath" -> {
                    if (pendingSaveResult != null || pendingFileResult != null) {
                        result.error("busy", "正在处理文件选择", null)
                        return@setMethodCallHandler
                    }
                    val args = call.arguments as? Map<*, *>
                    val name = (args?.get("name") as? String)?.ifBlank { "backup.json" } ?: "backup.json"
                    val path = args?.get("path") as? String
                    val mime = (args?.get("mimeType") as? String)?.ifBlank { "application/json" }
                        ?: "application/json"
                    if (path.isNullOrBlank() || !File(path).exists()) {
                        result.error("bad_path", "待保存的临时文件不存在", null)
                        return@setMethodCallHandler
                    }
                    val host = activity
                    if (host == null) {
                        result.error("no_activity", "请先打开应用界面", null)
                        return@setMethodCallHandler
                    }
                    pendingSaveResult = result
                    pendingSaveSourcePath = path
                    try {
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = mime
                            putExtra(Intent.EXTRA_TITLE, name)
                        }
                        @Suppress("DEPRECATION")
                        host.startActivityForResult(intent, REQUEST_SAVE_FILE)
                    } catch (e: Exception) {
                        pendingSaveResult = null
                        pendingSaveSourcePath = null
                        result.error("save_failed", e.message ?: "无法打开文件保存器", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    fun attach(host: Activity) {
        activity = host
    }

    /** 新界面可能先接上、旧界面后销毁，只有还是自己时才清掉。 */
    fun detach(host: Activity) {
        if (activity !== host) return
        activity = null
        // 界面是被用户关掉的，不会再有选择结果；系统回收后重建的则还会送回来。
        if (host.isFinishing) cancelPending()
    }

    /** 让还在等的一方收到「没选」，否则之后每次选文件都会提示正在处理。 */
    fun cancelPending() {
        pendingFileResult?.success(null)
        pendingFileResult = null
        pendingSaveResult?.success(false)
        pendingSaveResult = null
        pendingSaveSourcePath = null
        pendingPhotos?.success(shotWatch())
        pendingPhotos = null
    }

    /** on 是用户要不要，access 是相册权限：all、some（只给了选中的几张，看不到新截图）、none。 */
    private fun shotWatch() = mapOf("on" to AutoBillAccessibilityService.isWatchingShots(app), "access" to SystemShots.access(app))

    fun onRequestPermissionsResult(requestCode: Int) {
        if (requestCode != REQUEST_PHOTOS) return
        AutoBillAccessibilityService.setWatchingShots(app, SystemShots.access(app) == "all")
        pendingPhotos?.success(shotWatch())
        pendingPhotos = null
    }

    fun notifyCaptureReady() {
        channel.invokeMethod("onCaptureReady", null)
    }

    /** 引擎刚启动时 Dart 还收不到，它启动完会自己来问一次。 */
    fun notifyCaptureSubmitted() {
        channel.invokeMethod("onCaptureSubmitted", null)
    }

    private fun briefOf(call: MethodCall) = call.argument<List<String>>("lines")?.let {
        CaptureJob.Brief(it, call.argument<String>("hint").orEmpty(), call.argument<Boolean>("confirm") == true)
    }

    /** 用户在悬浮卡片上点了「记下」。 */
    fun notifyCaptureConfirmed() {
        channel.invokeMethod("onCaptureConfirmed", null)
    }

    /** 返回 true 表示这个结果由这里处理。 */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            REQUEST_PICK_IMPORT, REQUEST_PICK_BACKUP -> {
                val result = pendingFileResult ?: return true
                pendingFileResult = null
                val uri = data?.data
                if (resultCode != Activity.RESULT_OK || uri == null) {
                    result.success(null)
                    return true
                }
                copyToCache(uri, if (requestCode == REQUEST_PICK_BACKUP) "restores" else "imports", result)
            }
            REQUEST_PICK_GALLERY -> {
                val result = pendingFileResult ?: return true
                pendingFileResult = null
                val uris = when {
                    resultCode != Activity.RESULT_OK -> emptyList()
                    else -> data?.clipData?.let { c -> (0 until c.itemCount).mapNotNull { c.getItemAt(it).uri } }
                        ?: listOfNotNull(data?.data)
                }
                inBackground(result, "读取图片失败") {
                    val paths = uris.mapIndexedNotNull { i, uri -> GalleryImages.copy(app, uri, i) }
                    check(uris.isEmpty() || paths.isNotEmpty()) { "图片打不开" }
                    mapOf("paths" to paths, "skipped" to uris.size - paths.size)
                }
            }
            REQUEST_MANAGE_MEDIA -> {
                val result = pendingFileResult ?: return true
                pendingFileResult = null
                result.success(silentTrash())
            }
            REQUEST_TRASH -> {
                val result = pendingFileResult ?: return true
                pendingFileResult = null
                result.success(resultCode == Activity.RESULT_OK)
            }
            REQUEST_SAVE_FILE -> {
                val result = pendingSaveResult ?: return true
                val sourcePath = pendingSaveSourcePath
                pendingSaveResult = null
                pendingSaveSourcePath = null
                if (resultCode != Activity.RESULT_OK || data?.data == null) {
                    result.success(false)
                    return true
                }
                if (sourcePath.isNullOrBlank()) {
                    result.error("bad_path", "临时文件路径丢失", null)
                    return true
                }
                val target = data.data!!
                inBackground(result, "保存文件失败") {
                    val out = app.contentResolver.openOutputStream(target)
                        ?: throw IllegalStateException("无法写入所选文件")
                    out.use { to -> File(sourcePath).inputStream().use { it.copyTo(to, COPY_BUFFER) } }
                    true
                }
            }
            else -> return false
        }
        return true
    }

    /**
     * 免费试用用来记次数的手机标识：系统给每个应用的 ID 都不同，重装后不变，恢复出厂会变。
     * 只交出摘要，原值不出这里。
     */
    @android.annotation.SuppressLint("HardwareIds")
    private fun trialDevice(): String? {
        val id = Settings.Secure.getString(app.contentResolver, Settings.Secure.ANDROID_ID)
        if (id.isNullOrBlank()) return null
        return java.security.MessageDigest.getInstance("SHA-256")
            .digest("orangooo-trial-v1:$id".toByteArray())
            .joinToString("") { "%02x".format(it) }
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.Q)
    private fun saveJpegToAlbum(name: String, bytes: ByteArray): Boolean {
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, name)
            put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg")
            put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/橙团记账")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = app.contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: return false
        try {
            val out = app.contentResolver.openOutputStream(uri) ?: throw IllegalStateException("无法写入相册")
            out.use { it.write(bytes) }
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            app.contentResolver.update(uri, values, null, null)
            return true
        } catch (e: Exception) {
            app.contentResolver.delete(uri, null, null)
            throw e
        }
    }

    /** 系统的选图界面，不用相册权限；手机没有的返回 null，由 Flutter 那边换别的办法。 */
    private fun pickGalleryImages(result: MethodChannel.Result, limit: Int) {
        val intent = Intent(MediaStore.ACTION_PICK_IMAGES).setType("image/*")
        if (!GalleryImages.canPick) {
            result.success(null)
            return
        }
        if (limit > 1) intent.putExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, limit)
        launch(result, "无法打开相册") {
            @Suppress("DEPRECATION")
            it.startActivityForResult(intent, REQUEST_PICK_GALLERY)
        }
    }

    /** 移到回收站还弹不弹窗：on 不弹，off 可以去打开，none 这台手机不行（安卓 11），或没给全部照片权限、给了也没用。 */
    private fun silentTrash() = when {
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S || SystemShots.access(app) != "all" -> "none"
        MediaStore.canManageMedia(app) -> "on"
        else -> "off"
    }

    /** 系统会弹窗列出这几张图，用户点了允许才移到回收站；有「媒体管理」权限的直接移走。 */
    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private fun trashOriginals(result: MethodChannel.Result, ids: List<Long>) =
        launch(result, "无法移到回收站") { host ->
            val uris = ids.map { ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, it) }
            val request = MediaStore.createTrashRequest(app.contentResolver, uris, true)
            @Suppress("DEPRECATION")
            host.startIntentSenderForResult(request.intentSender, REQUEST_TRASH, null, 0, 0, 0)
        }

    private fun launchPicker(
        result: MethodChannel.Result,
        requestCode: Int,
        mimeTypes: Array<String>,
    ) = launch(result, "无法打开文件选择器") { host ->
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes)
        }
        @Suppress("DEPRECATION")
        host.startActivityForResult(intent, requestCode)
    }

    /** 打开一个系统界面，结果在 [onActivityResult] 里交给 [result]；同时只能有一个。 */
    private fun launch(result: MethodChannel.Result, failure: String, open: (Activity) -> Unit) {
        if (pendingFileResult != null || pendingSaveResult != null) {
            result.error("busy", "正在处理文件选择", null)
            return
        }
        val host = activity
        if (host == null) {
            result.error("no_activity", "请先打开应用界面", null)
            return
        }
        pendingFileResult = result
        try {
            open(host)
        } catch (e: Exception) {
            pendingFileResult = null
            result.error("pick_failed", e.message ?: failure, null)
        }
    }

    /** 文件可能上 GB：在后台做，不卡界面；成功和失败都回到主线程告诉 Flutter。 */
    private fun inBackground(result: MethodChannel.Result, failure: String, work: () -> Any?) {
        Thread {
            try {
                val value = work()
                main.post { result.success(value) }
            } catch (e: Exception) {
                main.post { result.error("io_failed", e.message ?: failure, null) }
            }
        }.start()
    }

    /** 把选中的文件复制到缓存目录 [folder]（先清掉上次留下的），返回文件名和路径。 */
    private fun copyToCache(uri: Uri, folder: String, result: MethodChannel.Result) {
        val dir = File(app.cacheDir, folder)
        inBackground(result, "读取文件失败") {
            dir.deleteRecursively()
            dir.mkdirs()
            try {
                val dest = File(dir, "file-${System.currentTimeMillis()}")
                val input = app.contentResolver.openInputStream(uri)
                    ?: throw IllegalStateException("无法读取这个文件")
                input.use { from -> dest.outputStream().use { from.copyTo(it, COPY_BUFFER) } }
                mapOf("name" to displayNameOf(uri, "文件"), "path" to dest.absolutePath)
            } catch (e: Exception) {
                dir.deleteRecursively()
                throw e
            }
        }
    }

    private fun displayNameOf(uri: Uri, fallback: String): String {
        var name = fallback
        app.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) {
                    val value = cursor.getString(idx)
                    if (!value.isNullOrBlank()) name = value
                }
            }
        }
        return name
    }
}
