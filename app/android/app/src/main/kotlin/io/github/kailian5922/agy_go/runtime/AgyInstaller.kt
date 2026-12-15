package io.github.kailian5922.agy_go.runtime

import android.content.Context
import android.os.Build
import android.system.Os
import org.apache.commons.compress.archivers.ar.ArArchiveInputStream
import org.apache.commons.compress.archivers.tar.TarArchiveInputStream
import org.apache.commons.compress.compressors.gzip.GzipCompressorInputStream
import org.apache.commons.compress.compressors.xz.XZCompressorInputStream
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.attribute.BasicFileAttributes
import java.security.KeyStore
import java.security.MessageDigest
import java.security.cert.X509Certificate
import java.util.Base64

/**
 * Downloads, cryptographically verifies, and atomically installs Google Antigravity CLI (`agy`)
 * into app-private storage (`filesDir/runtime/`) for BOTH execution modes:
 *
 * 1. **Native Android Bionic (`android_arm64`)**:
 *    Single official `agy` binary at `filesDir/runtime/bin/agy` + POSIX `bash` shim.
 * 2. **PRoot Ubuntu 24.04 Linux (`linux_arm64` / `linux_amd64`)**:
 *    Uses bundled APK assets when present (`runtime/build-rootfs.sh`), or downloads on demand:
 *    - Termux `proot` + `loader` + `libtalloc.so.2` + `libandroid-shmem.so` (SHA-256 verified)
 *    - Official Ubuntu 24.04 Base rootfs (SHA-256 verified) + Android system CA bundle + DNS
 *    - Official Google Linux `agy` binary (SHA-512 verified) at `rootfs/usr/local/bin/agy`
 */
class AgyInstaller(private val context: Context) {

    data class ReleaseManifest(
        val platform: String,
        val version: String,
        val url: String,
        val sha512: String,
    )

    data class InstalledInfo(
        val version: String,
        val platform: String,
        val binaryPath: String,
    )

    data class TermuxPackageRef(
        val name: String,
        val version: String,
        val filename: String,
        val sha256: String,
    )

    data class UbuntuRootfsRef(
        val filename: String,
        val sha256: String,
        val pointVersion: Int,
    )

    interface ProgressListener {
        fun onProgress(stage: String, fraction: Double, detail: String)
        fun onLog(line: String)
    }

    val runtimeRoot: File get() = File(context.filesDir, "runtime")
    val binDir: File get() = File(runtimeRoot, "bin")
    val agyBinary: File get() = File(binDir, "agy")
    val bashShim: File get() = File(binDir, "bash")
    val versionFile: File get() = File(runtimeRoot, "version.json")
    val homeDir: File get() = File(context.filesDir, "home")
    val workspaceDir: File get() = File(homeDir, "workspace")

    // PRoot Ubuntu Linux runtime layout (all inside runtimeRoot so reset(keepHome=true) stays clean).
    val prootDir: File get() = File(runtimeRoot, "proot")
    val prootBinDir: File get() = File(prootDir, "bin")
    val prootLibexecDir: File get() = File(prootDir, "libexec")
    val prootLibDir: File get() = File(prootDir, "lib")
    val prootBinary: File get() = File(prootBinDir, "proot")
    val prootLoader: File get() = File(prootLibexecDir, "loader")
    val prootLoader32: File get() = File(prootLibexecDir, "loader32")
    val prootRootfsDir: File get() = File(runtimeRoot, "rootfs")
    val prootAgyBinary: File get() = File(prootRootfsDir, "usr/local/bin/agy")
    val legacyProotAgyBinary: File get() = File(homeDir, ".local/bin/agy")
    val prootVersionFile: File get() = File(prootDir, "version.json")
    val droidspacesDir: File get() = File(runtimeRoot, "droidspaces")
    val droidspacesVersionFile: File get() = File(droidspacesDir, "version.json")

    // Appine Debian 13 (trixie) runtime layout (all inside runtimeRoot so reset(keepHome=true) keeps ~/.gemini).
    val appineDir: File get() = File(runtimeRoot, "appine")
    val appineBinDir: File get() = File(appineDir, "bin")
    val appineBinary: File get() = File(appineBinDir, "appine-run")
    val appineStoreDir: File get() = File(appineDir, "store")
    val appineVersionFile: File get() = File(appineDir, "version.json")

    fun primaryAbi(): String = Build.SUPPORTED_ABIS.firstOrNull() ?: "unknown"

    fun nativePlatformForDevice(): String? {
        val abis = Build.SUPPORTED_ABIS
        return if (abis.any { it == "arm64-v8a" }) "android_arm64" else null
    }

    fun appinePlatformForDevice(): String? =
        if (AppineRuntime.isSupportedOnDevice()) "linux_arm64" else null

    fun prootPlatformForDevice(): String? {
        val abis = Build.SUPPORTED_ABIS
        return when {
            abis.any { it == "arm64-v8a" } -> "linux_arm64"
            abis.any { it == "x86_64" } -> "linux_amd64"
            else -> null
        }
    }

    fun termuxArchForDevice(): String? {
        val abis = Build.SUPPORTED_ABIS
        return when {
            abis.any { it == "arm64-v8a" } -> "aarch64"
            abis.any { it == "x86_64" } -> "x86_64"
            else -> null
        }
    }

    fun ubuntuArchForDevice(): String? {
        val abis = Build.SUPPORTED_ABIS
        return when {
            abis.any { it == "arm64-v8a" } -> "arm64"
            abis.any { it == "x86_64" } -> "amd64"
            else -> null
        }
    }

    fun isAppineSupportedOnDevice(): Boolean = AppineRuntime.isSupportedOnDevice()

    fun isAppineBundledInApk(): Boolean {
        val nativeDir = File(context.applicationInfo.nativeLibraryDir)
        return File(nativeDir, AppineRuntime.BUNDLED_RUNNER_LIB_NAME).isFile
    }

    fun isAppineRootfsBundledInApk(): Boolean {
        return try {
            context.assets.open(AppineRuntime.BUNDLED_ROOTFS_ASSET).use { true }
        } catch (_: Throwable) {
            false
        }
    }

    fun resolveAppineExecutable(): File? {
        if (appineBinary.isFile && appineBinary.canExecute()) return appineBinary
        val bundled = File(context.applicationInfo.nativeLibraryDir, AppineRuntime.BUNDLED_RUNNER_LIB_NAME)
        return if (bundled.isFile && bundled.canExecute()) bundled else null
    }

    fun isAppineStoreReady(): Boolean =
        appineStoreDir.isDirectory && File(appineStoreDir, "meta.db").isFile

    fun isAppineInstalled(): Boolean =
        resolveAppineExecutable() != null && isAppineStoreReady() && appineVersionFile.isFile

    fun isAppineAvailable(): Boolean = isAppineInstalled()

    fun isProotSupportedOnDevice(): Boolean = prootPlatformForDevice() != null

    fun isProotBundledInApk(): Boolean {
        val nativeDir = File(context.applicationInfo.nativeLibraryDir)
        if (!File(nativeDir, "libproot.so").exists()) return false
        return try {
            context.assets.open("runtime/rootfs.tar.xz").use { true }
        } catch (_: Throwable) {
            false
        }
    }

    fun resolveProotExecutable(): File? {
        if (prootBinary.isFile && prootBinary.canExecute()) return prootBinary
        val bundled = File(context.applicationInfo.nativeLibraryDir, "libproot.so")
        return if (bundled.isFile && bundled.canExecute()) bundled else null
    }

