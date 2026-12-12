package io.github.kailian5922.agy_go.runtime

import android.content.Context
import android.os.Build
import org.json.JSONObject
import java.io.BufferedReader
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStreamReader
import java.io.RandomAccessFile
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/**
 * Supervises an on-device headless `agy remote-control serve` daemon process directly under
 * Android's foreground service (`AgyService`), bypassing `systemd` which does not exist on
 * Android (neither in Native Bionic nor in PRoot Ubuntu).
 *
 * Important stability & truthfulness invariants:
 *  - Uses the exact same OAuth credential environment as [AgyProcess] (no `GEMINI_FORCE_FILE_STORAGE`
 *    override that could diverge from `agy acp` or trigger UTC+8 `FileKeychain` expiry skew).
 *  - Seeds `cliRemoteControlHostname` in `~/.gemini/config/config.json` (when unset or generic
 *    `localhost`) so the device appears with a clear recognizable name on `antigravity.google.com`.
 *  - Snapshots pre-spawn byte offsets across `~/.gemini/antigravity-cli/log/`, `logs/`, and `cli.log`
 *    so neither newly created `cli-*.log` files nor appended pre-existing log files are ever missed.
 *  - Distinguishes true cloud registration confirmation (e.g. `remote_control_v2.go`
 *    `Connection status: Connected` or direct `/r/...` handoff link) from an alive-but-unconfirmed
 *    process, and detects post-connection drops / zombie auth wipes (`Remote control disabled,
 *    stopping connection`, `Connection loop exited: context canceled`, `Connection status: Disconnected`).
 *  - Never terminates a live daemon process solely on transient startup policy lines; surfaces
 *    diagnostics via [Listener.onWarning] and [Listener.onConnectionChanged] instead.
 */
