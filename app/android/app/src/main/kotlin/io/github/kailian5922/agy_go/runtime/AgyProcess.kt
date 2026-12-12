package io.github.kailian5922.agy_go.runtime

import android.content.Context
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.io.RandomAccessFile
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.ArrayDeque
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Semaphore
import kotlin.concurrent.thread

/**
 * Spawns the on-device `agy acp` process (Native Android Bionic by default, or optional PRoot Linux)
 * and bridges its stdin/stdout NDJSON stream to a token-authenticated loopback TCP socket.
 *
 * Workspace & phone storage mounting mirrors DSH Go:
 * - Native Bionic mode: `HOME` is `filesDir/runtime/home`, default workspace is `HOME/workspace`,
 *   and when phone storage is enabled & granted, `HOME/手机存储 -> /storage/emulated/0` is synced
 *   and `agy` can directly operate on any workspace path passed via ACP `cwd`.
 * - PRoot Linux mode: passes `-b /storage/emulated/0:/sdcard -b /storage` plus extra registered
 *   workspace binds before `/usr/bin/env`, and syncs `/root/手机存储 -> /sdcard`.
 */
class AgyProcess(
    private val context: Context,
    private val installer: AgyInstaller,
    private val authConfig: AgyAuthHelper.AuthConfig,
    private val executionPolicy: AgyAuthHelper.ExecutionPolicy,
    private val useProot: Boolean,
    private val phoneStorageMounted: Boolean,
    private val extraWorkspaceBinds: List<String>,
    private val phoneControlEnabled: Boolean,
    private val initialWorkingDir: String? = null,
    private val useDroidspaces: Boolean = false,
    private val droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(),
    private val listener: Listener,
) {
    interface Listener {
        fun onLog(line: String, stream: String)
        fun onReady(port: Int, token: String, executionMode: String)
        fun onOAuthUrl(url: String)
        fun onExit(code: Int, expected: Boolean)
    }

    @Volatile private var process: Process? = null
    @Volatile private var serverSocket: ServerSocket? = null
    @Volatile private var activeClient: Socket? = null
    @Volatile private var activeClientWriter: BufferedWriter? = null
    @Volatile private var processStdin: BufferedWriter? = null
    @Volatile private var stdoutThread: Thread? = null
    @Volatile private var stderrThread: Thread? = null
    @Volatile private var stopping = false

    val sessionToken: String = generateToken()
    var listenPort: Int = -1
        private set
    var executionMode: String = when {
        useDroidspaces -> DroidspacesRuntime.MODE_DROIDSPACES
        useProot -> "proot"
        else -> "native_bionic"
    }
        private set

    private val clientLock = Any()
    private val pendingFrames = ArrayDeque<String>()
    private var pendingFrameBytes: Int = 0
    private val trackedSockets = ConcurrentHashMap.newKeySet<Socket>()
    private val handshakeSlots = Semaphore(MAX_CONCURRENT_HANDSHAKES)

    fun start() {
        installer.ensureDirectories()
        AgyAuthHelper.applySettings(installer.homeDir, authConfig, executionPolicy)
        PhoneStorage.syncShortcuts(installer.homeDir, installer.prootRootfsDir, phoneStorageMounted)
        GuestWorkspaceSetup.writeInstructions(
            homeDir = installer.homeDir,
            workspaceDir = installer.workspaceDir,
            useProot = !useDroidspaces && useProot && installer.isProotAvailable(),
            phoneStorageMounted = phoneStorageMounted,
            phoneControlEnabled = phoneControlEnabled,
            useDroidspaces = useDroidspaces,
            droidspacesContainer = if (useDroidspaces) droidspacesConfig.effectiveContainerName else null,
        )
        if (useDroidspaces) {
            DroidspacesRuntime.syncHomeConfigToContainer(
                config = droidspacesConfig,
                homeDir = installer.homeDir,
                onLog = { msg -> listener.onLog(msg, "system") },
            )
        }

        val acpLogFile = File(installer.homeDir, ACP_LOG_REL_PATH).apply {
            parentFile?.mkdirs()
            runCatching { writeText("") }
        }

        val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        serverSocket = server
        listenPort = server.localPort

        try {
            val requestedDir = initialWorkingDir?.trim()?.takeIf { it.startsWith("/") }?.let(::File)
            val startDir = if (requestedDir != null && requestedDir.isDirectory) {
                requestedDir
            } else {
                installer.workspaceDir
            }

            val cmd = buildCommand(acpLogFile)
            val pb = ProcessBuilder(cmd).apply {
                directory(startDir)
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
                val loopbackBypass = mergeNoProxy(env["NO_PROXY"] ?: env["no_proxy"])
                env["NO_PROXY"] = loopbackBypass
                env["no_proxy"] = loopbackBypass
                if (phoneStorageMounted) {
                    env["AGY_PHONE_STORAGE"] = if (executionMode == "proot") PhoneStorage.GUEST_PATH else PhoneStorage.hostRoot()
                }
                val currentPath = env["PATH"] ?: "/system/bin:/system/xbin"
                env["PATH"] = "${installer.binDir.absolutePath}:$currentPath"
                if (executionMode == "proot") {
                    applyProotHostEnvironment(context, installer, env)
                }
                for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                    env[k] = v
                }
            }

            val redactedCmd = cmd.joinToString(" ") { arg ->
                if (arg.startsWith("GEMINI_API_KEY=") || arg.startsWith("GOOGLE_API_KEY=")) {
                    "${arg.substringBefore('=')}=***"
                } else {
                    arg
                }
            }
            listener.onLog(
                AgyAuthHelper.redactLine(
                    "[runtime] launching ($executionMode, cwd=${startDir.absolutePath}, storage=${if (phoneStorageMounted) "mounted" else "isolated"}, policy=${executionPolicy.toolPermission}): $redactedCmd",
                    authConfig.apiKey,
                ),
                "system",
            )
            val proc = pb.start()
            process = proc
            runCatching { AppLifetimeWatchdog.arm(context, useDroidspaces, droidspacesConfig) }
            processStdin = BufferedWriter(OutputStreamWriter(proc.outputStream, Charsets.UTF_8))

            // Pump agy acp stdout (JSON-RPC frames) -> currently attached Flutter loopback client.
            val outThread = thread(name = "agy-stdout", isDaemon = true) {
                try {
                    BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).use { reader ->
                        while (true) {
                            val line = reader.readLine() ?: break
                            val trimmed = line.trim()
                            if (trimmed.isEmpty()) continue
                            if (trimmed.startsWith("{")) {
                                forwardToClient(trimmed)
                            } else {
                                detectOAuthUrl(trimmed)
                                listener.onLog(AgyAuthHelper.redactLine(line, authConfig.apiKey), "stdout")
                            }
                        }
                    }
                } catch (e: Exception) {
                    if (!stopping) {
                        listener.onLog("[runtime] stdout pump ended: ${e.message}", "system")
                    }
                }
            }
            stdoutThread = outThread

            // Pump agy acp stderr -> redacted logs + OAuth URL detection.
            val errThread = thread(name = "agy-stderr", isDaemon = true) {
                try {
                    BufferedReader(InputStreamReader(proc.errorStream, Charsets.UTF_8)).use { reader ->
                        while (true) {
                            val line = reader.readLine() ?: break
                            detectOAuthUrl(line)
                            listener.onLog(AgyAuthHelper.redactLine(line, authConfig.apiKey), "stderr")
                        }
                    }
                } catch (e: Exception) {
                    if (!stopping) {
                        listener.onLog("[runtime] stderr pump ended: ${e.message}", "system")
                    }
                }
            }
            stderrThread = errThread

            // Tail `agy acp --log-file`: `agy acp` redirects its internal diagnostic logs
            // away from stderr so retries (429/503/network reset), compaction, and trajectory
            // state transitions are only visible via the log file.
            thread(name = "agy-log-tailer", isDaemon = true) {
                tailAcpLogFile(acpLogFile, proc)
            }

            // Accept loopback TCP connections from Flutter with token verification.
            thread(name = "agy-bridge-accept", isDaemon = true) {
                while (!stopping && !server.isClosed) {
                    val client = try {
                        server.accept()
                    } catch (_: Exception) {
                        break
                    }
                    if (!handshakeSlots.tryAcquire()) {
                        try {
                            client.close()
                        } catch (_: Exception) {}
                        continue
                    }
                    handleClientConnection(client)
                }
            }

            // Wait for child process exit.
            thread(name = "agy-waiter", isDaemon = true) {
                val code = try {
                    proc.waitFor()
                } catch (_: InterruptedException) {
                    -1
                }
                val expected = stopping
                // Give stdout/stderr pumps a brief window to flush final frames & crash diagnostics
                // before tearing down sockets and pipes.
                runCatching { outThread.join(500) }
                runCatching { errThread.join(500) }
                cleanupResources()
                listener.onExit(code, expected)
            }

            listener.onReady(listenPort, sessionToken, executionMode)
        } catch (t: Throwable) {
            cleanupResources()
            throw t
        }
    }

    fun isAlive(): Boolean = process?.isAlive == true

    fun stop(graceMs: Long = 2_000L) {
        stopping = true
        cleanupResources(graceMs)
    }

    private fun buildAcpArgs(logFilePath: String): List<String> {
        // Never pass global `--add-dir` here: each ACP conversation specifies its own `cwd`
        // (and optional per-session additionalDirectories via `/add-dir`), keeping workspaces isolated.
        val args = ArrayList<String>()
        args.add("acp")
        args.add("--log-file")
        args.add(logFilePath)
        if (executionPolicy.skipPermissions) {
            args.add("--dangerously-skip-permissions")
        }
        return args
    }

    private fun buildCommand(acpLogFile: File): List<String> {
        if (useDroidspaces) {
            executionMode = DroidspacesRuntime.MODE_DROIDSPACES
            val guestEnv = LinkedHashMap<String, String>()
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
                forwardStdin = true,
                guestArgs = buildList {
                    add(droidspacesConfig.effectiveAgyPath)
                    addAll(buildAcpArgs(DroidspacesRuntime.CONTAINER_ACP_LOG_PATH))
                },
            )
        }
        if (useProot && installer.isProotAvailable()) {
            executionMode = "proot"
            val guestCwd = resolveProotGuestWorkdir(
                requestedDir = initialWorkingDir,
                homeDir = installer.homeDir,
                phoneStorageMounted = phoneStorageMounted,
            )
            val extraGuestEnv = buildList {
                for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                    add("$k=$v")
                }
            }
            return buildProotCommand(
                installer = installer,
                guestWorkDir = guestCwd,
                phoneStorageMounted = phoneStorageMounted,
                extraWorkspaceBinds = extraWorkspaceBinds,
                guestEnv = extraGuestEnv,
                guestArgs = buildList {
                    add(installer.resolveProotAgyGuestPath())
                    addAll(buildAcpArgs("/root/$ACP_LOG_REL_PATH"))
                },
            )
        }
        executionMode = "native_bionic"
        return buildList {
            add(installer.agyBinary.absolutePath)
            addAll(buildAcpArgs(acpLogFile.absolutePath))
        }
    }

    private fun handleClientConnection(socket: Socket) {
        trackedSockets.add(socket)
        thread(name = "agy-client-reader", isDaemon = true) {
            var slotReleased = false
            fun releaseSlot() {
                if (!slotReleased) {
                    slotReleased = true
                    handshakeSlots.release()
                }
            }
            try {
                socket.tcpNoDelay = true
                socket.keepAlive = true
                socket.soTimeout = AUTH_READ_TIMEOUT_MS
                val input = BufferedInputStream(socket.getInputStream())
                val writer = BufferedWriter(OutputStreamWriter(socket.getOutputStream(), Charsets.UTF_8))

                val firstLine = readBoundedLine(input, MAX_AUTH_LINE_BYTES)
                val authed = try {
                    if (firstLine == null) {
                        false
                    } else {
                        val provided = JSONObject(firstLine).optString("auth", "")
                        MessageDigest.isEqual(
                            provided.toByteArray(Charsets.UTF_8),
                            sessionToken.toByteArray(Charsets.UTF_8),
                        )
                    }
                } catch (_: Exception) {
                    false
                }

                if (!authed) {
                    writer.write("{\"ok\":false,\"error\":\"unauthorized\"}\n")
                    writer.flush()
                    socket.close()
                    return@thread
                }

                // Clear handshake timeout once authenticated; release handshake slot.
                socket.soTimeout = 0
                releaseSlot()

                writer.write("{\"ok\":true}\n")
                writer.flush()

                synchronized(clientLock) {
                    try {
                        activeClient?.close()
                    } catch (_: Exception) {}
                    activeClient = socket
                    activeClientWriter = writer
                    // Flush any stdout frames buffered during a brief loopback reconnect.
                    while (pendingFrames.isNotEmpty()) {
                        val queued = pendingFrames.peekFirst() ?: break
                        writer.write(queued)
                        writer.newLine()
                        writer.flush()
                        pendingFrames.removeFirst()
                        pendingFrameBytes = (pendingFrameBytes - queued.length).coerceAtLeast(0)
                    }
                }
                listener.onLog("[bridge] Flutter client attached on 127.0.0.1:$listenPort", "system")

                while (!stopping) {
                    val frame = readBoundedLine(input, MAX_CLIENT_FRAME_BYTES) ?: break
                    val stdin = processStdin ?: break
                    synchronized(stdin) {
                        stdin.write(frame)
                        stdin.newLine()
                        stdin.flush()
                    }
                }
            } catch (_: Exception) {
                // Client detached; keep agy process alive so Flutter can reattach.
            } finally {
                releaseSlot()
                trackedSockets.remove(socket)
                synchronized(clientLock) {
                    if (activeClient === socket) {
                        activeClient = null
                        activeClientWriter = null
                    }
                }
                try {
                    socket.close()
                } catch (_: Exception) {}
            }
        }
    }

    private fun readBoundedLine(input: BufferedInputStream, maxBytes: Int): String? {
        val baos = ByteArrayOutputStream(256)
        while (true) {
            val b = input.read()
            if (b < 0) {
                return if (baos.size() == 0) null else String(baos.toByteArray(), Charsets.UTF_8).trimEnd('\r')
            }
            if (b == '\n'.code) {
                return String(baos.toByteArray(), Charsets.UTF_8).trimEnd('\r')
            }
            if (baos.size() >= maxBytes) {
                return null
            }
            baos.write(b)
        }
    }

    private fun enqueuePendingFrameLocked(line: String) {
        while (pendingFrames.size >= MAX_PENDING_FRAMES ||
            (pendingFrames.isNotEmpty() && pendingFrameBytes + line.length > MAX_PENDING_BYTES)
        ) {
            val dropped = pendingFrames.removeFirst()
            pendingFrameBytes = (pendingFrameBytes - dropped.length).coerceAtLeast(0)
        }
        if (line.length <= MAX_PENDING_BYTES) {
            pendingFrames.addLast(line)
            pendingFrameBytes += line.length
        }
    }

    private fun forwardToClient(line: String) {
        synchronized(clientLock) {
            val writer = activeClientWriter
            if (writer == null) {
                enqueuePendingFrameLocked(line)
                return
            }
            try {
                writer.write(line)
                writer.newLine()
                writer.flush()
            } catch (_: Exception) {
                try {
                    activeClient?.close()
                } catch (_: Exception) {}
                activeClient = null
                activeClientWriter = null
                enqueuePendingFrameLocked(line)
            }
        }
    }

    private fun tailAcpLogFile(logFile: File, proc: Process) {
        var offset = 0L
        val lineBuf = ByteArrayOutputStream(512)
        val readBuf = ByteArray(32768)
        var lineTruncated = false
        var idleTicks = 0

        fun drainOnce(): Boolean {
            var readAny = false
            try {
                if (logFile.exists()) {
                    val fileLen = logFile.length()
                    if (fileLen < offset) {
                        offset = 0L
                        lineBuf.reset()
                        lineTruncated = false
                    }
                    if (fileLen > offset) {
                        RandomAccessFile(logFile, "r").use { raf ->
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
                                        val raw = String(lineBuf.toByteArray(), Charsets.UTF_8)
                                            .trimEnd('\r')
                                        lineBuf.reset()
                                        lineTruncated = false
                                        handleAcpLogLine(raw)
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
                    }
                }
            } catch (_: Exception) {
                // File may be mid-rotation or temporarily unreadable; retry next tick.
            }
            return readAny
        }

        while (!stopping && proc.isAlive) {
            if (drainOnce()) {
                idleTicks = 0
            } else {
                idleTicks = (idleTicks + 1).coerceAtMost(6)
            }
            val sleepMs = when {
                idleTicks <= 2 -> LOG_TAIL_POLL_MS
                idleTicks <= 4 -> 1000L
                else -> 2000L
            }
            try {
                Thread.sleep(sleepMs)
            } catch (_: InterruptedException) {
                break
            }
        }
        // Final drain pass so last crash/fatal log lines are not dropped on process exit.
        drainOnce()
        if (lineBuf.size() > 0) {
            val tail = String(lineBuf.toByteArray(), Charsets.UTF_8).trimEnd('\r')
            handleAcpLogLine(tail)
        }
    }

    private fun handleAcpLogLine(rawLine: String) {
        val trimmed = rawLine.trim()
        if (trimmed.isEmpty()) return
        detectOAuthUrl(trimmed)
        if (!shouldForwardAcpLog(trimmed)) return
        listener.onLog(AgyAuthHelper.redactLine(trimmed, authConfig.apiKey), "acp")
    }

    private fun detectOAuthUrl(line: String) {
        val cleaned = ANSI_ESCAPE_REGEX.replace(line, "")
        val match = OAUTH_URL_REGEX.find(cleaned) ?: return
        val url = match.value.trimEnd('.', ',', ';', ')', ']')
        if (url.isNotEmpty()) {
            listener.onOAuthUrl(url)
        }
    }

    private fun cleanupResources(graceMs: Long = 2_000L) {
        synchronized(clientLock) {
            try {
                activeClient?.close()
            } catch (_: Exception) {}
            activeClient = null
            activeClientWriter = null
            pendingFrames.clear()
            pendingFrameBytes = 0
        }
        for (sock in trackedSockets) {
            try {
                sock.close()
            } catch (_: Exception) {}
        }
        trackedSockets.clear()
        try {
            serverSocket?.close()
        } catch (_: Exception) {}
        serverSocket = null

        val stdin = processStdin
        processStdin = null
        try {
            stdin?.close()
        } catch (_: Exception) {}

        val proc = process
        process = null
        if (proc != null) {
            if (proc.isAlive) {
                proc.destroy()
                try {
                    if (!proc.waitFor(graceMs, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                        proc.destroyForcibly()
                        runCatching { proc.waitFor(500, java.util.concurrent.TimeUnit.MILLISECONDS) }
                    }
                } catch (_: Exception) {
                    proc.destroyForcibly()
                    runCatching { proc.waitFor(500, java.util.concurrent.TimeUnit.MILLISECONDS) }
                }
            }
            // Close stdout/stderr pipes so reader threads cannot stay blocked forever if a
            // detached grandchild inherited the pipe file descriptors.
            runCatching { proc.inputStream.close() }
            runCatching { proc.errorStream.close() }
        }
        stdoutThread = null
        stderrThread = null
    }

    companion object {
        private const val ACP_LOG_REL_PATH = ".cache/agy-acp-live.log"
        private const val MAX_PENDING_FRAMES = 512
        private const val MAX_PENDING_BYTES = 8 * 1024 * 1024
        private const val MAX_LOG_LINE_BYTES = 16384
        private const val MAX_AUTH_LINE_BYTES = 512
        private const val MAX_CLIENT_FRAME_BYTES = 32 * 1024 * 1024
        private const val AUTH_READ_TIMEOUT_MS = 5_000
        private const val MAX_CONCURRENT_HANDSHAKES = 4
        private const val LOG_TAIL_POLL_MS = 350L
        private val ANSI_ESCAPE_REGEX = Regex("\\u001B\\[[;\\d]*[ -/]*[@-~]")
        private val OAUTH_URL_REGEX = Regex("https://accounts\\.google\\.com/[^\\s\"'<>]+")
        private val HTTP_429_REGEX = Regex(
            "(?:http(?:/[0-9.]+)?\\s+|status(?:[_ -]?code)?[\\s:=]+|code[\\s:=]+|error[\\s:=]+)429\\b|\\b429\\s+(?:too many requests|rate[_ -]?limit|resource_exhausted)",
            RegexOption.IGNORE_CASE,
        )
        private val HTTP_5XX_BUSY_REGEX = Regex(
            "(?:http(?:/[0-9.]+)?\\s+|status(?:[_ -]?code)?[\\s:=]+|code[\\s:=]+|error[\\s:=]+)(?:502|503|504)\\b|\\b(?:502\\s+bad gateway|503\\s+service unavailable|504\\s+gateway timeout)",
            RegexOption.IGNORE_CASE,
        )

        internal fun shouldForwardAcpLog(line: String): Boolean {
            val lower = line.lowercase()
            return lower.contains("retry") ||
                lower.contains("backoff") ||
                lower.contains("reconnect") ||
                HTTP_429_REGEX.containsMatchIn(line) ||
                lower.contains("rate limit") ||
                lower.contains("rate_limit") ||
                lower.contains("too many requests") ||
                lower.contains("resource_exhausted") ||
                lower.contains("quota exceeded") ||
                HTTP_5XX_BUSY_REGEX.containsMatchIn(line) ||
                lower.contains("overloaded") ||
                lower.contains("service unavailable") ||
                lower.contains("temporarily unavailable") ||
                lower.contains("connection reset") ||
                lower.contains("broken pipe") ||
                lower.contains("unexpected eof") ||
                lower.contains("timeout") ||
                lower.contains("deadline") ||
                lower.contains("stream error") ||
                lower.contains("stream interrupted") ||
                lower.contains("compaction") ||
                lower.contains("compacting") ||
                lower.contains("trajectorystateupdate") ||
                lower.contains("state_waiting_for_tasks") ||
                lower.contains("state_fully_idle") ||
                lower.contains("error") ||
                lower.contains("warn") ||
                lower.contains("fatal")
        }

        fun applyProotHostEnvironment(
            context: Context,
            installer: AgyInstaller,
            env: MutableMap<String, String>,
        ) {
            val prootTmp = File(context.cacheDir, "proot-tmp").apply { mkdirs() }
            val l2sDir = File(installer.prootRootfsDir, ".l2s").apply { mkdirs() }
            env["PROOT_TMP_DIR"] = prootTmp.absolutePath
            env["PROOT_L2S_DIR"] = l2sDir.absolutePath
            installer.resolveProotLoader()?.let { env["PROOT_LOADER"] = it.absolutePath }
            installer.resolveProotLoader32()?.let { env["PROOT_LOADER_32"] = it.absolutePath }
            val libs = buildList {
                if (installer.prootLibDir.isDirectory) add(installer.prootLibDir.absolutePath)
                val nativeLib = context.applicationInfo.nativeLibraryDir
                if (!nativeLib.isNullOrBlank()) add(nativeLib)
            }
            if (libs.isNotEmpty()) {
                env["LD_LIBRARY_PATH"] = libs.joinToString(":")
            }
        }

        fun resolveProotGuestWorkdir(
            requestedDir: String?,
            homeDir: File,
            phoneStorageMounted: Boolean,
        ): String {
            val clean = requestedDir?.trim()?.takeIf { it.startsWith("/") } ?: return "/root/workspace"
            val homePath = homeDir.absolutePath.trimEnd('/')
            if (clean == homePath || clean.startsWith("$homePath/")) {
                return clean
            }
            if (phoneStorageMounted && (clean.startsWith("/storage/") || clean == "/sdcard" || clean.startsWith("/sdcard/"))) {
                return clean
            }
            return "/root/workspace"
        }

        fun buildProotCommand(
            installer: AgyInstaller,
            guestWorkDir: String = "/root/workspace",
            phoneStorageMounted: Boolean = false,
            extraWorkspaceBinds: List<String> = emptyList(),
            guestEnv: List<String> = emptyList(),
            guestArgs: List<String>,
        ): List<String> {
            val prootExe = installer.resolveProotExecutable()?.absolutePath
                ?: throw IllegalStateException("PRoot 可执行文件缺失，请重新安装 PRoot Ubuntu 环境")
            val homePath = installer.homeDir.absolutePath
            val guestShell = if (File(installer.prootRootfsDir, "bin/bash").exists() ||
                File(installer.prootRootfsDir, "usr/bin/bash").exists()
            ) {
                "/bin/bash"
            } else {
                "/bin/sh"
            }
            val caBundleExists = File(installer.prootRootfsDir, "etc/ssl/certs/ca-certificates.crt").isFile
            return buildList {
                add(prootExe)
                add("--link2symlink")
                add("-0")
                add("-r"); add(installer.prootRootfsDir.absolutePath)
                add("-w"); add(guestWorkDir)
                add("-b"); add("/dev")
                add("-b"); add("/proc")
                add("-b"); add("/sys")
                add("-b"); add("$homePath:/root")
                // Also bind host homeDir at its exact host path so ACP `cwd` paths match 1:1.
                add("-b"); add("$homePath:$homePath")
                for (bind in PhoneStorage.prootBinds(phoneStorageMounted, extraWorkspaceBinds)) {
                    add("-b"); add(bind)
                }
                add("/usr/bin/env")
                add("-i")
                add("HOME=/root")
                add("USER=root")
                add("TERM=xterm-256color")
                add("LANG=C.UTF-8")
                add("SHELL=$guestShell")
                add("XDG_CONFIG_HOME=/root/.config")
                add("XDG_CACHE_HOME=/root/.cache")
                add("XDG_DATA_HOME=/root/.local/share")
                add("AGY_CLI_DISABLE_AUTO_UPDATE=true")
                add("NO_PROXY=127.0.0.1,localhost,::1")
                add("no_proxy=127.0.0.1,localhost,::1")
                add("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin")
                if (caBundleExists) {
                    add("SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt")
                }
                for (proxyKey in listOf("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy")) {
                    val v = System.getenv(proxyKey)
                    if (!v.isNullOrBlank()) add("$proxyKey=$v")
                }
                if (phoneStorageMounted) {
                    add("AGY_PHONE_STORAGE=${PhoneStorage.GUEST_PATH}")
                }
                addAll(guestEnv)
                addAll(guestArgs)
            }
        }

        fun mergeNoProxy(existing: String?): String {
            val parts = LinkedHashSet<String>()
            if (!existing.isNullOrBlank()) {
                for (entry in existing.split(',')) {
                    val trimmed = entry.trim()
                    if (trimmed.isNotEmpty()) parts.add(trimmed)
                }
            }
            parts.add("127.0.0.1")
            parts.add("localhost")
            parts.add("::1")
            return parts.joinToString(",")
        }

        private fun generateToken(): String {
            val bytes = ByteArray(24)
            SecureRandom().nextBytes(bytes)
            return bytes.joinToString("") { "%02x".format(it) }
        }
    }
}
