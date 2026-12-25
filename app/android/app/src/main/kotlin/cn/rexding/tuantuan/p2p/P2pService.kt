package cn.rexding.tuantuan.p2p

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import cn.rexding.tuantuan.ChengtuanApplication
import cn.rexding.tuantuan.LedgerActivity
import cn.rexding.tuantuan.R

/**
 * 让进程在后台活着，直连账本才能随时被对方找到。
 *
 * 类型是 connectedDevice：dataSync 在 Android 15 以上每天最多跑 6 小时，撑不起常驻。
 * 同步逻辑全在 Dart 里，这里只负责保活、通知和定时唤醒。
 */
class P2pService : Service() {
    companion object {
        private const val CHANNEL_ID = "p2p_keep_alive"
        private const val NOTIFICATION_ID = 50010
        private const val HEARTBEAT_MS = 4 * 60 * 1000L
        private const val WAKE_LOCK_MS = 15 * 1000L

        /** 只在主线程读写。 */
        private var instance: P2pService? = null
        private var status: String = "offline"

        /** 返回是否启动成功；安卓 12 起在后台启动会被系统拒绝。 */
        fun start(context: Context): Boolean = try {
            val intent = Intent(context, P2pService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            true
        } catch (_: IllegalStateException) {
            false
        } catch (_: SecurityException) {
            false
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, P2pService::class.java))
        }

        fun setStatus(value: String) {
            if (status == value) return
            status = value
            instance?.refreshNotification()
        }

        /** 服务没在运行时返回 false。 */
        fun onHeartbeatAlarm(): Boolean {
            val running = instance ?: return false
            running.heartbeat()
            return true
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        // 必须先亮出通知再做别的：启动引擎较慢，超时系统会直接判定崩溃。
        if (!enterForeground()) {
            stopSelf()
            return
        }
        (application as ChengtuanApplication).engine()
        scheduleHeartbeat()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // 每次 startForegroundService 都要求再声明一次前台。
        if (!enterForeground() || !P2pPrefs(this).keepAlive) {
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        alarmManager.cancel(heartbeatIntent())
        super.onDestroy()
    }

    private fun enterForeground(): Boolean = try {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        true
    } catch (_: IllegalStateException) {
        // 被系统杀掉后自动重启时，可能不允许再进入前台；等用户下次打开。
        false
    } catch (_: SecurityException) {
        false
    }

    private val notificationManager: NotificationManager
        get() = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    private val alarmManager: AlarmManager
        get() = getSystemService(Context.ALARM_SERVICE) as AlarmManager

    private fun buildNotification(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // 最低重要度：不响、不弹，只安静地待在通知栏里。
            val channel = NotificationChannel(
                CHANNEL_ID,
                getString(R.string.p2p_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            )
            channel.setShowBadge(false)
            notificationManager.createNotificationChannel(channel)
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        val open = PendingIntent.getActivity(
            this,
            0,
            packageManager.getLaunchIntentForPackage(packageName)
                ?: Intent(this, LedgerActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return builder
            .setSmallIcon(R.drawable.ic_p2p_status)
            .setContentTitle(getString(R.string.p2p_notification_title))
            .setContentText(getString(statusText()))
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
    }

    private fun statusText(): Int = when (status) {
        "online" -> R.string.p2p_status_online
        "syncing" -> R.string.p2p_status_syncing
        "peerOffline" -> R.string.p2p_status_peer_offline
        else -> R.string.p2p_status_offline
    }

    private fun refreshNotification() {
        // 没有通知权限时系统会忽略，不影响服务运行。
        notificationManager.notify(NOTIFICATION_ID, buildNotification())
    }

    private fun heartbeatIntent(): PendingIntent = PendingIntent.getBroadcast(
        this,
        0,
        Intent(this, P2pHeartbeatReceiver::class.java),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    /**
     * 手机静置时 CPU 会休眠，Dart 的定时器不走。用系统闹钟唤醒，
     * 否则发现服务 10 分钟收不到消息就会断开。
     */
    private fun scheduleHeartbeat() {
        alarmManager.setAndAllowWhileIdle(
            AlarmManager.ELAPSED_REALTIME_WAKEUP,
            SystemClock.elapsedRealtime() + HEARTBEAT_MS,
            heartbeatIntent(),
        )
    }

    private fun heartbeat() {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        // 广播一返回系统就可能重新休眠，留几秒给 Dart 把心跳发出去；到时自动释放。
        power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "chengtuan:p2p-heartbeat")
            .acquire(WAKE_LOCK_MS)
        (application as ChengtuanApplication).p2p.sendHeartbeat()
        scheduleHeartbeat()
    }
}
