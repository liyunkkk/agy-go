package io.github.kailian5922.agy_go.runtime

import io.github.kailian5922.agy_go.phone.RootAccessibilityKeeper
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Root-backed Linux kernel WakeLock (`/sys/power/wake_lock`) held strictly while an agent turn,
 * background `schedule` wait, phone-control session, or remote tunnel is active.
 *
 * Why this exists alongside Android's `PowerManager.PARTIAL_WAKE_LOCK`:
 * - OEM battery managers (MIUI/HyperOS PowerKeeper `miuiAuto`) can disable or ignore user-space
 *   `PARTIAL_WAKE_LOCK`s when the screen is off, letting the kernel enter `s2idle`.
 * - Inside Droidspaces, `agy acp` runs as `root` (Go runtime); its `schedule` timers rely on
 *   `CLOCK_MONOTONIC`, which freezes completely during `s2idle` suspend.
 * - Writing a bounded-timeout entry to `/sys/power/wake_lock` via Root blocks `s2idle` directly in
 *   the shared Linux kernel during active work, then immediately unlocks via `/sys/power/wake_unlock`
 *   when idle so standby battery drain remains zero.
 *
 * Safety layers against leaked locks:
 * 1. Every acquire includes a kernel-enforced timeout ([DEFAULT_TIMEOUT_NS], 45 min), renewed
 *    every [RENEW_INTERVAL_MS] (30 min) only while still active.
 * 2. Idle transitions, `AgyService.onDestroy`, and `AgyService.onTaskRemoved` unlock immediately.
 * 3. [AppLifetimeWatchdog] unlocks [LOCK_NAME] out-of-process if the app is hard-killed (`SIGKILL`).
 */
object KernelWakeLock {

    const val LOCK_NAME = "agy_go_active_turn"
    const val WAKE_LOCK_PATH = "/sys/power/wake_lock"
    const val WAKE_UNLOCK_PATH = "/sys/power/wake_unlock"
    const val DEFAULT_TIMEOUT_NS = 45L * 60L * 1_000_000_000L
    const val RENEW_INTERVAL_MS = 30L * 60L * 1000L
    private const val ROOT_RETRY_COOLDOWN_MS = 5L * 60L * 1000L
    private const val COMMAND_TIMEOUT_MS = 1_500L

