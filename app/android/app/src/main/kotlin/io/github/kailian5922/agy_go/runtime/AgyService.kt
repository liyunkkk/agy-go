package io.github.kailian5922.agy_go.runtime

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import io.github.kailian5922.agy_go.MainActivity
import io.github.kailian5922.agy_go.R

/**
 * ForegroundService keeping the on-device `agy acp` engine (and active SSH turns) alive when
 * the user switches apps or turns off the screen during a long agent turn.
 *
 * Acquires a non-reference-counted `PARTIAL_WAKE_LOCK` + low-latency `WifiLock` strictly while
 * at least one model turn is actively running, and releases both immediately once idle so standby
 * battery consumption stays minimal.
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
                    val needed = runtimeRunning || turnActive || phoneControlActive || remoteControlActive
                    val pending = startPending && !isInForeground
                    if (!needed) startPending = false
                    val t = when {
                        phoneControlActive -> PHONE_ACTIVE_TEXT
                        remoteControlActive -> REMOTE_CONTROL_ACTIVE_TEXT
                        runtimeRunning -> runtimeNotificationText
                        else -> TURN_ONLY_TEXT
                    }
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
                        isInForeground = false
                        startPending = false
                        releaseActiveTurnLocksLocked()
                    }
                    stopSelf()
                    return START_NOT_STICKY
                }
                return START_STICKY
            }
        }
    }

    private fun enterForegroundSafely(contentText: String): Boolean {
        return try {
            ensureChannel()
            val notification = buildNotification(contentText)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            synchronized(lockGuard) {
                isInForeground = true
                startPending = false
                lastNotificationText = contentText
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        synchronized(lockGuard) {
            runtimeRunning = false
            turnActive = false
            phoneControlActive = false
            remoteControlActive = false
            isInForeground = false
            startPending = false
            releaseActiveTurnLocksLocked()
        }
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf(startId)
    }

    override fun onDestroy() {
        synchronized(lockGuard) {
            runtimeRunning = false
            turnActive = false
            phoneControlActive = false
            remoteControlActive = false
            isInForeground = false
            startPending = false
            lastNotificationText = null
            releaseActiveTurnLocksLocked(releaseKernelAsync = false)
        }
        KernelWakeLock.releaseSync()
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

        return builder
            .setContentTitle("AGY Go")
            .setContentText(contentText)
            .setSmallIcon(R.drawable.ic_stat_agy)
            .setOngoing(true)
            .setContentIntent(openPi)
            .addAction(
                Notification.Action.Builder(null, "Stop", stopPi).build(),
            )
            .build()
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
        private const val WAKE_LOCK_TIMEOUT_MS = 45L * 60L * 1000L

        private val lockGuard = Any()
        @Volatile private var runtimeRunning: Boolean = false
        @Volatile private var turnActive: Boolean = false
        @Volatile private var phoneControlActive: Boolean = false
        @Volatile private var remoteControlActive: Boolean = false
        @Volatile private var isInForeground: Boolean = false
        @Volatile private var startPending: Boolean = false
        @Volatile private var runtimeNotificationText: String = DEFAULT_RUNTIME_TEXT
        @Volatile private var lastNotificationText: String? = null
        private var wakeLock: PowerManager.WakeLock? = null
        private var wifiLock: WifiManager.WifiLock? = null

        fun startForegroundService(context: Context, text: String) {
            val idleOnStart: Boolean
            synchronized(lockGuard) {
                runtimeRunning = true
                runtimeNotificationText = text
                idleOnStart = !(turnActive || phoneControlActive || remoteControlActive)
            }
            if (idleOnStart) {
                KernelWakeLock.clearStaleLockAsync()
            }
            launchOrUpdateService(context, text)
        }

        fun stopService(context: Context) {
            val notifText: String? = synchronized(lockGuard) {
                runtimeRunning = false
                when {
                    phoneControlActive -> PHONE_ACTIVE_TEXT
                    remoteControlActive -> REMOTE_CONTROL_ACTIVE_TEXT
                    turnActive -> TURN_ONLY_TEXT
                    else -> null
                }
            }
            if (notifText != null) {
                launchOrUpdateService(context, notifText)
                return
            }
            releaseActiveTurnLocks()
            stopServiceSafely(context)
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

        private fun updateLockState(
            context: Context,
            nextTurnActive: Boolean? = null,
            nextPhoneActive: Boolean? = null,
            nextRemoteControlActive: Boolean? = null,
        ) {
            val appCtx = context.applicationContext ?: context
            val holdLocks: Boolean
            val shouldKeepService: Boolean
            val notifText: String
            val textChanged: Boolean
            synchronized(lockGuard) {
                if (nextTurnActive != null) turnActive = nextTurnActive
                if (nextPhoneActive != null) phoneControlActive = nextPhoneActive
                if (nextRemoteControlActive != null) remoteControlActive = nextRemoteControlActive
                holdLocks = turnActive || phoneControlActive || remoteControlActive
                shouldKeepService = runtimeRunning || holdLocks
                notifText = when {
                    phoneControlActive -> PHONE_ACTIVE_TEXT
                    remoteControlActive -> REMOTE_CONTROL_ACTIVE_TEXT
                    runtimeRunning -> runtimeNotificationText
                    else -> TURN_ONLY_TEXT
                }
                textChanged = lastNotificationText != notifText
                if (holdLocks) {
                    acquireActiveTurnLocksLocked(appCtx)
                } else {
                    releaseActiveTurnLocksLocked()
                }
            }
            if (shouldKeepService &&
                (nextTurnActive == true ||
                    nextPhoneActive == true ||
                    nextRemoteControlActive == true ||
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
