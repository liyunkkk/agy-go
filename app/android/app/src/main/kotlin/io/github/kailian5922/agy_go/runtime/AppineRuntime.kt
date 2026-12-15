package io.github.kailian5922.agy_go.runtime

import android.os.Build
import io.github.kailian5922.agy_go.storage.SafMountStore
import java.io.File
import java.io.IOException
import java.util.concurrent.TimeUnit

/**
 * Configuration, device capability checks, Host-FUSE bind planning, and command builder for
 * the Appine Debian 13 ("trixie") runtime backend.
 *
 * Architectural boundary:
 * Kotlin interacts with Appine ONLY through the stable CLI contract of `libappine_run.so`
 * (`agy-appine-runner`). Upstream Appine engine updates stay confined to `runtime/appine/`.
 */
object AppineRuntime {
    const val APPINE_VERSION = "1.4.0"
    const val APPINE_COMMIT = "ad9590ed437327bf082b6b485eaff6f1478a40b3"

    const val DEBIAN13_CODENAME = "trixie"
    const val DEBIAN13_COMMIT = "e36653f9967231373aeba7cff2102fd004ac4f4a"
    const val DEBIAN13_ROOTFS_URL =
        "https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/" +
            "$DEBIAN13_COMMIT/trixie/oci/blobs/rootfs.tar.gz"
    const val DEBIAN13_ROOTFS_SHA256 =
        "dfb68c024d5cdf4872bb7f0be8d63874aa6d0b7a0050f1b06169573e34ea543a"
    const val DEBIAN13_ROOTFS_BYTES = 49_776_179L

    const val GUEST_AGY_PATH = "/usr/local/bin/agy"
    const val BUNDLED_RUNNER_LIB_NAME = "libappine_run.so"
    const val BUNDLED_ROOTFS_ASSET = "runtime/appine-debian13.tar.gz"

    /** Appine's `core/hal` requires Bionic `memfd_create` (Android 11 / API 30+). */
    const val MIN_ANDROID_API = 30

    /**
     * Appine's userspace kernel runs an in-process DNS stub at `127.0.0.53` forwarding to
     * Android's native `android_res_nsend` resolver (preserving VPN and Private DNS).
     * Docker's `debian:trixie` tarball ships an empty `/etc/resolv.conf`, so we overwrite it.
     */
    const val DEBIAN13_RESOLV_CONF = "nameserver 127.0.0.53\n"
    const val DEBIAN13_HOSTS = "127.0.0.1 localhost\n::1 localhost\n"
    const val DEBIAN13_APT_CONF = "APT::Sandbox::User \"root\";\n"

    val DEBIAN13_APT_SOURCES: String =
        """
        |Types: deb
        |URIs: http://deb.debian.org/debian
        |Suites: trixie trixie-updates
        |Components: main
        |Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
        |
        |Types: deb
        |URIs: http://deb.debian.org/debian-security
        |Suites: trixie-security
        |Components: main
        |Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
        |
        """.trimMargin()

    val DEBIAN13_PROFILE_SCRIPT: String =
        """
        |export HOME=/root
        |export LANG=C.UTF-8
        |export ANTIGRAVITY_APP_DATA_DIR=/root/.gemini/antigravity-cli
        |export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin:/root/.gemini/antigravity-cli/bin:/root/.gemini/antigravity/bin
        |export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
        |export AGY_CLI_DISABLE_AUTO_UPDATE=true
        |
        """.trimMargin()

    /**
     * Appine Debian 13 Tier 1 DBT requires Android 11+ (API 30+) and `arm64-v8a`.
     */
    fun isSupportedOnDevice(
        sdkInt: Int = Build.VERSION.SDK_INT,
        supportedAbis: Array<String> = Build.SUPPORTED_ABIS,
    ): Boolean = sdkInt >= MIN_ANDROID_API && supportedAbis.any { it == "arm64-v8a" }

    /**
     * Picks the default backend when the user has not explicitly persisted a preference yet:
     * prefers Appine Debian 13 by default, falling back gracefully on older Android or x86_64.
     */
    fun defaultBackendForDevice(
        appineSupported: Boolean,
        nativeSupported: Boolean,
        prootSupported: Boolean,
    ): RuntimeBackend = when {
        appineSupported -> RuntimeBackend.APPINE
        nativeSupported -> RuntimeBackend.NATIVE_BIONIC
        prootSupported -> RuntimeBackend.PROOT
        else -> RuntimeBackend.NATIVE_BIONIC
    }

