package com.example.ganci

import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import android.util.Base64
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.zip.CRC32

/**
 * Album art lagu yang sedang diputar, diproses SEKALI per perubahan (bukan tiap polling):
 *  - rgb565  : 240x240 RGB565 little-endian (115.200 byte) siap kirim ke ESP32
 *  - key     : CRC32 dari rgb565 -> Dart tahu kapan art benar-benar berubah
 *  - jpeg    : thumbnail kecil (base64) untuk tampilan di aplikasi
 *  - trackKey: lagu pemilik art ini -> art lagu sebelumnya tidak terkirim ke lagu baru
 */
object MediaArtCache {
    var trackKey: String = ""
        private set
    var key: String = ""
        private set
    var jpegBase64: String = ""
        private set
    var rgb565: ByteArray? = null
        private set

    private var lastAttemptTrack = ""
    private var lastAttemptAt = 0L

    fun trackKeyOf(meta: MediaMetadata?): String {
        if (meta == null) return ""
        val t = meta.getString(MediaMetadata.METADATA_KEY_TITLE) ?: ""
        val a = meta.getString(MediaMetadata.METADATA_KEY_ARTIST)
            ?: meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST) ?: ""
        return "$t|$a"
    }

    /** true jika art di cache memang milik lagu [meta]. */
    fun isValidFor(meta: MediaMetadata?): Boolean =
        key.isNotEmpty() && trackKey.isNotEmpty() && trackKey == trackKeyOf(meta)

    /**
     * Proses art dari [meta]. [fromCallback] = dipanggil dari MediaController.Callback
     * (metadata benar-benar berubah). Dari polling hanya dicoba jika art belum valid
     * untuk lagu ini, maksimal 1x per detik.
     */
    @Synchronized
    fun update(meta: MediaMetadata?, context: Context, fromCallback: Boolean) {
        if (meta == null) return
        val tk = trackKeyOf(meta)
        if (!fromCallback) {
            if (isValidFor(meta)) return
            val now = SystemClock.elapsedRealtime()
            if (tk == lastAttemptTrack && now - lastAttemptAt < 1000) return
            lastAttemptTrack = tk
            lastAttemptAt = now
        }
        val source = loadArtwork(meta, context) ?: return  // art belum tersedia
        try {
            val square = centerCropSquare(source)
            val rgb = toRgb565(scaleDown(square, 240))
            val crc = CRC32().apply { update(rgb) }.value
            val newKey = String.format("%08x", crc)
            if (newKey != key) {
                val thumb = scaleDown(square, 280)
                val out = ByteArrayOutputStream()
                thumb.compress(Bitmap.CompressFormat.JPEG, 80, out)
                jpegBase64 = Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
                rgb565 = rgb
                key = newKey
            }
            trackKey = tk
        } catch (e: Exception) {
            Log.e("MediaArtCache", "Gagal memproses album art", e)
        }
    }

    private fun loadArtwork(meta: MediaMetadata, context: Context): Bitmap? {
        var bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ART)
            ?: meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
            ?: meta.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON)
        if (bmp == null) {
            val uri = meta.getString(MediaMetadata.METADATA_KEY_ART_URI)
                ?: meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI)
                ?: meta.getString(MediaMetadata.METADATA_KEY_DISPLAY_ICON_URI)
            if (!uri.isNullOrEmpty() && (uri.startsWith("content://") || uri.startsWith("file://"))) {
                try {
                    context.contentResolver.openInputStream(android.net.Uri.parse(uri))?.use {
                        bmp = BitmapFactory.decodeStream(it)
                    }
                } catch (e: Exception) {
                    Log.e("MediaArtCache", "Gagal membaca art URI: $uri", e)
                }
            }
        }
        val b = bmp ?: return null
        // Bitmap HARDWARE tidak bisa dibaca pikselnya -> salin ke software.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && b.config == Bitmap.Config.HARDWARE) {
            return b.copy(Bitmap.Config.ARGB_8888, false)
        }
        return b
    }

    private fun centerCropSquare(src: Bitmap): Bitmap {
        if (src.width == src.height) return src
        val side = minOf(src.width, src.height)
        return Bitmap.createBitmap(src, (src.width - side) / 2, (src.height - side) / 2, side, side)
    }

    /** Perkecil bertahap (maks 2x per langkah) supaya hasil halus, tidak aliasing. */
    private fun scaleDown(src: Bitmap, target: Int): Bitmap {
        var cur = src
        while (cur.width > target * 2) {
            cur = Bitmap.createScaledBitmap(cur, cur.width / 2, cur.height / 2, true)
        }
        return if (cur.width == target && cur.height == target) cur
        else Bitmap.createScaledBitmap(cur, target, target, true)
    }

    private fun toRgb565(bmp: Bitmap): ByteArray {
        val n = bmp.width * bmp.height
        val px = IntArray(n)
        bmp.getPixels(px, 0, bmp.width, 0, 0, bmp.width, bmp.height)
        val out = ByteArray(n * 2)
        for (i in 0 until n) {
            val c = px[i]
            val r = (c shr 16) and 0xFF
            val g = (c shr 8) and 0xFF
            val b = c and 0xFF
            val v = ((r and 0xF8) shl 8) or ((g and 0xFC) shl 3) or (b shr 3)
            out[i * 2] = (v and 0xFF).toByte()          // little-endian (sesuai firmware)
            out[i * 2 + 1] = ((v shr 8) and 0xFF).toByte()
        }
        return out
    }
}

