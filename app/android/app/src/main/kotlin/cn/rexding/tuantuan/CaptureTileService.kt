package cn.rexding.tuantuan

import android.app.Activity
import android.app.PendingIntent
import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/** 下拉快捷开关里的「截屏记账」：没有自动弹出团子的页面，也能马上截下来记。 */
class CaptureTileService : TileService() {
    companion object {
        private const val KEY_ADDED = "tile_added"

        private fun prefs(context: Context) =
            context.getSharedPreferences(AutoBillAccessibilityService.PREFS_NAME, Context.MODE_PRIVATE)

        fun isAdded(context: Context) = prefs(context).getBoolean(KEY_ADDED, false)

        private fun setAdded(context: Context, added: Boolean) =
            prefs(context).edit().putBoolean(KEY_ADDED, added).apply()

        /** 让系统问用户要不要添加。[done] 收到 added / refused / manual，manual 是这台手机要自己去拖。 */
        fun requestAdd(context: Context, activity: Activity?, done: (String) -> Unit) {
            if (isAdded(context)) return done("added")
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || activity == null) return done("manual")
            try {
                activity.getSystemService(StatusBarManager::class.java).requestAddTileService(
                    ComponentName(context, CaptureTileService::class.java),
                    context.getString(R.string.capture_tile_label),
                    Icon.createWithResource(context, R.drawable.ic_capture_tile),
                    context.mainExecutor,
                ) { code ->
                    when (code) {
                        StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED,
                        StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED,
                        -> {
                            setAdded(context, true)
                            done("added")
                        }
                        StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_NOT_ADDED -> done("refused")
                        else -> done("manual")
                    }
                }
            } catch (_: Exception) {
                done("manual")
            }
        }
    }

    override fun onTileAdded() = setAdded(this, true)

    override fun onTileRemoved() = setAdded(this, false)

    override fun onStartListening() {
        setAdded(this, true)
        qsTile?.apply {
            // 点一下就截，不是开着关着的那种。
            state = Tile.STATE_INACTIVE
            updateTile()
        }
    }

    override fun onClick() {
        if (isLocked) unlockAndRun(::capture) else capture()
    }

    private fun capture() {
        val service = AutoBillAccessibilityService.instance
        if (service != null && AutoBillAccessibilityService.isCaptureEnabled(this)) return service.captureFromTile()
        // 开关还开着、服务却没了，多半是系统在后台把它关掉了。
        val stopped = service == null && AutoBillAccessibilityService.isCaptureEnabled(this)
        val open = Intent(this, LedgerActivity::class.java)
            .putExtra(if (stopped) LedgerActivity.EXTRA_CAPTURE_STOPPED else LedgerActivity.EXTRA_CAPTURE_OFF, true)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        } else {
            @Suppress("DEPRECATION", "StartActivityAndCollapseDeprecated")
            startActivityAndCollapse(open)
        }
    }
}
