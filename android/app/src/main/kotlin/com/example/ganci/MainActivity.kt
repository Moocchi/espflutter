package com.example.ganci

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * Activity hanya "menempel" ke FlutterEngine bersama (GanciEngine).
 * Engine tidak dihancurkan saat Activity ditutup, sehingga sinkronisasi lagu,
 * album art, dan lirik ke ESP32 tetap berjalan di background.
 * MethodChannel native didaftarkan di NativeChannels (sekali per engine).
 */
class MainActivity : FlutterActivity() {

    override fun provideFlutterEngine(context: Context): FlutterEngine = GanciEngine.get(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        GanciEngine.setActivity(this)
        startSyncService()
    }

    override fun onResume() {
        super.onResume()
        GanciEngine.setActivity(this)
    }

    override fun onDestroy() {
        if (GanciEngine.currentActivity() === this) GanciEngine.setActivity(null)
        super.onDestroy()
    }

    private fun startSyncService() {
        try {
            val serviceIntent = Intent(this, GanciForegroundService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(serviceIntent)
            } else {
                startService(serviceIntent)
            }
        } catch (e: Exception) {
            Log.e("MainActivity", "Could not start foreground service: ${e.message}")
        }
    }
}
