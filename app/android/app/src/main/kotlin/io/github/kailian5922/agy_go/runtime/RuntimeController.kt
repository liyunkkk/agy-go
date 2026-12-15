package io.github.kailian5922.agy_go.runtime

import android.content.Context
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.util.ArrayDeque
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Single source of truth for the on-device Antigravity CLI lifecycle on Android.
 *
 * Flutter mirrors events emitted here; all process/installer transitions run on a dedicated worker.
 */
class RuntimeController private constructor(private val context: Context) {

    interface EventListener {
        fun onEvent(event: Map<String, Any?>)
    }

    private val installer = AgyInstaller(context)
    private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "agy-runtime-ctrl") }
    private val quotaWorker = Executors.newSingleThreadExecutor { r -> Thread(r, "agy-quota-worker") }
    private val listeners = CopyOnWriteArraySet<EventListener>()
    private val logRing = ArrayDeque<String>(MAX_LOG_LINES)
    private val lock = Any()

    @Volatile private var phase: String = "notInstalled"
    @Volatile private var installedVersion: String? = null
    @Volatile private var executionMode: String = "native_bionic"
    @Volatile private var port: Int? = null
    @Volatile private var token: String? = null
    @Volatile private var lastError: String? = null
    @Volatile private var authConfig: AgyAuthHelper.AuthConfig = AgyAuthHelper.AuthConfig()
    @Volatile private var executionPolicy: AgyAuthHelper.ExecutionPolicy = AgyAuthHelper.ExecutionPolicy(
        agentMode = prefs.getString(K_AGENT_MODE, "") ?: "",
        toolPermission = prefs.getString(K_TOOL_PERMISSION, "request-review") ?: "request-review",
        artifactReviewPolicy = prefs.getString(K_ARTIFACT_REVIEW, "asks-for-review") ?: "asks-for-review",
        allowNonWorkspaceAccess = prefs.getBoolean(K_ALLOW_NON_WS, false),
        queuedMessages = prefs.getString(K_QUEUED_MESSAGES, "queue") ?: "queue",
    )
    @Volatile private var runtimeMode: String = normalizeRuntimeMode(
        prefs.getString(K_RUNTIME_MODE, null)
            ?: DroidspacesRuntime.MODE_DROIDSPACES,
    )
    @Volatile private var preferProot: Boolean = runtimeMode == "proot"
    @Volatile private var droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(
        containerName = prefs.getString(K_DS_CONTAINER, DroidspacesRuntime.DEFAULT_CONTAINER_NAME)
            ?: DroidspacesRuntime.DEFAULT_CONTAINER_NAME,
        user = prefs.getString(K_DS_USER, "") ?: "",
        binaryPath = prefs.getString(K_DS_BIN, DroidspacesRuntime.DEFAULT_BINARY_PATH)
            ?: DroidspacesRuntime.DEFAULT_BINARY_PATH,
        agyPath = prefs.getString(K_DS_AGY, DroidspacesRuntime.DEFAULT_AGY_PATH)
            ?: DroidspacesRuntime.DEFAULT_AGY_PATH,
        workdir = prefs.getString(K_DS_WORKDIR, DroidspacesRuntime.DEFAULT_WORKDIR)
            ?: DroidspacesRuntime.DEFAULT_WORKDIR,
    )
    @Volatile private var droidspacesProbe: DroidspacesRuntime.ProbeResult? = null
    @Volatile private var phoneStorageEnabled: Boolean = prefs.getBoolean(K_PHONE_STORAGE, false)
    @Volatile private var phoneControlEnabled: Boolean = false
    @Volatile private var extraWorkspaceBinds: List<String> = emptyList()
    @Volatile private var preferredWorkingDir: String? = null
    @Volatile private var process: AgyProcess? = null

    // On-device headless Remote Control daemon (`agy remote-control serve`), if active.
    @Volatile private var remoteControlPhase: String = "stopped"
    @Volatile private var remoteControlConfirmed: Boolean = false
    @Volatile private var remoteControlDeviceName: String? = null
    @Volatile private var remoteControlUrl: String? = null
    @Volatile private var remoteControlError: String? = null
    @Volatile private var remoteControlWarning: String? = null
    @Volatile private var remoteControlProcess: AgyRemoteControlProcess? = null
    @Volatile private var lastRcLogEmitMs: Long = 0L
    private val remoteControlLogRing = ArrayDeque<String>(MAX_RC_LOG_LINES)

    // Interactive OAuth login helper process (`agy acp --login`), if active.
    private val loginLock = Any()
    @Volatile private var loginProcess: Process? = null
    @Volatile private var loginStdin: BufferedWriter? = null

    init {
        installer.ensureDirectories()
        refreshInstalledStateLocked()
        remoteControlDeviceName = AgyRemoteControlProcess.readRemoteControlHostname(installer.homeDir)
        val granted = PhoneStorage.isGranted(context)
        PhoneStorage.syncShortcuts(installer.homeDir, installer.prootRootfsDir, phoneStorageEnabled && granted)
        if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES) {
            refreshDroidspacesProbeAsync()
        }
    }

    fun addListener(listener: EventListener) {
        listeners.add(listener)
    }

    fun removeListener(listener: EventListener) {
        listeners.remove(listener)
    }

    fun statusSnapshot(): Map<String, Any?> = synchronized(lock) {
        val storageGranted = PhoneStorage.isGranted(context)
        val nativeInfo = installer.installedInfo(forProot = false)
        val prootInfo = installer.installedInfo(forProot = true)
        val rcLogs = synchronized(remoteControlLogRing) { remoteControlLogRing.toList() }
        val rcDeviceName = remoteControlDeviceName
            ?: AgyRemoteControlProcess.readRemoteControlHostname(installer.homeDir)
        mapOf(
            "phase" to phase,
            "abi" to installer.primaryAbi(),
            "nativeSupported" to (installer.nativePlatformForDevice() != null),
            "nativeInstalled" to (nativeInfo != null),
            "nativeVersion" to nativeInfo?.version,
            "prootSupported" to installer.isProotSupportedOnDevice(),
            "prootBundled" to installer.isProotBundledInApk(),
            "prootInstalled" to (prootInfo != null),
            "prootAvailable" to (prootInfo != null),
            "prootVersion" to prootInfo?.version,
            "droidspacesSupported" to (installer.prootPlatformForDevice() != null),
            "droidspacesAvailable" to (droidspacesProbe?.containerRunning == true),
            "droidspacesInstalled" to (droidspacesProbe?.agyInstalled == true),
            "droidspacesVersion" to droidspacesProbe?.agyVersion,
            "droidspacesContainer" to droidspacesConfig.effectiveContainerName,
            "droidspacesUser" to droidspacesConfig.effectiveUser,
            "droidspacesBinPath" to droidspacesConfig.effectiveBinaryPath,
            "droidspacesAgyPath" to (droidspacesProbe?.agyResolvedPath ?: droidspacesConfig.effectiveAgyPath),
            "droidspacesWorkdir" to droidspacesConfig.effectiveWorkdir,
            "droidspacesError" to droidspacesProbe?.error,
            "droidspacesContainers" to (droidspacesProbe?.containers?.map { it.toMap() } ?: emptyList<Map<String, Any?>>()),
            "preferProot" to (runtimeMode == "proot"),
            "runtimeMode" to runtimeMode,
            "executionMode" to executionMode,
            "installedVersion" to installedVersion,
            "workspacePath" to (if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES) droidspacesConfig.effectiveWorkdir else installer.workspaceDir.absolutePath),
            "homePath" to installer.homeDir.absolutePath,
            "binPath" to installer.binDir.absolutePath,
            "prootBinPath" to installer.resolveProotExecutable()?.absolutePath,
            "prootLoaderPath" to installer.resolveProotLoader()?.absolutePath,
            "prootLoader32Path" to installer.resolveProotLoader32()?.absolutePath,
            "prootLibPath" to installer.prootLibDir.absolutePath,
            "prootRootfsPath" to installer.prootRootfsDir.absolutePath,
            "phoneStorageEnabled" to phoneStorageEnabled,
            "phoneStorageGranted" to storageGranted,
            "phoneStorageMounted" to (phoneStorageEnabled && storageGranted),
            "phoneStoragePath" to PhoneStorage.hostRoot(),
            "port" to port,
            "token" to token,
            "error" to lastError,
            "authMode" to authConfig.mode,
            "oauthLoggedIn" to (if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES) (droidspacesProbe?.oauthLoggedIn == true || AgyAuthHelper.hasOAuthCredentials(installer.homeDir)) else AgyAuthHelper.hasOAuthCredentials(installer.homeDir)),
            "remoteControlPhase" to remoteControlPhase,
            "remoteControlConfirmed" to remoteControlConfirmed,
            "remoteControlDeviceName" to rcDeviceName,
            "remoteControlUrl" to remoteControlUrl,
            "remoteControlError" to remoteControlError,
            "remoteControlWarning" to remoteControlWarning,
            "remoteControlLogs" to rcLogs,
        )
    }

    fun recentLogs(): List<String> = synchronized(logRing) { logRing.toList() }

    fun setAuthConfig(mode: String, apiKey: String, baseUrl: String) {
        val cfg: AgyAuthHelper.AuthConfig
        val pol: AgyAuthHelper.ExecutionPolicy
        synchronized(lock) {
            cfg = AgyAuthHelper.AuthConfig(mode = mode, apiKey = apiKey, baseUrl = baseUrl)
            authConfig = cfg
            pol = executionPolicy
        }
        worker.execute {
            runCatching { AgyAuthHelper.applySettings(installer.homeDir, cfg, pol) }
            emitStatus()
        }
        emitStatus()
    }

    fun setExecutionPolicy(
        agentMode: String,
        toolPermission: String,
        artifactReviewPolicy: String,
        allowNonWorkspaceAccess: Boolean,
        queuedMessages: String,
    ) {
        val pol: AgyAuthHelper.ExecutionPolicy
        synchronized(lock) {
            pol = AgyAuthHelper.ExecutionPolicy(
                agentMode = agentMode,
                toolPermission = toolPermission,
                artifactReviewPolicy = artifactReviewPolicy,
                allowNonWorkspaceAccess = allowNonWorkspaceAccess,
                queuedMessages = queuedMessages,
            )
            executionPolicy = pol
            prefs.edit()
                .putString(K_AGENT_MODE, agentMode)
                .putString(K_TOOL_PERMISSION, toolPermission)
                .putString(K_ARTIFACT_REVIEW, artifactReviewPolicy)
                .putBoolean(K_ALLOW_NON_WS, allowNonWorkspaceAccess)
                .putString(K_QUEUED_MESSAGES, queuedMessages)
                .apply()
        }
        worker.execute {
            runCatching { AgyAuthHelper.applyExecutionPolicy(installer.homeDir, pol) }
            emitStatus()
        }
        emitStatus()
    }

    fun setPreferProot(enabled: Boolean) {
        setRuntimeMode(if (enabled) "proot" else "native_bionic")
    }

    fun setRuntimeMode(mode: String) {
        val normalized = normalizeRuntimeMode(mode)
        val prevProc: AgyProcess?
        val prevRcProc: AgyRemoteControlProcess?
        val storageOn: Boolean
        val phoneCtrl: Boolean
        val dsConfig: DroidspacesRuntime.Config
        synchronized(lock) {
            if (runtimeMode == normalized) {
                emitStatus()
                if (normalized == DroidspacesRuntime.MODE_DROIDSPACES && droidspacesProbe == null) {
                    refreshDroidspacesProbeAsync()
                }
                return
            }
            if (phase == "installing") {
                runtimeMode = normalized
                preferProot = normalized == "proot"
                prefs.edit()
                    .putString(K_RUNTIME_MODE, normalized)
                    .putBoolean(K_PREFER_PROOT, preferProot)
                    .apply()
                emitStatus()
                return
            }
            prevProc = if (process?.isAlive() == true || phase == "running" || phase == "starting") {
                detachProcessLocked()
            } else {
                null
            }
            prevRcProc = detachRemoteControlLocked()
            runtimeMode = normalized
            preferProot = normalized == "proot"
            prefs.edit()
                .putString(K_RUNTIME_MODE, normalized)
                .putBoolean(K_PREFER_PROOT, preferProot)
                .apply()
            lastError = null
            refreshInstalledStateLocked()
            storageOn = phoneStorageEnabled
            phoneCtrl = phoneControlEnabled
            dsConfig = droidspacesConfig
        }
        emitStatus()
        worker.execute {
            if (prevRcProc != null) {
                prevRcProc.stop()
                AgyService.setRemoteControlActive(context, false)
            }
            if (prevProc != null) {
                prevProc.stop()
                AgyService.stopService(context)
            }
            val mounted = storageOn && PhoneStorage.isGranted(context)
            val isDs = normalized == DroidspacesRuntime.MODE_DROIDSPACES
            GuestWorkspaceSetup.writeInstructions(
                homeDir = installer.homeDir,
                workspaceDir = installer.workspaceDir,
                useProot = normalized == "proot" && installer.isProotInstalled(),
                phoneStorageMounted = mounted,
                phoneControlEnabled = phoneCtrl,
                useDroidspaces = isDs,
                droidspacesContainer = if (isDs) dsConfig.effectiveContainerName else null,
            )
            if (isDs) {
                val probed = DroidspacesRuntime.probe(dsConfig)
                synchronized(lock) {
                    droidspacesProbe = probed
                    if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES &&
                        phase != "running" && phase != "starting" && phase != "installing"
                    ) {
                        refreshInstalledStateLocked()
                    }
                }
            }
            emitStatus()
        }
    }

    fun setDroidspacesConfig(
        containerName: String,
        user: String,
        binaryPath: String,
        agyPath: String,
        workdir: String,
    ) {
        val nextCfg = DroidspacesRuntime.Config(
            containerName = containerName.trim().ifEmpty { DroidspacesRuntime.DEFAULT_CONTAINER_NAME },
            user = user.trim(),
            binaryPath = binaryPath.trim().ifEmpty { DroidspacesRuntime.DEFAULT_BINARY_PATH },
            agyPath = agyPath.trim().ifEmpty { DroidspacesRuntime.DEFAULT_AGY_PATH },
            workdir = workdir.trim().ifEmpty { DroidspacesRuntime.DEFAULT_WORKDIR },
        )
        synchronized(lock) {
            droidspacesConfig = nextCfg
            droidspacesProbe = null
            prefs.edit()
                .putString(K_DS_CONTAINER, nextCfg.effectiveContainerName)
                .putString(K_DS_USER, nextCfg.effectiveUser)
                .putString(K_DS_BIN, nextCfg.effectiveBinaryPath)
                .putString(K_DS_AGY, nextCfg.effectiveAgyPath)
                .putString(K_DS_WORKDIR, nextCfg.effectiveWorkdir)
                .apply()
            if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES &&
                phase != "running" && phase != "starting" && phase != "installing"
            ) {
                refreshInstalledStateLocked()
            }
        }
        emitStatus()
        refreshDroidspacesProbeAsync()
    }

    fun listDroidspacesContainers(callback: (Result<Map<String, Any?>>) -> Unit) {
        quotaWorker.execute {
            try {
                val cfg = synchronized(lock) { droidspacesConfig }
                val probed = DroidspacesRuntime.probe(cfg)
                synchronized(lock) {
                    droidspacesProbe = probed
                    if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES &&
                        phase != "running" && phase != "starting" && phase != "installing"
                    ) {
                        refreshInstalledStateLocked()
                    }
                }
                emitStatus()
                callback(Result.success(probed.toMap(cfg)))
            } catch (e: Throwable) {
                callback(Result.failure(e))
            }
        }
    }

    private fun refreshDroidspacesProbeAsync() {
        quotaWorker.execute {
            val cfg = synchronized(lock) { droidspacesConfig }
            val probed = runCatching { DroidspacesRuntime.probe(cfg) }.getOrNull() ?: return@execute
            synchronized(lock) {
                droidspacesProbe = probed
                if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES &&
                    phase != "running" && phase != "starting" && phase != "installing"
                ) {
                    refreshInstalledStateLocked()
                }
            }
            emitStatus()
        }
    }

    fun setPhoneStorage(enabled: Boolean) {
        val useProot: Boolean
        val useDroidspaces: Boolean
        val dsContainer: String?
        val phoneCtrl: Boolean
        synchronized(lock) {
            phoneStorageEnabled = enabled
            prefs.edit().putBoolean(K_PHONE_STORAGE, enabled).apply()
            useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
            dsContainer = if (useDroidspaces) droidspacesConfig.effectiveContainerName else null
            useProot = !useDroidspaces && preferProot && installer.isProotAvailable()
            phoneCtrl = phoneControlEnabled
        }
        worker.execute {
            val mounted = enabled && PhoneStorage.isGranted(context)
            PhoneStorage.syncShortcuts(installer.homeDir, installer.prootRootfsDir, mounted)
            GuestWorkspaceSetup.writeInstructions(
                homeDir = installer.homeDir,
                workspaceDir = installer.workspaceDir,
                useProot = useProot,
                phoneStorageMounted = mounted,
                phoneControlEnabled = phoneCtrl,
                useDroidspaces = useDroidspaces,
                droidspacesContainer = dsContainer,
            )
            emitStatus()
        }
        emitStatus()
    }

    fun setWorkspaceBinds(paths: List<String>) {
        synchronized(lock) {
            extraWorkspaceBinds = paths.filter { it.startsWith("/") && !it.contains(':') }.distinct()
        }
    }

    fun setPhoneControlEnabled(enabled: Boolean) {
        val storageOn: Boolean
        val useProot: Boolean
        val useDroidspaces: Boolean
        val dsContainer: String?
        synchronized(lock) {
            phoneControlEnabled = enabled
            storageOn = phoneStorageEnabled
            useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
            dsContainer = if (useDroidspaces) droidspacesConfig.effectiveContainerName else null
            useProot = !useDroidspaces && preferProot && installer.isProotAvailable()
        }
        worker.execute {
            val mounted = storageOn && PhoneStorage.isGranted(context)
            GuestWorkspaceSetup.writeInstructions(
                homeDir = installer.homeDir,
                workspaceDir = installer.workspaceDir,
                useProot = useProot,
                phoneStorageMounted = mounted,
                phoneControlEnabled = enabled,
                useDroidspaces = useDroidspaces,
                droidspacesContainer = dsContainer,
            )
        }
    }

    fun installOrUpdate(forProot: Boolean? = null, modeOverride: String? = null) {
        worker.execute {
            val targetMode: String
            val dsConfig: DroidspacesRuntime.Config
            val prevProc: AgyProcess?
            val prevRcProc: AgyRemoteControlProcess?
            synchronized(lock) {
                if (phase == "installing") return@execute
                prevProc = if (phase == "running" || phase == "starting") detachProcessLocked() else null
                prevRcProc = detachRemoteControlLocked()
                val explicitMode = when {
                    modeOverride != null -> normalizeRuntimeMode(modeOverride)
                    forProot != null -> if (forProot) "proot" else "native_bionic"
                    else -> null
                }
                if (explicitMode != null) {
                    runtimeMode = explicitMode
                    preferProot = explicitMode == "proot"
                    prefs.edit()
                        .putString(K_RUNTIME_MODE, explicitMode)
                        .putBoolean(K_PREFER_PROOT, preferProot)
                        .apply()
                }
                targetMode = runtimeMode
                dsConfig = droidspacesConfig
                executionMode = targetMode
                phase = "installing"
                lastError = null
            }
            if (prevRcProc != null) {
                prevRcProc.stop()
                AgyService.setRemoteControlActive(context, false)
            }
            if (prevProc != null) {
                prevProc.stop()
                AgyService.stopService(context)
            }
            emitStatus()

            try {
                val progressListener = object : AgyInstaller.ProgressListener {
                    override fun onProgress(stage: String, fraction: Double, detail: String) {
                        emit(
                            mapOf(
                                "type" to "progress",
                                "stage" to stage,
                                "fraction" to fraction,
                                "detail" to detail,
                            ),
                        )
                    }

                    override fun onLog(line: String) {
                        appendLog(line, "installer")
                    }
                }
                val info = when (targetMode) {
                    DroidspacesRuntime.MODE_DROIDSPACES -> {
                        val installed = installer.installDroidspacesAgy(progressListener, dsConfig)
                        val probed = runCatching { DroidspacesRuntime.probe(dsConfig) }.getOrNull()
                        if (probed != null) {
                            synchronized(lock) { droidspacesProbe = probed }
                        }
                        installed
                    }
                    "proot" -> installer.installOrUpdate(progressListener, forProot = true)
                    else -> installer.installOrUpdate(progressListener, forProot = false)
                }
                synchronized(lock) {
                    executionMode = targetMode
                    installedVersion = info.version
                    phase = "installed"
                    lastError = null
                }
            } catch (e: Throwable) {
                val msg = e.message ?: e.javaClass.simpleName
                appendLog("[installer] failed: $msg", "error")
                synchronized(lock) {
                    refreshInstalledStateLocked()
                    lastError = msg
                    if (installedVersion == null) phase = "error"
                }
            }
            emitStatus()
        }
    }

    fun checkLatestVersion(callback: (Result<Map<String, Any?>>) -> Unit) {
        worker.execute {
            try {
                val platform = if (runtimeMode == "proot" || runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES) {
                    installer.prootPlatformForDevice() ?: "linux_arm64"
                } else {
                    installer.nativePlatformForDevice() ?: "android_arm64"
                }
                val manifest = installer.fetchManifest(platform)
                callback(
                    Result.success(
                        mapOf(
                            "latestVersion" to manifest.version,
                            "installedVersion" to installedVersion,
                            "platform" to manifest.platform,
                            "updateAvailable" to (installedVersion != null && installedVersion != manifest.version),
                        ),
                    ),
                )
            } catch (e: Throwable) {
                callback(Result.failure(e))
            }
        }
    }

    fun start(
        phoneStorage: Boolean? = null,
        extraBinds: List<String>? = null,
        workingDir: String? = null,
    ) {
        worker.execute {
            val targetMode: String
            val useProot: Boolean
            val useDroidspaces: Boolean
            var activeDsConfig: DroidspacesRuntime.Config
            val currentAuth: AgyAuthHelper.AuthConfig
            val currentPolicy: AgyAuthHelper.ExecutionPolicy
            val mountStorage: Boolean
            val binds: List<String>
            val startDir: String?
            synchronized(lock) {
                if (phoneStorage != null) {
                    phoneStorageEnabled = phoneStorage
                    prefs.edit().putBoolean(K_PHONE_STORAGE, phoneStorage).apply()
                }
                if (extraBinds != null) {
                    extraWorkspaceBinds = extraBinds.filter { it.startsWith("/") && !it.contains(':') }.distinct()
                }
                if (!workingDir.isNullOrBlank()) {
                    preferredWorkingDir = workingDir.trim()
                }
                if (phase == "running" && process?.isAlive() == true) {
                    emitStatus()
                    return@execute
                }
                if (phase == "installing" || phase == "starting") return@execute
                targetMode = runtimeMode
                useDroidspaces = targetMode == DroidspacesRuntime.MODE_DROIDSPACES
                activeDsConfig = droidspacesConfig
                if (!useDroidspaces) {
                    refreshInstalledStateLocked()
                    if (installedVersion == null) {
                        lastError = if (targetMode == "proot") {
                            "PRoot Ubuntu 环境尚未安装，请先点击安装。"
                        } else {
                            "Antigravity CLI 尚未安装。"
                        }
                        phase = "notInstalled"
                        emitStatus()
                        return@execute
                    }
                }
                phase = "starting"
                lastError = null
                port = null
                token = null
                useProot = targetMode == "proot" && installer.isProotInstalled()
                currentAuth = authConfig
                currentPolicy = executionPolicy
                mountStorage = phoneStorageEnabled && PhoneStorage.isGranted(context)
                binds = extraWorkspaceBinds
                startDir = preferredWorkingDir
            }
            if (useDroidspaces) {
                val probed = DroidspacesRuntime.probe(activeDsConfig)
                synchronized(lock) {
                    droidspacesProbe = probed
                }
                if (!probed.suAvailable || !probed.binaryFound || !probed.containerRunning) {
                    synchronized(lock) {
                        phase = "error"
                        lastError = probed.error ?: "Droidspaces 容器未就绪"
                    }
                    emitStatus()
                    return@execute
                }
                if (!probed.agyInstalled) {
                    synchronized(lock) {
                        installedVersion = null
                        phase = "notInstalled"
                        lastError = "Droidspaces 容器「${activeDsConfig.effectiveContainerName}」中未安装 agy，请点击一键安装。"
                    }
                    emitStatus()
                    return@execute
                }
                synchronized(lock) {
                    installedVersion = probed.agyVersion ?: "installed"
                }
                val resolvedPath = probed.agyResolvedPath
                if (!resolvedPath.isNullOrBlank() && resolvedPath != activeDsConfig.effectiveAgyPath) {
                    activeDsConfig = activeDsConfig.copy(agyPath = resolvedPath)
                }
                if (activeDsConfig.effectiveWorkdir.startsWith(PhoneStorage.hostRoot())) {
                    runCatching { File(activeDsConfig.effectiveWorkdir).mkdirs() }
                }
            }
            // Prepare PhoneController OUTSIDE RuntimeController.lock to avoid AB-BA deadlock.
            val phoneCtrl = io.github.kailian5922.agy_go.phone.PhoneController.get(context).prepareForEngineLaunch()
            val stillStarting = synchronized(lock) {
                phoneControlEnabled = phoneCtrl
                phase == "starting" && runtimeMode == targetMode
            }
            if (!stillStarting) {
                emitStatus()
                return@execute
            }
            if (phoneStorageEnabled && !mountStorage) {
                appendLog("[runtime] phone storage requested but permission not granted", "system")
            }
            emitStatus()

            var launchedProc: AgyProcess? = null
            try {
                lateinit var proc: AgyProcess
                proc = AgyProcess(
                    context = context,
                    installer = installer,
                    authConfig = currentAuth,
                    executionPolicy = currentPolicy,
                    useProot = useProot,
                    phoneStorageMounted = mountStorage,
                    extraWorkspaceBinds = binds,
                    phoneControlEnabled = phoneCtrl,
                    initialWorkingDir = startDir,
                    useDroidspaces = useDroidspaces,
                    droidspacesConfig = activeDsConfig,
                    listener = object : AgyProcess.Listener {
                        override fun onLog(line: String, stream: String) {
                            appendLog(line, stream)
                        }

                        override fun onReady(port: Int, token: String, executionMode: String) {
                            val isActive = synchronized(lock) {
                                if (this@RuntimeController.process !== proc) return@synchronized false
                                this@RuntimeController.port = port
                                this@RuntimeController.token = token
                                this@RuntimeController.executionMode = executionMode
                                phase = "running"
                                lastError = null
                                true
                            }
                            if (!isActive) return
                            AgyService.startForegroundService(
                                context,
                                "Antigravity CLI running ($executionMode · :$port)",
                            )
                            emitStatus()
                        }

                        override fun onOAuthUrl(url: String) {
                            emit(mapOf("type" to "oauthUrl", "url" to url))
                        }

                        override fun onExit(code: Int, expected: Boolean) {
                            appendLog("[runtime] agy exited (code=$code, expected=$expected)", "system")
                            val wasActive = synchronized(lock) {
                                if (this@RuntimeController.process !== proc) return@synchronized false
                                process = null
                                port = null
                                token = null
                                if (expected) {
                                    refreshInstalledStateLocked()
                                } else {
                                    phase = "error"
                                    lastError = "agy exited unexpectedly with code $code"
                                }
                                true
                            }
                            if (!wasActive) return
                            AgyService.stopService(context)
                            emitStatus()
                        }
                    },
                )
                launchedProc = proc
                val committed = synchronized(lock) {
                    if (phase != "starting" || runtimeMode != targetMode) {
                        false
                    } else {
                        process = proc
                        true
                    }
                }
                if (!committed) {
                    emitStatus()
                    return@execute
                }
                proc.start()
            } catch (e: Throwable) {
                val msg = e.message ?: e.javaClass.simpleName
                appendLog("[runtime] start failed: $msg", "error")
                val wasActive = synchronized(lock) {
                    if (launchedProc != null && process !== launchedProc) return@synchronized false
                    process = null
                    port = null
                    token = null
                    phase = "error"
                    lastError = msg
                    true
                }
                if (wasActive) {
                    AgyService.stopService(context)
                    emitStatus()
                }
            }
        }
    }

    fun stop() {
        worker.execute {
            stopLoginProcess()
            val (prevProc, prevRcProc) = synchronized(lock) {
                val p = detachProcessLocked()
                val rc = detachRemoteControlLocked()
                refreshInstalledStateLocked()
                p to rc
            }
            prevRcProc?.stop()
            AgyService.setRemoteControlActive(context, false)
            prevProc?.stop()
            AgyService.stopService(context)
            emitStatus()
        }
    }

    /**
     * Recents swipe: Android keeps a started foreground service alive and only delivers
     * `onTaskRemoved`, so the engine and the `agy remote-control serve` tunnel have to be stopped
     * explicitly here, otherwise they keep running inside the container after the app is gone.
     */
    fun onAppTaskRemoved() {
        appendLog("[runtime] app task removed, stopping managed processes", "system")
        stop()
    }

    /**
     * Foreground service destroyed by the system or by [stop]: the service was the only owner of
     * the managed processes, so detach and reap them synchronously. Runs on the main thread and
     * must not call `AgyService.stopService` again, which would re-enter `onDestroy`.
     */
    internal fun onServiceDestroyed() {
        val (prevProc, prevRcProc) = synchronized(lock) {
            val p = detachProcessLocked()
            val rc = detachRemoteControlLocked()
            p to rc
        }
        AgyService.clearRemoteControlState()
        runCatching { prevRcProc?.stop(graceMs = 400L) }
        runCatching { prevProc?.stop(graceMs = 600L) }
        runCatching { emitStatus() }
    }

    fun reset(keepHome: Boolean) {
        worker.execute {
            stopLoginProcess()
            val (prevProc, prevRcProc) = synchronized(lock) {
                detachProcessLocked() to detachRemoteControlLocked()
            }
            prevRcProc?.stop()
            AgyService.setRemoteControlActive(context, false)
            prevProc?.stop()
            installer.resetRuntime(keepHome = keepHome)
            synchronized(lock) {
                refreshInstalledStateLocked()
                lastError = null
            }
            AgyService.stopService(context)
            appendLog("[runtime] reset completed (keepHome=$keepHome)", "system")
            emitStatus()
        }
    }

    /**
     * Starts a single managed on-device `agy remote-control serve` tunnel under [AgyService]
     * so the user can open https://antigravity.google.com via Chrome Custom Tabs or from a PC.
     */
    fun startRemoteControl() {
        worker.execute {
            val useProot: Boolean
            val useDroidspaces: Boolean
            var activeDsConfig: DroidspacesRuntime.Config
            val currentAuth: AgyAuthHelper.AuthConfig
            val mountStorage: Boolean
            val binds: List<String>
            val startDir: String?
            synchronized(lock) {
                if (remoteControlPhase == "running" && remoteControlProcess?.isAlive() == true) {
                    emitStatus()
                    return@execute
                }
                if (remoteControlPhase == "starting") {
                    emitStatus()
                    return@execute
                }
                if (phase == "installing") {
                    remoteControlPhase = "error"
                    remoteControlError = "正在安装或更新 Antigravity CLI，请稍后再试。"
                    emitStatus()
                    return@execute
                }
                if (authConfig.mode == AgyAuthHelper.MODE_GEMINI_API_KEY) {
                    remoteControlPhase = "error"
                    remoteControlUrl = null
                    remoteControlError = "Remote Control 仅支持 Google 账号登录，请先在「本机引擎」切换为 Google 账号认证。"
                    emitStatus()
                    return@execute
                }
                useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
                activeDsConfig = droidspacesConfig
                useProot = runtimeMode == "proot" && installer.isProotInstalled()
                if (!useDroidspaces) {
                    val info = installer.installedInfo(forProot = preferProot)
                    if (info == null) {
                        remoteControlPhase = "error"
                        remoteControlUrl = null
                        remoteControlError = if (preferProot) {
                            "PRoot Ubuntu 环境尚未安装，请先在「本机引擎」安装并登录。"
                        } else {
                            "Antigravity CLI 尚未安装，请先在「本机引擎」安装并登录。"
                        }
                        emitStatus()
                        return@execute
                    }
                    if (!useProot && (!installer.agyBinary.exists() || !installer.agyBinary.canExecute())) {
                        remoteControlPhase = "error"
                        remoteControlUrl = null
                        remoteControlError = "本机 agy 可执行文件缺失，请在「本机引擎」重新安装。"
                        emitStatus()
                        return@execute
                    }
                }
                remoteControlPhase = "starting"
                remoteControlConfirmed = false
                remoteControlUrl = null
                remoteControlError = null
                remoteControlWarning = null
                lastRcLogEmitMs = 0L
                synchronized(remoteControlLogRing) { remoteControlLogRing.clear() }
                currentAuth = authConfig
                mountStorage = phoneStorageEnabled && PhoneStorage.isGranted(context)
                binds = extraWorkspaceBinds
                startDir = preferredWorkingDir
            }

            AgyService.setRemoteControlActive(context, true)
            emitStatus()

            var launchedProc: AgyRemoteControlProcess? = null
            try {
                lateinit var proc: AgyRemoteControlProcess
                if (useDroidspaces) {
                    val probed = DroidspacesRuntime.probe(activeDsConfig)
                    synchronized(lock) { droidspacesProbe = probed }
                    if (!probed.containerRunning || !probed.agyInstalled) {
                        throw IllegalStateException(
                            probed.error ?: "Droidspaces 容器「${activeDsConfig.effectiveContainerName}」中尚未安装 agy",
                        )
                    }
                    probed.agyResolvedPath?.let { activeDsConfig = activeDsConfig.copy(agyPath = it) }
                }
                proc = AgyRemoteControlProcess(
                    context = context,
                    installer = installer,
                    authConfig = currentAuth,
                    useProot = useProot,
                    phoneStorageMounted = mountStorage,
                    extraWorkspaceBinds = binds,
                    initialWorkingDir = startDir,
                    useDroidspaces = useDroidspaces,
                    droidspacesConfig = activeDsConfig,
                    listener = object : AgyRemoteControlProcess.Listener {
                        override fun onLog(line: String, stream: String) {
                            appendLog(line, stream)
                            appendRemoteControlLog("[$stream] $line")
                            val shouldPush = synchronized(lock) {
                                if (remoteControlProcess !== proc) return@synchronized false
                                val now = System.currentTimeMillis()
                                if (now - lastRcLogEmitMs >= RC_LOG_STATUS_THROTTLE_MS) {
                                    lastRcLogEmitMs = now
                                    true
                                } else {
                                    false
                                }
                            }
                            if (shouldPush) emitStatus()
                        }

                        override fun onReady(url: String, confirmed: Boolean, deviceName: String?) {
                            val active = synchronized(lock) {
                                if (remoteControlProcess !== proc) return@synchronized false
                                remoteControlPhase = "running"
                                remoteControlConfirmed = confirmed
                                if (!deviceName.isNullOrBlank()) {
                                    remoteControlDeviceName = deviceName
                                }
                                remoteControlUrl = url
                                remoteControlError = null
                                true
                            }
                            if (active) emitStatus()
                        }

                        override fun onConnectionChanged(
                            confirmed: Boolean,
                            url: String?,
                            deviceName: String?,
                        ) {
                            val active = synchronized(lock) {
                                if (remoteControlProcess !== proc) return@synchronized false
                                remoteControlConfirmed = confirmed
                                if (!url.isNullOrBlank()) {
                                    remoteControlUrl = url
                                }
                                if (!deviceName.isNullOrBlank()) {
                                    remoteControlDeviceName = deviceName
                                }
                                if (confirmed) {
                                    remoteControlWarning = null
                                }
                                true
                            }
                            if (active) emitStatus()
                        }

                        override fun onWarning(message: String?) {
                            val changed = synchronized(lock) {
                                if (remoteControlProcess !== proc) return@synchronized false
                                if (remoteControlWarning == message) return@synchronized false
                                remoteControlWarning = message
                                true
                            }
                            if (changed) emitStatus()
                        }

                        override fun onExit(code: Int, expected: Boolean, lastError: String?) {
                            appendLog("[remote-control] exited (code=$code, expected=$expected)", "system")
                            appendRemoteControlLog("[system] exited (code=$code, expected=$expected)")
                            val wasActive = synchronized(lock) {
                                if (remoteControlProcess !== proc) return@synchronized false
                                remoteControlProcess = null
                                remoteControlConfirmed = false
                                remoteControlUrl = null
                                remoteControlWarning = null
                                if (expected) {
                                    remoteControlPhase = "stopped"
                                    remoteControlError = null
                                } else {
                                    remoteControlPhase = "error"
                                    remoteControlError = lastError
                                        ?: "Remote Control 隧道已退出（exit $code），请查看下方隧道日志或确认 Google 登录状态。"
                                }
                                true
                            }
                            if (!wasActive) return
                            AgyService.setRemoteControlActive(context, false)
                            emitStatus()
                        }
                    },
                )
                launchedProc = proc
                val committed = synchronized(lock) {
                    if (remoteControlPhase != "starting") {
                        false
                    } else {
                        remoteControlProcess = proc
                        true
                    }
                }
                if (!committed) {
                    AgyService.setRemoteControlActive(context, false)
                    emitStatus()
                    return@execute
                }
                proc.start()
            } catch (e: Throwable) {
                val msg = e.message ?: e.javaClass.simpleName
                appendLog("[remote-control] start failed: $msg", "error")
                appendRemoteControlLog("[error] start failed: $msg")
                val wasActive = synchronized(lock) {
                    if (launchedProc != null && remoteControlProcess !== launchedProc) return@synchronized false
                    remoteControlProcess = null
                    remoteControlPhase = "error"
                    remoteControlConfirmed = false
                    remoteControlUrl = null
                    remoteControlError = msg
                    remoteControlWarning = null
                    true
                }
                if (wasActive) {
                    AgyService.setRemoteControlActive(context, false)
                    emitStatus()
                }
            }
        }
    }

    fun stopRemoteControl() {
        worker.execute {
            val prevRcProc = synchronized(lock) { detachRemoteControlLocked() }
            prevRcProc?.stop()
            AgyService.setRemoteControlActive(context, false)
            appendLog("[remote-control] stopped", "system")
            emitStatus()
        }
    }

    fun scanEmptyConversations(
        excludeIds: List<String>,
        knownNonEmptyIds: List<String>,
        callback: (Result<Map<String, Any?>>) -> Unit,
    ) {
        quotaWorker.execute {
            try {
                val currentAuth: AgyAuthHelper.AuthConfig
                val useProot: Boolean
                val useDroidspaces: Boolean
                val dsConfig: DroidspacesRuntime.Config
                synchronized(lock) {
                    currentAuth = authConfig
                    useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
                    dsConfig = droidspacesConfig
                    useProot = !useDroidspaces && preferProot && installer.isProotAvailable()
                }
                val res = ConversationCleaner.scanEmptyConversations(
                    context = context,
                    installer = installer,
                    authConfig = currentAuth,
                    useProot = useProot,
                    excludeIds = excludeIds.toSet(),
                    knownNonEmptyIds = knownNonEmptyIds.toSet(),
                    useDroidspaces = useDroidspaces,
                    droidspacesConfig = dsConfig,
                )
                callback(
                    Result.success(
                        mapOf(
                            "emptyIds" to res.emptyIds,
                            "totalDiscovered" to res.totalDiscovered,
                            "skippedNonEmpty" to res.skippedNonEmpty,
                        ),
                    ),
                )
            } catch (e: Throwable) {
                callback(Result.failure(e))
            }
        }
    }

    fun cleanConversations(
        sessionIds: List<String>,
        onlyEmpty: Boolean,
        callback: (Result<Map<String, Any?>>) -> Unit,
    ) {
        quotaWorker.execute {
            var restartedRemoteControl = false
            try {
                val currentAuth: AgyAuthHelper.AuthConfig
                val useProot: Boolean
                val useDroidspaces: Boolean
                val dsConfig: DroidspacesRuntime.Config
                val pausedRc: AgyRemoteControlProcess?
                synchronized(lock) {
                    val rcRunning = remoteControlProcess?.isAlive() == true &&
                        (remoteControlPhase == "running" || remoteControlPhase == "starting")
                    pausedRc = if (rcRunning && sessionIds.isNotEmpty()) {
                        detachRemoteControlLocked()
                    } else {
                        null
                    }
                    currentAuth = authConfig
                    useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
                    dsConfig = droidspacesConfig
                    useProot = !useDroidspaces && preferProot && installer.isProotAvailable()
                }
                if (pausedRc != null) {
                    // Stop Remote Control daemon BEFORE pruning conversation_summaries.db and
                    // agyhub_summaries_proto.pb so its in-memory summary cache cannot overwrite
                    // our disk cleanup or keep serving stale Untitled Conversations to the Web UI.
                    pausedRc.stop()
                    restartedRemoteControl = true
                }
                val res = ConversationCleaner.clean(
                    context = context,
                    installer = installer,
                    authConfig = currentAuth,
                    useProot = useProot,
                    sessionIds = sessionIds,
                    onlyEmpty = onlyEmpty,
                    useDroidspaces = useDroidspaces,
                    droidspacesConfig = dsConfig,
                )
                if (restartedRemoteControl) {
                    startRemoteControl()
                }
                callback(
                    Result.success(
                        mapOf(
                            "requested" to res.requested,
                            "cleanedCount" to res.cleanedIds.size,
                            "cleanedIds" to res.cleanedIds,
                            "skippedNonEmpty" to res.skippedNonEmpty,
                            "cliExitCode" to res.cliExitCode,
                            "output" to res.output,
                            "restartedRemoteControl" to restartedRemoteControl,
                        ),
                    ),
                )
            } catch (e: Throwable) {
                if (restartedRemoteControl) {
                    runCatching { startRemoteControl() }
                }
                callback(Result.failure(e))
            }
        }
    }

    /**
     * Runs `agy acp --login` in headless SSH-style URL loop mode so the user can sign in with
     * their Google account via the system browser and paste back the authorization code.
     */
    fun startOAuthLogin() {
        worker.execute {
            val useDroidspaces: Boolean
            val useProot: Boolean
            var dsConfig: DroidspacesRuntime.Config
            synchronized(lock) {
                useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
                dsConfig = droidspacesConfig
                useProot = !useDroidspaces && preferProot && installer.isProotInstalled()
            }
            val binary = installer.agyBinary
            if (!useDroidspaces && !useProot && (!binary.exists() || !binary.canExecute())) {
                appendLog("[auth] cannot login: agy binary not installed", "error")
                return@execute
            }
            if (useDroidspaces) {
                val probed = DroidspacesRuntime.probe(dsConfig)
                synchronized(lock) { droidspacesProbe = probed }
                if (!probed.containerRunning || !probed.agyInstalled) {
                    appendLog("[auth] cannot login in Droidspaces: ${probed.error ?: "agy not installed"}", "error")
                    return@execute
                }
                probed.agyResolvedPath?.let { dsConfig = dsConfig.copy(agyPath = it) }
            }
            stopLoginProcess()
            try {
                val cmd = if (useDroidspaces) {
                    DroidspacesRuntime.buildRunCommand(
                        config = dsConfig,
                        guestEnv = mapOf(
                            "SSH_CONNECTION" to "127.0.0.1 0 127.0.0.1 22",
                            "NO_BROWSER" to "1",
                        ),
                        forwardStdin = true,
                        guestArgs = listOf(dsConfig.effectiveAgyPath, "acp", "--login"),
                    )
                } else if (useProot) {
                    AgyProcess.buildProotCommand(
                        installer = installer,
                        guestWorkDir = "/root/workspace",
                        guestEnv = listOf(
                            "SSH_CONNECTION=127.0.0.1 0 127.0.0.1 22",
                            "NO_BROWSER=1",
                        ),
                        guestArgs = listOf(installer.resolveProotAgyGuestPath(), "acp", "--login"),
                    )
                } else {
                    listOf(binary.absolutePath, "acp", "--login")
                }
                val pb = ProcessBuilder(cmd).apply {
                    directory(installer.workspaceDir)
                    redirectErrorStream(true)
                    val env = environment()
                    env["HOME"] = installer.homeDir.absolutePath
                    env["SHELL"] = if (useProot) "/bin/sh" else "/system/bin/sh"
                    env["TMPDIR"] = File(context.cacheDir, "tmp").apply { mkdirs() }.absolutePath
                    env["XDG_CONFIG_HOME"] = File(installer.homeDir, ".config").absolutePath
                    env["XDG_CACHE_HOME"] = File(installer.homeDir, ".cache").absolutePath
                    env["XDG_DATA_HOME"] = File(installer.homeDir, ".local/share").absolutePath
                    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
                    env["SSH_CONNECTION"] = "127.0.0.1 0 127.0.0.1 22"
                    env["NO_BROWSER"] = "1"
                    if (useProot) {
                        AgyProcess.applyProotHostEnvironment(context, installer, env)
                    }
                }
                val proc = pb.start()
                val stdinWriter = BufferedWriter(OutputStreamWriter(proc.outputStream, Charsets.UTF_8))
                synchronized(loginLock) {
                    loginProcess = proc
                    loginStdin = stdinWriter
                }
                appendLog("[auth] started agy acp --login", "system")

                Thread({
                    try {
                        BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).use { reader ->
                            while (true) {
                                val line = reader.readLine() ?: break
                                appendLog(AgyAuthHelper.redactLine(line, authConfig.apiKey), "auth")
                                val match = Regex("https://accounts\\.google\\.com/[^\\s\"'<>\\u001B]+").find(line)
                                if (match != null) {
                                    val cleanUrl = match.value.trimEnd('.', ',', ';', ')', ']')
                                    emit(mapOf("type" to "oauthUrl", "url" to cleanUrl))
                                }
                            }
                        }
                    } catch (_: Exception) {
                        // Stream closed when login process is cancelled or exits.
                    } finally {
                        val code = try {
                            if (proc.waitFor(5, TimeUnit.SECONDS)) proc.exitValue() else -1
                        } catch (_: Exception) {
                            -1
                        }
                        appendLog("[auth] login process finished (code=$code)", "system")
                        emit(mapOf("type" to "oauthDone", "exitCode" to code))
                        stopLoginProcess(expected = proc)
                        if (useDroidspaces) {
                            val refreshed = runCatching { DroidspacesRuntime.probe(dsConfig) }.getOrNull()
                            if (refreshed != null) {
                                synchronized(lock) { droidspacesProbe = refreshed }
                            }
                        }
                        emitStatus()
                    }
                }, "agy-oauth-reader").apply { isDaemon = true }.start()
            } catch (e: Throwable) {
                appendLog("[auth] login failed: ${e.message}", "error")
            }
        }
    }

    fun submitOAuthCode(code: String) {
        worker.execute {
            val stdin = synchronized(loginLock) { loginStdin } ?: return@execute
            val sanitized = code.replace(Regex("[\\r\\n]+"), "").trim()
            if (sanitized.isEmpty()) return@execute
            try {
                stdin.write(sanitized)
                stdin.newLine()
                stdin.flush()
                appendLog("[auth] submitted authorization code", "system")
            } catch (e: Throwable) {
                appendLog("[auth] failed to submit code: ${e.message}", "error")
            }
        }
    }

    /**
     * Fetches the user's current 5-hour and weekly quota summary on demand via
     * `agy -p /usage --output-format json` (zero turns, zero tokens consumed).
     */
    fun fetchQuota(callback: (Result<Map<String, Any?>>) -> Unit) {
        quotaWorker.execute {
            val currentAuth: AgyAuthHelper.AuthConfig
            val useProot: Boolean
            val useDroidspaces: Boolean
            var dsConfig: DroidspacesRuntime.Config
            synchronized(lock) {
                currentAuth = authConfig
                useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
                dsConfig = droidspacesConfig
                useProot = !useDroidspaces && preferProot && installer.isProotAvailable()
            }

            if (currentAuth.mode == AgyAuthHelper.MODE_GEMINI_API_KEY && currentAuth.apiKey.isNotBlank()) {
                callback(
                    Result.success(
                        mapOf(
                            "exitCode" to 0,
                            "apiKeyMode" to true,
                            "stdout" to "",
                            "stderr" to "",
                        ),
                    ),
                )
                return@execute
            }

            if (!useDroidspaces && !useProot && (!installer.agyBinary.exists() || !installer.agyBinary.canExecute())) {
                callback(Result.failure(IllegalStateException("Antigravity CLI 尚未安装")))
                return@execute
            }
            if (useDroidspaces) {
                val probed = DroidspacesRuntime.probe(dsConfig)
                synchronized(lock) { droidspacesProbe = probed }
                if (!probed.containerRunning || !probed.agyInstalled) {
                    callback(Result.failure(IllegalStateException(probed.error ?: "Droidspaces 容器中未安装 agy")))
                    return@execute
                }
                probed.agyResolvedPath?.let { dsConfig = dsConfig.copy(agyPath = it) }
            }

            var proc: Process? = null
            var outReader: Thread? = null
            var errReader: Thread? = null
            try {
                installer.ensureDirectories()
                val cmd = if (useDroidspaces) {
                    DroidspacesRuntime.buildRunCommand(
                        config = dsConfig,
                        guestEnv = mapOf("NO_BROWSER" to "1"),
                        forwardStdin = false,
                        guestArgs = listOf(
                            dsConfig.effectiveAgyPath,
                            "-p", "/usage",
                            "--output-format", "json",
                        ),
                    )
                } else if (useProot) {
                    AgyProcess.buildProotCommand(
                        installer = installer,
                        guestWorkDir = "/root/workspace",
                        guestEnv = listOf("NO_BROWSER=1"),
                        guestArgs = listOf(
                            installer.resolveProotAgyGuestPath(),
                            "-p", "/usage",
                            "--output-format", "json",
                        ),
                    )
                } else {
                    listOf(
                        installer.agyBinary.absolutePath,
                        "-p", "/usage",
                        "--output-format", "json",
                    )
                }

                val pb = ProcessBuilder(cmd).apply {
                    directory(installer.workspaceDir)
                    val env = environment()
                    env["HOME"] = installer.homeDir.absolutePath
                    env["USER"] = "agy"
                    env["SHELL"] = if (useProot) "/bin/sh" else "/system/bin/sh"
                    env["TMPDIR"] = File(context.cacheDir, "tmp").apply { mkdirs() }.absolutePath
                    env["XDG_CONFIG_HOME"] = File(installer.homeDir, ".config").absolutePath
                    env["XDG_CACHE_HOME"] = File(installer.homeDir, ".cache").absolutePath
                    env["XDG_DATA_HOME"] = File(installer.homeDir, ".local/share").absolutePath
                    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
                    env["NO_BROWSER"] = "1"
                    val currentPath = env["PATH"] ?: "/system/bin:/system/xbin"
                    env["PATH"] = "${installer.binDir.absolutePath}:$currentPath"
                    if (useProot) {
                        AgyProcess.applyProotHostEnvironment(context, installer, env)
                    }
                    for ((k, v) in AgyAuthHelper.environmentOverrides(currentAuth)) {
                        env[k] = v
                    }
                }

                val started = pb.start()
                proc = started
                try {
                    started.outputStream.close()
                } catch (_: Exception) {}

                val stdoutBuf = StringBuffer()
                val stderrBuf = StringBuffer()
                outReader = Thread({
                    try {
                        BufferedReader(InputStreamReader(started.inputStream, Charsets.UTF_8)).use { r ->
                            val chunk = CharArray(4096)
                            while (true) {
                                val n = r.read(chunk)
                                if (n < 0) break
                                if (stdoutBuf.length < 256 * 1024) {
                                    stdoutBuf.append(chunk, 0, n)
                                }
                            }
                        }
                    } catch (_: Exception) {}
                }, "agy-quota-stdout").apply {
                    isDaemon = true
                    start()
                }
                errReader = Thread({
                    try {
                        BufferedReader(InputStreamReader(started.errorStream, Charsets.UTF_8)).use { r ->
                            val chunk = CharArray(2048)
                            while (true) {
                                val n = r.read(chunk)
                                if (n < 0) break
                                if (stderrBuf.length < 64 * 1024) {
                                    stderrBuf.append(chunk, 0, n)
                                }
                            }
                        }
                    } catch (_: Exception) {}
                }, "agy-quota-stderr").apply {
                    isDaemon = true
                    start()
                }

                val finished = started.waitFor(30, TimeUnit.SECONDS)
                if (!finished) {
                    started.destroyForcibly()
                    runCatching { started.inputStream.close() }
                    runCatching { started.errorStream.close() }
                    outReader.join(1000)
                    errReader.join(1000)
                    callback(Result.failure(IllegalStateException("查询额度超时（30 秒）")))
                    return@execute
                }
                outReader.join(2000)
                errReader.join(2000)
                if (outReader.isAlive) runCatching { started.inputStream.close() }
                if (errReader.isAlive) runCatching { started.errorStream.close() }
                val code = started.exitValue()
                callback(
                    Result.success(
                        mapOf(
                            "exitCode" to code,
                            "apiKeyMode" to false,
                            "stdout" to stdoutBuf.toString(),
                            "stderr" to AgyAuthHelper.redactLine(stderrBuf.toString(), currentAuth.apiKey),
                        ),
                    ),
                )
            } catch (e: Throwable) {
                try {
                    proc?.destroyForcibly()
                } catch (_: Exception) {}
                callback(Result.failure(e))
            } finally {
                proc?.let { p ->
                    runCatching { p.inputStream.close() }
                    runCatching { p.errorStream.close() }
                    runCatching { p.outputStream.close() }
                }
            }
        }
    }

    fun notifyStorageChanged() {
        worker.execute {
            val storageOn: Boolean
            val useProot: Boolean
            val useDroidspaces: Boolean
            val dsContainer: String?
            val phoneCtrl: Boolean
            synchronized(lock) {
                storageOn = phoneStorageEnabled
                useDroidspaces = runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES
                dsContainer = if (useDroidspaces) droidspacesConfig.effectiveContainerName else null
                useProot = !useDroidspaces && preferProot && installer.isProotAvailable()
                phoneCtrl = phoneControlEnabled
            }
            val mounted = storageOn && PhoneStorage.isGranted(context)
            PhoneStorage.syncShortcuts(installer.homeDir, installer.prootRootfsDir, mounted)
            GuestWorkspaceSetup.writeInstructions(
                homeDir = installer.homeDir,
                workspaceDir = installer.workspaceDir,
                useProot = useProot,
                phoneStorageMounted = mounted,
                phoneControlEnabled = phoneCtrl,
                useDroidspaces = useDroidspaces,
                droidspacesContainer = dsContainer,
            )
            emitStatus()
        }
    }

    private fun stopLoginProcess(expected: Process? = null) {
        val current: Process?
        val stdin: BufferedWriter?
        synchronized(loginLock) {
            val existing = loginProcess
            if (expected != null && existing !== expected) return
            current = existing
            stdin = loginStdin
            loginProcess = null
            loginStdin = null
        }
        try {
            stdin?.close()
        } catch (_: Exception) {}
        if (current != null) {
            if (current.isAlive) {
                try {
                    current.destroy()
                    if (!current.waitFor(1, TimeUnit.SECONDS)) {
                        current.destroyForcibly()
                    }
                } catch (_: Exception) {
                    runCatching { current.destroyForcibly() }
                }
            }
            runCatching { current.inputStream.close() }
            runCatching { current.errorStream.close() }
        }
    }

    private fun detachProcessLocked(): AgyProcess? {
        val current = process
        if (current != null) {
            phase = "stopping"
            process = null
        }
        port = null
        token = null
        return current
    }

    private fun detachRemoteControlLocked(): AgyRemoteControlProcess? {
        val current = remoteControlProcess
        remoteControlProcess = null
        remoteControlPhase = "stopped"
        remoteControlConfirmed = false
        remoteControlUrl = null
        remoteControlError = null
        remoteControlWarning = null
        return current
    }

    private fun appendRemoteControlLog(formatted: String) {
        synchronized(remoteControlLogRing) {
            if (remoteControlLogRing.size >= MAX_RC_LOG_LINES) remoteControlLogRing.removeFirst()
            remoteControlLogRing.addLast(formatted)
        }
    }

    private fun refreshInstalledStateLocked() {
        if (runtimeMode == DroidspacesRuntime.MODE_DROIDSPACES) {
            executionMode = DroidspacesRuntime.MODE_DROIDSPACES
            val probed = droidspacesProbe
            if (probed != null) {
                installedVersion = if (probed.agyInstalled) (probed.agyVersion ?: "installed") else null
                phase = when {
                    probed.agyInstalled && probed.containerRunning -> "installed"
                    !probed.suAvailable || !probed.binaryFound || !probed.containerRunning -> {
                        lastError = probed.error
                        "error"
                    }
                    else -> "notInstalled"
                }
            } else {
                val cachedVer = readCachedDroidspacesVersion()
                installedVersion = cachedVer
                phase = if (cachedVer != null) "installed" else "notInstalled"
            }
            return
        }
        val info = installer.installedInfo(forProot = preferProot)
        executionMode = if (preferProot) "proot" else "native_bionic"
        installedVersion = info?.version
        phase = if (info != null) "installed" else "notInstalled"
    }

    private fun readCachedDroidspacesVersion(): String? {
        val f = installer.droidspacesVersionFile
        if (!f.isFile) return null
        return runCatching {
            val json = org.json.JSONObject(f.readText())
            val cachedContainer = json.optString("container", "")
            if (cachedContainer.isNotEmpty() && cachedContainer != droidspacesConfig.effectiveContainerName) {
                return null
            }
            json.optString("version", "").takeIf { it.isNotBlank() }
        }.getOrNull()
    }

    private fun appendLog(line: String, stream: String) {
        val formatted = "[$stream] $line"
        synchronized(logRing) {
            if (logRing.size >= MAX_LOG_LINES) logRing.removeFirst()
            logRing.addLast(formatted)
        }
        emit(mapOf("type" to "log", "line" to formatted, "stream" to stream))
    }

    private fun emitStatus() {
        emit(mapOf("type" to "status", "status" to statusSnapshot()))
    }

    private fun emit(event: Map<String, Any?>) {
        for (l in listeners) {
            l.onEvent(event)
        }
    }

    fun runPluginCommand(
        rawArgs: List<String>,
        timeoutSeconds: Long = 120L,
        callback: (Result<Map<String, Any?>>) -> Unit,
    ) {
        val validated = try {
            validatePluginCommandArgs(rawArgs)
        } catch (e: IllegalArgumentException) {
            callback(Result.failure(e))
            return
        }

        quotaWorker.execute {
            val currentAuth: AgyAuthHelper.AuthConfig
            val targetMode: String
            val activeDsConfig: DroidspacesRuntime.Config
            synchronized(lock) {
                currentAuth = authConfig
                targetMode = runtimeMode
                activeDsConfig = droidspacesConfig
            }
            val useDroidspaces = targetMode == DroidspacesRuntime.MODE_DROIDSPACES
            if (!useDroidspaces && (!installer.agyBinary.exists() || !installer.agyBinary.canExecute())) {
                callback(Result.failure(IllegalStateException("Antigravity CLI 尚未安装")))
                return@execute
            }

            var proc: Process? = null
            var outReader: Thread? = null
            var errReader: Thread? = null
            try {
                installer.ensureDirectories()
                val mappedArgs = validated.map { arg ->
                    translatePluginArgForBackend(
                        arg = arg,
                        homePath = installer.homeDir.absolutePath,
                        isLinuxContainer = useDroidspaces,
                    )
                }
                val pluginArgs = listOf("plugin") + mappedArgs
                val extraEnv = linkedMapOf(
                    "NO_BROWSER" to "1",
                    "NO_COLOR" to "1",
                    "CLICOLOR" to "0",
                )
                for ((k, v) in AgyAuthHelper.environmentOverrides(currentAuth)) {
                    extraEnv[k] = v
                }

                val cmd = if (useDroidspaces) {
                    DroidspacesRuntime.buildRunCommand(
                        config = activeDsConfig,
                        guestArgs = listOf(activeDsConfig.effectiveAgyPath) + pluginArgs,
                        guestWorkDir = activeDsConfig.effectiveWorkdir,
                        guestEnv = extraEnv,
                    )
                } else {
                    listOf(installer.agyBinary.absolutePath) + pluginArgs
                }

                val pb = ProcessBuilder(cmd).apply {
                    if (!useDroidspaces) {
                        directory(installer.workspaceDir)
                        val env = environment()
                        env["HOME"] = installer.homeDir.absolutePath
                        env["TMPDIR"] = installer.tmpDir.absolutePath
                        env.putAll(extraEnv)
                    }
                }
                val started = pb.start()
                proc = started
                runCatching { started.outputStream.close() }

                val stdoutBuf = StringBuffer()
                val stderrBuf = StringBuffer()
                outReader = Thread({
                    try {
                        BufferedReader(InputStreamReader(started.inputStream, Charsets.UTF_8)).use { r ->
                            val chunk = CharArray(4096)
                            while (true) {
                                val n = r.read(chunk)
                                if (n < 0) break
                                if (stdoutBuf.length < 512 * 1024) {
                                    stdoutBuf.append(chunk, 0, n)
                                }
                            }
                        }
                    } catch (_: Exception) {}
                }, "agy-plugin-stdout").apply {
                    isDaemon = true
                    start()
                }
                errReader = Thread({
                    try {
                        BufferedReader(InputStreamReader(started.errorStream, Charsets.UTF_8)).use { r ->
                            val chunk = CharArray(2048)
                            while (true) {
                                val n = r.read(chunk)
                                if (n < 0) break
                                if (stderrBuf.length < 128 * 1024) {
                                    stderrBuf.append(chunk, 0, n)
                                }
                            }
                        }
                    } catch (_: Exception) {}
                }, "agy-plugin-stderr").apply {
                    isDaemon = true
                    start()
                }

                val effectiveTimeout = timeoutSeconds.coerceIn(10L, 240L)
                val finished = started.waitFor(effectiveTimeout, TimeUnit.SECONDS)
                if (!finished) {
                    started.destroyForcibly()
                    runCatching { started.inputStream.close() }
                    runCatching { started.errorStream.close() }
                    outReader.join(1000)
                    errReader.join(1000)
                    callback(Result.failure(IllegalStateException("插件命令执行超时（${effectiveTimeout} 秒）")))
                    return@execute
                }
                outReader.join(2000)
                errReader.join(2000)
                if (outReader.isAlive) runCatching { started.inputStream.close() }
                if (errReader.isAlive) runCatching { started.errorStream.close() }

                val code = started.exitValue()
                callback(
                    Result.success(
                        mapOf(
                            "exitCode" to code,
                            "backend" to targetMode,
                            "stdout" to AgyAuthHelper.redactLine(stdoutBuf.toString(), currentAuth.apiKey),
                            "stderr" to AgyAuthHelper.redactLine(stderrBuf.toString(), currentAuth.apiKey),
                        ),
                    ),
                )
            } catch (e: Throwable) {
                runCatching { proc?.destroyForcibly() }
                callback(Result.failure(e))
            } finally {
                runCatching { outReader?.join(200) }
                runCatching { errReader?.join(200) }
            }
        }
    }

    companion object {
        private val ALLOWED_PLUGIN_SUBCOMMANDS = setOf(
            "list",
            "install",
            "uninstall",
            "enable",
            "disable",
            "validate",
            "import",
        )

        internal fun validatePluginCommandArgs(rawArgs: List<String>): List<String> {
            require(rawArgs.isNotEmpty()) { "缺少 agy plugin 子命令" }
            require(rawArgs.size <= 8) { "插件命令参数过多" }
            val cleaned = rawArgs.map { it.trim() }
            val sub = cleaned.first().lowercase(java.util.Locale.ROOT)
            require(sub in ALLOWED_PLUGIN_SUBCOMMANDS) {
                "不支持的插件子命令：$sub"
            }
            for (arg in cleaned) {
                require(arg.isNotEmpty()) { "插件命令包含空参数" }
                require(arg.length <= 512) { "插件命令参数过长" }
                require('\u0000' !in arg && '\n' !in arg && '\r' !in arg) {
                    "插件命令参数包含非法控制字符"
                }
            }
            return listOf(sub) + cleaned.drop(1)
        }

        internal fun translatePluginArgForBackend(
            arg: String,
            homePath: String,
            isLinuxContainer: Boolean,
        ): String {
            val trimmedHome = homePath.trimEnd('/')
            if (arg == "~") {
                return if (isLinuxContainer) "/root" else trimmedHome
            }
            if (arg.startsWith("~/")) {
                val suffix = arg.removePrefix("~/")
                return if (isLinuxContainer) "/root/$suffix" else "$trimmedHome/$suffix"
            }
            if (isLinuxContainer && trimmedHome.isNotEmpty()) {
                if (arg == trimmedHome) return "/root"
                if (arg.startsWith("$trimmedHome/")) {
                    return "/root/${arg.removePrefix("$trimmedHome/")}"
                }
            }
            return arg
        }

        private const val MAX_LOG_LINES = 400
        private const val MAX_RC_LOG_LINES = 60
        private const val RC_LOG_STATUS_THROTTLE_MS = 400L
        private const val PREFS_NAME = "agy_runtime_prefs"
        private const val K_RUNTIME_MODE = "runtime_mode"
        private const val K_PREFER_PROOT = "prefer_proot"
        private const val K_DS_CONTAINER = "droidspaces_container"
        private const val K_DS_USER = "droidspaces_user"
        private const val K_DS_BIN = "droidspaces_bin"
        private const val K_DS_AGY = "droidspaces_agy_path"
        private const val K_DS_WORKDIR = "droidspaces_workdir"

        private fun normalizeRuntimeMode(raw: String?): String = when (raw?.trim()) {
            "native_bionic", "native" -> "native_bionic"
            else -> DroidspacesRuntime.MODE_DROIDSPACES
        }
        private const val K_PHONE_STORAGE = "phone_storage"
        private const val K_AGENT_MODE = "agent_mode"
        private const val K_TOOL_PERMISSION = "tool_permission"
        private const val K_ARTIFACT_REVIEW = "artifact_review_policy"
        private const val K_ALLOW_NON_WS = "allow_non_workspace_access"
        private const val K_QUEUED_MESSAGES = "queued_messages"

        @Volatile private var instance: RuntimeController? = null

        fun get(context: Context): RuntimeController =
            instance ?: synchronized(this) {
                instance ?: RuntimeController(context.applicationContext).also { instance = it }
            }
    }
}
