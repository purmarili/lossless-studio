package io.github.purmarili.lossless_studio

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
import androidx.core.content.ContextCompat

/**
 * Keeps an export running after the user leaves the app: a foreground service with a progress
 * notification. Without it Android freezes the app soon after it leaves the screen.
 *
 * The export itself runs in [Exporter]; this service only tells the system that work is going on
 * and keeps the processor awake when the screen turns off.
 */
class ExportService : Service() {
    companion object {
        private const val CHANNEL = "export"
        private const val RUNNING_ID = 1
        private const val DONE_ID = 2

        @Volatile private var instance: ExportService? = null
        @Volatile private var wanted = false
        @Volatile private var title = ""
        @Volatile private var percent = 0

        fun start(ctx: Context, name: String) {
            wanted = true
            title = name
            percent = 0
            ctx.getSystemService(NotificationManager::class.java).cancel(DONE_ID)
            try {
                ContextCompat.startForegroundService(ctx, Intent(ctx, ExportService::class.java))
            } catch (_: Exception) {
                wanted = false   // not allowed right now: the export still runs while the app is open
            }
        }

        fun progress(fraction: Double) {
            val p = (fraction * 100).toInt().coerceIn(0, 100)
            if (p == percent) return
            percent = p
            instance?.show()
        }

        /** With [finished] or [error], a notification tells the user how the export ended. */
        fun stop(ctx: Context, finished: Boolean = false, error: String? = null) {
            if (!wanted) return
            wanted = false
            // A service started as "foreground" has to get as far as its notification before it
            // may stop, so one that has not started yet stops itself in onStartCommand.
            instance?.finish()
            if (finished || error != null) {
                val n = builder(ctx)
                    .setContentTitle(if (error == null) "Export finished" else "Export failed")
                    .setContentText(error ?: "Saved to your gallery")
                    .setSmallIcon(
                        if (error == null) android.R.drawable.stat_sys_download_done
                        else android.R.drawable.stat_notify_error
                    )
                    .setAutoCancel(true)
                    .build()
                try {
                    ctx.getSystemService(NotificationManager::class.java).notify(DONE_ID, n)
                } catch (_: Exception) {
                }
            }
        }

        private fun builder(ctx: Context): Notification.Builder {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(NotificationChannel(CHANNEL, "Exports", NotificationManager.IMPORTANCE_LOW))
            val open = PendingIntent.getActivity(
                ctx, 0,
                Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            return Notification.Builder(ctx, CHANNEL).setContentIntent(open).setOnlyAlertOnce(true)
        }
    }

    private var wake: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        instance = this
        try {
            if (Build.VERSION.SDK_INT >= 35) {
                startForeground(RUNNING_ID, running(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING)
            } else {
                startForeground(RUNNING_ID, running())
            }
        } catch (_: Exception) {
            // The system refused (an Android version without this service type): go on without it.
            finish()
            return START_NOT_STICKY
        }
        if (!wanted) {
            finish()
            return START_NOT_STICKY
        }
        if (wake == null) {
            wake = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "LosslessStudio:export")
                .apply { acquire(3 * 60 * 60 * 1000L) }
        }
        return START_NOT_STICKY
    }

    /** Android limits this kind of service to a few hours a day; stop cleanly when it says so. */
    override fun onTimeout(startId: Int, fgsType: Int) = finish()

    override fun onDestroy() {
        release()
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun running(): Notification = builder(this)
        .setContentTitle("Exporting $title")
        .setContentText("$percent%")
        .setSmallIcon(android.R.drawable.stat_sys_download)
        .setProgress(100, percent, percent == 0)
        .setOngoing(true)
        .build()

    private fun show() {
        try {
            getSystemService(NotificationManager::class.java).notify(RUNNING_ID, running())
        } catch (_: Exception) {
        }
    }

    private fun release() {
        try {
            wake?.takeIf { it.isHeld }?.release()
        } catch (_: Exception) {
        }
        wake = null
    }

    private fun finish() {
        release()
        if (instance === this) instance = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }
}