    fun resolveProotLoader(): File? {
        if (prootLoader.isFile && prootLoader.canExecute()) return prootLoader
        val bundled = File(context.applicationInfo.nativeLibraryDir, "libproot-loader.so")
        return if (bundled.isFile) bundled else null
    }

    fun resolveProotLoader32(): File? =
        if (prootLoader32.isFile && prootLoader32.canExecute()) prootLoader32 else null

    fun resolveProotAgyGuestPath(): String =
        if (prootAgyBinary.isFile) "/usr/local/bin/agy" else "/root/.local/bin/agy"

    fun isProotRootfsReady(): Boolean =
        File(prootRootfsDir, "bin/sh").exists() || File(prootRootfsDir, "usr/bin/sh").exists()

    fun isProotInstalled(): Boolean {
        val prootOk = resolveProotExecutable() != null
        val tallocOk = File(prootLibDir, "libtalloc.so.2").exists() ||
            File(context.applicationInfo.nativeLibraryDir, "libtalloc.so").exists()
        val agyOk = (prootAgyBinary.isFile && prootAgyBinary.canExecute()) ||
            (legacyProotAgyBinary.isFile && legacyProotAgyBinary.canExecute())
        return prootOk && tallocOk && isProotRootfsReady() && agyOk
    }

    fun isProotAvailable(): Boolean = isProotInstalled()

    fun isInstalled(backend: RuntimeBackend): Boolean = when (backend) {
        RuntimeBackend.APPINE -> isAppineInstalled()
        RuntimeBackend.PROOT -> isProotInstalled()
        RuntimeBackend.NATIVE_BIONIC -> agyBinary.exists() && agyBinary.canExecute()
    }

    fun installedInfo(): InstalledInfo? = installedInfo(RuntimeBackend.NATIVE_BIONIC)

    fun installedInfo(forProot: Boolean): InstalledInfo? =
        installedInfo(if (forProot) RuntimeBackend.PROOT else RuntimeBackend.NATIVE_BIONIC)

    fun installedInfo(backend: RuntimeBackend): InstalledInfo? = when (backend) {
        RuntimeBackend.APPINE -> {
            if (!isAppineInstalled()) {
                null
            } else {
                val fallbackPlatform = appinePlatformForDevice() ?: "linux_arm64"
                readInstalledMeta(appineVersionFile, fallbackPlatform, AppineRuntime.GUEST_AGY_PATH)
            }
        }
        RuntimeBackend.PROOT -> {
            if (!isProotInstalled()) {
                null
            } else {
                val binPath = if (prootAgyBinary.isFile) {
                    prootAgyBinary.absolutePath
                } else {
                    legacyProotAgyBinary.absolutePath
                }
                val fallbackPlatform = prootPlatformForDevice() ?: "linux_arm64"
                readInstalledMeta(prootVersionFile, fallbackPlatform, binPath)
            }
        }
        RuntimeBackend.NATIVE_BIONIC -> {
            if (!agyBinary.exists() || !agyBinary.canExecute()) {
                null
            } else {
                val fallbackPlatform = nativePlatformForDevice() ?: "android_arm64"
                readInstalledMeta(versionFile, fallbackPlatform, agyBinary.absolutePath)
            }
        }
    }

    private fun readInstalledMeta(
        metaFile: File,
        fallbackPlatform: String,
        binaryPath: String,
    ): InstalledInfo {
        if (!metaFile.exists()) {
            return InstalledInfo("unknown", fallbackPlatform, binaryPath)
        }
        return try {
            val json = JSONObject(metaFile.readText())
            InstalledInfo(
                version = json.optString("version", "unknown"),
                platform = json.optString("platform", fallbackPlatform),
                binaryPath = binaryPath,
            )
        } catch (_: Exception) {
            InstalledInfo("unknown", fallbackPlatform, binaryPath)
        }
    }

    fun fetchManifest(platform: String = "android_arm64"): ReleaseManifest {
        val manifestUrl = "$MANIFEST_BASE_URL/manifests/$platform.json"
        val body = httpGetText(manifestUrl)
        val json = JSONObject(body)
        val version = json.getString("version")
        val url = json.getString("url")
        val sha512 = json.getString("sha512").lowercase().trim()
        if (version.isBlank() || url.isBlank() || sha512.length != 128) {
            throw IOException("Malformed release manifest for $platform")
        }
        return ReleaseManifest(platform, version, url, sha512)
    }

    fun installOrUpdate(listener: ProgressListener, forProot: Boolean = false): InstalledInfo =
        installOrUpdate(listener, if (forProot) RuntimeBackend.PROOT else RuntimeBackend.NATIVE_BIONIC)

    fun installOrUpdate(listener: ProgressListener, backend: RuntimeBackend): InstalledInfo = when (backend) {
        RuntimeBackend.APPINE -> installAppineEnvironment(listener)
        RuntimeBackend.PROOT -> installProotEnvironment(listener)
        RuntimeBackend.NATIVE_BIONIC -> installNativeBinary(listener)
    }

    fun installNativeBinary(listener: ProgressListener): InstalledInfo {
        val platform = nativePlatformForDevice()
            ?: throw UnsupportedOperationException(
                "原生 Android 模式需要 arm64-v8a 设备（当前 ABI: ${primaryAbi()}）。" +
                    "在 x86_64 模拟器上请切换至 PRoot Ubuntu 模式或 SSH 远程主机。",
            )

        ensureDirectories()

        listener.onProgress("manifest", 0.05, "正在获取官方 Antigravity CLI 清单 ($platform)…")
        listener.onLog("[installer] fetching manifest for $platform")
        val manifest = fetchManifest(platform)
        listener.onLog("[installer] latest version: ${manifest.version}")

        val stagingDir = File(context.cacheDir, "agy-staging").apply {
            deleteRecursivelyNoFollow(this)
            mkdirs()
        }
        val archiveFile = File(stagingDir, "agy.tar.gz")
        val extractedFile = File(stagingDir, "antigravity")

        try {
            listener.onProgress("download", 0.1, "正在下载 agy ${manifest.version}…")
            downloadAndHash(
                urlString = manifest.url,
                dest = archiveFile,
                expectedHash = manifest.sha512,
                algorithm = "SHA-512",
                progressStart = 0.10,
                progressEnd = 0.82,
                label = "agy ${manifest.version}",
                listener = listener,
            )

            listener.onProgress("extract", 0.86, "正在解压 agy ${manifest.version}…")
            extractBinaryFromTarGz(archiveFile, extractedFile)
            listener.onLog("[installer] extracted ${extractedFile.length()} bytes")

            listener.onProgress("finalize", 0.95, "正在激活原生运行环境…")
            activateExecutable(extractedFile, agyBinary)
            writeVersionMeta(versionFile, manifest)
            ensureShellShims()

            listener.onProgress("done", 1.0, "已安装原生 agy ${manifest.version}")
            listener.onLog("[installer] native ready at ${agyBinary.absolutePath}")
            return InstalledInfo(manifest.version, manifest.platform, agyBinary.absolutePath)
        } finally {
            deleteRecursivelyNoFollow(stagingDir)
        }
    }

