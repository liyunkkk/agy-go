package io.github.kailian5922.agy_go.phone

import android.content.ComponentName
import android.content.Context
import io.github.kailian5922.agy_go.runtime.DroidspacesRuntime
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Build
import android.os.IBinder
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.view.Display
import android.view.Surface
import org.json.JSONArray
import org.json.JSONObject
import rikka.shizuku.Shizuku
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Process-wide bridge between AGY Go and the privileged Shizuku [RutoShizukuUserService]
 * adapted from iamr0s/Ruto-GLM (Apache-2.0).
 *
 * Safe to instantiate even when Shizuku is not installed or inside JVM unit tests: every
 * static `Shizuku.*` call is guarded so non-Shizuku devices fall back cleanly to Accessibility.
 */
class ShizukuPhoneBridge(private val appContext: Context) {

    data class DisplayInfoModel(
        val displayId: Int,
        val name: String,
        val width: Int,
        val height: Int,
        val densityDpi: Int,
        val ownedByAgy: Boolean,
        val previewAttached: Boolean,
        val foregroundPackage: String? = null,
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "displayId" to displayId,
            "name" to name,
            "width" to width,
            "height" to height,
            "densityDpi" to densityDpi,
            "ownedByAgy" to ownedByAgy,
            "previewAttached" to previewAttached,
            "foregroundPackage" to foregroundPackage,
        )
    }

    data class Status(
        val installed: Boolean,
        val running: Boolean,
        val permissionGranted: Boolean,
        val serviceConnected: Boolean,
        val uid: Int?,
        val rootAvailable: Boolean = false,
        val rootConnected: Boolean = false,
        val usingRoot: Boolean = false,
    ) {
        val shizukuReady: Boolean get() = running && permissionGranted
        val ready: Boolean get() = rootAvailable || shizukuReady
    }

    private val stateListeners = CopyOnWriteArraySet<() -> Unit>()
    private val bindLock = Any()
    private val imeLock = Any()
    private val listenersRegistered = AtomicBoolean(false)

    @Volatile private var boundService: IRutoControlService? = null
    @Volatile private var activeConnection: ServiceConnection? = null
    @Volatile private var activeServiceArgs: Shizuku.UserServiceArgs? = null
    @Volatile private var rootProcess: Process? = null
    @Volatile private var usingRootTransport: Boolean = false
    @Volatile private var preferRootTransport: Boolean = true
    @Volatile private var allowShizukuFallback: Boolean = true
    @Volatile private var cachedDisplays: List<DisplayInfoModel> = emptyList()
    @Volatile var lastErrorMessage: String? = null
        private set
    @Volatile var lastUiDumpDiagnostic: String? = null
        private set
    private val pendingBindLatch = AtomicReference<CountDownLatch?>(null)

    private val binderReceivedListener = Shizuku.OnBinderReceivedListener {
        notifyStateChanged()
    }

    private val binderDeadListener = Shizuku.OnBinderDeadListener {
        clearBoundService()
        notifyStateChanged()
    }

    private val permissionResultListener = Shizuku.OnRequestPermissionResultListener { code, grantResult ->
        if (code == REQ_SHIZUKU_PERMISSION) {
            if (grantResult == PackageManager.PERMISSION_GRANTED) {
                // Eagerly warm up UserService on a daemon thread after grant.
                Thread({ ensureService() }, "agy-shizuku-warmup").apply {
                    isDaemon = true
                    start()
                }
            }
            notifyStateChanged()
        }
    }

    init {
        registerShizukuListenersSafely()
    }

    private fun registerShizukuListenersSafely() {
        if (!listenersRegistered.compareAndSet(false, true)) return
        try {
            Shizuku.addBinderReceivedListenerSticky(binderReceivedListener)
            Shizuku.addBinderDeadListener(binderDeadListener)
            Shizuku.addRequestPermissionResultListener(permissionResultListener)
        } catch (_: Throwable) {
            listenersRegistered.set(false)
        }
    }

    fun addStateListener(listener: () -> Unit) {
        stateListeners.add(listener)
    }

    fun removeStateListener(listener: () -> Unit) {
        stateListeners.remove(listener)
    }

    private fun notifyStateChanged() {
        for (l in stateListeners) {
            try {
                l()
            } catch (_: Throwable) {}
        }
    }

    fun setTransportPreference(mode: PhoneBackendMode) {
        when (mode) {
            PhoneBackendMode.ROOT -> {
                preferRootTransport = true
                allowShizukuFallback = false
            }
            PhoneBackendMode.SHIZUKU -> {
                preferRootTransport = false
                allowShizukuFallback = true
            }
            PhoneBackendMode.AUTO -> {
                preferRootTransport = true
                allowShizukuFallback = true
            }
            PhoneBackendMode.ACCESSIBILITY -> {
                preferRootTransport = false
                allowShizukuFallback = false
            }
        }
    }

    fun isRootAvailable(forceRefresh: Boolean = false): Boolean =
        RootAccessibilityKeeper.isRootAvailable(forceRefresh = forceRefresh)

    fun isPrivilegedReady(mode: PhoneBackendMode = PhoneBackendMode.AUTO): Boolean = when (mode) {
        PhoneBackendMode.ROOT -> isRootAvailable()
        PhoneBackendMode.SHIZUKU -> isBinderAlive() && hasPermission()
        PhoneBackendMode.AUTO -> isRootAvailable() || (isBinderAlive() && hasPermission())
        PhoneBackendMode.ACCESSIBILITY -> false
    }

    fun status(): Status {
        val rootAvail = isRootAvailable()
        val installed = isShizukuInstalled()
        val running = isBinderAlive()
        val granted = if (running) hasPermission() else false
        val connected = isServiceAlive()
        val rootConn = connected && usingRootTransport
        val uid = when {
            rootConn -> 0
            running -> try {
                Shizuku.getUid()
            } catch (_: Throwable) {
                null
            }
            rootAvail -> 0
            else -> null
        }
        return Status(
            installed = installed,
            running = running,
            permissionGranted = granted,
            serviceConnected = connected,
            uid = uid,
            rootAvailable = rootAvail,
            rootConnected = rootConn,
            usingRoot = rootConn,
        )
    }

    fun isShizukuInstalled(): Boolean {
        val pm = try {
            appContext.packageManager
        } catch (_: Throwable) {
            return false
        } ?: return false
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(SHIZUKU_PACKAGE, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(SHIZUKU_PACKAGE, 0)
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    fun isBinderAlive(): Boolean = try {
        Shizuku.pingBinder()
    } catch (_: Throwable) {
        false
    }

    fun hasPermission(): Boolean {
        if (!isBinderAlive()) return false
        return try {
            if (Shizuku.isPreV11()) false
            else Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
        } catch (_: Throwable) {
            false
        }
    }

    fun requestPermission(): Boolean {
        if (!isBinderAlive()) return false
        return try {
            if (Shizuku.isPreV11()) return false
            if (Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED) {
                notifyStateChanged()
                return true
            }
            Shizuku.requestPermission(REQ_SHIZUKU_PERMISSION)
            true
        } catch (_: Throwable) {
            false
        }
    }

    fun openShizukuApp(): Boolean {
        return try {
            val intent = appContext.packageManager?.getLaunchIntentForPackage(SHIZUKU_PACKAGE)
                ?: return false
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            appContext.startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    fun isServiceAlive(): Boolean {
        val svc = boundService ?: return false
        return try {
            val binder = svc.asBinder()
            binder.isBinderAlive && binder.pingBinder()
        } catch (_: Throwable) {
            clearBoundService()
            false
        }
    }

    fun ensureService(timeoutMs: Long = 6_000L): IRutoControlService? {
        if (isServiceAlive()) return boundService
        if (preferRootTransport && isRootAvailable()) {
            val rootSvc = ensureRootService(timeoutMs)
            if (rootSvc != null) return rootSvc
            if (!allowShizukuFallback) return null
        }
        if (!allowShizukuFallback) {
            if (lastErrorMessage.isNullOrBlank()) {
                lastErrorMessage = "Root 特权服务未就绪（请在 KernelSU / Magisk 中授权）"
            }
            return null
        }
        if (!isBinderAlive()) {
            lastErrorMessage = "Root 与 Shizuku 均未就绪（建议授予 Root 权限，或在 Shizuku 中启动服务）"
            return null
        }
        if (!hasPermission()) {
            lastErrorMessage = "尚未获得 Shizuku 授权（请先点击「请求 Shizuku 授权」）"
            return null
        }
        // Shizuku UserService ServiceConnection callbacks are delivered on the Main Looper;
        // blocking latch.await on the Main Thread would always deadlock until timeout.
        val isMainThread = try {
            Looper.myLooper() != null && Looper.myLooper() == Looper.getMainLooper()
        } catch (_: Throwable) {
            false
        }
        if (isMainThread) {
            return null
        }

        val latch: CountDownLatch
        val shouldInitiateBind: Boolean
        synchronized(bindLock) {
            if (isServiceAlive()) return boundService
            val existingLatch = pendingBindLatch.get()
            if (existingLatch != null) {
                latch = existingLatch
                shouldInitiateBind = false
            } else {
                latch = CountDownLatch(1)
                pendingBindLatch.set(latch)
                shouldInitiateBind = true
            }
        }

        var initiatedArgs: Shizuku.UserServiceArgs? = null
        var initiatedConn: ServiceConnection? = null
        if (shouldInitiateBind) {
            try {
                val component = ComponentName(appContext.packageName, RutoShizukuUserService::class.java.name)
                val isDebuggable = try {
                    (appContext.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
                } catch (_: Throwable) {
                    false
                }
                val args = Shizuku.UserServiceArgs(component)
                    .daemon(false)
                    .processNameSuffix("ruto_ctrl")
                    .debuggable(isDebuggable)
                    .version(USER_SERVICE_VERSION)

                val conn = object : ServiceConnection {
                    override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
                        val accepted = synchronized(bindLock) {
                            if (activeConnection !== this) return@synchronized false
                            if (service != null && service.pingBinder()) {
                                boundService = IRutoControlService.Stub.asInterface(service)
                                lastErrorMessage = null
                            }
                            if (pendingBindLatch.compareAndSet(latch, null)) {
                                latch.countDown()
                            } else {
                                pendingBindLatch.getAndSet(null)?.countDown()
                            }
                            true
                        }
                        if (accepted) {
                            notifyStateChanged()
                        }
                    }

                    override fun onServiceDisconnected(name: ComponentName?) {
                        val wasActive = synchronized(bindLock) {
                            if (activeConnection !== this) return@synchronized false
                            clearBoundServiceLocked()
                            true
                        }
                        if (wasActive) {
                            notifyStateChanged()
                        }
                    }
                }
                synchronized(bindLock) {
                    activeServiceArgs = args
                    activeConnection = conn
                }
                initiatedArgs = args
                initiatedConn = conn
                Shizuku.bindUserService(args, conn)
            } catch (t: Throwable) {
                lastErrorMessage = "bindUserService 失败: ${t.javaClass.simpleName}: ${t.message}"
                clearBoundService()
                latch.countDown()
                return null
            }
        }

        val completed = try {
            latch.await(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        if (!completed && !isServiceAlive()) {
            lastErrorMessage = "绑定 Shizuku UserService 超时（请确认 Shizuku 版本 ≥ v11 且允许后台拉起）"
            val staleToUnbind: Pair<Shizuku.UserServiceArgs, ServiceConnection>? = synchronized(bindLock) {
                if (pendingBindLatch.compareAndSet(latch, null)) {
                    latch.countDown()
                }
                if (initiatedConn != null && activeConnection === initiatedConn) {
                    val pair = if (initiatedArgs != null) initiatedArgs to initiatedConn else null
                    clearBoundServiceLocked()
                    pair
                } else {
                    null
                }
            }
            if (staleToUnbind != null) {
                try {
                    Shizuku.unbindUserService(staleToUnbind.first, staleToUnbind.second, true)
                } catch (_: Throwable) {}
            }
        }
        return if (isServiceAlive()) boundService else null
    }

    fun ensureRootService(timeoutMs: Long = 7_000L): IRutoControlService? {
        if (isServiceAlive() && usingRootTransport) return boundService
        val isMainThread = try {
            Looper.myLooper() != null && Looper.myLooper() == Looper.getMainLooper()
        } catch (_: Throwable) {
            false
        }
        if (isMainThread) return null

        val info = try {
            appContext.applicationInfo
        } catch (_: Throwable) {
            null
        } ?: return null

        val apkPaths = (listOfNotNull(info.sourceDir) + (info.splitSourceDirs?.toList() ?: emptyList()))
            .filter { it.startsWith("/") && !it.contains(' ') && !it.contains(':') }
        if (apkPaths.isEmpty()) {
            lastErrorMessage = "无法定位 APK 路径以启动 Root 特权服务"
            return null
        }

        val handshake = RootRutoProvider.beginHandshake()
        var proc: Process? = null
        try {
            val suBin = DroidspacesRuntime.findSuBinary()
            val classpath = apkPaths.joinToString(":")
            val shellCmd = "CLASSPATH=${DroidspacesRuntime.shellQuote(classpath)} " +
                "exec /system/bin/app_process /system/bin ${RootRutoMain::class.java.name} " +
                "${DroidspacesRuntime.shellQuote(appContext.packageName)} " +
                DroidspacesRuntime.shellQuote(handshake.token)
            val started = ProcessBuilder(suBin, "-c", shellCmd).start()
            proc = started

            val errTail = StringBuilder()
            Thread({
                runCatching {
                    started.errorStream.bufferedReader(Charsets.UTF_8).use { r ->
                        while (true) {
                            val line = r.readLine() ?: break
                            if (errTail.length < 512) {
                                if (errTail.isNotEmpty()) errTail.append(" | ")
                                errTail.append(line.trim())
                            }
                        }
                    }
                }
            }, "agy-root-ruto-stderr").apply {
                isDaemon = true
                start()
            }
            Thread({
                runCatching {
                    val buf = ByteArray(1024)
                    while (started.inputStream.read(buf) >= 0) Unit
                }
            }, "agy-root-ruto-stdout").apply {
                isDaemon = true
                start()
            }

            val arrived = try {
                handshake.latch.await(timeoutMs, TimeUnit.MILLISECONDS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                false
            }
            val binder = handshake.binderRef.get()
            if (!arrived || binder == null || !binder.pingBinder()) {
                val detail = errTail.toString().takeIf { it.isNotBlank() }
                lastErrorMessage = if (detail != null) {
                    "Root 特权引擎启动失败：$detail"
                } else {
                    "Root 特权引擎握手超时（请确认已在 KernelSU / Magisk 授予 Root 权限）"
                }
                runCatching { started.destroyForcibly() }
                return null
            }

            val iface = IRutoControlService.Stub.asInterface(binder)
            runCatching {
                binder.linkToDeath(
                    IBinder.DeathRecipient {
                        synchronized(bindLock) {
                            if (boundService?.asBinder() === binder) {
                                clearBoundServiceLocked()
                            }
                        }
                        notifyStateChanged()
                    },
                    0,
                )
            }
            synchronized(bindLock) {
                stopRootProcessLocked()
                boundService = iface
                rootProcess = started
                usingRootTransport = true
                lastErrorMessage = null
            }
            notifyStateChanged()
            return iface
        } catch (t: Throwable) {
            lastErrorMessage = "Root 特权引擎启动异常：${t.javaClass.simpleName}: ${t.message}"
            runCatching { proc?.destroyForcibly() }
            return null
        } finally {
            RootRutoProvider.clearHandshake(handshake)
        }
    }

    fun disconnectService() {
        val pair = synchronized(bindLock) {
            val args = activeServiceArgs
            val conn = activeConnection
            clearBoundServiceLocked()
            if (args != null && conn != null) args to conn else null
        }
        if (pair != null) {
            try {
                Shizuku.unbindUserService(pair.first, pair.second, true)
            } catch (_: Throwable) {}
        }
        notifyStateChanged()
    }

    private fun clearBoundService() {
        synchronized(bindLock) {
            clearBoundServiceLocked()
        }
    }

    private fun stopRootProcessLocked() {
        val oldSvc = if (usingRootTransport) boundService else null
        val oldProc = rootProcess
        rootProcess = null
        usingRootTransport = false
        if (oldSvc != null) {
            runCatching { oldSvc.destroy() }
        }
        if (oldProc != null) {
            runCatching { oldProc.outputStream.close() }
            runCatching { oldProc.destroyForcibly() }
        }
    }

    private fun clearBoundServiceLocked() {
        stopRootProcessLocked()
        boundService = null
        activeConnection = null
        activeServiceArgs = null
        cachedDisplays = emptyList()
        pendingBindLatch.getAndSet(null)?.countDown()
    }

    // ── Display APIs ─────────────────────────────────────────────────────────────────

    fun cachedManagedDisplays(): List<DisplayInfoModel> =
        cachedDisplays.filter { it.ownedByAgy }

    fun listDisplays(includeForeground: Boolean = false): List<DisplayInfoModel> {
        val svc = ensureService() ?: return emptyList()
        return try {
            val raw = svc.listDisplaysJson() ?: return emptyList()
            val arr = JSONArray(raw)
            val parsed = buildList(arr.length()) {
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val id = obj.optInt("displayId", -1)
                    if (id < 0) continue
                    val fg = if (includeForeground) {
                        try {
                            svc.getForegroundPackage(id)
                        } catch (_: Throwable) {
                            null
                        }
                    } else {
                        null
                    }
                    add(
                        DisplayInfoModel(
                            displayId = id,
                            name = obj.optString("name", "屏幕 #$id"),
                            width = obj.optInt("width", 0),
                            height = obj.optInt("height", 0),
                            densityDpi = obj.optInt("densityDpi", 320),
                            ownedByAgy = obj.optBoolean("ownedByAgy", false),
                            previewAttached = obj.optBoolean("previewAttached", false),
                            foregroundPackage = fg,
                        ),
                    )
                }
            }
            cachedDisplays = parsed
            parsed
        } catch (_: Throwable) {
            emptyList()
        }
    }

    fun getDisplayDimensions(displayId: Int): Pair<Int, Int>? {
        val match = listDisplays().firstOrNull { it.displayId == displayId }
        if (match != null && match.width > 0 && match.height > 0) {
            return match.width to match.height
        }
        return null
    }

    fun createVirtualDisplay(
        name: String? = null,
        width: Int = 0,
        height: Int = 0,
        densityDpi: Int = 0,
        surface: Surface? = null,
    ): Int {
        lastErrorMessage = null
        val svc = ensureService() ?: return -1
        return try {
            val id = svc.createVirtualDisplay(name, width, height, densityDpi, surface)
            if (id > 0) {
                lastErrorMessage = null
                listDisplays(includeForeground = false)
                notifyStateChanged()
            } else {
                lastErrorMessage = try {
                    svc.lastError?.takeIf { it.isNotBlank() }
                } catch (_: Throwable) {
                    null
                } ?: "UserService 返回 displayId=$id"
            }
            id
        } catch (t: Throwable) {
            lastErrorMessage = "${t.javaClass.simpleName}: ${t.message}"
            -1
        }
    }

    fun setDisplaySurface(displayId: Int, surface: Surface?): Boolean {
        val svc = ensureService() ?: return false
        return try {
            val ok = svc.setDisplaySurface(displayId, surface)
            if (ok) {
                listDisplays(includeForeground = false)
                notifyStateChanged()
            }
            ok
        } catch (_: Throwable) {
            false
        }
    }

    fun releaseDisplay(displayId: Int): Boolean {
        val svc = ensureService() ?: return false
        return try {
            val ok = svc.releaseDisplay(displayId)
            if (ok) {
                listDisplays(includeForeground = false)
                notifyStateChanged()
            }
            ok
        } catch (_: Throwable) {
            false
        }
    }

    // ── Screen observation ───────────────────────────────────────────────────────────

    fun getForegroundPackage(displayId: Int = Display.DEFAULT_DISPLAY): String? {
        val svc = ensureService() ?: return null
        return try {
            svc.getForegroundPackage(displayId)?.takeIf { it.isNotBlank() }
        } catch (_: Throwable) {
            null
        }
    }

    fun captureScreenshotJpegBase64(
        displayId: Int = Display.DEFAULT_DISPLAY,
        maxDim: Int = 1080,
        quality: Int = 75,
    ): String? {
        val svc = ensureService() ?: return null
        return try {
            val bytes = svc.captureDisplayJpeg(displayId, maxDim, quality) ?: return null
            if (bytes.isEmpty()) return null
            Base64.encodeToString(bytes, Base64.NO_WRAP)
        } catch (_: Throwable) {
            null
        }
    }

    fun dumpUiXml(displayId: Int = Display.DEFAULT_DISPLAY): String {
        val svc = ensureService() ?: run {
            lastUiDumpDiagnostic = lastErrorMessage ?: "Shizuku UserService 未连接"
            return ""
        }
        return try {
            val xml = svc.dumpUiHierarchyXml(displayId).orEmpty()
            if (xml.isBlank() || !xml.contains("<node ")) {
                val remoteDiag = try {
                    svc.lastError?.takeIf { it.isNotBlank() }
                } catch (e: Throwable) {
                    "getLastErrorErr=${e.javaClass.simpleName}:${e.message}"
                }
                val diag = remoteDiag ?: "Shizuku dumpUiHierarchyXml(display=$displayId) returned 0 nodes"
                lastUiDumpDiagnostic = diag
                runCatching { Log.w(LOG_TAG, "UI dump empty on display $displayId: $diag") }
            } else {
                lastUiDumpDiagnostic = null
            }
            xml
        } catch (t: Throwable) {
            val diag = "dumpUiXml(display=$displayId) IPC error: ${t.javaClass.simpleName}: ${t.message}"
            lastUiDumpDiagnostic = diag
            runCatching { Log.w(LOG_TAG, diag, t) }
            ""
        }
    }

    fun readScreenTree(
        displayId: Int = Display.DEFAULT_DISPLAY,
        maxNodes: Int = 140,
        preloadedXml: String? = null,
    ): JSONObject? {
        val svc = ensureService() ?: run {
            lastUiDumpDiagnostic = lastErrorMessage ?: "Shizuku UserService 未连接"
            return null
        }
        return try {
            val dims = getDisplayDimensions(displayId)
            val fg = try {
                svc.getForegroundPackage(displayId)
            } catch (_: Throwable) {
                null
            }
            val xml = if (preloadedXml != null) {
                if ((preloadedXml.isBlank() || !preloadedXml.contains("<node ")) && lastUiDumpDiagnostic.isNullOrBlank()) {
                    lastUiDumpDiagnostic = try {
                        svc.lastError?.takeIf { it.isNotBlank() }
                    } catch (_: Throwable) {
                        null
                    }
                }
                preloadedXml
            } else {
                dumpUiXml(displayId)
            }
            RutoUiXmlParser.parseUiHierarchyXml(
                xml = xml,
                displayId = displayId,
                width = dims?.first ?: 0,
                height = dims?.second ?: 0,
                fallbackPackage = fg,
                maxNodes = maxNodes,
                diagnostic = lastUiDumpDiagnostic,
            )
        } catch (t: Throwable) {
            val diag = "readScreenTree(display=$displayId) error: ${t.javaClass.simpleName}: ${t.message}"
            lastUiDumpDiagnostic = diag
            runCatching { Log.w(LOG_TAG, diag, t) }
            null
        }
    }

    fun readSafetySnippet(
        displayId: Int = Display.DEFAULT_DISPLAY,
        tapX: Float? = null,
        tapY: Float? = null,
    ): String {
        val (target, ambient) = readSafetySnippets(displayId, tapX, tapY)
        return when {
            target.isNotEmpty() && ambient.isNotEmpty() -> "$target $ambient".take(2048)
            target.isNotEmpty() -> target
            else -> ambient
        }
    }

    fun readSafetySnippets(
        displayId: Int = Display.DEFAULT_DISPLAY,
        tapX: Float? = null,
        tapY: Float? = null,
        preloadedXml: String? = null,
    ): Pair<String, String> {
        val xml = preloadedXml ?: dumpUiXml(displayId)
        if (xml.isBlank()) return "" to ""
        return try {
            RutoUiXmlParser.extractSafetySnippetsFromXml(xml, tapX?.toInt(), tapY?.toInt())
        } catch (_: Throwable) {
            "" to ""
        }
    }

    fun setDisplayImePolicy(displayId: Int, policy: Int): Boolean {
        val svc = ensureService() ?: return false
        return try {
            svc.setDisplayImePolicy(displayId, policy)
        } catch (_: Throwable) {
            false
        }
    }

    // ── Input gestures & keys ────────────────────────────────────────────────────────

    fun tap(x: Float, y: Float, durationMs: Long = 60L, displayId: Int = Display.DEFAULT_DISPLAY): Boolean {
        val svc = ensureService() ?: return false
        return try {
            svc.tap(x, y, durationMs, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    fun doubleTap(x: Float, y: Float, displayId: Int = Display.DEFAULT_DISPLAY): Boolean {
        val svc = ensureService() ?: return false
        return try {
            svc.doubleTap(x, y, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    fun longPress(x: Float, y: Float, durationMs: Long = 800L, displayId: Int = Display.DEFAULT_DISPLAY): Boolean {
        val svc = ensureService() ?: return false
        return try {
            svc.longPress(x, y, durationMs, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    fun swipe(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long = 400L,
        displayId: Int = Display.DEFAULT_DISPLAY,
    ): Boolean {
        val svc = ensureService() ?: return false
        return try {
            svc.swipe(x1, y1, x2, y2, durationMs, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    fun injectTouchMotion(
        x: Float,
        y: Float,
        action: Int,
        downTime: Long,
        displayId: Int,
    ): Boolean {
        val svc = ensureService() ?: return false
        return try {
            svc.injectTouchMotion(x, y, action, downTime, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    fun pressKey(rawKey: String, displayId: Int = Display.DEFAULT_DISPLAY): Boolean {
        val svc = ensureService() ?: return false
        val lower = rawKey.trim().lowercase()
        return try {
            when (lower) {
                "notifications" -> svc.expandStatusBar(false)
                "quick_settings" -> svc.expandStatusBar(true)
                else -> {
                    val code = RutoUiXmlParser.resolveKeyCode(lower) ?: return false
                    svc.pressKey(code, displayId)
                }
            }
        } catch (_: Throwable) {
            false
        }
    }

    // ── Text input via built-in auxiliary IME (adapted from Ruto-GLM ImeManagerService) ─

    fun inputText(
        text: String,
        clearFirst: Boolean = false,
        displayId: Int = Display.DEFAULT_DISPLAY,
    ): Boolean {
        val svc = ensureService() ?: return false
        if (displayId > Display.DEFAULT_DISPLAY) {
            try {
                svc.setDisplayImePolicy(displayId, RutoShizukuUserService.DISPLAY_IME_POLICY_LOCAL)
            } catch (_: Throwable) {}
        }
        val committed = runWithAuxiliaryIme(svc, displayId) { ime ->
            if (clearFirst) ime.clearText()
            if (text.isEmpty()) true else ime.commitText(text)
        }
        if (committed) return true

        // Fallback 1: Pure printable ASCII via `input -d <displayId> text`.
        if (!clearFirst && text.all { it.code in 0x20..0x7E }) {
            val asciiOk = try {
                svc.inputAsciiText(text, displayId)
            } catch (_: Throwable) {
                false
            }
            if (asciiOk) return true
        }

        // Fallback 2: Shell-privileged clipboard + display-targeted KEYCODE_PASTE (supports
        // full Chinese/Unicode/emoji on virtual displays and custom editors when IME didn't bind).
        return try {
            svc.pasteTextViaClipboard(text, clearFirst, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    fun clearText(displayId: Int = Display.DEFAULT_DISPLAY): Boolean {
        val svc = ensureService() ?: return false
        val cleared = runWithAuxiliaryIme(svc, displayId) { ime -> ime.clearText() }
        if (cleared) return true
        return try {
            svc.pasteTextViaClipboard("", true, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    private fun normalizeImeId(raw: String?): String? {
        val clean = raw?.trim()?.takeIf { it.isNotEmpty() && it != "null" } ?: return null
        return ComponentName.unflattenFromString(clean)?.flattenToShortString() ?: clean
    }

    private fun runWithAuxiliaryIme(
        svc: IRutoControlService,
        displayId: Int,
        action: (AgyPhoneInputMethodService) -> Boolean,
    ): Boolean = synchronized(imeLock) {
        val myImeId = ComponentName(appContext, AgyPhoneInputMethodService::class.java)
            .flattenToShortString()
        val originalImeId = try {
            normalizeImeId(svc.defaultIme)
        } catch (_: Throwable) {
            null
        }
        val needSwitch = originalImeId != myImeId
        // Never temporarily switch the user's keyboard if we could not read their original IME
        // to restore afterwards (falls back safely to clipboard paste).
        if (needSwitch && originalImeId.isNullOrBlank()) {
            return@synchronized false
        }
        try {
            if (needSwitch) {
                svc.setImeEnabled(myImeId, true)
                svc.switchIme(myImeId)
            }
            var readyIme: AgyPhoneInputMethodService? = null
            for (i in 0 until 50) {
                val inst = AgyPhoneInputMethodService.instance
                if (inst != null && inst.hasActiveInputConnection()) {
                    // Fail closed when targeting a virtual display (displayId > 0): only commit via
                    // auxiliary IME if the IME is demonstrably bound to that exact displayId.
                    val boundDisplay = inst.currentDisplayId()
                    val displayOk = if (displayId > Display.DEFAULT_DISPLAY) {
                        boundDisplay == displayId
                    } else {
                        boundDisplay <= Display.DEFAULT_DISPLAY
                    }
                    if (displayOk) {
                        readyIme = inst
                        break
                    }
                }
                Thread.sleep(50L)
            }
            val target = readyIme ?: return@synchronized false
            action(target)
        } catch (_: Throwable) {
            false
        } finally {
            if (displayId > Display.DEFAULT_DISPLAY) {
                try {
                    svc.setDisplayImePolicy(displayId, RutoShizukuUserService.DISPLAY_IME_POLICY_LOCAL)
                } catch (_: Throwable) {}
            }
            if (needSwitch) {
                try {
                    if (!originalImeId.isNullOrBlank()) {
                        svc.setImeEnabled(originalImeId, true)
                        svc.switchIme(originalImeId)
                    }
                    svc.setImeEnabled(myImeId, false)
                } catch (_: Throwable) {}
            }
        }
    }

    // ── Fuzzy app resolution & launch on arbitrary display ───────────────────────────

    fun listInstalledApps(): List<RutoUiXmlParser.InstalledAppEntry> {
        val pm = try {
            appContext.packageManager
        } catch (_: Throwable) {
            return emptyList()
        } ?: return emptyList()
        val query = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val activities = try {
            pm.queryIntentActivities(query, 0)
        } catch (_: Throwable) {
            return emptyList()
        }
        val seen = HashSet<String>()
        return buildList {
            for (ri in activities) {
                val pkg = ri.activityInfo?.packageName ?: continue
                if (!seen.add(pkg)) continue
                val label = try {
                    ri.loadLabel(pm).toString()
                } catch (_: Throwable) {
                    pkg
                }
                add(RutoUiXmlParser.InstalledAppEntry(pkg, label))
            }
        }
    }

    fun resolveAppPackage(queryOrPackage: String): RutoUiXmlParser.InstalledAppEntry? {
        val clean = queryOrPackage.trim()
        if (clean.isEmpty()) return null
        val apps = listInstalledApps()
        RutoUiXmlParser.matchInstalledApp(clean, apps)?.let { return it }
        // Direct package fallback for launchable apps without launcher intent cached.
        val pm = try {
            appContext.packageManager
        } catch (_: Throwable) {
            null
        }
        if (pm?.getLaunchIntentForPackage(clean) != null) {
            return RutoUiXmlParser.InstalledAppEntry(clean, clean)
        }
        return null
    }

    fun launchAppOnDisplay(packageName: String, displayId: Int = Display.DEFAULT_DISPLAY): Boolean {
        val pm = try {
            appContext.packageManager
        } catch (_: Throwable) {
            return false
        } ?: return false
        val launchIntent = pm.getLaunchIntentForPackage(packageName) ?: return false
        val comp = launchIntent.component?.flattenToShortString()
            ?: run {
                val resolved = pm.resolveActivity(launchIntent, 0)?.activityInfo
                if (resolved != null) "${resolved.packageName}/${resolved.name}" else null
            }
            ?: return false

        val svc = ensureService() ?: return false
        return try {
            svc.launchActivityOnDisplay(comp, displayId)
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * Applies standard Android background keep-alive exemptions strictly to AGY Go itself
     * via the authorized Shizuku UserService (Doze whitelist, AppOps background allow,
     * active standby bucket, netpolicy background network whitelist, and optional Android 12+
     * phantom-process monitor disable).
     */
    fun applySelfKeepAlive(disablePhantomProcKiller: Boolean = false): Map<String, Any?> {
        val st = status()
        if (!st.ready) {
            return mapOf(
                "ok" to false,
                "error" to "未检测到 Root 权限或已授权的 Shizuku（建议在 KernelSU / Magisk 中授予 Root 权限）",
            )
        }
        val svc = ensureService() ?: return mapOf(
            "ok" to false,
            "error" to (lastErrorMessage ?: "连接 Root / Shizuku 特权服务超时"),
        )
        return try {
            val raw = svc.applyPackageKeepAlive(
                appContext.packageName,
                android.os.Process.myUid(),
                disablePhantomProcKiller,
            )
            val json = JSONObject(raw)
            val stepsArr = json.optJSONArray("steps")
            val stepsList = buildList {
                if (stepsArr != null) {
                    for (i in 0 until stepsArr.length()) {
                        val item = stepsArr.optJSONObject(i) ?: continue
                        add(
                            mapOf(
                                "id" to item.optString("id"),
                                "label" to item.optString("label"),
                                "ok" to item.optBoolean("ok"),
                                "detail" to item.optString("detail"),
                            ),
                        )
                    }
                }
            }
            mapOf(
                "ok" to json.optBoolean("ok"),
                "passedCount" to json.optInt("passedCount"),
                "totalCount" to json.optInt("totalCount"),
                "error" to json.optString("error").takeIf { it.isNotEmpty() },
                "steps" to stepsList,
            )
        } catch (t: Throwable) {
            mapOf(
                "ok" to false,
                "error" to (t.message ?: t.javaClass.simpleName),
            )
        }
    }

    companion object {
        const val SHIZUKU_PACKAGE = "moe.shizuku.privileged.api"
        private const val LOG_TAG = "AgyShizuku"
        private const val REQ_SHIZUKU_PERMISSION = 49201
        private const val USER_SERVICE_VERSION = 5
    }
}