class AgyRemoteControlProcess(
    private val context: Context,
    private val installer: AgyInstaller,
    private val authConfig: AgyAuthHelper.AuthConfig,
    private val useProot: Boolean,
    private val phoneStorageMounted: Boolean,
    private val extraWorkspaceBinds: List<String>,
    private val initialWorkingDir: String? = null,
    private val useDroidspaces: Boolean = false,
    private val droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(),
    private val listener: Listener,
) {
    interface Listener {
        fun onLog(line: String, stream: String)
        fun onReady(url: String, confirmed: Boolean, deviceName: String?)
        fun onConnectionChanged(confirmed: Boolean, url: String?, deviceName: String?)
        fun onWarning(message: String?)
        fun onExit(code: Int, expected: Boolean, lastError: String?)
    }

    @Volatile private var process: Process? = null
    @Volatile private var stopping = false
    @Volatile private var detectedUrl: String? = null
    @Volatile private var resolvedDeviceName: String? = null
    @Volatile private var lastErrorDetail: String? = null
    @Volatile private var lastStdOutputLine: String? = null
    @Volatile private var confirmedConnected = false
    @Volatile private var pendingPolicyWarning: String? = null
    @Volatile private var lastImmediateWarning: String? = null
    private val readyEmitted = AtomicBoolean(false)

    /** Guards the shared [liveInstances] counter so only the last daemon reaps strays. */
    private val countedAlive = AtomicBoolean(false)

    var executionMode: String = when {
        useDroidspaces -> DroidspacesRuntime.MODE_DROIDSPACES
        useProot -> "proot"
        else -> "native_bionic"
    }
        private set

    fun start() {
        installer.ensureDirectories()
        // Keep settings.json aligned with current authConfig (e.g., clear stale modelProvider).
        runCatching { AgyAuthHelper.applySettings(installer.homeDir, authConfig) }
        val deviceName = runCatching {
            ensureRemoteControlHostname(installer.homeDir, Build.MODEL ?: "")
        }.getOrNull() ?: readRemoteControlHostname(installer.homeDir)
        resolvedDeviceName = deviceName

        val logLocations = candidateLogLocations(installer.homeDir)
        val preExistingOffsets = snapshotLogFileOffsets(logLocations)
        val requestedDir = initialWorkingDir?.trim()?.takeIf { it.startsWith("/") }?.let(::File)
        val startDir = if (requestedDir != null && requestedDir.isDirectory) {
            requestedDir
        } else {
            installer.workspaceDir
        }

        val cmd = buildCommand()
        val pb = ProcessBuilder(cmd).apply {
            directory(startDir)
            val devNull = File("/dev/null")
            if (devNull.exists()) {
                redirectInput(ProcessBuilder.Redirect.from(devNull))
            }
            val env = environment()
            env["HOME"] = installer.homeDir.absolutePath
            env["USER"] = "agy"
            env["SHELL"] = if (executionMode == "proot") "/bin/sh" else "/system/bin/sh"
            env["TMPDIR"] = File(context.cacheDir, "tmp").apply { mkdirs() }.absolutePath
            env["XDG_CONFIG_HOME"] = File(installer.homeDir, ".config").absolutePath
            env["XDG_CACHE_HOME"] = File(installer.homeDir, ".cache").absolutePath
            env["XDG_DATA_HOME"] = File(installer.homeDir, ".local/share").absolutePath
            env["TERM"] = "xterm-256color"
            env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
            env["NO_BROWSER"] = "1"
            val loopbackBypass = AgyProcess.mergeNoProxy(env["NO_PROXY"] ?: env["no_proxy"])
            env["NO_PROXY"] = loopbackBypass
            env["no_proxy"] = loopbackBypass
            if (phoneStorageMounted) {
                env["AGY_PHONE_STORAGE"] =
                    if (executionMode == "proot") PhoneStorage.GUEST_PATH else PhoneStorage.hostRoot()
            }
            val currentPath = env["PATH"] ?: "/system/bin:/system/xbin"
            env["PATH"] = "${installer.binDir.absolutePath}:$currentPath"
            if (executionMode == "proot") {
                AgyProcess.applyProotHostEnvironment(context, installer, env)
            }
            for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                env[k] = v
            }
        }

        val nameLabel = deviceName?.let { ", device=$it" } ?: ""
        listener.onLog(
            "[remote-control] launching ($executionMode$nameLabel, cwd=${startDir.absolutePath}): agy remote-control serve",
            "system",
        )
        val proc = pb.start()
        process = proc
        countedAlive.set(true)
        liveInstances.incrementAndGet()
        runCatching { AppLifetimeWatchdog.arm(context, useDroidspaces, droidspacesConfig) }
        if (!File("/dev/null").exists()) {
            runCatching { proc.outputStream.close() }
        }

        val outThread = thread(name = "agy-rc-stdout", isDaemon = true) {
            pumpStream(proc.inputStream, "rc-stdout")
        }
        val errThread = thread(name = "agy-rc-stderr", isDaemon = true) {
            pumpStream(proc.errorStream, "rc-stderr")
        }
        thread(name = "agy-rc-log-tailer", isDaemon = true) {
            tailDaemonLogLocations(logLocations, preExistingOffsets, proc)
        }
        thread(name = "agy-rc-ready-timer", isDaemon = true) {
            try {
                Thread.sleep(READY_GRACE_MS)
            } catch (_: InterruptedException) {
                return@thread
            }
            if (!stopping && proc.isAlive) {
                if (!confirmedConnected) {
                    emitReadyOnce(confirmed = false)
                    val warningToShow = lastImmediateWarning
                        ?: pendingPolicyWarning
                        ?: UNCONFIRMED_GRACE_WARNING
                    listener.onWarning(warningToShow)
                } else {
                    emitReadyOnce(confirmed = true)
                }
            }
        }
        thread(name = "agy-rc-waiter", isDaemon = true) {
            val code = try {
                proc.waitFor()
            } catch (_: InterruptedException) {
                -1
            }
            val expected = stopping
            runCatching { outThread.join(400) }
            runCatching { errThread.join(400) }
            cleanupProcessOnly()
            val exitReason = lastErrorDetail
                ?: lastStdOutputLine?.takeIf { it.isNotBlank() }
            listener.onExit(code, expected, exitReason)
        }
    }

    fun isAlive(): Boolean = process?.isAlive == true

    /**
     * Stops the supervised daemon.
     *
     * [graceMs] bounds the wait for the wrapper process to die. Keep it short when this is called
     * from [android.app.Service.onDestroy], because Android can reap the app process right after
     * that callback returns and a long wait would be cut off mid-cleanup.
     */
    fun stop(graceMs: Long = 1_500L) {
        stopping = true
        cleanupProcessOnly(graceMs = graceMs)
    }

    private fun buildCommand(): List<String> {
        if (useDroidspaces) {
            executionMode = DroidspacesRuntime.MODE_DROIDSPACES
            DroidspacesRuntime.syncHomeConfigToContainer(
                config = droidspacesConfig,
                homeDir = installer.homeDir,
            )
            val guestEnv = LinkedHashMap<String, String>()
            guestEnv["NO_BROWSER"] = "1"
            if (phoneStorageMounted) {
                guestEnv["AGY_PHONE_STORAGE"] = PhoneStorage.hostRoot()
            }
            for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                guestEnv[k] = v
            }
            return DroidspacesRuntime.buildRunCommand(
                config = droidspacesConfig,
                guestWorkDir = initialWorkingDir,
                guestEnv = guestEnv,
                forwardStdin = false,
                guestArgs = listOf(
                    droidspacesConfig.effectiveAgyPath,
                    "remote-control",
                    "serve",
                ),
            )
        }
        if (useProot && installer.isProotAvailable()) {
            executionMode = "proot"
            val guestCwd = AgyProcess.resolveProotGuestWorkdir(
                requestedDir = initialWorkingDir,
                homeDir = installer.homeDir,
                phoneStorageMounted = phoneStorageMounted,
            )
            val extraGuestEnv = buildList {
                add("NO_BROWSER=1")
                for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                    add("$k=$v")
                }
            }
            return AgyProcess.buildProotCommand(
                installer = installer,
                guestWorkDir = guestCwd,
                phoneStorageMounted = phoneStorageMounted,
                extraWorkspaceBinds = extraWorkspaceBinds,
                guestEnv = extraGuestEnv,
                guestArgs = listOf(
                    installer.resolveProotAgyGuestPath(),
                    "remote-control",
                    "serve",
                ),
            )
        }
        executionMode = "native_bionic"
        return listOf(
            installer.agyBinary.absolutePath,
            "remote-control",
            "serve",
        )
    }

    private fun pumpStream(stream: java.io.InputStream, label: String) {
        try {
            BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { reader ->
                while (true) {
                    val line = reader.readLine() ?: break
                    handleLine(line, label, fromStdio = true, daemonLineIndex = 0)
                }
            }
        } catch (_: Exception) {
            // Stream closed on process exit/stop.
        }
    }

    private fun tailDaemonLogLocations(
        logLocations: List<File>,
        preExistingOffsets: Map<String, Long>,
        proc: Process,
    ) {
        val trackedOffsets = preExistingOffsets.toMutableMap()
        val lineBuf = ByteArrayOutputStream(512)
        val readBuf = ByteArray(16384)
        var activeFile: File? = null
        var activeIsPreExisting = false
        var lineTruncated = false
        var daemonLinesSeen = 0

        fun drainFile(file: File): Boolean {
            var readAny = false
            val path = file.absolutePath
            try {
                if (!file.exists()) return false
                var offset = trackedOffsets[path] ?: 0L
                val fileLen = file.length()
                if (fileLen < offset) {
                    offset = 0L
                    lineBuf.reset()
                    lineTruncated = false
                }
                if (fileLen > offset) {
                    RandomAccessFile(file, "r").use { raf ->
                        raf.seek(offset)
                        var remaining = fileLen - offset
                        while (remaining > 0L) {
                            val toRead = remaining.coerceAtMost(readBuf.size.toLong()).toInt()
                            val read = raf.read(readBuf, 0, toRead)
                            if (read <= 0) break
                            readAny = true
                            offset += read
                            remaining -= read
                            for (i in 0 until read) {
                                val b = readBuf[i]
                                if (b == '\n'.code.toByte()) {
                                    val raw = String(lineBuf.toByteArray(), Charsets.UTF_8).trimEnd('\r')
                                    lineBuf.reset()
                                    lineTruncated = false
                                    daemonLinesSeen++
                                    handleLine(
                                        rawLine = raw,
                                        stream = "rc-log",
                                        fromStdio = false,
                                        daemonLineIndex = daemonLinesSeen,
                                    )
                                } else if (!lineTruncated) {
                                    if (lineBuf.size() < MAX_LOG_LINE_BYTES) {
                                        lineBuf.write(b.toInt())
                                    } else {
                                        lineTruncated = true
                                    }
                                }
                            }
                        }
                    }
                    trackedOffsets[path] = offset
                }
            } catch (_: Exception) {
                // Ignore transient rotation / read errors.
            }
            return readAny
        }

        var idleTicks = 0
        while (!stopping && proc.isAlive) {
            val candidates = discoverTailableLogFiles(logLocations, preExistingOffsets, trackedOffsets)
            val best = candidates.firstOrNull()
            if (best != null) {
                val bestIsNew = best.absolutePath !in preExistingOffsets
                val shouldSwitch = activeFile == null ||
                    (!activeFile.exists()) ||
                    (activeIsPreExisting && bestIsNew)
                if (shouldSwitch && best.absolutePath != activeFile?.absolutePath) {
                    activeFile = best
                    activeIsPreExisting = !bestIsNew
                    if (bestIsNew && best.absolutePath !in trackedOffsets) {
                        trackedOffsets[best.absolutePath] = 0L
                    }
                    lineBuf.reset()
                    lineTruncated = false
                }
            }
            val readAny = activeFile?.let(::drainFile) ?: false
            idleTicks = if (readAny) 0 else (idleTicks + 1).coerceAtMost(6)
            val sleepMs = when {
                idleTicks <= 2 -> 350L
                idleTicks <= 4 -> 1000L
                else -> 2000L
            }
            try {
                Thread.sleep(sleepMs)
            } catch (_: InterruptedException) {
                break
            }
        }
        activeFile?.let(::drainFile)
        if (lineBuf.size() > 0) {
            val tail = String(lineBuf.toByteArray(), Charsets.UTF_8).trimEnd('\r')
            daemonLinesSeen++
            handleLine(tail, "rc-log", fromStdio = false, daemonLineIndex = daemonLinesSeen)
        }
    }

    private fun handleLine(
        rawLine: String,
        stream: String,
        fromStdio: Boolean,
        daemonLineIndex: Int,
    ) {
        val trimmed = rawLine.trim()
        if (trimmed.isEmpty()) return
        val redacted = AgyAuthHelper.redactLine(trimmed, authConfig.apiKey)
        if (fromStdio) {
            lastStdOutputLine = redacted
        }
        val forwardStartupLine = !fromStdio && daemonLineIndex in 1..INITIAL_DAEMON_LOG_LINES
        if (fromStdio || forwardStartupLine || shouldForwardDaemonLog(trimmed)) {
            listener.onLog(redacted, stream)
        }

        val parsedHost = extractRemoteControlHostname(trimmed)
        if (parsedHost != null && parsedHost != resolvedDeviceName) {
            resolvedDeviceName = parsedHost
            if (readyEmitted.get()) {
                listener.onConnectionChanged(confirmedConnected, detectedUrl, parsedHost)
            }
        }

        val disconnectMsg = detectRemoteControlDisconnected(trimmed)
        if (disconnectMsg != null) {
            lastErrorDetail = disconnectMsg
            lastImmediateWarning = disconnectMsg
            val wasConfirmed = confirmedConnected
            confirmedConnected = false
            if (wasConfirmed || readyEmitted.get()) {
                listener.onConnectionChanged(false, detectedUrl, resolvedDeviceName)
            }
            listener.onWarning(disconnectMsg)
            return
        }

        val url = extractRemoteControlUrl(trimmed)
        if (url != null) {
            val prev = detectedUrl
            val urlImproved = prev == null || (isDirectSessionUrl(url) && !isDirectSessionUrl(prev))
            if (urlImproved) {
                detectedUrl = url
            }
            val lowerLine = trimmed.lowercase()
            val directConfirmed = isDirectSessionUrl(url) &&
                !lowerLine.contains("error") &&
                !lowerLine.contains("failed")
            if (directConfirmed) {
                val wasConfirmed = confirmedConnected
                confirmedConnected = true
                pendingPolicyWarning = null
                lastImmediateWarning = null
                listener.onWarning(null)
                if (!readyEmitted.get()) {
                    emitReadyOnce(confirmed = true)
                } else if (!wasConfirmed || urlImproved) {
                    listener.onConnectionChanged(true, detectedUrl ?: DEFAULT_WEB_URL, resolvedDeviceName)
                }
            } else if (urlImproved && readyEmitted.get()) {
                listener.onConnectionChanged(confirmedConnected, detectedUrl ?: DEFAULT_WEB_URL, resolvedDeviceName)
            }
        }

        if (detectRemoteControlReady(trimmed)) {
            val wasConfirmed = confirmedConnected
            confirmedConnected = true
            pendingPolicyWarning = null
            lastImmediateWarning = null
            listener.onWarning(null)
            if (!readyEmitted.get()) {
                emitReadyOnce(confirmed = true)
            } else if (!wasConfirmed) {
                listener.onConnectionChanged(true, detectedUrl ?: DEFAULT_WEB_URL, resolvedDeviceName)
            }
            return
        }

        val diagnostic = detectRemoteControlWarning(trimmed, executionMode)
        if (diagnostic != null) {
            lastErrorDetail = diagnostic.message
            if (diagnostic.debounceOnStartup && !confirmedConnected) {
                // Hold transient startup policy warnings until grace window expires.
                pendingPolicyWarning = diagnostic.message
            } else {
                lastImmediateWarning = diagnostic.message
                // Surface non-fatal warning in UI while keeping the daemon process alive.
                listener.onWarning(diagnostic.message)
            }
        }
    }

    private fun emitReadyOnce(confirmed: Boolean) {
        if (readyEmitted.compareAndSet(false, true)) {
            listener.onReady(
                url = detectedUrl ?: DEFAULT_WEB_URL,
                confirmed = confirmed,
                deviceName = resolvedDeviceName,
            )
        }
    }

    private fun cleanupProcessOnly(graceMs: Long = 1_500L) {
        val proc = process
        process = null
        if (proc != null) {
            if (proc.isAlive) {
                proc.destroy()
                try {
                    if (!proc.waitFor(graceMs, TimeUnit.MILLISECONDS)) {
                        proc.destroyForcibly()
                        runCatching { proc.waitFor(500, TimeUnit.MILLISECONDS) }
                    }
                } catch (_: Exception) {
                    proc.destroyForcibly()
                    runCatching { proc.waitFor(500, TimeUnit.MILLISECONDS) }
                }
            }
            runCatching { proc.inputStream.close() }
            runCatching { proc.errorStream.close() }
        }
        killStrayServeProcesses()
    }

    /**
     * Reaps `agy remote-control serve` processes that outlived their wrapper.
     *
     * Killing the [Process] handle only reaches the wrapper we spawned: `su -c "droidspaces … run"`
     * in Droidspaces mode and the `proot` binary in PRoot mode both fork the real `agy` inside the
     * container, so a destroyed wrapper leaves the daemon running (and still bound to the cloud
     * relay) after the app is gone. This runs one kill pass inside the same execution environment
     * the daemon was started in, and only when no other supervised instance is alive so a freshly
     * started daemon is never shot in the back.
     */
    private fun killStrayServeProcesses(timeoutMs: Long = 2_000L) {
        val wasCounted = countedAlive.compareAndSet(true, false)
        val remaining = if (wasCounted) liveInstances.decrementAndGet() else liveInstances.get()
        // A newer daemon is already supervised: never sweep while it is alive.
        if (remaining > 0) return
        for (cmd in strayKillCommands()) {
            runCatching {
                val killer = ProcessBuilder(cmd)
                    .redirectErrorStream(true)
                    .apply {
                        val devNull = File("/dev/null")
                        if (devNull.exists()) {
                            redirectInput(ProcessBuilder.Redirect.from(devNull))
                        }
                    }
                    .start()
                if (!killer.waitFor(timeoutMs, TimeUnit.MILLISECONDS)) {
                    killer.destroyForcibly()
                    runCatching { killer.waitFor(300, TimeUnit.MILLISECONDS) }
                }
                runCatching { killer.inputStream.close() }
                runCatching { killer.errorStream.close() }
            }
        }
    }

    internal fun strayKillCommands(): List<List<String>> = buildList {
        runCatching {
            when (executionMode) {
                DroidspacesRuntime.MODE_DROIDSPACES -> add(
                    DroidspacesRuntime.buildRunCommand(
                        config = droidspacesConfig,
                        guestArgs = strayKillGuestArgs(),
                        forwardStdin = false,
                    ),
                )
                "proot" -> add(
                    AgyProcess.buildProotCommand(
                        installer = installer,
                        guestWorkDir = "/root",
                        phoneStorageMounted = phoneStorageMounted,
                        guestArgs = strayKillGuestArgs(),
                    ),
                )
                else -> add(buildNativeStrayKillCommand())
            }
        }.onFailure {
            // Fall back to the host-namespace sweep when the guest command cannot be assembled.
            add(buildNativeStrayKillCommand())
        }
    }

    internal data class DiagnosticWarning(
        val message: String,
        val debounceOnStartup: Boolean = false,
    )

    companion object {
        const val DEFAULT_WEB_URL = "https://antigravity.google.com"
        private const val CLI_CONFIG_REL_PATH = ".gemini/config/config.json"
        private const val CLI_LOG_DIR_REL_PATH = ".gemini/antigravity-cli/log"
        private const val CLI_LOGS_ALT_DIR_REL_PATH = ".gemini/antigravity-cli/logs"
        private const val CLI_ROOT_DIR_REL_PATH = ".gemini/antigravity-cli"
        private const val READY_GRACE_MS = 9000L
        private const val INITIAL_DAEMON_LOG_LINES = 15
        private const val MAX_LOG_LINE_BYTES = 16384
        private const val UNCONFIRMED_GRACE_WARNING =
            "隧道进程已运行，但 9 秒内尚未收到云端注册确认。请展开下方「隧道日志」检查登录或网络状态，或点击「重启隧道」重试。"

        /**
         * argv pattern of the supervised daemon. `/proc/<pid>/cmdline` stores argv NUL-separated,
         * and `pkill -f` flattens it back to spaces, so this single string matches the guest process
         * without ever matching the `su` / `droidspaces` / `proot` wrapper we spawned.
         */
        internal const val REMOTE_CONTROL_PATTERN = "remote-control serve"

        /** Live [AgyRemoteControlProcess] instances; only the last one reaps stray daemons. */
        private val liveInstances = AtomicInteger(0)

        internal fun strayKillGuestArgs(): List<String> =
            listOf("pkill", "-9", "-f", REMOTE_CONTROL_PATTERN)

        internal fun buildNativeStrayKillCommand(shellPath: String = "/system/bin/sh"): List<String> =
            listOf(shellPath, "-c", NATIVE_STRAY_KILL_SCRIPT)

        /**
         * Toybox only ships `pkill` on some Android builds, so native mode sweeps `/proc` directly:
         * flatten every cmdline and kill whatever still carries the daemon argv.
         */
        private const val NATIVE_STRAY_KILL_SCRIPT = "SELF=\$\$; " +
            "for d in /proc/[0-9]*; do " +
            "pid=\${d#/proc/}; " +
            "[ \"\$pid\" = \"\$SELF\" ] && continue; " +
            "c=\$(tr '\\0' ' ' < \"\$d/cmdline\" 2>/dev/null); " +
            "case \"\$c\" in *remote-control*serve*) kill -9 \"\$pid\" 2>/dev/null ;; esac; " +
            "done; true"

        private val ANSI_ESCAPE_REGEX = Regex("\\u001B\\[[;\\d]*[ -/]*[@-~]")
        private val DIRECT_RC_URL_REGEX = Regex("https://antigravity\\.google\\.com/r/[^\\s\"'<>`]+")
        private val ANY_RC_URL_REGEX = Regex("https://antigravity\\.google\\.com(?:/[^\\s\"'<>`]*)?")
        private val HOSTNAME_LOG_REGEX = Regex(
            "(?:hostname|instance\\s+name)\\s*[:=]\\s*\"?([A-Za-z0-9][A-Za-z0-9._-]{1,62})\"?",
            RegexOption.IGNORE_CASE,
        )
        private val GLOG_WARN_ERR_PREFIX = Regex("^[EWF]\\d{4}\\s+\\d{2}:\\d{2}:\\d{2}")

        internal fun configFile(homeDir: File): File = File(homeDir, CLI_CONFIG_REL_PATH)

        internal fun sanitizeHostnameSuffix(rawModel: String): String {
            val collapsed = rawModel.trim()
                .replace(Regex("[^A-Za-z0-9]+"), "-")
                .trim('-')
            return collapsed.take(22).trimEnd('-')
        }

        internal fun readRemoteControlHostname(homeDir: File): String? {
            val file = configFile(homeDir)
            if (!file.isFile) return null
            return try {
                val value = JSONObject(file.readText()).optString("cliRemoteControlHostname", "").trim()
                value.takeIf { it.isNotEmpty() }
            } catch (_: Exception) {
                null
            }
        }

        /**
         * Ensures `~/.gemini/config/config.json` has a recognizable `cliRemoteControlHostname`
         * instead of Android's generic `localhost` (which renders truncated as `loc...` in the
         * official web UI). Preserves all existing keys and user-customized hostnames.
         */
        internal fun ensureRemoteControlHostname(homeDir: File, deviceModel: String): String {
            val file = configFile(homeDir)
            val json = if (file.isFile) {
                try {
                    JSONObject(file.readText())
                } catch (_: Exception) {
                    // Never clobber a corrupted/non-JSON config file; fall back without writing.
                    return buildDefaultHostname(deviceModel)
                }
            } else {
                JSONObject()
            }

            val existing = json.optString("cliRemoteControlHostname", "").trim()
            if (existing.isNotEmpty() &&
                !existing.equals("localhost", ignoreCase = true) &&
                !existing.equals("localhost.localdomain", ignoreCase = true)
            ) {
                return existing
            }

            val generated = buildDefaultHostname(deviceModel)
            json.put("cliRemoteControlHostname", generated)
            writeJsonAtomic(file, json)
            return generated
        }

        private fun buildDefaultHostname(deviceModel: String): String {
            val suffix = sanitizeHostnameSuffix(deviceModel)
            return if (suffix.isNotEmpty()) "AGY-Go-$suffix" else "AGY-Go-Android"
        }

        private fun writeJsonAtomic(file: File, json: JSONObject) {
            val parent = file.parentFile ?: return
            parent.mkdirs()
            val tmp = File.createTempFile(".config.", ".tmp", parent)
            try {
                tmp.writeText(json.toString(2))
                tmp.setReadable(false, false)
                tmp.setReadable(true, true)
                tmp.setWritable(false, false)
                tmp.setWritable(true, true)
                if (!tmp.renameTo(file)) {
                    tmp.copyTo(file, overwrite = true)
                    file.setReadable(false, false)
                    file.setReadable(true, true)
                    file.setWritable(false, false)
                    file.setWritable(true, true)
                    tmp.delete()
                }
            } catch (t: Throwable) {
                tmp.delete()
                throw t
            }
        }

        internal fun candidateLogLocations(homeDir: File): List<File> = listOf(
            File(homeDir, CLI_LOG_DIR_REL_PATH),
            File(homeDir, CLI_LOGS_ALT_DIR_REL_PATH),
            File(homeDir, CLI_ROOT_DIR_REL_PATH),
        )

        private fun isCandidateDaemonLogFile(file: File): Boolean =
            file.isFile &&
                file.name.endsWith(".log", ignoreCase = true) &&
                !file.name.contains("acp", ignoreCase = true)

        internal fun snapshotLogFileOffsets(logLocations: List<File>): Map<String, Long> {
            val snapshot = LinkedHashMap<String, Long>()
            for (dir in logLocations) {
                if (!dir.isDirectory) continue
                val files = dir.listFiles() ?: continue
                for (f in files) {
                    if (isCandidateDaemonLogFile(f)) {
                        snapshot[f.absolutePath] = f.length()
                    }
                }
            }
            return snapshot
        }

        /**
         * Returns non-ACP `.log` files that were either created after launch (preferred) OR
         * existed before launch and have grown past their tracked byte offset.
         */
        internal fun discoverTailableLogFiles(
            logLocations: List<File>,
            preExistingOffsets: Map<String, Long>,
            trackedOffsets: Map<String, Long>,
        ): List<File> {
            val newFiles = ArrayList<File>()
            val grownFiles = ArrayList<File>()
            val seen = HashSet<String>()
            for (dir in logLocations) {
                if (!dir.isDirectory) continue
                val files = dir.listFiles() ?: continue
                for (f in files) {
                    if (!isCandidateDaemonLogFile(f)) continue
                    val path = f.absolutePath
                    if (!seen.add(path)) continue
                    if (path !in preExistingOffsets) {
                        newFiles.add(f)
                    } else {
                        val baseOffset = trackedOffsets[path] ?: preExistingOffsets[path] ?: Long.MAX_VALUE
                        if (f.length() > baseOffset) {
                            grownFiles.add(f)
                        }
                    }
                }
            }
            newFiles.sortByDescending { it.lastModified() }
            grownFiles.sortByDescending { it.lastModified() }
            return newFiles + grownFiles
        }

        internal fun isDirectSessionUrl(url: String): Boolean =
            url.startsWith("https://antigravity.google.com/r/")

        internal fun extractRemoteControlUrl(rawLine: String): String? {
            val cleaned = ANSI_ESCAPE_REGEX.replace(rawLine, "")
            val direct = DIRECT_RC_URL_REGEX.find(cleaned)?.value
                ?.trimEnd('.', ',', ';', ')', ']', '}')
            if (!direct.isNullOrEmpty()) return direct
            val generic = ANY_RC_URL_REGEX.find(cleaned)?.value
                ?.trimEnd('.', ',', ';', ')', ']', '}')
            return generic?.takeIf { it.isNotEmpty() }
        }

        internal fun extractRemoteControlHostname(rawLine: String): String? {
            val cleaned = ANSI_ESCAPE_REGEX.replace(rawLine, "")
            val match = HOSTNAME_LOG_REGEX.find(cleaned) ?: return null
            val candidate = match.groupValues[1].trim()
            if (candidate.equals("localhost", ignoreCase = true) ||
                candidate.equals("unknown", ignoreCase = true) ||
                candidate.equals("none", ignoreCase = true)
            ) {
                return null
            }
            return candidate
        }

        internal fun detectRemoteControlDisconnected(rawLine: String): String? {
            val lower = ANSI_ESCAPE_REGEX.replace(rawLine, "").lowercase()
            if (lower.contains("session toggle is off") ||
                lower.contains("cli launched without --remote-control")
            ) {
                return null
            }
            return when {
                lower.contains("remote control disabled, stopping connection") ||
                    lower.contains("connection loop exited: context canceled") ->
                    "远程隧道连接已停止（CLI 进入离线状态，可能因令牌刷新或网络切换导致），请点击「重启隧道」重新上线。"

                lower.contains("connection status: disconnected") ->
                    "远程隧道已与云端断开，正在等待重连（如网页仍未看到本机，请点击「重启隧道」）。"

                lower.contains("reconnection attempt") && lower.contains("failed") ->
                    "远程隧道重连 Google 云端失败，请检查网络连接或代理后点击「重启隧道」。"

                lower.contains("auth mode is unspecified") ||
                    (lower.contains("singleflight refresh failed") && lower.contains("not logged")) ->
                    "OAuth 登录态刷新异常导致隧道离线，请点击「重启隧道」或前往「本机引擎」重新登录 Google 账号。"

                else -> null
            }
        }

        internal fun detectRemoteControlWarning(
            rawLine: String,
            executionMode: String = "native_bionic",
        ): DiagnosticWarning? {
            val lower = ANSI_ESCAPE_REGEX.replace(rawLine, "").lowercase()
            // Ignore lines from ordinary non-RC CLI invocations if ever seen.
            if (lower.contains("session toggle is off") ||
                lower.contains("cli launched without --remote-control")
            ) {
                return null
            }
            return when {
                lower.contains("netlinkrib") && lower.contains("permission denied") -> {
                    val prootHint = if (executionMode == "proot") {
                        "（当前为 PRoot 模式，建议在「本机引擎」切换为原生 Android 模式 v1.5.21+）"
                    } else {
                        "（已在 v1.5.21 修复，请在「本机引擎」升级 CLI）"
                    }
                    DiagnosticWarning(
                        message = "检测到当前 agy CLI 触发 Android netlinkrib 断连（上游问题 #2041）$prootHint。",
                        debounceOnStartup = false,
                    )
                }

                lower.contains("not signed in") ||
                    lower.contains("not logged into antigravity") ||
                    lower.contains("you are not logged in") ||
                    lower.contains("no oauth token") ->
                    DiagnosticWarning(
                        message = "本机 agy 尚未登录 Google 账号，请先在「本机引擎」完成 Google 登录。",
                        debounceOnStartup = false,
                    )

                lower.contains("unauthenticated") ||
                    lower.contains("invalid authentication credentials") ||
                    (lower.contains("http") && lower.contains("401")) ->
                    DiagnosticWarning(
                        message = "本机 Google OAuth 认证已失效（HTTP 401），请点击「重启隧道」或前往「本机引擎」重新登录。",
                        debounceOnStartup = false,
                    )

                lower.contains("dial tcp") &&
                    (
                        lower.contains("no such host") ||
                            lower.contains("connection refused") ||
                            lower.contains("i/o timeout") ||
                            lower.contains("network is unreachable")
                        ) ->
                    DiagnosticWarning(
                        message = "本机 agy 无法连接 Google 云端服务（DNS/网络异常），请检查网络或代理设置后点击「重启隧道」。",
                        debounceOnStartup = false,
                    )

                (lower.contains("x509:") || lower.contains("certificate")) &&
                    (lower.contains("unknown authority") || lower.contains("failed to verify")) ->
                    DiagnosticWarning(
                        message = "TLS 证书校验失败，请检查系统时间或代理证书配置。",
                        debounceOnStartup = false,
                    )

                lower.contains("remotecontrolenabled value: false") ||
                    lower.contains("remote-control-setting-enabled") ||
                    lower.contains("staying disconnected") ||
                    lower.contains("not enabled for the account") ||
                    lower.contains("remote control is not enabled") ||
                    lower.contains("remote control is disabled") ->
                    DiagnosticWarning(
                        message = "当前 Google 账号暂未开通 Antigravity Remote Control 权限（部分企业/Workspace 账号默认关闭）。",
                        debounceOnStartup = true,
                    )

                lower.contains("gemini_api_key") &&
                    (lower.contains("not supported") || lower.contains("unsupported") || lower.contains("cannot")) ->
                    DiagnosticWarning(
                        message = "Remote Control 仅支持 Google 账号登录，不支持仅 API Key 模式。",
                        debounceOnStartup = false,
                    )

                lower.contains("unknown command") && lower.contains("remote-control") ->
                    DiagnosticWarning(
                        message = "当前安装的 agy CLI 版本暂不支持 remote-control，请在「本机引擎」更新到最新版本。",
                        debounceOnStartup = false,
                    )

                else -> null
            }
        }

        internal fun detectRemoteControlReady(rawLine: String): Boolean {
            val lower = ANSI_ESCAPE_REGEX.replace(rawLine, "").lowercase()
            if (lower.contains("disconnected") ||
                lower.contains("not connected") ||
                lower.contains("false") ||
                lower.contains("failed") ||
                lower.contains("stopping connection") ||
                lower.contains("loop exited") ||
                lower.contains("reconnection attempt")
            ) {
                return false
            }
            if (lower.contains("connection status: connected") ||
                lower.contains("upgraded to authenticated webrtc datachannel") ||
                lower.contains("remote control on for this session")
            ) {
                return true
            }
            val isRemoteControlTag = lower.contains("[remotecontrol]") ||
                lower.contains("[remote-control") ||
                lower.contains("remote_control_v2")
            return isRemoteControlTag &&
                (
                    lower.contains("connected") ||
                        lower.contains("registered") ||
                        lower.contains("listening") ||
                        lower.contains("signaling") ||
                        lower.contains("remotecontrolenabled value: true")
                    )
        }

        internal fun shouldForwardDaemonLog(rawLine: String): Boolean {
            val trimmed = rawLine.trim()
            if (GLOG_WARN_ERR_PREFIX.containsMatchIn(trimmed)) {
                return true
            }
            val lower = trimmed.lowercase()
            return lower.contains("remotecontrol") ||
                lower.contains("remote-control") ||
                lower.contains("remote_control") ||
                lower.contains("connection status:") ||
                lower.contains("connection loop") ||
                lower.contains("reconnection attempt") ||
                lower.contains("antigravity.google.com") ||
                lower.contains("headless auth") ||
                lower.contains("auth-status") ||
                lower.contains("authprovider") ||
                lower.contains("composite_token_storage") ||
                lower.contains("keyring") ||
                lower.contains("token refreshed") ||
                lower.contains("loadcodeassist") ||
                lower.contains("mesh_routing") ||
                lower.contains("webchannel") ||
                lower.contains("netlinkrib") ||
                lower.contains("handleincominghandshake") ||
                lower.contains("webrtc datachannel") ||
                lower.contains("hostname") ||
                lower.contains("instance name") ||
                lower.contains("not signed in") ||
                lower.contains("not logged") ||
                lower.contains("unauthenticated") ||
                lower.contains("dial tcp") ||
                lower.contains("no such host") ||
                lower.contains("x509:") ||
                lower.contains("error") ||
                lower.contains("warn") ||
                lower.contains("fatal")
        }
    }
}