    /**
     * Downloads and SHA-512 verifies the official Google Linux `agy` binary and installs it
     * directly into the configured Droidspaces container without downloading any PRoot rootfs.
     */
    fun installDroidspacesAgy(
        listener: ProgressListener,
        config: DroidspacesRuntime.Config,
    ): InstalledInfo {
        val linuxPlatform = prootPlatformForDevice()
            ?: throw UnsupportedOperationException("Droidspaces 模式仅支持 arm64-v8a / x86_64（当前 ABI: ${primaryAbi()}）")

        ensureDirectories()
        droidspacesDir.mkdirs()

        listener.onProgress("probe", 0.05, "正在检查 Droidspaces 容器 ${config.effectiveContainerName}…")
        val probe = DroidspacesRuntime.probe(config)
        if (!probe.suAvailable) {
            throw IllegalStateException(probe.error ?: "未获取到 Root 权限，请在 KernelSU / Magisk 中授权")
        }
        if (!probe.binaryFound) {
            throw IllegalStateException(probe.error ?: "未找到 Droidspaces 二进制：${config.effectiveBinaryPath}")
        }
        if (!probe.containerRunning) {
            throw IllegalStateException(probe.error ?: "Droidspaces 容器「${config.effectiveContainerName}」未运行")
        }

        val stagingDir = File(context.cacheDir, "agy-droidspaces-staging").apply {
            deleteRecursivelyNoFollow(this)
            mkdirs()
        }

        try {
            listener.onProgress("manifest", 0.12, "正在获取官方 Linux 版 agy 清单 ($linuxPlatform)…")
            listener.onLog("[droidspaces-installer] fetching manifest for $linuxPlatform")
            val manifest = fetchManifest(linuxPlatform)
            listener.onLog("[droidspaces-installer] latest Linux agy: ${manifest.version}")

            val agyArchive = File(stagingDir, "agy-linux.tar.gz")
            val extractedAgy = File(stagingDir, "antigravity-linux")
            downloadAndHash(
                urlString = manifest.url,
                dest = agyArchive,
                expectedHash = manifest.sha512,
                algorithm = "SHA-512",
                progressStart = 0.15,
                progressEnd = 0.78,
                label = "Linux agy ${manifest.version}",
                listener = listener,
            )

            listener.onProgress("extract", 0.82, "正在解压 Linux 版 agy ${manifest.version}…")
            extractBinaryFromTarGz(agyArchive, extractedAgy)
            listener.onLog("[droidspaces-installer] extracted ${extractedAgy.length()} bytes")

            listener.onProgress(
                "install",
                0.90,
                "正在写入容器「${config.effectiveContainerName}」:${config.effectiveAgyPath}…",
            )
            DroidspacesRuntime.installBinaryIntoContainer(config, extractedAgy)
            writeVersionMeta(
                droidspacesVersionFile,
                manifest,
                extra = mapOf(
                    "container" to config.effectiveContainerName,
                    "agyPath" to config.effectiveAgyPath,
                ),
            )

            listener.onProgress("done", 1.0, "已在 Droidspaces 容器安装 agy ${manifest.version}")
            listener.onLog("[droidspaces-installer] installed ${manifest.version} into ${config.effectiveContainerName}:${config.effectiveAgyPath}")
            return InstalledInfo(manifest.version, manifest.platform, config.effectiveAgyPath)
        } finally {
            deleteRecursivelyNoFollow(stagingDir)
        }
    }

    fun installProotEnvironment(listener: ProgressListener): InstalledInfo {
        val linuxPlatform = prootPlatformForDevice()
            ?: throw UnsupportedOperationException("PRoot Ubuntu 仅支持 arm64-v8a / x86_64（当前 ABI: ${primaryAbi()}）")
        val termuxArch = termuxArchForDevice()
            ?: throw UnsupportedOperationException("不支持的 Termux 架构: ${primaryAbi()}")
        val ubuntuArch = ubuntuArchForDevice()
            ?: throw UnsupportedOperationException("不支持的 Ubuntu 架构: ${primaryAbi()}")

        ensureDirectories()
        prootBinDir.mkdirs()
        prootLibexecDir.mkdirs()
        prootLibDir.mkdirs()

        val stagingDir = File(context.cacheDir, "agy-proot-staging").apply {
            deleteRecursivelyNoFollow(this)
            mkdirs()
        }

        try {
            // Stage 1: PRoot binary + loader + libtalloc.so.2 + libandroid-shmem.so
            ensureProotBinaries(termuxArch, stagingDir, listener)

            // Stage 2: Ubuntu 24.04 Base rootfs (from bundled asset or on-demand download)
            val ubuntuArchive = ensureUbuntuRootfs(ubuntuArch, stagingDir, listener)

            // Stage 3: Google official Linux `agy` binary inside rootfs/usr/local/bin/agy
            listener.onProgress("manifest", 0.70, "正在获取官方 Linux 版 agy 清单 ($linuxPlatform)…")
            listener.onLog("[proot-installer] fetching manifest for $linuxPlatform")
            val manifest = fetchManifest(linuxPlatform)
            listener.onLog("[proot-installer] latest Linux agy: ${manifest.version}")

            val agyArchive = File(stagingDir, "agy-linux.tar.gz")
            val extractedAgy = File(stagingDir, "antigravity-linux")
            downloadAndHash(
                urlString = manifest.url,
                dest = agyArchive,
                expectedHash = manifest.sha512,
                algorithm = "SHA-512",
                progressStart = 0.72,
                progressEnd = 0.92,
                label = "Linux agy ${manifest.version}",
                listener = listener,
            )

            listener.onProgress("extract", 0.94, "正在安装 Linux 版 agy ${manifest.version}…")
            extractBinaryFromTarGz(agyArchive, extractedAgy)
            activateExecutable(extractedAgy, prootAgyBinary)

            // Ensure rootfs runtime config (DNS, hosts, apt sandbox, CA certs) is always fresh.
            configureRootfsDefaults(prootRootfsDir, listener)
            writeVersionMeta(prootVersionFile, manifest, extra = mapOf("ubuntuArchive" to ubuntuArchive))

            listener.onProgress("done", 1.0, "PRoot Ubuntu + agy ${manifest.version} 已就绪")
            listener.onLog("[proot-installer] ready at ${prootAgyBinary.absolutePath}")
            return InstalledInfo(manifest.version, manifest.platform, prootAgyBinary.absolutePath)
        } finally {
            deleteRecursivelyNoFollow(stagingDir)
        }
    }