/** Akses MediaSession (lagu yang sedang diputar). */
object MediaBridge {
    fun controllers(context: Context): List<MediaController> {
        val mgr = context.getSystemService(Context.MEDIA_SESSION_SERVICE) as MediaSessionManager
        val cn = ComponentName(context, MediaNotificationListener::class.java)
        return mgr.getActiveSessions(cn)
    }

    /** Utamakan sesi yang sedang PLAYING (mis. Spotify), bukan sekadar sesi pertama. */
    fun pickController(context: Context): MediaController? {
        val list = controllers(context)
        list.firstOrNull { it.playbackState?.state == PlaybackState.STATE_PLAYING }?.let { return it }
        val listenerCtrl = MediaNotificationListener.activeController
        if (listenerCtrl != null && list.any { it.sessionToken == listenerCtrl.sessionToken }) return listenerCtrl
        return list.firstOrNull() ?: listenerCtrl
    }

    fun getMediaInfo(context: Context): Map<String, Any> {
        return try {
            val controller = pickController(context)
            if (controller != null) {
                val metadata = controller.metadata
                val state = controller.playbackState
                MediaArtCache.update(metadata, context, fromCallback = false)

                var positionMs = state?.position ?: 0L
                if (state != null && state.state == PlaybackState.STATE_PLAYING) {
                    val delta = SystemClock.elapsedRealtime() - state.lastPositionUpdateTime
                    positionMs += (delta * state.playbackSpeed).toLong()
                }
                mapOf(
                    "track" to (metadata?.getString(MediaMetadata.METADATA_KEY_TITLE) ?: "Unknown Track"),
                    "artist" to (metadata?.getString(MediaMetadata.METADATA_KEY_ARTIST)
                        ?: metadata?.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST) ?: "Unknown Artist"),
                    "thumbnailKey" to (if (MediaArtCache.isValidFor(metadata)) MediaArtCache.key else ""),
                    "isPlaying" to (state?.state == PlaybackState.STATE_PLAYING),
                    "positionMs" to positionMs,
                    "durationMs" to (metadata?.getLong(MediaMetadata.METADATA_KEY_DURATION) ?: 0L)
                )
            } else if (MediaNotificationListener.cachedTitle.isNotEmpty()) {
                var positionMs = MediaNotificationListener.cachedPositionMs
                if (MediaNotificationListener.cachedIsPlaying) {
                    positionMs += (System.nanoTime() - MediaNotificationListener.cachedStateTimestamp) / 1000000L
                }
                val tk = "${MediaNotificationListener.cachedTitle}|${MediaNotificationListener.cachedArtist}"
                mapOf(
                    "track" to MediaNotificationListener.cachedTitle,
                    "artist" to MediaNotificationListener.cachedArtist,
                    "thumbnailKey" to (if (MediaArtCache.trackKey == tk) MediaArtCache.key else ""),
                    "isPlaying" to MediaNotificationListener.cachedIsPlaying,
                    "positionMs" to positionMs,
                    "durationMs" to MediaNotificationListener.cachedDurationMs
                )
            } else {
                mapOf("track" to "No track playing", "artist" to "Unknown artist", "thumbnailKey" to "", "isPlaying" to false)
            }
        } catch (e: SecurityException) {
            Log.e("MediaBridge", "SecurityException: izin notification listener belum diberikan")
            mapOf("track" to "No permission", "artist" to "Needs permission", "thumbnailKey" to "", "isPlaying" to false)
        }
    }

    fun mediaAction(context: Context, action: String) {
        try {
            val c = pickController(context) ?: return
            when (action) {
                "previous" -> c.transportControls.skipToPrevious()
                "playPause" -> if (c.playbackState?.state == PlaybackState.STATE_PLAYING) c.transportControls.pause() else c.transportControls.play()
                "next" -> c.transportControls.skipToNext()
            }
        } catch (e: SecurityException) {
            Log.e("MediaBridge", "SecurityException during media action")
        }
    }

    fun seekTo(context: Context, positionMs: Long) {
        try {
            pickController(context)?.transportControls?.seekTo(positionMs)
        } catch (e: SecurityException) {
            Log.e("MediaBridge", "SecurityException during seek")
        }
    }
}

