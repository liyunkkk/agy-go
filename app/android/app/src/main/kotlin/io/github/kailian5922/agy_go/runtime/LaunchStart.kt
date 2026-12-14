package io.github.kailian5922.agy_go.runtime

import android.content.Context
import kotlin.concurrent.thread

/**
 * Parallel cold-launch accelerator for the on-device engine.
 *
 * Mirrors DSH Go's `LaunchStart`: starts the local runtime in `MainActivity.onCreate()` on a
 * background thread in parallel with Flutter engine initialization and the launch animation,
 * saving ~1–1.5s compared to waiting until Flutter hydrates `SharedPreferences` and renders the
 * first frame.
 */
object LaunchStart {
    private const val FLUTTER_PREFS = "FlutterSharedPreferences"
    private const val K_AUTO_START = "flutter.agy.autoStartLocal"
    private const val K_LAUNCH_ANIMATION = "flutter.agy.launchAnimation"
    private const val K_PHONE_STORAGE = "flutter.agy.phoneStorage"
    private const val K_ACTIVE_HOST = "flutter.agy.activeHost"

    private val lock = Any()
    @Volatile private var tried = false
    @Volatile private var coldLaunchAvailable = false
    @Volatile private var earlyStartTriggered = false

    internal fun isLocalActiveHost(rawActiveHost: String?): Boolean {
        val raw = rawActiveHost?.trim().orEmpty()
        if (raw.isEmpty()) return true
        return !raw.contains("\"ssh\"")
    }

    internal fun shouldEarlyStart(
        autoStartEnabled: Boolean,
        isLocalHost: Boolean,
        currentPhase: String?,
    ): Boolean {
        if (!autoStartEnabled || !isLocalHost) return false
        return currentPhase != "running" &&
            currentPhase != "starting" &&
            currentPhase != "installing"
    }

    internal fun shouldShowOverlay(
        coldLaunch: Boolean,
        launchAnimationEnabled: Boolean,
        engineAlreadyRunning: Boolean,
    ): Boolean = coldLaunch && launchAnimationEnabled && !engineAlreadyRunning

    /**
     * Called once per process from `MainActivity.onCreate()`.
     * Decides cold-launch animation eligibility and starts the local runtime eagerly if enabled.
     */
    fun onActivityCreate(context: Context) {
        val app = context.applicationContext ?: context
        synchronized(lock) {
            if (tried) return
            tried = true
            coldLaunchAvailable = true
        }
        thread(name = "agy-launch-start", isDaemon = true) {
            runCatching {
                val prefs = app.getSharedPreferences(FLUTTER_PREFS, Context.MODE_PRIVATE)
                val autoStart = prefs.getBoolean(K_AUTO_START, true)
                val isLocal = isLocalActiveHost(prefs.getString(K_ACTIVE_HOST, null))
                val controller = RuntimeController.get(app)
                val phase = controller.statusSnapshot()["phase"] as? String
                if (shouldEarlyStart(autoStart, isLocal, phase)) {
                    earlyStartTriggered = true
                    controller.start(phoneStorage = prefs.getBoolean(K_PHONE_STORAGE, false))
                }
            }
        }
    }

    /**
     * Consumes the one-shot cold launch flag for `main.dart` before frame 0 so the launch overlay
     * mounts immediately with zero flash on cold start, and never reappears on activity recreation
     * or hot restart.
     */
    fun consumeLaunchState(context: Context): Map<String, Any> {
        val app = context.applicationContext ?: context
        val isCold: Boolean
        synchronized(lock) {
            isCold = coldLaunchAvailable
            coldLaunchAvailable = false
        }
        val prefs = app.getSharedPreferences(FLUTTER_PREFS, Context.MODE_PRIVATE)
        val animationEnabled = prefs.getBoolean(K_LAUNCH_ANIMATION, true)
        val phase = runCatching {
            RuntimeController.get(app).statusSnapshot()["phase"] as? String
        }.getOrNull()
        val alreadyRunning = phase == "running"
        val showOverlay = shouldShowOverlay(
            coldLaunch = isCold,
            launchAnimationEnabled = animationEnabled,
            engineAlreadyRunning = alreadyRunning,
        )
        return mapOf(
            "showOverlay" to showOverlay,
            "launchAnimationEnabled" to animationEnabled,
            "earlyStartTriggered" to earlyStartTriggered,
            "enginePhase" to (phase ?: "unknown"),
        )
    }

    internal fun resetForTesting() {
        synchronized(lock) {
            tried = false
            coldLaunchAvailable = false
            earlyStartTriggered = false
        }
    }
}