    /**
     * Installs or updates the Appine Debian 13 ("trixie") runtime backend:
     *  1. Locates the bundled or installed `libappine_run.so` (`agy-appine-runner`).
     *  2. Imports Debian 13 (`trixie`) arm64 rootfs from APK assets or SHA-256 verified download
     *     into Appine's SQLite inode store (`filesDir/runtime/appine/store`).
     *  3. Writes `/etc/resolv.conf` (`127.0.0.53`), `/etc/hosts`, Debian `trixie` APT sources,
     *     `/etc/profile.d/agy-appine.sh`, and Android system CA certificates into the store.
     *  4. Reuses the official Google `linux_arm64` `agy` manifest + SHA-512 verification + tar.gz
     *     extraction pipeline and stream-imports `agy` into `/usr/local/bin/agy` inside the store.
     */
    fun installAppineEnvironment(listener: ProgressListener): InstalledInfo {
        if (!isAppineSupportedOnDevice()) {
            throw UnsupportedOperationException(
                "Appine Debian 13 需要 Android 11+ (API ${AppineRuntime.MIN_ANDROID_API}+) 与 arm64-v8a 设备" +
                    "（当前 API ${Build.VERSION.SDK_INT} · ABI ${primaryAbi()}）。请切换至原生运行或 PRoot Ubuntu 模式。",
            )
        }
        val linuxPlatform = appinePlatformForDevice() ?: "linux_arm64"
        ensureDirectories()
        appineBinDir.mkdirs()

        val stagingDir = File(context.cacheDir, "agy-appine-staging").apply {
            deleteRecursivelyNoFollow(this)
            mkdirs()
        }

        try {
            // Stage 1: Locate Appine runner executable (bundled libappine_run.so or local copy).
            val runnerExe = ensureAppineRunner(listener)

            // Stage 2: Import Debian 13 (trixie) rootfs into Appine inode store (idempotent).
            val rootfsSource = ensureAppineDebian13Store(runnerExe, stagingDir, listener)

            // Stage 3: Configure DNS (127.0.0.53), hosts, Debian trixie apt sources, and Android CAs.
            configureAppineDebian13Store(runnerExe, stagingDir, listener)

            // Stage 4: Reuse existing Google official Linux `agy` download, SHA-512 verify, and extract.
            listener.onProgress("manifest", 0.66, "正在获取官方 Linux 版 agy 清单 ($linuxPlatform)…")
            listener.onLog("[appine-installer] fetching manifest for $linuxPlatform")
            val manifest = fetchManifest(linuxPlatform)
            listener.onLog("[appine-installer] latest Linux agy: ${manifest.version}")

            val agyArchive = File(stagingDir, "agy-linux.tar.gz")
            val extractedAgy = File(stagingDir, "antigravity-linux")
            downloadAndHash(
                urlString = manifest.url,
                dest = agyArchive,
                expectedHash = manifest.sha512,
                algorithm = "SHA-512",
                progressStart = 0.68,
                progressEnd = 0.90,
                label = "Linux agy ${manifest.version}",
                listener = listener,
            )

            listener.onProgress("extract", 0.92, "正在解压并写入 Linux 版 agy ${manifest.version}…")
            extractBinaryFromTarGz(agyArchive, extractedAgy)
            listener.onLog("[appine-installer] importing agy (${extractedAgy.length()} B) into Appine store")
            AppineRuntime.runRunnerTool(
                runnerExe = runnerExe,
                args = listOf(
                    "--rootfs", appineStoreDir.absolutePath,
                    "--import-file", "${extractedAgy.absolutePath}:${AppineRuntime.GUEST_AGY_PATH}:0755",
                ),
                timeoutSec = 180L,
            )

            listener.onProgress("finalize", 0.98, "正在激活 Appine Debian 13 环境…")
            writeVersionMeta(
                appineVersionFile,
                manifest,
                extra = mapOf(
                    "backend" to RuntimeBackend.APPINE.wireValue,
                    "distro" to "debian-13-${AppineRuntime.DEBIAN13_CODENAME}",
                    "appineVersion" to AppineRuntime.APPINE_VERSION,
                    "appineCommit" to AppineRuntime.APPINE_COMMIT,
                    "rootfsSource" to rootfsSource,
                ),
            )

            listener.onProgress("done", 1.0, "Appine Debian 13 + agy ${manifest.version} 已就绪")
            listener.onLog("[appine-installer] ready at ${appineStoreDir.absolutePath}")
            return InstalledInfo(manifest.version, manifest.platform, AppineRuntime.GUEST_AGY_PATH)
        } finally {
            deleteRecursivelyNoFollow(stagingDir)
        }
    }

    private fun ensureAppineRunner(listener: ProgressListener): File {
        resolveAppineExecutable()?.let { exe ->
            listener.onLog("[appine-installer] using runner at ${exe.absolutePath}")
            return exe
        }
        throw IOException(
            "当前 APK 未内置 Appine 引擎（缺少 ${AppineRuntime.BUNDLED_RUNNER_LIB_NAME}）。" +
                "请使用 ./runtime/build-appine.sh 构建包含 Appine 的安装包，或暂且切换为 PRoot Ubuntu / 原生运行模式。",
        )
    }

    private fun ensureAppineDebian13Store(
        runnerExe: File,
        stagingDir: File,
        listener: ProgressListener,
    ): String {
        if (isAppineStoreReady()) {
            listener.onLog("[appine-installer] Debian 13 store already ready at ${appineStoreDir.absolutePath}")
            return "existing"
        }

        val tarball = File(stagingDir, "debian13-trixie-arm64.tar.gz")
        val sourceLabel: String
        val bundledStream = try {
            context.assets.open(AppineRuntime.BUNDLED_ROOTFS_ASSET)
        } catch (_: Throwable) {
            null
        }
        if (bundledStream != null) {
            listener.onProgress("rootfs", 0.14, "正在读取内置 Debian 13 (trixie) 镜像…")
            listener.onLog("[appine-installer] staging bundled ${AppineRuntime.BUNDLED_ROOTFS_ASSET}")
            bundledStream.use { input ->
                FileOutputStream(tarball).use { output -> input.copyTo(output) }
            }
            sourceLabel = "bundled-appine-debian13.tar.gz"
        } else {
            listener.onProgress("rootfs", 0.10, "正在下载 Debian 13 (trixie) 官方镜像 (~50 MB)…")
            listener.onLog("[appine-installer] downloading ${AppineRuntime.DEBIAN13_ROOTFS_URL}")
            downloadAndHash(
                urlString = AppineRuntime.DEBIAN13_ROOTFS_URL,
                dest = tarball,
                expectedHash = AppineRuntime.DEBIAN13_ROOTFS_SHA256,
                algorithm = "SHA-256",
                progressStart = 0.10,
                progressEnd = 0.44,
                label = "Debian 13 (trixie) arm64",
                listener = listener,
            )
            sourceLabel = "debuerreotype-trixie-${AppineRuntime.DEBIAN13_COMMIT.take(12)}"
        }

        listener.onProgress("import-rootfs", 0.48, "正在导入 Debian 13 到 Appine 文件存储…")
        val storeTmp = File(appineDir, "store.new").apply {
            deleteRecursivelyNoFollow(this)
            mkdirs()
        }
        try {
            val out = AppineRuntime.runRunnerTool(
                runnerExe = runnerExe,
                args = listOf(
                    "--rootfs", storeTmp.absolutePath,
                    "--import", tarball.absolutePath,
                ),
                timeoutSec = 240L,
            )
            if (out.isNotBlank()) {
                listener.onLog("[appine-installer] ${out.trim()}")
            }
            if (appineStoreDir.exists()) {
                deleteRecursivelyNoFollow(appineStoreDir)
            }
            if (!storeTmp.renameTo(appineStoreDir)) {
                throw IOException("无法激活 Appine Debian 13 存储目录")
            }
        } catch (t: Throwable) {
            deleteRecursivelyNoFollow(storeTmp)
            throw t
        }
        listener.onLog("[appine-installer] Debian 13 store imported at ${appineStoreDir.absolutePath}")
        return sourceLabel
    }

    private fun configureAppineDebian13Store(
        runnerExe: File,
        stagingDir: File,
        listener: ProgressListener,
    ) {
        listener.onProgress("configure", 0.58, "正在配置 Debian 13 DNS、APT 源与系统证书…")
        val filesToWrite = listOf(
            "/etc/resolv.conf:0644" to AppineRuntime.DEBIAN13_RESOLV_CONF,
            "/etc/hosts:0644" to AppineRuntime.DEBIAN13_HOSTS,
            "/etc/apt/sources.list.d/debian.sources:0644" to AppineRuntime.DEBIAN13_APT_SOURCES,
            "/etc/apt/apt.conf.d/99agy-appine:0644" to AppineRuntime.DEBIAN13_APT_CONF,
            "/etc/profile.d/agy-appine.sh:0644" to AppineRuntime.DEBIAN13_PROFILE_SCRIPT,
        )
        for ((spec, content) in filesToWrite) {
            AppineRuntime.runRunnerTool(
                runnerExe = runnerExe,
                args = listOf(
                    "--rootfs", appineStoreDir.absolutePath,
                    "--write-file", spec,
                ),
                stdinBytes = content.toByteArray(Charsets.UTF_8),
                timeoutSec = 60L,
            )
        }

        val caTemp = File(stagingDir, "ca-certificates.crt")
        val certCount = exportAndroidCaBundle(caTemp)
        if (certCount > 0 && caTemp.isFile) {
            AppineRuntime.runRunnerTool(
                runnerExe = runnerExe,
                args = listOf(
                    "--rootfs", appineStoreDir.absolutePath,
                    "--import-file", "${caTemp.absolutePath}:/etc/ssl/certs/ca-certificates.crt:0644",
                ),
                timeoutSec = 60L,
            )
            listener.onLog("[appine-installer] synced $certCount Android CA certs into Debian 13 store")
        }
    }

