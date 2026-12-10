package io.github.kailian5922.agy_go.runtime

import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedReader
import java.io.File
import java.io.FileInputStream
import java.io.InputStreamReader
import java.util.concurrent.TimeUnit

/**
 * Integrates Droidspaces native Linux containers (Root namespaces + cgroups) as a first-class
 * on-device runtime backend for AGY Go.
 *
 * Uses `su -c "<droidspaces> --name=<container> [--user=<user>] [--stdin] run -- ..."` to run
 * the official Linux `agy` binary directly inside an existing Droidspaces container with zero
 * PRoot overhead and a clean non-PTY stdio JSON-RPC pipe.
 */
object DroidspacesRuntime {

    const val MODE_DROIDSPACES = "droidspaces"
    const val DEFAULT_BINARY_PATH = "/data/local/Droidspaces/bin/droidspaces"
    const val DEFAULT_CONTAINER_NAME = "ubuntu"
    const val DEFAULT_AGY_PATH = "/usr/local/bin/agy"
    const val DEFAULT_WORKDIR = "/storage/emulated/0/Download/agy-worker"
    const val CONTAINER_ACP_LOG_PATH = "/tmp/agy-acp-live.log"

    private val SAFE_IDENTIFIER = Regex("^[A-Za-z0-9._-]+$")
    private val SAFE_PATH = Regex("^/[A-Za-z0-9._/@+\\-\\s]+$")

    private val SU_CANDIDATES = listOf(
        "/system/bin/su",
        "/system/xbin/su",
        "/vendor/bin/su",
        "/sbin/su",
        "/debug_ramdisk/su",
        "/data/adb/ksu/bin/su",
        "/data/adb/ap/bin/su",
    )

    private val OAUTH_REL_PATHS = listOf(
        ".gemini/antigravity-cli/antigravity-oauth-token",
        ".gemini/antigravity-cli/oauth_creds.json",
        ".gemini/oauth_creds.json",
        ".config/antigravity/oauth_creds.json",
        ".config/antigravity/antigravity-oauth-token",
    )

    data class Config(
        val containerName: String = DEFAULT_CONTAINER_NAME,
        val user: String = "",
        val binaryPath: String = DEFAULT_BINARY_PATH,
        val agyPath: String = DEFAULT_AGY_PATH,
        val workdir: String = DEFAULT_WORKDIR,
    ) {
        val effectiveContainerName: String
            get() = containerName.trim().ifEmpty { DEFAULT_CONTAINER_NAME }

        val effectiveUser: String
            get() = user.trim()

        val effectiveBinaryPath: String
            get() = binaryPath.trim().ifEmpty { DEFAULT_BINARY_PATH }

        val effectiveAgyPath: String
            get() = agyPath.trim().ifEmpty { DEFAULT_AGY_PATH }

        val effectiveWorkdir: String
            get() {
                val raw = workdir.trim()
                if (raw.startsWith("/")) return raw
                return DEFAULT_WORKDIR
            }

        val guestHomeDir: String
            get() {
                val u = effectiveUser
                return if (u.isEmpty() || u == "root") "/root" else "/home/$u"
            }
    }

