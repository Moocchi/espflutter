package com.example.ganci

import android.app.Activity
import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import java.lang.ref.WeakReference

/**
 * Satu FlutterEngine untuk seluruh proses aplikasi.
 *
 * Engine dibuat sekali (oleh Activity atau oleh GanciForegroundService) dan TIDAK
 * ikut dihancurkan saat Activity ditutup. Dengan begitu kode Dart (polling lagu,
 * kirim BLE, cari lirik) tetap berjalan di background selama foreground service
 * hidup — bukan hanya saat aplikasi sedang dibuka.
 */
object GanciEngine {
    const val ENGINE_ID = "ganci_main"

    private val mainHandler = Handler(Looper.getMainLooper())
    private var activityRef: WeakReference<Activity>? = null

    @Synchronized
    fun get(context: Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(ENGINE_ID)?.let { return it }
        val app = context.applicationContext
        // Konstruktor ini otomatis mendaftarkan semua plugin (GeneratedPluginRegistrant).
        val engine = FlutterEngine(app)
        NativeChannels.register(app, engine)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
        return engine
    }

    fun setActivity(activity: Activity?) {
        activityRef = if (activity != null) WeakReference(activity) else null
    }

    fun currentActivity(): Activity? = activityRef?.get()

    /** Beri tahu Dart bahwa lagu/metadata/status berubah (tanpa menunggu polling). */
    fun notifyMediaChanged() {
        mainHandler.post { NativeChannels.notifyMediaChanged() }
    }

    fun runOnMain(block: () -> Unit) {
        mainHandler.post(block)
    }
}