    private fun ensureProotBinaries(
        termuxArch: String,
        stagingDir: File,
        listener: ProgressListener,
    ) {
        val talloc2 = File(prootLibDir, "libtalloc.so.2")
        val shmem = File(prootLibDir, "libandroid-shmem.so")
        if (prootBinary.isFile && prootBinary.canExecute() &&
            prootLoader.isFile && prootLoader.canExecute() &&
            talloc2.isFile && shmem.isFile
        ) {
            listener.onLog("[proot-installer] proot binaries already present, skipping download")
            return
        }

        // Fast path: copy bundled jniLibs if APK was built with runtime/build-rootfs.sh.
        val nativeDir = File(context.applicationInfo.nativeLibraryDir)
        val bundledProot = File(nativeDir, "libproot.so")
        val bundledTalloc = File(nativeDir, "libtalloc.so")
        val bundledShmem = File(nativeDir, "libandroid-shmem.so")
        val bundledLoader = File(nativeDir, "libproot-loader.so")
        if (bundledProot.isFile && bundledTalloc.isFile && bundledShmem.isFile) {
            listener.onProgress("proot", 0.08, "正在准备内置 PRoot 组件…")
            activateExecutable(bundledProot, prootBinary)
            if (bundledLoader.isFile) activateExecutable(bundledLoader, prootLoader)
            activateExecutable(bundledTalloc, talloc2)
            activateExecutable(bundledTalloc, File(prootLibDir, "libtalloc.so"))
            activateExecutable(bundledShmem, shmem)
            listener.onLog("[proot-installer] staged bundled proot binaries from jniLibs")
            return
        }

        // On-demand path: fetch Termux Packages index + proot/libtalloc/libandroid-shmem .debs (~144 KB total).
        listener.onProgress("proot", 0.05, "正在获取 PRoot 运行时索引 ($termuxArch)…")
        val indexUrl = "$TERMUX_REPO/dists/stable/main/binary-$termuxArch/Packages"
        listener.onLog("[proot-installer] fetching $indexUrl")
        val indexText = httpGetText(indexUrl)

        val pkgNames = listOf("proot", "libtalloc", "libandroid-shmem")
        val refs = pkgNames.map { pkg ->
            parseTermuxPackageEntry(indexText, pkg)
                ?: throw IOException("Termux 仓库索引中未找到包: $pkg ($termuxArch)")
        }

        refs.forEachIndexed { idx, ref ->
            val pStart = 0.08 + idx * 0.04
            val pEnd = pStart + 0.035
            val debFile = File(stagingDir, "${ref.name}.deb")
            downloadAndHash(
                urlString = "$TERMUX_REPO/${ref.filename}",
                dest = debFile,
                expectedHash = ref.sha256,
                algorithm = "SHA-256",
                progressStart = pStart,
                progressEnd = pEnd,
                label = "${ref.name} ${ref.version}",
                listener = listener,
            )
            extractTermuxDebBinaries(ref.name, debFile, listener)
        }

        if (!prootBinary.isFile || !talloc2.isFile || !shmem.isFile) {
            throw IOException("PRoot 组件解压不完整（缺少 proot / libtalloc.so.2 / libandroid-shmem.so）")
        }
        listener.onLog("[proot-installer] proot + loader + libs installed in ${prootDir.absolutePath}")
    }

    private fun extractTermuxDebBinaries(
        pkgName: String,
        debFile: File,
        listener: ProgressListener,
    ) {
        ArArchiveInputStream(BufferedInputStream(FileInputStream(debFile))).use { ar ->
            var arEntry = ar.nextEntry
            while (arEntry != null) {
                val entryName = arEntry.name.trimEnd('/')
                if (entryName.startsWith("data.tar")) {
                    val dataBytes = ByteArrayOutputStream().apply { ar.copyTo(this) }.toByteArray()
                    val tarStream: InputStream = when {
                        entryName.endsWith(".xz") -> XZCompressorInputStream(ByteArrayInputStream(dataBytes))
                        entryName.endsWith(".gz") -> GzipCompressorInputStream(ByteArrayInputStream(dataBytes))
                        else -> ByteArrayInputStream(dataBytes)
                    }
                    TarArchiveInputStream(tarStream).use { tar ->
                        var entry = tar.nextEntry
                        while (entry != null) {
                            if (entry.isFile && !entry.isSymbolicLink) {
                                val base = File(entry.name).name
                                when (pkgName) {
                                    "proot" -> when {
                                        entry.name.endsWith("/bin/proot") -> {
                                            writeTarEntryToFile(tar, prootBinary, executable = true)
                                            listener.onLog("[proot-installer] extracted proot (${prootBinary.length()} B)")
                                        }
                                        entry.name.endsWith("/libexec/proot/loader") -> {
                                            writeTarEntryToFile(tar, prootLoader, executable = true)
                                            listener.onLog("[proot-installer] extracted loader (${prootLoader.length()} B)")
                                        }
                                        entry.name.endsWith("/libexec/proot/loader32") -> {
                                            writeTarEntryToFile(tar, prootLoader32, executable = true)
                                        }
                                    }
                                    "libtalloc" -> if (base.startsWith("libtalloc.so")) {
                                        val target2 = File(prootLibDir, "libtalloc.so.2")
                                        writeTarEntryToFile(tar, target2, executable = true)
                                        activateExecutable(target2, File(prootLibDir, "libtalloc.so"))
                                        listener.onLog("[proot-installer] extracted libtalloc.so.2 (${target2.length()} B)")
                                    }
                                    "libandroid-shmem" -> if (base.startsWith("libandroid-shmem.so")) {
                                        val target = File(prootLibDir, "libandroid-shmem.so")
                                        writeTarEntryToFile(tar, target, executable = true)
                                        listener.onLog("[proot-installer] extracted libandroid-shmem.so (${target.length()} B)")
                                    }
                                }
                            }
                            entry = tar.nextEntry
                        }
                    }
                    return
                }
                arEntry = ar.nextEntry
            }
        }
        throw IOException("$pkgName.deb 中未找到 data.tar.*")
    }

    private fun writeTarEntryToFile(tar: TarArchiveInputStream, dest: File, executable: Boolean) {
        dest.parentFile?.mkdirs()
        val tmp = File(dest.parentFile, ".${dest.name}.tmp")
        FileOutputStream(tmp).use { out -> tar.copyTo(out) }
        if (executable) {
            activateExecutable(tmp, dest)
            tmp.delete()
        } else {
            if (!tmp.renameTo(dest)) {
                tmp.copyTo(dest, overwrite = true)
                tmp.delete()
            }
        }
    }