/** Mengikat proses ke Wi-Fi ESP (Ganci-AP) untuk transfer file, dan melepasnya lagi. */
class WifiBinding(private val context: Context) {
    private val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private var requestCallback: ConnectivityManager.NetworkCallback? = null
    private var watchCallback: ConnectivityManager.NetworkCallback? = null
    private var boundNetwork: Network? = null
    var isBound = false
        private set

    private fun markBound(network: Network) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            cm.bindProcessToNetwork(network)
        }
        boundNetwork = network
        isBound = true
        watchBoundNetwork()
    }

    /** Jika jaringan yang diikat hilang, lepas ikatan agar internet (lirik) tidak mati. */
    private fun watchBoundNetwork() {
        if (watchCallback != null) return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onLost(network: Network) {
                if (network == boundNetwork) {
                    Log.i("WifiBinding", "Jaringan terikat hilang -> lepas ikatan proses")
                    unbind()
                }
            }
        }
        try {
            cm.registerNetworkCallback(
                NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), cb
            )
            watchCallback = cb
        } catch (e: Exception) {
            Log.e("WifiBinding", "Gagal memantau jaringan: ${e.message}")
        }
    }

    fun bind(ssid: String?, passphrase: String?, result: MethodChannel.Result) {
        for (net in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(net)
            if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                markBound(net)
                Log.i("WifiBinding", "Proses diikat ke Wi-Fi aktif")
                result.success(mapOf("success" to true, "bound" to true, "message" to "Bound to active Wi-Fi"))
                return
            }
        }

        val builder = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        if (!ssid.isNullOrEmpty() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val specifier = WifiNetworkSpecifier.Builder().setSsid(ssid).apply {
                if (!passphrase.isNullOrEmpty()) setWpa2Passphrase(passphrase)
            }.build()
            builder.setNetworkSpecifier(specifier)
        }

        requestCallback?.let { try { cm.unregisterNetworkCallback(it) } catch (_: Exception) {} }
        var responded = false
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                markBound(network)
                if (!responded) {
                    responded = true
                    GanciEngine.runOnMain {
                        try { result.success(mapOf("success" to true, "bound" to true, "message" to "Connected and bound")) } catch (_: Exception) {}
                    }
                }
            }

            override fun onUnavailable() {
                if (!responded) {
                    responded = true
                    GanciEngine.runOnMain {
                        try { result.success(mapOf("success" to false, "bound" to false, "message" to "Wi-Fi tidak tersedia / dibatalkan")) } catch (_: Exception) {}
                    }
                }
            }

            override fun onLost(network: Network) {
                if (network == boundNetwork) unbind()
            }
        }
        requestCallback = cb
        try {
            cm.requestNetwork(builder.build(), cb)
        } catch (e: Exception) {
            Log.e("WifiBinding", "Gagal requestNetwork: ${e.message}")
            result.error("NETWORK_ERROR", e.message, null)
        }
    }

    fun unbind() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            cm.bindProcessToNetwork(null)
        }
        isBound = false
        boundNetwork = null
        requestCallback?.let { try { cm.unregisterNetworkCallback(it) } catch (_: Exception) {} }
        requestCallback = null
        watchCallback?.let { try { cm.unregisterNetworkCallback(it) } catch (_: Exception) {} }
        watchCallback = null
        Log.i("WifiBinding", "Ikatan proses ke Wi-Fi dilepas")
    }
}