    /**
     * Computes Host-FUSE `--bind <host>:<guest>` specs for Appine.
     *
     * Strategy F2:
     * - Bind `homeDir` to BOTH `/root` and its exact host path so OAuth tokens, `settings.json`,
     *   `mcp_config.json`, ACP logs, SQLite conversations, and host-path ACP `cwd` all map 1:1
     *   with zero copy/sync lag.
     * - When shared phone storage is mounted, bind `/storage/emulated/0` to BOTH `/sdcard` and
     *   its exact host path (`/storage/emulated/0`), avoiding nested overlapping binds.
     * - Bind any extra registered workspace folders outside `homeDir` and shared storage.
     */
    fun buildBindSpecs(
        homeDir: File,
        phoneStorageMounted: Boolean,
        phoneStorageHostRoot: String = PhoneStorage.hostRoot(),
        extraWorkspaceBinds: List<String> = emptyList(),
        existsCheck: (String) -> Boolean = { File(it).isDirectory },
    ): List<String> {
        val binds = LinkedHashSet<String>()
        val homePath = homeDir.absolutePath.trimEnd('/')
        if (homePath.startsWith("/") && homePath.length > 1) {
            binds += "$homePath:/root"
            binds += "$homePath:$homePath"
        }

        val cleanStorageRoot = phoneStorageHostRoot.trim().trimEnd('/')
        val storageActive = phoneStorageMounted &&
            cleanStorageRoot.startsWith("/") &&
            cleanStorageRoot.length > 1 &&
            existsCheck(cleanStorageRoot)
        if (storageActive) {
            binds += "$cleanStorageRoot:${PhoneStorage.GUEST_PATH}"
            binds += "$cleanStorageRoot:$cleanStorageRoot"
        }

        for (raw in extraWorkspaceBinds) {
            val clean = raw.trim().trimEnd('/')
            if (!isSafeHostBindPath(clean)) continue
            if (SafMountStore.isSafGuestPath(clean)) continue
            if (homePath.isNotEmpty() && (clean == homePath || clean.startsWith("$homePath/"))) {
                continue
            }
            if (storageActive && (clean == cleanStorageRoot || clean.startsWith("$cleanStorageRoot/"))) {
                continue
            }
            if (existsCheck(clean)) {
                binds += "$clean:$clean"
            }
        }
        return binds.toList()
    }

    fun isSafeHostBindPath(path: String): Boolean {
        val clean = path.trim()
        if (!clean.startsWith("/") || clean == "/") return false
        if (clean.contains(':') || clean.contains('\u0000')) return false
        return !clean.split('/').any { it == ".." }
    }

    /**
     * Resolves the guest working directory for an Appine launch, keeping 1:1 path parity with
     * host `homeDir`, mounted shared storage paths, and SAF FUSE mount paths (`/mnt/saf/...`).
     */
    fun resolveGuestWorkdir(
        requestedDir: String?,
        homeDir: File,
        phoneStorageMounted: Boolean,
        phoneStorageHostRoot: String = PhoneStorage.hostRoot(),
    ): String {
        val clean = requestedDir?.trim()?.takeIf { it.startsWith("/") } ?: return "/root/workspace"
        val homePath = homeDir.absolutePath.trimEnd('/')
        if (clean == homePath || clean.startsWith("$homePath/")) {
            return clean
        }
        if (SafMountStore.splitSafGuestPath(clean) != null) {
            return clean.trimEnd('/').ifEmpty { SafMountStore.GUEST_ROOT }
        }
        val storageRoot = phoneStorageHostRoot.trim().trimEnd('/')
        if (phoneStorageMounted && (
                clean == PhoneStorage.GUEST_PATH ||
                clean.startsWith("${PhoneStorage.GUEST_PATH}/") ||
                (storageRoot.isNotEmpty() && (clean == storageRoot || clean.startsWith("$storageRoot/")))
            )
        ) {
            return clean
        }
        return "/root/workspace"
    }