    private fun ensureUbuntuRootfs(
        ubuntuArch: String,
        stagingDir: File,
        listener: ProgressListener,
    ): String {
        if (isProotRootfsReady()) {
            listener.onLog("[proot-installer] Ubuntu rootfs already unpacked at ${prootRootfsDir.absolutePath}")
            return "existing"
        }

        // Fast path: unpack bundled assets/runtime/rootfs.tar.xz if present in APK.
        val bundledStream = try {
            context.assets.open("runtime/rootfs.tar.xz")
        } catch (_: Throwable) {
            null
        }
        if (bundledStream != null) {
            listener.onProgress("rootfs", 0.24, "正在解压内置 Ubuntu 24.04 容器镜像…")
            listener.onLog("[proot-installer] extracting bundled assets/runtime/rootfs.tar.xz")
            val rootfsTmp = File(runtimeRoot, "rootfs.new").apply {
                deleteRecursivelyNoFollow(this)
                mkdirs()
            }
            try {
                bundledStream.use { raw ->
                    XZCompressorInputStream(BufferedInputStream(raw)).use { xz ->
                        extractRootfsTar(xz, rootfsTmp, listener)
                    }
                }
                if (prootRootfsDir.exists()) {
                    deleteRecursivelyNoFollow(prootRootfsDir)
                }
                if (!rootfsTmp.renameTo(prootRootfsDir)) {
                    throw IOException("无法激活内置 Ubuntu 根文件系统目录")
                }
            } catch (t: Throwable) {
                deleteRecursivelyNoFollow(rootfsTmp)
                throw t
            }
            return "bundled-rootfs.tar.xz"
        }

        // On-demand path: download latest Ubuntu 24.04 Base tarball + verify SHA-256.
        listener.onProgress("rootfs", 0.22, "正在查询 Ubuntu 24.04 Base 镜像 ($ubuntuArch)…")
        val sumsUrl = "$UBUNTU_BASE_MIRROR/SHA256SUMS"
        listener.onLog("[proot-installer] fetching $sumsUrl")
        val sumsText = httpGetText(sumsUrl)
        val ref = parseLatestUbuntuBaseEntry(sumsText, ubuntuArch)
            ?: throw IOException("未在 Ubuntu 24.04 SHA256SUMS 中找到 $ubuntuArch 镜像")
        listener.onLog("[proot-installer] selected ${ref.filename}")

        val tarball = File(stagingDir, ref.filename)
        downloadAndHash(
            urlString = "$UBUNTU_BASE_MIRROR/${ref.filename}",
            dest = tarball,
            expectedHash = ref.sha256,
            algorithm = "SHA-256",
            progressStart = 0.25,
            progressEnd = 0.56,
            label = ref.filename,
            listener = listener,
        )

        listener.onProgress("extract-rootfs", 0.58, "正在解压 Ubuntu 24.04 根文件系统…")
        val rootfsTmp = File(runtimeRoot, "rootfs.new").apply {
            deleteRecursivelyNoFollow(this)
            mkdirs()
        }
        try {
            GzipCompressorInputStream(BufferedInputStream(FileInputStream(tarball))).use { gz ->
                extractRootfsTar(gz, rootfsTmp, listener)
            }
            if (prootRootfsDir.exists()) {
                deleteRecursivelyNoFollow(prootRootfsDir)
            }
            if (!rootfsTmp.renameTo(prootRootfsDir)) {
                throw IOException("无法激活 Ubuntu 根文件系统目录")
            }
        } catch (t: Throwable) {
            deleteRecursivelyNoFollow(rootfsTmp)
            throw t
        }
        listener.onLog("[proot-installer] Ubuntu rootfs ready at ${prootRootfsDir.absolutePath}")
        return ref.filename
    }

    private fun extractRootfsTar(
        tarBytes: InputStream,
        destRoot: File,
        listener: ProgressListener,
    ) {
        var count = 0
        TarArchiveInputStream(tarBytes).use { tar ->
            var entry = tar.nextEntry
            while (entry != null) {
                val rel = sanitizeArchiveEntryPath(entry.name)
                if (rel == null || rel == "dev" || rel.startsWith("dev/") ||
                    entry.isBlockDevice || entry.isCharacterDevice || entry.isFIFO
                ) {
                    entry = tar.nextEntry
                    continue
                }
                val outFile = File(destRoot, rel)
                when {
                    entry.isDirectory -> {
                        outFile.mkdirs()
                        chmodSafe(outFile, (entry.mode and 0x1FF) or 0b111_000_000)
                    }
                    entry.isSymbolicLink -> {
                        outFile.parentFile?.mkdirs()
                        deletePathForce(outFile)
                        runCatching { Os.symlink(entry.linkName, outFile.absolutePath) }
                    }
                    entry.isLink -> {
                        val linkRel = sanitizeArchiveEntryPath(entry.linkName)
                        if (linkRel != null) {
                            val target = File(destRoot, linkRel)
                            outFile.parentFile?.mkdirs()
                            deletePathForce(outFile)
                            val linked = runCatching { Os.link(target.absolutePath, outFile.absolutePath) }.isSuccess
                            if (!linked && target.isFile) {
                                runCatching { target.copyTo(outFile, overwrite = true) }
                            } else if (!linked) {
                                runCatching { Os.symlink("/$linkRel", outFile.absolutePath) }
                            }
                        }
                    }
                    entry.isFile -> {
                        outFile.parentFile?.mkdirs()
                        deletePathForce(outFile)
                        FileOutputStream(outFile).use { out -> tar.copyTo(out) }
                        val mode = (entry.mode and 0x1FF) or 0b110_000_000
                        chmodSafe(outFile, mode)
                    }
                }
                count++
                if (count % 1500 == 0) {
                    val frac = (0.58 + (count / 25000.0).coerceAtMost(0.10))
                    listener.onProgress("extract-rootfs", frac, "正在解压 Ubuntu 文件 ($count)…")
                }
                entry = tar.nextEntry
            }
        }
        listener.onLog("[proot-installer] unpacked $count entries into ${destRoot.name}")
    }

    private fun configureRootfsDefaults(rootfsDir: File, listener: ProgressListener) {
        File(rootfsDir, "root/workspace").mkdirs()
        File(rootfsDir, "usr/local/bin").mkdirs()
        File(rootfsDir, ".l2s").mkdirs()
        val tmpDir = File(rootfsDir, "tmp").apply { mkdirs() }
        chmodSafe(tmpDir, 0b111_111_111)

        val etcDir = File(rootfsDir, "etc").apply { mkdirs() }
        val resolv = File(etcDir, "resolv.conf")
        deletePathForce(resolv)
        resolv.writeText("nameserver 8.8.8.8\nnameserver 1.1.1.1\n", Charsets.UTF_8)

        val hosts = File(etcDir, "hosts")
        if (!hosts.isFile) {
            hosts.writeText("127.0.0.1 localhost\n::1 localhost\n", Charsets.UTF_8)
        }

        // Prevent apt `_apt` sandbox privilege-drop errors inside unprivileged PRoot.
        val aptConfDir = File(etcDir, "apt/apt.conf.d").apply { mkdirs() }
        File(aptConfDir, "99agy-proot").writeText(
            "APT::Sandbox::User \"root\";\n",
            Charsets.UTF_8,
        )

        // Export Android system CA certificates into /etc/ssl/certs/ca-certificates.crt
        // so HTTPS works immediately inside minimal Ubuntu Base (even before `apt install ca-certificates`).
        val certCount = exportAndroidCaBundle(File(etcDir, "ssl/certs/ca-certificates.crt"))
        if (certCount > 0) {
            listener.onLog("[proot-installer] synced $certCount system CA certs into rootfs")
        }
    }