    private val stateLock = Any()
    private val executor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "agy-kernel-wakelock").apply { isDaemon = true }
    }

    @Volatile private var desiredHeld = false
    @Volatile private var kernelHeld = false
    @Volatile private var everAttempted = false
    @Volatile private var rootRetryAfterMs = 0L
    private var renewTask: ScheduledFuture<*>? = null

    internal var nowMsProvider: () -> Long = { System.currentTimeMillis() }
    internal var rootAvailableProvider: () -> Boolean = { RootAccessibilityKeeper.isRootAvailable() }
    internal var commandRunner: (String) -> Boolean = ::defaultRunAsRoot

    internal fun buildAcquireShellCommand(
        lockName: String = LOCK_NAME,
        timeoutNs: Long = DEFAULT_TIMEOUT_NS,
    ): String =
        "if [ -e $WAKE_LOCK_PATH ]; then " +
            "printf '%s %s\\n' '$lockName' '$timeoutNs' > $WAKE_LOCK_PATH 2>/dev/null || " +
            "printf '%s\\n' '$lockName' > $WAKE_LOCK_PATH; " +
            "fi"

    internal fun buildReleaseShellCommand(lockName: String = LOCK_NAME): String =
        "if [ -e $WAKE_UNLOCK_PATH ]; then " +
            "printf '%s\\n' '$lockName' > $WAKE_UNLOCK_PATH 2>/dev/null || true; " +
            "fi"

    /**
     * Requests the kernel wake lock to be held ([held] = true) or released ([held] = false).
     * Non-blocking: all `su` I/O is serialized on a single daemon thread.
     */
    fun setHeld(held: Boolean) {
        val shouldDispatch: Boolean
        synchronized(stateLock) {
            if (held == desiredHeld && (!held || kernelHeld)) {
                return
            }
            desiredHeld = held
            cancelRenewLocked()
            if (held) {
                val now = nowMsProvider()
                if (now < rootRetryAfterMs) {
                    return
                }
                shouldDispatch = true
            } else {
                shouldDispatch = kernelHeld || everAttempted
            }
        }
        if (!shouldDispatch) return
        executor.execute {
            if (held) {
                acquireOnWorker()
            } else {
                releaseOnWorker()
            }
        }
    }

    /**
     * Best-effort cleanup of any stale [LOCK_NAME] left by a crashed previous process instance.
     * Safe to invoke during cold startup; skipped if a lock is already desired or no `su` exists.
     */
    fun clearStaleLockAsync() {
        synchronized(stateLock) {
            if (desiredHeld) return
            if (nowMsProvider() < rootRetryAfterMs) return
        }
        executor.execute {
            val skip = synchronized(stateLock) { desiredHeld }
            if (skip) return@execute
            if (!rootAvailableProvider()) return@execute
            runCatching { commandRunner(buildReleaseShellCommand()) }
        }
    }

    /**
     * Synchronous release intended for `Service.onDestroy` / `Service.onTaskRemoved` where Android
     * may kill the process immediately after the callback returns.
     */
    fun releaseSync() {
        val mustUnlock: Boolean
        synchronized(stateLock) {
            desiredHeld = false
            cancelRenewLocked()
            mustUnlock = kernelHeld || everAttempted
            kernelHeld = false
        }
        if (!mustUnlock) return
        if (!rootAvailableProvider()) return
        runCatching { commandRunner(buildReleaseShellCommand()) }
    }

    private fun acquireOnWorker() {
        synchronized(stateLock) {
            if (!desiredHeld) return
            if (nowMsProvider() < rootRetryAfterMs) return
        }
        if (!rootAvailableProvider()) {
            synchronized(stateLock) {
                rootRetryAfterMs = nowMsProvider() + ROOT_RETRY_COOLDOWN_MS
            }
            return
        }
        synchronized(stateLock) {
            everAttempted = true
        }
        val ok = runCatching { commandRunner(buildAcquireShellCommand()) }.getOrDefault(false)
        synchronized(stateLock) {
            if (!desiredHeld) {
                // Released while acquire was in flight; ensure the kernel does not stay locked.
                if (ok) {
                    runCatching { commandRunner(buildReleaseShellCommand()) }
                }
                kernelHeld = false
                cancelRenewLocked()
                return
            }
            if (ok) {
                kernelHeld = true
                rootRetryAfterMs = 0L
                scheduleRenewLocked()
            } else {
                kernelHeld = false
                rootRetryAfterMs = nowMsProvider() + ROOT_RETRY_COOLDOWN_MS
            }
        }
    }

    private fun releaseOnWorker() {
        synchronized(stateLock) {
            if (desiredHeld) return
            cancelRenewLocked()
            if (!kernelHeld && !everAttempted) return
            kernelHeld = false
        }
        if (!rootAvailableProvider()) return
        runCatching { commandRunner(buildReleaseShellCommand()) }
    }

    private fun scheduleRenewLocked() {
        cancelRenewLocked()
        renewTask = executor.schedule(
            {
                val stillWanted = synchronized(stateLock) { desiredHeld }
                if (stillWanted) {
                    acquireOnWorker()
                }
            },
            RENEW_INTERVAL_MS,
            TimeUnit.MILLISECONDS,
        )
    }

    private fun cancelRenewLocked() {
        renewTask?.cancel(false)
        renewTask = null
    }

    private fun defaultRunAsRoot(shellCommand: String): Boolean {
        val su = DroidspacesRuntime.findSuBinary()
        var proc: Process? = null
        return try {
            proc = ProcessBuilder(su, "-c", shellCommand)
                .redirectErrorStream(true)
                .start()
            runCatching { proc.outputStream.close() }
            val finished = proc.waitFor(COMMAND_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            if (!finished) {
                proc.destroyForcibly()
                false
            } else {
                proc.exitValue() == 0
            }
        } catch (_: Throwable) {
            false
        } finally {
            proc?.let {
                runCatching { it.inputStream.close() }
                runCatching { it.errorStream.close() }
            }
        }
    }

    /** Test-only helper to reset singleton state and drain queued work. */
    internal fun resetForTesting() {
        synchronized(stateLock) {
            desiredHeld = false
            kernelHeld = false
            everAttempted = false
            rootRetryAfterMs = 0L
            cancelRenewLocked()
        }
        nowMsProvider = { System.currentTimeMillis() }
        rootAvailableProvider = { RootAccessibilityKeeper.isRootAvailable() }
        commandRunner = ::defaultRunAsRoot
    }

    /** Test-only barrier waiting for previously queued tasks on the worker thread. */
    internal fun flushForTesting() {
        executor.submit {}.get(2, TimeUnit.SECONDS)
    }
}
