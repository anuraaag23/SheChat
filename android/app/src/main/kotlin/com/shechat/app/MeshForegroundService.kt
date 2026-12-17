package com.shechat.app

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
import androidx.core.app.NotificationCompat

/**
 * Keeps the SheChat BLE mesh alive reliably when the screen locks or the user
 * switches apps, using a minimal connected-device foreground notification.
 */
class MeshForegroundService : Service() {
    companion object {
        private const val CHANNEL_ID = "shechat_mesh_service"
        private const val NOTIFICATION_ID = 1001
        private const val EXTRA_PEER_COUNT = "peer_count"

        fun startOrUpdate(context: Context, peerCount: Int = 0) {
            val intent = Intent(context, MeshForegroundService::class.java).apply {
                putExtra(EXTRA_PEER_COUNT, peerCount)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (_: Throwable) {
                // Background start restrictions on OS >= 12 can defer until foreground resume.
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, MeshForegroundService::class.java))
            } catch (_: Throwable) {}
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val peerCount = intent?.getIntExtra(EXTRA_PEER_COUNT, 0) ?: 0
        val notification = buildNotification(peerCount)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (_: Throwable) {
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val existing = mgr.getNotificationChannel(CHANNEL_ID)
        if (existing != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "SheChat Mesh Service",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Maintains local Bluetooth LE encrypted mesh connectivity."
            setShowBadge(false)
        }
        mgr.createNotificationChannel(channel)
    }

    private fun buildNotification(peerCount: Int): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val subtitle = if (peerCount <= 0) {
            "Scanning & relaying encrypted BLE mesh"
        } else {
            "$peerCount nearby ${if (peerCount == 1) "peer" else "peers"} connected over BLE"
        }
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_shechat)
            .setColor(0xFFD9AE92.toInt())
            .setContentTitle("SheChat Mesh Active")
            .setContentText(subtitle)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setContentIntent(pi)
            .build()
    }
}