    private fun exportAndroidCaBundle(dest: File): Int {
        return try {
            val ks = KeyStore.getInstance("AndroidCAStore")
            ks.load(null)
            val encoder = Base64.getMimeEncoder(64, "\n".toByteArray(Charsets.US_ASCII))
            val sb = StringBuilder()
            var count = 0
            val aliases = ks.aliases()
            while (aliases.hasMoreElements()) {
                val alias = aliases.nextElement()
                val cert = ks.getCertificate(alias) as? X509Certificate ?: continue
                sb.append("-----BEGIN CERTIFICATE-----\n")
                sb.append(encoder.encodeToString(cert.encoded))
                sb.append("\n-----END CERTIFICATE-----\n")
                count++
            }
            if (count > 0) {
                dest.parentFile?.mkdirs()
                deletePathForce(dest)
                dest.writeText(sb.toString(), Charsets.US_ASCII)
            }
            count
        } catch (_: Throwable) {
            0
        }
    }

    private fun activateExecutable(src: File, dest: File) {
        dest.parentFile?.mkdirs()
        val staged = File(dest.parentFile, ".${dest.name}.new")
        src.copyTo(staged, overwrite = true)
        staged.setExecutable(true, false)
        chmodSafe(staged, 0b111_101_101)
        if (!staged.renameTo(dest)) {
            staged.copyTo(dest, overwrite = true)
            staged.delete()
        }
        dest.setExecutable(true, false)
        chmodSafe(dest, 0b111_101_101)
    }

