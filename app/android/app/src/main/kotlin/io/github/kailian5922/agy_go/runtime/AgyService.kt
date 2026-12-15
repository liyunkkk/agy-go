package io.github.kailian5922.agy_go.runtime

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import io.github.kailian5922.agy_go.MainActivity
import io.github.kailian5922.agy_go.R

/**
 * ForegroundService keeping the on-device `agy acp` engine (and active SSH turns) alive when
 * the user switches apps or turns off the screen during a long agent turn.
 *
 * - Holds a non-reference-counted `PARTIAL_WAKE_LOCK` + low-latency `WifiLock` while a model turn,
 *   virtual display / phone control, remote-control tunnel, native ACP traffic window, or opt-in
 *   continuous engine keep-alive is active.
 * - Supports an opt-in zero-focus silent `AudioTrack` anchor (no audio focus requested, never pauses
 *   music/video) strictly while backgrounded with an active workload, preventing aggressive Chinese
 *   ROM background freezers (HyperOS / ColorOS / OriginOS / HarmonyOS) from throttling CPU or cutting
 *   outbound sockets.
 */
class AgyService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) {
            // Do not keep a zombie foreground notification after OS process kill/restart.
            synchronized(lockGuard) {
                runtimeRunning = false
                turnActive = false
                phoneControlActive = false
                remoteControlActive = false
                nativeTrafficUntilMs = 0L
                isInForeground = false
                startPending = false
                releaseActiveTurnLocksLocked()
            }
            stopSelf()
            return START_NOT_STICKY
        }
        when (intent.action) {
            ACTION_STOP -> {
                val mustEnterForegroundFirst = synchronized(lockGuard) {
                    val pending = startPending && !isInForeground
                    runtimeRunning = false
                    turnActive = false
                    phoneControlActive = false
                    remoteControlActive = false
                    nativeTrafficUntilMs = 0L
                    startPending = false
                    releaseActiveTurnLocksLocked()
                    pending
                }
                if (mustEnterForegroundFirst && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    enterForegroundSafely(DEFAULT_RUNTIME_TEXT)
                }
                RuntimeController.get(applicationContext).stop()
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                synchronized(lockGuard) { isInForeground = false }
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_SHUTDOWN_IDLE -> {
                val (mustEnterForegroundFirst, stillNeeded, text) = synchronized(lockGuard) {
                    val needed = runtimeRunning || shouldHoldLocksLocked()
                    val pending = startPending && !isInForeground
                    if (!needed) startPending = false
                    val t = currentNotificationTextLocked()
                    Triple(pending, needed, t)
                }
                if (stillNeeded) {
                    if (!enterForegroundSafely(text)) {
                        stopSelf()
                        return START_NOT_STICKY
                    }
                    return START_STICKY
                }
                if (mustEnterForegroundFirst && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    enterForegroundSafely(DEFAULT_RUNTIME_TEXT)
                }
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                synchronized(lockGuard) { isInForeground = false }
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                val text = intent.getStringExtra(EXTRA_TEXT) ?: DEFAULT_RUNTIME_TEXT
                if (!enterForegroundSafely(text)) {
                    synchronized(lockGuard) {
                        runtimeRunning = false
                        turnActive = false
                        phoneControlActive = false
                        remoteControlActive = false
                        nativeTrafficUntilMs = 0L
                        isInForeground = false
                        startPending = false
                        releaseActiveTurnLocksLocked()
                    }
                    stopSelf()
                    return START_NOT_STICKY
                }
                synchronized(lockGuard) {
                    syncLocksAndSilentAudioLocked(applicationContext)
                }
                return START_STICKY
            }
        }
    }

    private fun enterForegroundSafely(contentText: String): Boolean {
        ensureChannel()
        val notification = buildNotification(contentText)
        val wantMediaType = synchronized(lockGuard) { shouldPlaySilentAudioLocked() }
        val errors = ArrayList<String>(3)

        val candidates: List<Int?> = when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> buildList {
                if (wantMediaType) {
                    add(
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE or
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                    )
                }
                add(ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
                add(ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                add(null)
            }
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q -> buildList {
                if (wantMediaType) {
                    add(
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC or
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                    )
                }
                add(ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                add(null)
            }
            else -> listOf(null)
        }

        for (fgsType in candidates) {
            try {
                if (fgsType != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    startForeground(NOTIFICATION_ID, notification, fgsType)
                } else {
                    startForeground(NOTIFICATION_ID, notification)
                }
                synchronized(lockGuard) {
                    isInForeground = true
                    startPending = false
                    lastNotificationText = contentText
                    activeFgsType = fgsType ?: 0
                    lastForegroundError = null
                }
                return true
            } catch (t: Throwable) {
                errors.add("${fgsType ?: "legacy"}:${t.javaClass.simpleName}:${t.message}")
            }
        }
        synchronized(lockGuard) {
            lastForegroundError = errors.joinToString(" | ").take(240)
        }
        return false
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        synchronized(lockGuard) {
            runtimeRunning = false
            turnActive = false
            phoneControlActive = false
            remoteControlActive = false
            nativeTrafficUntilMs = 0L
            isInForeground = false
            startPending = false
            releaseActiveTurnLocksLocked()
        }
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf(startId)
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        synchronized(lockGuard) {
            runtimeRunning = false
            turnActive = false
            phoneControlActive = false
            remoteControlActive = false
            nativeTrafficUntilMs = 0L
            isInForeground = false
            startPending = false
            lastNotificationText = null
            releaseActiveTurnLocksLocked()
        }
        runCatching { RuntimeController.get(applicationContext).onAppTaskRemoved() }
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        synchronized(lockGuard) {
            runtimeRunning = false
            turnActive = false
            phoneControlActive = false
            remoteControlActive = false
            nativeTrafficUntilMs = 0L
            isInForeground = false
            startPending = false
            lastNotificationText = null
            releaseActiveTurnLocksLocked(releaseKernelAsync = false)
        }
        KernelWakeLock.releaseSync()
        runCatching { RuntimeController.get(applicationContext).onServiceDestroyed() }
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        // The service is the only owner of the managed `agy acp` / `agy remote-control serve`
        // processes. Once it is destroyed nobody can stop them from the UI, so reap them here
        // synchronously; Android can kill the app process right after this callback returns.
        runCatching { RuntimeController.get(applicationContext).onServiceDestroyed() }
        super.onDestroy()
    }

    /**
     * Swiping the app out of Recents does not destroy a started foreground service, it only
     * delivers this callback (and `START_STICKY` can even restart the service). Without this hook
     * the engine and the `agy remote-control serve` daemon keep running inside the container long
     * after the user believes the app is closed, which is the standby-drain path.
     */
    override fun onTaskRemoved(rootIntent: Intent?) {
        synchronized(lockGuard) {
            runtimeRunning = false
            turnActive = false
            phoneControlActive = false
            remoteControlActive = false
            releaseActiveTurnLocksLocked(releaseKernelAsync = false)
        }
        KernelWakeLock.releaseSync()
        runCatching { RuntimeController.get(applicationContext).onAppTaskRemoved() }
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NotificationManager::class.java)
            val channel = NotificationChannel(
                CHANNEL_ID,
                "AGY Local Runtime",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Keeps the on-device Antigravity CLI engine running in the background."
                setShowBadge(false)
            }
            nm.createNotificationChannel(channel)
        }
    }

    private fun buildNotification(contentText: String): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPi = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stopIntent = Intent(this, AgyService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPi = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        builder
            .setContentTitle("AGY Go")
            .setContentText(contentText)
            .setSmallIcon(R.drawable.ic_stat_agy)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setContentIntent(openPi)
            .addAction(
                Notification.Action.Builder(null, "Stop", stopPi).build(),
            )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder.build()
    }

    companion object {
        private const val CHANNEL_ID = "agy_local_runtime"
        private const val NOTIFICATION_ID = 4107
        private const val ACTION_START = "io.github.kailian5922.agy_go.ACTION_START_RUNTIME"
        private const val ACTION_STOP = "io.github.kailian5922.agy_go.ACTION_STOP_RUNTIME"
        private const val ACTION_SHUTDOWN_IDLE = "io.github.kailian5922.agy_go.ACTION_SHUTDOWN_IDLE"
        private const val EXTRA_TEXT = "text"
        private const val DEFAULT_RUNTIME_TEXT = "On-device Antigravity CLI is active"
        private const val TURN_ONLY_TEXT = "模型任务后台运行中…"
        private const val PHONE_ACTIVE_TEXT = "手机操控 / 虚拟屏后台运行中…"
        private const val REMOTE_CONTROL_ACTIVE_TEXT = "官方网页版远程隧道运行中…"
        private const val SILENT_AUDIO_TEXT = "强力防冻结保活运行中…"
        private const val WAKE_LOCK_TIMEOUT_MS = 45L * 60L * 1000L
        private const val NATIVE_TRAFFIC_WINDOW_MS = 90L * 1000L
        private const val NATIVE_TRAFFIC_THROTTLE_MS = 15L * 1000L

        private val lockGuard = Any()
        @Volatile private var runtimeRunning: Boolean = false
        @Volatile private var turnActive: Boolean = false
        @Volatile private var phoneControlActive: Boolean = false
        @Volatile private var remoteControlActive: Boolean = false
        @Volatile private var keepEngineAwake: Boolean = false
        @Volatile private var silentAudioEnabled: Boolean = false
        @Volatile private var appInBackground: Boolean = false
        @Volatile private var nativeTrafficUntilMs: Long = 0L
        @Volatile private var lastNativeTrafficTouchMs: Long = 0L
        @Volatile private var isInForeground: Boolean = false
        @Volatile private var startPending: Boolean = false
        @Volatile private var activeFgsType: Int = 0
        @Volatile private var lastForegroundError: String? = null
        @Volatile private var runtimeNotificationText: String = DEFAULT_RUNTIME_TEXT
        @Volatile private var lastNotificationText: String? = null
        private var wakeLock: PowerManager.WakeLock? = null
        private var wifiLock: WifiManager.WifiLock? = null
        private var silentAudioTrack: AudioTrack? = null

        fun startForegroundService(context: Context, text: String) {
            val appCtx = context.applicationContext ?: context
            val idleOnStart: Boolean
            synchronized(lockGuard) {
                runtimeRunning = true
                runtimeNotificationText = text
                idleOnStart = !(turnActive || phoneControlActive || remoteControlActive)
                syncLocksAndSilentAudioLocked(appCtx)
            }
            if (idleOnStart) {
                KernelWakeLock.clearStaleLockAsync()
            }
            launchOrUpdateService(appCtx, text)
        }

        fun stopService(context: Context) {
            val appCtx = context.applicationContext ?: context
            val notifText: String? = synchronized(lockGuard) {
                runtimeRunning = false
                nativeTrafficUntilMs = 0L
                syncLocksAndSilentAudioLocked(appCtx)
                if (shouldHoldLocksLocked()) currentNotificationTextLocked() else null
            }
            if (notifText != null) {
                launchOrUpdateService(appCtx, notifText)
                return
            }
            releaseActiveTurnLocks()
            stopServiceSafely(appCtx)
        }

        /**
         * Holds a CPU `PARTIAL_WAKE_LOCK` + low-latency `WifiLock` (and ForegroundService for SSH
         * sessions) strictly while at least one model turn is actively streaming/working, preventing
         * Android background throttling from dropping HTTP/2 / gRPC or SSH streams and causing retries.
         */
        fun setTurnActive(context: Context, active: Boolean) {
            updateLockState(context, nextTurnActive = active)
        }

        /**
         * Updates user-configured background keep-alive policies and live app foreground state
         * (driven by a headless Riverpod listener so background transitions fire even without VSync).
         */
        fun configureKeepAlive(
            context: Context,
            turnActive: Boolean? = null,
            keepEngineAwake: Boolean? = null,
            silentAudioAntiFreeze: Boolean? = null,
            inBackground: Boolean? = null,
        ) {
            updateLockState(
                context = context,
                nextTurnActive = turnActive,
                nextKeepEngineAwake = keepEngineAwake,
                nextSilentAudioEnabled = silentAudioAntiFreeze,
                nextAppInBackground = inBackground,
            )
        }

        /**
         * Native rolling heartbeat invoked from [AgyProcess] whenever ACP stdin/stdout frames flow,
         * keeping CPU/Wi-Fi locks alive even if Flutter's UI thread is paused in the background.
         */
        fun noteNativeTraffic(context: Context) {
            val now = SystemClock.elapsedRealtime()
            if (now - lastNativeTrafficTouchMs < NATIVE_TRAFFIC_THROTTLE_MS) return
            val appCtx = context.applicationContext ?: context
            val shouldPromote: Boolean
            val notifText: String
            synchronized(lockGuard) {
                if (!runtimeRunning) return
                lastNativeTrafficTouchMs = now
                nativeTrafficUntilMs = now + NATIVE_TRAFFIC_WINDOW_MS
                val hadSilent = silentAudioTrack != null
                syncLocksAndSilentAudioLocked(appCtx)
                val nowSilent = silentAudioTrack != null
                shouldPromote = !isInForeground || (nowSilent && !hadSilent)
                notifText = currentNotificationTextLocked()
            }
            if (shouldPromote) {
                launchOrUpdateService(appCtx, notifText)
            }
        }

        /**
         * Holds ForegroundService + CPU/Wi-Fi locks while MCP phone control tools or background
         * virtual displays are active so switching the main screen to another app (e.g. Bilibili)
         * does not freeze AGY Go's loopback bridge or drop network streams.
         */
        fun setPhoneControlActive(context: Context, active: Boolean) {
            updateLockState(context, nextPhoneActive = active)
        }

        /**
         * Holds ForegroundService + CPU/Wi-Fi locks while the on-device `agy remote-control serve`
         * tunnel is running so Chrome Custom Tabs or a remote PC browser never loses connectivity
         * when AGY Go moves behind the browser window.
         */
        fun setRemoteControlActive(context: Context, active: Boolean) {
            updateLockState(context, nextRemoteControlActive = active)
        }

        /**
         * Clears the tunnel flag without touching the service lifecycle. Used from
         * [onDestroy] where calling [setRemoteControlActive] would re-enter `stopSelf`.
         */
        fun clearRemoteControlState() {
            synchronized(lockGuard) {
                remoteControlActive = false
            }
        }

        /** Live keep-alive telemetry exposed to KeepAliveScreen via SystemPlugin. */
        fun diagnostics(): Map<String, Any?> = synchronized(lockGuard) {
            mapOf(
                "foregroundServiceActive" to isInForeground,
                "wakeLockHeld" to (wakeLock?.isHeld == true),
                "wifiLockHeld" to (wifiLock?.isHeld == true),
                "silentAudioActive" to (silentAudioTrack != null),
                "keepEngineAwake" to keepEngineAwake,
                "silentAudioEnabled" to silentAudioEnabled,
                "activeFgsType" to activeFgsType,
                "lastForegroundError" to lastForegroundError,
            )
        }

        private fun isNativeTrafficFreshLocked(): Boolean =
            nativeTrafficUntilMs > 0L && SystemClock.elapsedRealtime() < nativeTrafficUntilMs

        private fun shouldHoldLocksLocked(): Boolean =
            turnActive ||
                phoneControlActive ||
                remoteControlActive ||
                (keepEngineAwake && runtimeRunning) ||
                (runtimeRunning && isNativeTrafficFreshLocked())

        private fun shouldPlaySilentAudioLocked(): Boolean =
            silentAudioEnabled && appInBackground && shouldHoldLocksLocked()

        private fun currentNotificationTextLocked(): String = when {
            shouldPlaySilentAudioLocked() -> SILENT_AUDIO_TEXT
            phoneControlActive -> PHONE_ACTIVE_TEXT
            remoteControlActive -> REMOTE_CONTROL_ACTIVE_TEXT
            runtimeRunning -> runtimeNotificationText
            else -> TURN_ONLY_TEXT
        }

        private fun syncLocksAndSilentAudioLocked(appCtx: Context) {
            if (shouldHoldLocksLocked()) {
                acquireActiveTurnLocksLocked(appCtx)
            } else {
                releaseWakeAndWifiLocksLocked()
            }
            if (shouldPlaySilentAudioLocked()) {
                startSilentAudioLocked()
            } else {
                stopSilentAudioLocked()
            }
        }

        private fun updateLockState(
            context: Context,
            nextTurnActive: Boolean? = null,
            nextPhoneActive: Boolean? = null,
            nextRemoteControlActive: Boolean? = null,
            nextKeepEngineAwake: Boolean? = null,
            nextSilentAudioEnabled: Boolean? = null,
            nextAppInBackground: Boolean? = null,
        ) {
            val appCtx = context.applicationContext ?: context
            val shouldKeepService: Boolean
            val notifText: String
            val textChanged: Boolean
            val silentChanged: Boolean
            synchronized(lockGuard) {
                val prevSilent = silentAudioTrack != null
                if (nextTurnActive != null) {
                    turnActive = nextTurnActive
                    if (!nextTurnActive) nativeTrafficUntilMs = 0L
                }
                if (nextPhoneActive != null) phoneControlActive = nextPhoneActive
                if (nextRemoteControlActive != null) remoteControlActive = nextRemoteControlActive
                if (nextKeepEngineAwake != null) keepEngineAwake = nextKeepEngineAwake
                if (nextSilentAudioEnabled != null) silentAudioEnabled = nextSilentAudioEnabled
                if (nextAppInBackground != null) appInBackground = nextAppInBackground

                shouldKeepService = runtimeRunning || shouldHoldLocksLocked()
                syncLocksAndSilentAudioLocked(appCtx)
                val nowSilent = silentAudioTrack != null
                silentChanged = nowSilent != prevSilent
                notifText = currentNotificationTextLocked()
                textChanged = lastNotificationText != notifText
            }
            if (shouldKeepService &&
                (nextTurnActive == true ||
                    nextPhoneActive == true ||
                    nextRemoteControlActive == true ||
                    silentChanged ||
                    textChanged)
            ) {
                launchOrUpdateService(appCtx, notifText)
            } else if (!shouldKeepService) {
                stopServiceSafely(appCtx)
            }
        }

        private fun stopServiceSafely(context: Context) {
            val appCtx = context.applicationContext ?: context
            val pendingStart = synchronized(lockGuard) { startPending && !isInForeground }
            if (pendingStart && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                // Deliver idle shutdown intent so onStartCommand satisfies startForegroundService()
                // before stopping, avoiding RemoteServiceException on rapid start->stop races.
                runCatching {
                    appCtx.startForegroundService(
                        Intent(appCtx, AgyService::class.java).apply {
                            action = ACTION_SHUTDOWN_IDLE
                        },
                    )
                }.onFailure {
                    runCatching { appCtx.stopService(Intent(appCtx, AgyService::class.java)) }
                }
                return
            }
            runCatching {
                appCtx.stopService(Intent(appCtx, AgyService::class.java))
            }
        }

        internal fun releaseActiveTurnLocks() {
            synchronized(lockGuard) {
                releaseActiveTurnLocksLocked()
            }
        }

        private fun acquireActiveTurnLocksLocked(appCtx: Context) {
            runCatching {
                val pm = appCtx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                if (pm != null) {
                    val wl = wakeLock ?: pm.newWakeLock(
                        PowerManager.PARTIAL_WAKE_LOCK,
                        "agy-go:active-turn",
                    ).apply {
                        setReferenceCounted(false)
                        wakeLock = this
                    }
                    wl.acquire(WAKE_LOCK_TIMEOUT_MS)
                }
            }
            runCatching {
                val wm = (appCtx.applicationContext ?: appCtx)
                    .getSystemService(Context.WIFI_SERVICE) as? WifiManager
                if (wm != null) {
                    val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                    } else {
                        @Suppress("DEPRECATION")
                        WifiManager.WIFI_MODE_FULL_HIGH_PERF
                    }
                    val lock = wifiLock ?: wm.createWifiLock(mode, "agy-go:active-turn-wifi").apply {
                        setReferenceCounted(false)
                        wifiLock = this
                    }
                    if (!lock.isHeld) {
                        lock.acquire()
                    }
                }
            }
            KernelWakeLock.setHeld(true)
        }

        private fun startSilentAudioLocked() {
            if (silentAudioTrack != null) return
            runCatching {
                val sampleRate = 8000
                val frames = 1600 // 200ms looping silence
                val silence = ShortArray(frames)
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                val format = AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
                val track = AudioTrack.Builder()
                    .setAudioAttributes(attrs)
                    .setAudioFormat(format)
                    .setTransferMode(AudioTrack.MODE_STATIC)
                    .setBufferSizeInBytes(frames * 2)
                    .build()
                if (track.state != AudioTrack.STATE_INITIALIZED) {
                    track.release()
                    return
                }
                track.write(silence, 0, silence.size)
                track.setLoopPoints(0, frames, -1)
                track.setVolume(0f)
                // Deliberately do NOT request AudioFocus so music/videos never pause.
                track.play()
                silentAudioTrack = track
            }
        }

        private fun stopSilentAudioLocked() {
            val track = silentAudioTrack ?: return
            silentAudioTrack = null
            runCatching { track.pause() }
            runCatching { track.flush() }
            runCatching { track.stop() }
            runCatching { track.release() }
        }

        private fun releaseActiveTurnLocksLocked(releaseKernelAsync: Boolean = true) {
            runCatching {
                wakeLock?.let { if (it.isHeld) it.release() }
            }
            runCatching {
                wifiLock?.let { if (it.isHeld) it.release() }
            }
            if (releaseKernelAsync) {
                KernelWakeLock.setHeld(false)
            }
        }

        private fun releaseActiveTurnLocksLocked() {
            releaseWakeAndWifiLocksLocked()
            stopSilentAudioLocked()
        }

        private fun launchOrUpdateService(context: Context, text: String) {
            val intent = Intent(context, AgyService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_TEXT, text)
            }
            val started = runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    synchronized(lockGuard) {
                        if (!isInForeground) startPending = true
                    }
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            }.getOrDefault(false)
            if (!started) {
                synchronized(lockGuard) {
                    if (!isInForeground) startPending = false
                }
            }
        }
    }
}

