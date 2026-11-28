package com.example.ganci

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSession
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log

/**
 * Memantau sesi media (Spotify, YT Music, dll). Setiap metadata/status berubah:
 *  - album art diproses SEKALI ke MediaArtCache (RGB565 + thumbnail), bukan tiap polling
 *  - Dart diberi tahu seketika (GanciEngine.notifyMediaChanged) supaya judul/art/lirik
 *    langsung dikirim ke ESP32 walaupun aplikasi tidak sedang dibuka.
 */
class MediaNotificationListener : NotificationListenerService() {

    companion object {
        @Volatile var cachedTitle: String = ""
        @Volatile var cachedArtist: String = ""
        @Volatile var cachedDurationMs: Long = 0L
        @Volatile var cachedPositionMs: Long = 0L
        @Volatile var cachedIsPlaying: Boolean = false
        @Volatile var cachedStateTimestamp: Long = 0L
        @Volatile var activeController: MediaController? = null
    }

    private val controllerCallback = object : MediaController.Callback() {
        override fun onMetadataChanged(metadata: MediaMetadata?) {
            if (metadata != null) {
                seedMetadata(metadata)
                MediaArtCache.update(metadata, this@MediaNotificationListener, fromCallback = true)
            }
            GanciEngine.notifyMediaChanged()
        }

        override fun onPlaybackStateChanged(state: PlaybackState?) {
            if (state != null) {
                cachedIsPlaying = state.state == PlaybackState.STATE_PLAYING
                cachedPositionMs = state.position
                cachedStateTimestamp = System.nanoTime()
            }
            GanciEngine.notifyMediaChanged()
        }
    }

    private fun seedMetadata(meta: MediaMetadata) {
        cachedTitle = meta.getString(MediaMetadata.METADATA_KEY_TITLE) ?: ""
        cachedArtist = meta.getString(MediaMetadata.METADATA_KEY_ARTIST)
            ?: meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST) ?: ""
        val dur = meta.getLong(MediaMetadata.METADATA_KEY_DURATION)
        if (dur > 0) cachedDurationMs = dur
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        Log.d("MediaNotification", "NotificationListener connected")
        try {
            val mgr = getSystemService(Context.MEDIA_SESSION_SERVICE) as MediaSessionManager
            val cn = ComponentName(this, MediaNotificationListener::class.java)
            val controllers = mgr.getActiveSessions(cn)
            val playing = controllers.firstOrNull { it.playbackState?.state == PlaybackState.STATE_PLAYING }
            (playing ?: controllers.firstOrNull())?.let { attachController(it) }
        } catch (_: SecurityException) {
            Log.d("MediaNotification", "getActiveSessions permission denied -- will wait for notification")
        }

        try {
            activeNotifications?.forEach { sbn -> tryAttachFromNotification(sbn) }
        } catch (_: Exception) {}
    }

    override fun onListenerDisconnected() {
        super.onListenerDisconnected()
        unregisterCallback()
        activeController = null
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        sbn ?: return
        tryAttachFromNotification(sbn)
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        sbn ?: return
        val token = getSessionToken(sbn) ?: return
        if (activeController?.sessionToken == token) {
            Log.d("MediaNotification", "Media notification removed, clearing controller")
            unregisterCallback()
            activeController = null
            GanciEngine.notifyMediaChanged()
        }
    }

    private fun tryAttachFromNotification(sbn: StatusBarNotification) {
        val token = getSessionToken(sbn) ?: return
        if (activeController?.sessionToken == token) return
        try {
            val controller = MediaController(this, token)
            // Jangan pindah dari sesi yang sedang diputar ke sesi lain yang sedang diam.
            val current = activeController
            val currentPlaying = current?.playbackState?.state == PlaybackState.STATE_PLAYING
            val newPlaying = controller.playbackState?.state == PlaybackState.STATE_PLAYING
            if (current != null && currentPlaying && !newPlaying) return
            Log.d("MediaNotification", "Media notification from ${sbn.packageName} -- attaching controller")
            attachController(controller)
        } catch (e: Exception) {
            Log.e("MediaNotification", "Failed to attach controller: ${e.message}")
        }
    }

    @Suppress("DEPRECATION")
    private fun getSessionToken(sbn: StatusBarNotification): MediaSession.Token? {
        val extras = sbn.notification?.extras ?: return null
        return extras.getParcelable(Notification.EXTRA_MEDIA_SESSION)
    }

    private fun attachController(controller: MediaController) {
        unregisterCallback()
        activeController = controller
        controller.registerCallback(controllerCallback)

        controller.metadata?.let {
            seedMetadata(it)
            MediaArtCache.update(it, this, fromCallback = true)
        }
        controller.playbackState?.let {
            cachedIsPlaying = it.state == PlaybackState.STATE_PLAYING
            cachedPositionMs = it.position
            cachedStateTimestamp = System.nanoTime()
        }
        GanciEngine.notifyMediaChanged()
    }

    private fun unregisterCallback() {
        try { activeController?.unregisterCallback(controllerCallback) } catch (_: Exception) {}
    }
}