    private fun writeVersionMeta(
        target: File,
        manifest: ReleaseManifest,
        extra: Map<String, String> = emptyMap(),
    ) {
        val meta = JSONObject().apply {
            put("version", manifest.version)
            put("platform", manifest.platform)
            put("sha512", manifest.sha512)
            put("installedAtMs", System.currentTimeMillis())
            for ((k, v) in extra) put(k, v)
        }
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, ".${target.name}.tmp")
        tmp.writeText(meta.toString(2))
        if (!tmp.renameTo(target)) {
            tmp.copyTo(target, overwrite = true)
            tmp.delete()
        }
    }

    private fun chmodSafe(file: File, mode: Int) {
        try {
            Os.chmod(file.absolutePath, mode)
        } catch (_: Throwable) {}
    }

    private fun deletePathForce(file: File) {
        try {
            Files.deleteIfExists(file.toPath())
        } catch (_: Throwable) {
            file.delete()
        }
    }

    fun ensureDirectories() {
        runtimeRoot.mkdirs()
        binDir.mkdirs()
        homeDir.mkdirs()
        workspaceDir.mkdirs()
        File(homeDir, ".cache/tmp").mkdirs()
        File(context.cacheDir, "tmp").mkdirs()
        ensureShellShims()
    }

    /**
     * Installs an executable `bash` compatibility shim inside [binDir] (which is prepended to
     * `PATH` for `agy`) because Android ships `/system/bin/sh` (`mksh`) without `bash` while
     * `agy`'s built-in `run_command` tool looks up `bash` on `$PATH`.
     */
    fun ensureShellShims(): File = writeBashShim(binDir)

    fun resetRuntime(keepHome: Boolean = true) {
        // Always detach phone-storage shortcuts before wiping directories so no symlink
        // inside runtimeRoot or homeDir can ever reach shared storage.
        PhoneStorage.syncShortcuts(homeDir, prootRootfsDir, enabled = false)
        deleteRecursivelyNoFollow(runtimeRoot)
        if (!keepHome) {
            deleteRecursivelyNoFollow(homeDir)
        }
        ensureDirectories()
    }

    private fun httpGetText(urlString: String): String {
        val conn = (URL(urlString).openConnection() as HttpURLConnection).apply {
            connectTimeout = 20_000
            readTimeout = 30_000
            instanceFollowRedirects = true
            requestMethod = "GET"
            setRequestProperty("User-Agent", "agy-go/1.0.0")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IOException("HTTP $code 请求失败 ($urlString)")
            }
            return conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
        } finally {
            conn.disconnect()
        }
    }

    private fun downloadAndHash(
        urlString: String,
        dest: File,
        expectedHash: String,
        algorithm: String,
        progressStart: Double,
        progressEnd: Double,
        label: String,
        listener: ProgressListener,
    ) {
        val conn = (URL(urlString).openConnection() as HttpURLConnection).apply {
            connectTimeout = 25_000
            readTimeout = 90_000
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", "agy-go/1.0.0")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IOException("下载 $label 失败 (HTTP $code)")
            }
            val total = conn.contentLengthLong
            val digest = MessageDigest.getInstance(algorithm)
            var downloaded = 0L
            var lastReportedPct = -1
            val span = (progressEnd - progressStart).coerceAtLeast(0.01)

            BufferedInputStream(conn.inputStream).use { input ->
                FileOutputStream(dest).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        output.write(buffer, 0, read)
                        digest.update(buffer, 0, read)
                        downloaded += read
                        if (total > 0) {
                            val pct = ((downloaded * 100) / total).toInt()
                            if (pct != lastReportedPct && pct % 2 == 0) {
                                lastReportedPct = pct
                                val fraction = progressStart + (span * downloaded / total.toDouble())
                                val mb = downloaded / (1024.0 * 1024.0)
                                val totalMb = total / (1024.0 * 1024.0)
                                listener.onProgress(
                                    "download",
                                    fraction.coerceIn(progressStart, progressEnd),
                                    String.format("正在下载 %s (%.1f / %.1f MB · %d%%)", label, mb, totalMb, pct),
                                )
                            }
                        }
                    }
                }
            }

            listener.onProgress("verify", progressEnd, "正在校验 $label ($algorithm)…")
            val actualHash = digest.digest().joinToString("") { "%02x".format(it) }
            if (actualHash != expectedHash.lowercase().trim()) {
                dest.delete()
                throw SecurityException(
                    "$algorithm 校验失败 ($label)! Expected $expectedHash, got $actualHash",
                )
            }
            listener.onLog("[installer] $algorithm verified for $label (${downloaded / 1024} KB)")
        } finally {
            conn.disconnect()
        }
    }

    private fun extractBinaryFromTarGz(archive: File, outputFile: File) {
        TarArchiveInputStream(GzipCompressorInputStream(BufferedInputStream(FileInputStream(archive)))).use { tar ->
            var entry = tar.nextEntry
            while (entry != null) {
                val baseName = File(entry.name).name
                if (entry.isFile && !entry.isSymbolicLink && entry.size > 0 &&
                    (baseName == "antigravity" || baseName == "agy")
                ) {
                    FileOutputStream(outputFile).use { out ->
                        tar.copyTo(out)
                    }
                    return
                }
                entry = tar.nextEntry
            }
        }
        throw IOException("Archive did not contain expected 'antigravity' binary")
    }

    companion object {
        const val MANIFEST_BASE_URL =
            "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app"
        const val TERMUX_REPO =
            "https://packages.termux.dev/apt/termux-main"
        const val UBUNTU_BASE_MIRROR =
            "https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release"

        /**
         * Recursively deletes [target] without ever following symbolic links (unlike Kotlin's
         * `File.deleteRecursively()`, which traverses directory symlinks and could wipe external
         * storage if `手机存储 -> /storage/emulated/0` is present).
         */
        internal fun deleteRecursivelyNoFollow(target: File) {
            val root = target.toPath()
            if (!Files.exists(root, LinkOption.NOFOLLOW_LINKS)) return
            if (Files.isSymbolicLink(root) || !Files.isDirectory(root, LinkOption.NOFOLLOW_LINKS)) {
                runCatching { Files.deleteIfExists(root) }
                return
            }
            runCatching {
                Files.walkFileTree(
                    root,
                    object : SimpleFileVisitor<Path>() {
                        override fun preVisitDirectory(dir: Path, attrs: BasicFileAttributes): FileVisitResult {
                            if (Files.isSymbolicLink(dir)) {
                                runCatching { Files.deleteIfExists(dir) }
                                return FileVisitResult.SKIP_SUBTREE
                            }
                            return FileVisitResult.CONTINUE
                        }

                        override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                            runCatching { Files.deleteIfExists(file) }
                            return FileVisitResult.CONTINUE
                        }

                        override fun visitFileFailed(file: Path, exc: IOException): FileVisitResult {
                            runCatching { Files.deleteIfExists(file) }
                            return FileVisitResult.CONTINUE
                        }

                        override fun postVisitDirectory(dir: Path, exc: IOException?): FileVisitResult {
                            runCatching { Files.deleteIfExists(dir) }
                            return FileVisitResult.CONTINUE
                        }
                    },
                )
            }
        }

        /** Parses a single package stanza (`Filename`, `SHA256`, `Version`) from a Debian/Termux `Packages` file. */
        fun parseTermuxPackageEntry(packagesText: String, wantPackage: String): TermuxPackageRef? {
            var curPkg = ""
            var curVer = ""
            var curFile = ""
            var curSha256 = ""

            fun flush(): TermuxPackageRef? {
                if (curPkg == wantPackage && curFile.isNotBlank() && curSha256.length == 64) {
                    return TermuxPackageRef(curPkg, curVer, curFile, curSha256.lowercase())
                }
                curPkg = ""
                curVer = ""
                curFile = ""
                curSha256 = ""
                return null
            }

            for (raw in packagesText.lineSequence()) {
                val line = raw.trimEnd('\r')
                if (line.isBlank()) {
                    flush()?.let { return it }
                    continue
                }
                if (line[0].isWhitespace()) continue
                val idx = line.indexOf(':')
                if (idx <= 0) continue
                val key = line.substring(0, idx).trim()
                val value = line.substring(idx + 1).trim()
                when (key) {
                    "Package" -> curPkg = value
                    "Version" -> curVer = value
                    "Filename" -> curFile = value
                    "SHA256" -> curSha256 = value
                }
            }
            return flush()
        }

        /** Picks the latest Ubuntu 24.04.x base tarball for [ubuntuArch] (`arm64` / `amd64`) from `SHA256SUMS`. */
        fun parseLatestUbuntuBaseEntry(sha256Sums: String, ubuntuArch: String): UbuntuRootfsRef? {
            val regex = Regex(
                """^([0-9a-fA-F]{64})\s+\*?(ubuntu-base-24\.04\.(\d+)-base-${Regex.escape(ubuntuArch)}\.tar\.gz)$""",
            )
            var best: UbuntuRootfsRef? = null
            for (raw in sha256Sums.lineSequence()) {
                val m = regex.matchEntire(raw.trim()) ?: continue
                val sha = m.groupValues[1].lowercase()
                val file = m.groupValues[2]
                val point = m.groupValues[3].toIntOrNull() ?: 0
                if (best == null || point >= best.pointVersion) {
                    best = UbuntuRootfsRef(filename = file, sha256 = sha, pointVersion = point)
                }
            }
            return best
        }

        /** Normalizes a tar archive member path and rejects any `..` traversal outside the target root. */
        fun sanitizeArchiveEntryPath(rawName: String): String? {
            var cleaned = rawName.trim().replace('\\', '/')
            while (cleaned.startsWith("./")) cleaned = cleaned.removePrefix("./")
            cleaned = cleaned.trimStart('/')
            if (cleaned.isEmpty() || cleaned == ".") return null
            val parts = cleaned.split('/').filter { it.isNotEmpty() && it != "." }
            if (parts.isEmpty() || parts.any { it == ".." }) return null
            return parts.joinToString("/")
        }

        val BASH_SHIM_SCRIPT: String =
            """
            |#!/system/bin/sh
            |# AGY Go Android bash shim: delegates bash invocations to Android /system/bin/sh (mksh).
            |SHELL_BIN="${"$"}{AGY_SH_BIN:-/system/bin/sh}"
            |n=${"$"}#
            |i=0
            |skip_next=0
            |keep_next=0
            |end_opts=0
            |while [ "${"$"}i" -lt "${"$"}n" ]; do
            |  arg=${"$"}1
            |  shift
            |  i=${"$"}((i + 1))
            |  if [ "${"$"}skip_next" -eq 1 ]; then
            |    skip_next=0
            |    continue
            |  fi
            |  if [ "${"$"}keep_next" -eq 1 ]; then
            |    keep_next=0
            |    set -- "${"$"}@" "${"$"}arg"
            |    continue
            |  fi
            |  if [ "${"$"}end_opts" -eq 1 ]; then
            |    set -- "${"$"}@" "${"$"}arg"
            |    continue
            |  fi
            |  case "${"$"}arg" in
            |    --version)
            |      printf '%s\n' "GNU bash, version 5.2.0(1)-release (aarch64-linux-android; agy-go sh shim)"
            |      exit 0
            |      ;;
            |    --norc|--noprofile|--login|--posix|--noediting|--restricted|--verbose|--dump-strings|--dump-po-strings|-l)
            |      ;;
            |    --rcfile|--init-file|-O|+O)
            |      skip_next=1
            |      ;;
            |    --rcfile=*|--init-file=*|--O=*|+O=*)
            |      ;;
            |    -o|+o)
            |      set -- "${"$"}@" "${"$"}arg"
            |      keep_next=1
            |      ;;
            |    -lc|-cl)
            |      set -- "${"$"}@" "-c"
            |      end_opts=1
            |      ;;
            |    -elc|-ecl|-lec|-lce|-cel|-cle)
            |      set -- "${"$"}@" "-ec"
            |      end_opts=1
            |      ;;
            |    -c)
            |      set -- "${"$"}@" "-c"
            |      end_opts=1
            |      ;;
            |    --)
            |      set -- "${"$"}@" "--"
            |      end_opts=1
            |      ;;
            |    -*)
            |      set -- "${"$"}@" "${"$"}arg"
            |      ;;
            |    *)
            |      set -- "${"$"}@" "${"$"}arg"
            |      end_opts=1
            |      ;;
            |  esac
            |done
            |exec "${"$"}SHELL_BIN" "${"$"}@"
            |
            """.trimMargin().replace("\r\n", "\n")

        fun writeBashShim(binDir: File): File {
            binDir.mkdirs()
            val target = File(binDir, "bash")
            val alreadyReady = target.isFile && target.canExecute() && try {
                target.readText(Charsets.UTF_8) == BASH_SHIM_SCRIPT
            } catch (_: Exception) {
                false
            }
            if (alreadyReady) return target

            val tmp = File(binDir, "bash.tmp")
            tmp.writeText(BASH_SHIM_SCRIPT, Charsets.UTF_8)
            tmp.setExecutable(true, false)
            try {
                Os.chmod(tmp.absolutePath, 0b111_101_101) // 0755
            } catch (_: Throwable) {}
            if (!tmp.renameTo(target)) {
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            }
            target.setExecutable(true, false)
            try {
                Os.chmod(target.absolutePath, 0b111_101_101) // 0755
            } catch (_: Throwable) {}
            return target
        }
    }
}