    /**
     * Builds the `appine-run` (`libappine_run.so`) argv vector for launching a guest program
     * inside the Appine Debian 13 inode store with Host-FUSE and optional SAF-FUSE bind mounts.
     */
    fun buildCommand(
        runnerExe: String,
        storeDir: File,
        homeDir: File,
        guestWorkDir: String = "/root/workspace",
        phoneStorageMounted: Boolean = false,
        phoneStorageHostRoot: String = PhoneStorage.hostRoot(),
        extraWorkspaceBinds: List<String> = emptyList(),
        safBridgePort: Int? = null,
        safGuestRoot: String = SafMountStore.GUEST_ROOT,
        guestEnv: List<String> = emptyList(),
        guestArgs: List<String>,
        usePty: Boolean = false,
        tier: Int = 1,
        hostEnvProvider: (String) -> String? = { System.getenv(it) },
        existsCheck: (String) -> Boolean = { File(it).isDirectory },
    ): List<String> {
        require(runnerExe.isNotBlank()) { "Appine runner executable path is blank" }
        require(guestArgs.isNotEmpty()) { "Appine guest command cannot be empty" }

        val binds = buildBindSpecs(
            homeDir = homeDir,
            phoneStorageMounted = phoneStorageMounted,
            phoneStorageHostRoot = phoneStorageHostRoot,
            extraWorkspaceBinds = extraWorkspaceBinds,
            existsCheck = existsCheck,
        )
        val safEnabled = safBridgePort != null && safBridgePort > 0 && safGuestRoot.startsWith("/")

        return buildList {
            add(runnerExe)
            add("--tier"); add(tier.toString())
            add(if (usePty) "--pty" else "--no-pty")
            add("--rootfs"); add(storeDir.absolutePath)
            for (bind in binds) {
                add("--bind"); add(bind)
            }
            if (safEnabled) {
                add("--saf-bind"); add("127.0.0.1:$safBridgePort:$safGuestRoot")
            }
            if (guestWorkDir.startsWith("/")) {
                add("--workdir"); add(guestWorkDir)
            }
            add("--env"); add("HOME=/root")
            add("--env"); add("USER=root")
            add("--env"); add("TERM=xterm-256color")
            add("--env"); add("LANG=C.UTF-8")
            add("--env"); add("SHELL=/bin/bash")
            add("--env"); add("TMPDIR=/root/.cache/tmp")
            add("--env"); add("XDG_CONFIG_HOME=/root/.config")
            add("--env"); add("XDG_CACHE_HOME=/root/.cache")
            add("--env"); add("XDG_DATA_HOME=/root/.local/share")
            add("--env"); add("ANTIGRAVITY_APP_DATA_DIR=/root/.gemini/antigravity-cli")
            add("--env"); add("AGY_CLI_DISABLE_AUTO_UPDATE=true")
            add("--env"); add("NO_PROXY=127.0.0.1,localhost,::1")
            add("--env"); add("no_proxy=127.0.0.1,localhost,::1")
            add("--env"); add("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin:/root/.gemini/antigravity-cli/bin:/root/.gemini/antigravity/bin")
            add("--env"); add("SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt")
            for (proxyKey in listOf("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy")) {
                val v = hostEnvProvider(proxyKey)
                if (!v.isNullOrBlank()) {
                    add("--env"); add("$proxyKey=$v")
                }
            }
            if (phoneStorageMounted) {
                add("--env"); add("AGY_PHONE_STORAGE=${PhoneStorage.GUEST_PATH}")
            }
            if (safEnabled) {
                add("--env"); add("AGY_SAF_ROOT=$safGuestRoot")
            }
            for (entry in guestEnv) {
                if (entry.contains('=')) {
                    add("--env"); add(entry)
                }
            }
            add("--")
            addAll(guestArgs)
        }
    }

    /**
     * Runs a one-shot Appine runner utility command (`--import`, `--import-file`, `--write-file`)
     * during installation/provisioning and throws [IOException] on non-zero exit or timeout.
     */
    fun runRunnerTool(
        runnerExe: File,
        args: List<String>,
        stdinBytes: ByteArray? = null,
        timeoutSec: Long = 180L,
    ): String {
        val cmd = buildList {
            add(runnerExe.absolutePath)
            addAll(args)
        }
        val proc = ProcessBuilder(cmd)
            .redirectErrorStream(true)
            .start()
        try {
            if (stdinBytes != null) {
                proc.outputStream.use { it.write(stdinBytes) }
            } else {
                runCatching { proc.outputStream.close() }
            }
            val output = proc.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val finished = proc.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                throw IOException("appine-run 超时 (${timeoutSec}s): ${args.take(3).joinToString(" ")}")
            }
            val code = proc.exitValue()
            if (code != 0) {
                val snippet = output.trim().takeLast(600)
                throw IOException("appine-run 失败 (exit $code): $snippet")
            }
            return output
        } finally {
            runCatching { proc.inputStream.close() }
            runCatching { proc.outputStream.close() }
        }
    }
}