/** Semua MethodChannel native, terdaftar sekali pada engine (pakai applicationContext). */
object NativeChannels {
    private const val MEDIA_CHANNEL = "flutter_media_controller"
    private const val PERMISSION_CHANNEL = "media_permission_check"
    private const val NETWORK_CHANNEL = "com.example.ganci/network"
    private const val PERMISSION_REQUEST_CODE = 1001

    private var mediaChannel: MethodChannel? = null
    private var wifi: WifiBinding? = null

    fun notifyMediaChanged() {
        try { mediaChannel?.invokeMethod("onMediaChanged", null) } catch (_: Exception) {}
    }

    fun isNotificationListenerEnabled(context: Context): Boolean {
        val enabled = Settings.Secure.getString(context.contentResolver, "enabled_notification_listeners") ?: return false
        return enabled.contains("${context.packageName}/")
    }

    fun register(app: Context, engine: FlutterEngine) {
        val messenger = engine.dartExecutor.binaryMessenger
        val wifiBinding = WifiBinding(app)
        wifi = wifiBinding

        MethodChannel(messenger, NETWORK_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "bindProcessToWifi" -> wifiBinding.bind(call.argument("ssid"), call.argument("passphrase"), result)
                "unbindProcess" -> { wifiBinding.unbind(); result.success(true) }
                "isWifiBound" -> result.success(wifiBinding.isBound)
                else -> result.notImplemented()
            }
        }

        MethodChannel(messenger, PERMISSION_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "isNotificationListenerEnabled") result.success(isNotificationListenerEnabled(app))
            else result.notImplemented()
        }

        val media = MethodChannel(messenger, MEDIA_CHANNEL)
        mediaChannel = media
        media.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestPermissions" -> { requestMediaPermissions(app); result.success(true) }
                "getMediaInfo" -> {
                    try { result.success(MediaBridge.getMediaInfo(app)) }
                    catch (e: Exception) { result.error("MEDIA_ERROR", "Failed to get media info", e.message) }
                }
                "getThumbnail" -> {
                    val key = call.argument<String>("key")
                    result.success(if (key != null && key == MediaArtCache.key) MediaArtCache.jpegBase64 else "")
                }
                "getAlbumArt565" -> {
                    val key = call.argument<String>("key")
                    result.success(if (key != null && key == MediaArtCache.key) MediaArtCache.rgb565 else null)
                }
                "mediaAction" -> {
                    val action = call.argument<String>("action")
                    if (action != null) { MediaBridge.mediaAction(app, action); result.success(null) }
                    else result.error("INVALID_ARGUMENT", "Action cannot be null", null)
                }
                "seekTo" -> {
                    val positionMs = call.argument<Number>("position")?.toLong()
                    if (positionMs != null) { MediaBridge.seekTo(app, positionMs); result.success(null) }
                    else result.error("INVALID_ARGUMENT", "Position cannot be null", null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun requestMediaPermissions(app: Context) {
        val activity: Activity? = GanciEngine.currentActivity()
        if (activity != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(app, android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(activity, arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), PERMISSION_REQUEST_CODE)
        }
        val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
        if (activity != null) activity.startActivity(intent)
        else app.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }
}
