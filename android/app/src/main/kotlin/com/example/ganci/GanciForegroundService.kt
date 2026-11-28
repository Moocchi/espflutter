package com.example.ganci

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.ComponentName
import android.content.Intent
import android.os.Build
import android.os.IBinder
import android.service.notification.NotificationListenerService
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import android.content.pm.PackageManager

/**
 * Menjaga proses tetap hidup DAN memastikan FlutterEngine (kode Dart sinkronisasi)
 * berjalan, walaupun Activity tidak dibuka / sudah ditutup.
 */
class GanciForegroundService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        createNotificationChannel()
        val notification = NotificationCompat.Builder(this, "ganci_bg")
            .setContentTitle("Ganci Background Sync")
            .setContentText("Mengirim lagu, album art & lirik ke Ganci")
            .setSmallIcon(R.mipmap.ic_launcher)
            .setOngoing(true)
            .build()

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                val hasBtPerm = ContextCompat.checkSelfPermission(this, android.Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED
                if (hasBtPerm) {
                    startForeground(199, notification, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
                } else {
                    startForeground(199, notification, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                }
            } else {
                startForeground(199, notification)
            }
        } catch (e: Exception) {
            try {
                startForeground(199, notification)
            } catch (ignored: Exception) {}
        }

        // Pastikan kode Dart berjalan walau aplikasi tidak dibuka (mis. setelah proses
        // dimatikan sistem lalu service dihidupkan ulang lewat START_STICKY).
        try {
            GanciEngine.get(this)
        } catch (e: Exception) {
            Log.e("GanciService", "Gagal menyiapkan FlutterEngine: ${e.message}")
        }

        // Minta sistem menyambungkan ulang listener notifikasi media (kadang terputus
        // setelah update aplikasi / proses dimatikan).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && NativeChannels.isNotificationListenerEnabled(this)) {
            try {
                NotificationListenerService.requestRebind(ComponentName(this, MediaNotificationListener::class.java))
            } catch (_: Exception) {}
        }

        return START_STICKY
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                "ganci_bg",
                "Ganci Background Sync",
                NotificationManager.IMPORTANCE_LOW
            )
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(channel)
        }
    }
}