    data class ContainerInfo(
        val name: String,
        val os: String,
        val ip: String,
        val pid: Int,
        val uptime: String,
        val ramUsedKb: Long,
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "name" to name,
            "os" to os,
            "ip" to ip,
            "pid" to pid,
            "uptime" to uptime,
            "ramUsedKb" to ramUsedKb,
        )
    }

    data class ProbeResult(
        val suAvailable: Boolean = false,
        val binaryFound: Boolean = false,
        val containers: List<ContainerInfo> = emptyList(),
        val containerRunning: Boolean = false,
        val agyInstalled: Boolean = false,
        val agyVersion: String? = null,
        val agyResolvedPath: String? = null,
        val oauthLoggedIn: Boolean = false,
        val error: String? = null,
    ) {
        fun toMap(config: Config): Map<String, Any?> = mapOf(
            "suAvailable" to suAvailable,
            "binaryFound" to binaryFound,
            "containers" to containers.map { it.toMap() },
            "containerName" to config.effectiveContainerName,
            "containerRunning" to containerRunning,
            "agyInstalled" to agyInstalled,
            "agyVersion" to agyVersion,
            "agyResolvedPath" to agyResolvedPath,
            "oauthLoggedIn" to oauthLoggedIn,
            "error" to error,
        )
    }

    fun findSuBinary(): String {
        for (path in SU_CANDIDATES) {
            val f = File(path)
            if (f.exists() && f.canExecute()) return path
        }
        return "su"
    }

    fun validateConfig(config: Config) {
        val name = config.effectiveContainerName
        if (!SAFE_IDENTIFIER.matches(name)) {
            throw IllegalArgumentException("无效的 Droidspaces 容器名称: $name")
        }
        val user = config.effectiveUser
        if (user.isNotEmpty() && !SAFE_IDENTIFIER.matches(user)) {
            throw IllegalArgumentException("无效的容器用户名: $user")
        }
        val bin = config.effectiveBinaryPath
        if (!SAFE_PATH.matches(bin)) {
            throw IllegalArgumentException("无效的 droidspaces 路径: $bin")
        }
    }

    fun shellQuote(arg: String): String = "'" + arg.replace("'", "'\"'\"'") + "'"

    fun resolveGuestWorkdir(requestedDir: String?, config: Config): String {
        val clean = requestedDir?.trim()
        if (!clean.isNullOrEmpty() && clean.startsWith("/")) {
            // Avoid passing Android app-private paths that do not exist inside Droidspaces rootfs.
            if (!clean.startsWith("/data/user/") && !clean.startsWith("/data/data/")) {
                return clean
            }
        }
        return config.effectiveWorkdir
    }

    /**
     * Builds the host `su -c ...` command list to execute [guestArgs] inside the configured
     * Droidspaces container. All Droidspaces flags (`--name`, `--user`, `--stdin`) are placed
     * strictly BEFORE `run --` as required by Droidspaces CLI.
     */
    fun buildRunCommand(
        config: Config,
        guestArgs: List<String>,
        guestWorkDir: String? = null,
        guestEnv: Map<String, String> = emptyMap(),
        forwardStdin: Boolean = false,
        suBinary: String = findSuBinary(),
    ): List<String> {
        validateConfig(config)
        val innerShell = buildInnerShellCommand(
            config = config,
            guestArgs = guestArgs,
            guestWorkDir = guestWorkDir,
            guestEnv = guestEnv,
        )
        val dsParts = buildList {
            add(shellQuote(config.effectiveBinaryPath))
            add("--name=${shellQuote(config.effectiveContainerName)}")
            if (config.effectiveUser.isNotEmpty()) {
                add("--user=${shellQuote(config.effectiveUser)}")
            }
            if (forwardStdin) {
                add("--stdin")
            }
            add("run")
            add("--")
            add("sh")
            add("-c")
            add(shellQuote(innerShell))
        }
        return listOf(suBinary, "-c", dsParts.joinToString(" "))
    }

    internal fun buildInnerShellCommand(
        config: Config,
        guestArgs: List<String>,
        guestWorkDir: String?,
        guestEnv: Map<String, String>,
    ): String {
        val targetDir = resolveGuestWorkdir(guestWorkDir, config)
        val fallbackDir = config.effectiveWorkdir
        val home = config.guestHomeDir
        val mergedEnv = LinkedHashMap<String, String>()
        mergedEnv["HOME"] = home
        mergedEnv["TERM"] = "xterm-256color"
        mergedEnv["LANG"] = "C.UTF-8"
        mergedEnv["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        mergedEnv["NO_PROXY"] = "127.0.0.1,localhost,::1"
        mergedEnv["no_proxy"] = "127.0.0.1,localhost,::1"
        mergedEnv["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$home/.local/bin"
        for ((k, v) in guestEnv) {
            if (k.isNotBlank()) mergedEnv[k] = v
        }

        val envAssignments = mergedEnv.entries.joinToString(" ") { (k, v) ->
            "$k=${shellQuote(v)}"
        }
        val cmdStr = guestArgs.joinToString(" ") { shellQuote(it) }
        val cdPrefix = if (targetDir == fallbackDir) {
            "mkdir -p ${shellQuote(fallbackDir)} && cd ${shellQuote(fallbackDir)}"
        } else {
            "if [ -d ${shellQuote(targetDir)} ]; then cd ${shellQuote(targetDir)}; else mkdir -p ${shellQuote(fallbackDir)} && cd ${shellQuote(fallbackDir)}; fi"
        }
        return "$cdPrefix && exec env $envAssignments $cmdStr"
    }

    fun parseRunningContainersJson(rawJson: String): List<ContainerInfo> {
        val trimmed = rawJson.trim()
        val jsonStart = trimmed.indexOf('{')
        if (jsonStart < 0) return emptyList()
        val json = JSONObject(trimmed.substring(jsonStart))
        val arr = json.optJSONArray("running") ?: JSONArray()
        val out = ArrayList<ContainerInfo>(arr.length())
        for (i in 0 until arr.length()) {
            val item = arr.optJSONObject(i) ?: continue
            val name = item.optString("name", "").trim()
            if (name.isEmpty()) continue
            out.add(
                ContainerInfo(
                    name = name,
                    os = item.optString("os", ""),
                    ip = item.optString("ip", ""),
                    pid = item.optInt("pid", 0),
                    uptime = item.optString("uptime", ""),
                    ramUsedKb = item.optLong("ram_used_kb", 0L),
                ),
            )
        }
        return out
    }

    fun parseAgyVersionOutput(rawOutput: String): String? {
        val cleaned = rawOutput.trim()
        if (cleaned.isEmpty()) return null
        val semver = Regex("\\b\\d+\\.\\d+\\.\\d+(?:[-+][0-9A-Za-z.-]+)?\\b").find(cleaned)?.value
        if (!semver.isNullOrBlank()) return semver
        return cleaned.lineSequence().firstOrNull { it.isNotBlank() }?.trim()?.take(48)
    }

    /**
     * Probes Root access, Droidspaces binary, running containers, and `agy` + OAuth status inside
     * the configured container in a short timeout window.
     */
    fun probe(config: Config, timeoutSec: Long = 10L): ProbeResult {
        try {
            validateConfig(config)
        } catch (e: IllegalArgumentException) {
            return ProbeResult(error = e.message)
        }

        val suBin = findSuBinary()
        val dsBin = config.effectiveBinaryPath
        val showCmd = listOf(
            suBin,
            "-c",
            "if [ ! -x ${shellQuote(dsBin)} ]; then echo __DS_NO_BIN__; exit 0; fi; ${shellQuote(dsBin)} show --json",
        )
        val (showCode, showOut) = runHostCommand(showCmd, timeoutSec)
        if (showCode != 0 && showOut.isBlank()) {
            return ProbeResult(
                suAvailable = false,
                error = "未获取到 Root 权限，请在 KernelSU / Magisk 中为 AGY Go 授予 Root 权限",
            )
        }
        if (showOut.contains("__DS_NO_BIN__")) {
            return ProbeResult(
                suAvailable = true,
                binaryFound = false,
                error = "未找到 Droidspaces 二进制文件：$dsBin",
            )
        }
        val containers = try {
            parseRunningContainersJson(showOut)
        } catch (e: Exception) {
            return ProbeResult(
                suAvailable = showCode == 0,
                binaryFound = showCode == 0,
                error = if (showCode != 0) {
                    "无法执行 su / droidspaces（exit $showCode）：${showOut.trim().take(180)}"
                } else {
                    "解析 Droidspaces 容器列表失败：${e.message}"
                },
            )
        }

        val targetName = config.effectiveContainerName
        val running = containers.any { it.name == targetName }
        if (!running) {
            return ProbeResult(
                suAvailable = true,
                binaryFound = true,
                containers = containers,
                containerRunning = false,
                error = if (containers.isEmpty()) {
                    "当前没有正在运行的 Droidspaces 容器，请先启动容器。"
                } else {
                    "容器「$targetName」未运行（运行中：${containers.joinToString(", ") { it.name }}）"
                },
            )
        }

        val agyPath = config.effectiveAgyPath
        val home = config.guestHomeDir
        val oauthChecks = OAUTH_REL_PATHS.joinToString(" || ") { rel ->
            "[ -s ${shellQuote("$home/$rel")} ]"
        }
        val probeScript = """
            AGY_BIN=""
            if [ -x ${shellQuote(agyPath)} ]; then
              AGY_BIN=${shellQuote(agyPath)}
            elif command -v agy >/dev/null 2>&1; then
              AGY_BIN=${'$'}(command -v agy)
            fi
            echo "AGY_BIN=${'$'}AGY_BIN"
            if [ -n "${'$'}AGY_BIN" ]; then
              VER=${'$'}("${'$'}AGY_BIN" --version 2>/dev/null | head -n 1 || true)
              echo "AGY_VER=${'$'}VER"
            fi
            if $oauthChecks; then
              echo "OAUTH=1"
            else
              echo "OAUTH=0"
            fi
        """.trimIndent()

        val probeCmd = buildRunCommand(
            config = config,
            guestArgs = listOf("sh", "-c", probeScript),
            guestWorkDir = config.effectiveWorkdir,
            forwardStdin = false,
            suBinary = suBin,
        )
        val (probeCode, probeOut) = runHostCommand(probeCmd, timeoutSec)
        if (probeCode != 0 && probeOut.isBlank()) {
            return ProbeResult(
                suAvailable = true,
                binaryFound = true,
                containers = containers,
                containerRunning = true,
                error = "探测容器内 agy 失败（exit $probeCode）",
            )
        }

        var resolvedPath: String? = null
        var version: String? = null
        var oauth = false
        for (line in probeOut.lineSequence()) {
            when {
                line.startsWith("AGY_BIN=") -> {
                    resolvedPath = line.removePrefix("AGY_BIN=").trim().takeIf { it.isNotEmpty() }
                }
                line.startsWith("AGY_VER=") -> {
                    version = parseAgyVersionOutput(line.removePrefix("AGY_VER="))
                }
                line.trim() == "OAUTH=1" -> oauth = true
            }
        }

        return ProbeResult(
            suAvailable = true,
            binaryFound = true,
            containers = containers,
            containerRunning = true,
            agyInstalled = resolvedPath != null,
            agyVersion = version ?: if (resolvedPath != null) "installed" else null,
            agyResolvedPath = resolvedPath,
            oauthLoggedIn = oauth,
            error = null,
        )
    }

    /**
     * Streams a verified local Linux `agy` binary directly into the target Droidspaces container
     * via `droidspaces --stdin run` and activates it atomically at `config.effectiveAgyPath`.
     */
    fun installBinaryIntoContainer(
        config: Config,
        localBinary: File,
        timeoutSec: Long = 60L,
    ) {
        validateConfig(config)
        val targetPath = config.effectiveAgyPath
        val parentDir = File(targetPath).parent ?: "/usr/local/bin"
        val tmpPath = "$targetPath.tmp"
        val installScript = "mkdir -p ${shellQuote(parentDir)} && " +
            "cat > ${shellQuote(tmpPath)} && " +
            "chmod 755 ${shellQuote(tmpPath)} && " +
            "mv -f ${shellQuote(tmpPath)} ${shellQuote(targetPath)}"

        val dsParts = buildList {
            add(shellQuote(config.effectiveBinaryPath))
            add("--name=${shellQuote(config.effectiveContainerName)}")
            add("--stdin")
            add("run")
            add("--")
            add("sh")
            add("-c")
            add(shellQuote(installScript))
        }
        val pb = ProcessBuilder(findSuBinary(), "-c", dsParts.joinToString(" ")).apply {
            redirectErrorStream(true)
        }
        val proc = pb.start()
        try {
            BufferedInputStream(FileInputStream(localBinary)).use { input ->
                proc.outputStream.use { out ->
                    input.copyTo(out, bufferSize = 64 * 1024)
                    out.flush()
                }
            }
            val output = proc.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val finished = proc.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                throw IllegalStateException("向 Droidspaces 容器写入 agy 超时")
            }
            if (proc.exitValue() != 0) {
                throw IllegalStateException("写入容器失败（exit ${proc.exitValue()}）：${output.trim().take(200)}")
            }
        } catch (t: Throwable) {
            runCatching { proc.destroyForcibly() }
            throw t
        }
    }

    /**
     * Syncs AGY Go managed configuration files (`settings.json`, `mcp_config.json`, managed
     * `GEMINI.md`/`AGENTS.md`, and optionally host OAuth credentials if the container has none)
     * from Android app-private [homeDir] into the Droidspaces container `$HOME`.
     */
    fun syncHomeConfigToContainer(
        config: Config,
        homeDir: File,
        onLog: ((String) -> Unit)? = null,
    ) {
        try {
            validateConfig(config)
        } catch (_: Exception) {
            return
        }

        val guestHome = config.guestHomeDir
        val filesToAlwaysSync = listOf(
            ".gemini/antigravity-cli/settings.json" to "600",
            ".gemini/antigravity-cli/hooks.json" to "644",
            ".gemini/config/mcp_config.json" to "600",
            ".gemini/config/config.json" to "644",
            ".gemini/GEMINI.md" to "644",
            "AGENTS.md" to "644",
        )
        for ((rel, mode) in filesToAlwaysSync) {
            val hostFile = File(homeDir, rel)
            if (!hostFile.isFile) continue
            runCatching {
                writeFileToContainer(config, hostFile, "$guestHome/$rel", mode, overwrite = true)
            }.onFailure { e ->
                onLog?.invoke("[droidspaces] sync $rel skipped: ${e.message}")
            }
        }

        // Sync user customization directories (skills, rules, agents) from host homeDir into container.
        for (relDir in listOf(
            ".gemini/antigravity-cli/skills",
            ".gemini/antigravity-cli/rules",
            ".gemini/antigravity-cli/agents",
            ".gemini/skills",
            ".gemini/rules",
        )) {
            val hostDir = File(homeDir, relDir)
            if (!hostDir.isDirectory) continue
            runCatching {
                syncDirectoryToContainer(config, hostDir, "$guestHome/$relDir")
            }.onFailure { e ->
                onLog?.invoke("[droidspaces] sync dir $relDir skipped: ${e.message}")
            }
        }

        // Seed container with existing host OAuth credentials if container is not signed in yet,
        // so switching from Native Bionic / PRoot to Droidspaces reuses Google login seamlessly.
        for (rel in OAUTH_REL_PATHS) {
            val hostFile = File(homeDir, rel)
            if (hostFile.isFile && hostFile.length() >= 16L) {
                runCatching {
                    writeFileToContainer(config, hostFile, "$guestHome/$rel", "600", overwrite = false)
                }
            }
        }
    }

    private fun syncDirectoryToContainer(
        config: Config,
        hostDir: File,
        guestDirPath: String,
    ) {
        val files = hostDir.walkTopDown()
            .filter { it.isFile }
            .take(128)
            .toList()
        if (files.isEmpty()) return
        val basePath = hostDir.absolutePath.trimEnd('/')
        for (f in files) {
            val rel = f.absolutePath.removePrefix(basePath).trimStart('/')
            if (rel.isEmpty() || rel.contains("..")) continue
            writeFileToContainer(config, f, "$guestDirPath/$rel", "644", overwrite = true)
        }
    }

    private fun writeFileToContainer(
        config: Config,
        hostFile: File,
        guestPath: String,
        chmodMode: String,
        overwrite: Boolean,
    ) {
        val parentDir = File(guestPath).parent ?: config.guestHomeDir
        val tmpPath = "$guestPath.agygo.tmp"
        val script = if (overwrite) {
            "mkdir -p ${shellQuote(parentDir)} && cat > ${shellQuote(tmpPath)} && chmod $chmodMode ${shellQuote(tmpPath)} && mv -f ${shellQuote(tmpPath)} ${shellQuote(guestPath)}"
        } else {
            "if [ -s ${shellQuote(guestPath)} ]; then cat >/dev/null; else mkdir -p ${shellQuote(parentDir)} && cat > ${shellQuote(tmpPath)} && chmod $chmodMode ${shellQuote(tmpPath)} && mv -f ${shellQuote(tmpPath)} ${shellQuote(guestPath)}; fi"
        }
        val dsParts = buildList {
            add(shellQuote(config.effectiveBinaryPath))
            add("--name=${shellQuote(config.effectiveContainerName)}")
            if (config.effectiveUser.isNotEmpty()) {
                add("--user=${shellQuote(config.effectiveUser)}")
            }
            add("--stdin")
            add("run")
            add("--")
            add("sh")
            add("-c")
            add(shellQuote(script))
        }
        val proc = ProcessBuilder(findSuBinary(), "-c", dsParts.joinToString(" "))
            .redirectErrorStream(true)
            .start()
        try {
            FileInputStream(hostFile).use { input ->
                proc.outputStream.use { out ->
                    input.copyTo(out)
                    out.flush()
                }
            }
            proc.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            if (!proc.waitFor(10, TimeUnit.SECONDS)) {
                proc.destroyForcibly()
            }
        } catch (_: Throwable) {
            runCatching { proc.destroyForcibly() }
        }
    }

    private fun runHostCommand(cmd: List<String>, timeoutSec: Long): Pair<Int, String> {
        var proc: Process? = null
        return try {
            proc = ProcessBuilder(cmd).redirectErrorStream(true).start()
            runCatching { proc.outputStream.close() }
            val out = StringBuilder()
            val reader = Thread({
                try {
                    BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).use { r ->
                        val buf = CharArray(2048)
                        while (true) {
                            val n = r.read(buf)
                            if (n < 0) break
                            if (out.length < 128 * 1024) out.append(buf, 0, n)
                        }
                    }
                } catch (_: Exception) {}
            }, "ds-probe-reader").apply {
                isDaemon = true
                start()
            }
            val finished = proc.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                runCatching { proc.inputStream.close() }
                reader.join(500)
                return -1 to "命令超时（${timeoutSec}s）"
            }
            reader.join(1000)
            proc.exitValue() to out.toString()
        } catch (t: Throwable) {
            runCatching { proc?.destroyForcibly() }
            -1 to (t.message ?: t.javaClass.simpleName)
        } finally {
            proc?.let { p ->
                runCatching { p.inputStream.close() }
                runCatching { p.errorStream.close() }
                runCatching { p.outputStream.close() }
            }
        }
    }
}
