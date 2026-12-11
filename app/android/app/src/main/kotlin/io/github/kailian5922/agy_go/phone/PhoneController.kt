package io.github.kailian5922.agy_go.phone

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.github.kailian5922.agy_go.MainActivity
import io.github.kailian5922.agy_go.R
import io.github.kailian5922.agy_go.pet.PetOverlayService
import io.github.kailian5922.agy_go.runtime.AgyAuthHelper
import io.github.kailian5922.agy_go.runtime.AgyInstaller
import io.github.kailian5922.agy_go.runtime.AgyService
import io.github.kailian5922.agy_go.runtime.RuntimeController
import org.json.JSONObject
import java.io.File
import java.util.ArrayDeque
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * Process-wide singleton owning Android Phone Control state, SafetyGate, and the local
 * Streamable HTTP MCP server (`PhoneMcpServer`).
 *
 * Keeping this singleton outside [io.github.kailian5922.agy_go.MainActivity] guarantees:
 * 1. Activity recreation or switching to another app NEVER stops `PhoneMcpServer`.
 * 2. Persisted `enabled` / `safetyMode` survive app restarts and stay synced with
 *    Antigravity CLI's official `~/.gemini/config/mcp_config.json` (`serverUrl`) BEFORE `agy acp` launches.
 * 3. Live AccessibilityService bind/unbind events and MCP client handshakes update Flutter immediately.
 */
class PhoneController private constructor(private val appContext: Context) {

    private val prefs = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private val installer = AgyInstaller(appContext)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "agy-phone-ctrl").apply { isDaemon = true }
    }
    private val listeners = CopyOnWriteArraySet<(Map<String, Any?>) -> Unit>()
    private val auditLog = ArrayDeque<Map<String, Any?>>(120)
    private val shellAuditLog = ArrayDeque<Map<String, Any?>>(60)
    private val activeToolCalls = AtomicInteger(0)
    private val approvalNotifIds = java.util.concurrent.ConcurrentHashMap<String, Int>()
    private val releaseKeepAliveRunnable = Runnable {
        if (activeToolCalls.get() <= 0 && !hasActiveVirtualDisplays()) {
            AgyService.setPhoneControlActive(appContext, false)
        }
    }

    @Volatile var enabled: Boolean = prefs.getBoolean(KEY_ENABLED, false)
        private set

    @Volatile var backendMode: PhoneBackendMode =
        PhoneBackendMode.parse(prefs.getString(KEY_BACKEND_MODE, null))
        private set

    @Volatile var autoRestoreAccessibility: Boolean =
        prefs.getBoolean(KEY_AUTO_RESTORE_A11Y, true)
        private set

    @Volatile var shellMode: ShellMode =
        ShellMode.of(prefs.getString(KEY_SHELL_MODE, null))
        private set

    @Volatile var shellSdcardAllowed: Boolean =
        prefs.getBoolean(KEY_SHELL_SDCARD, false)
        private set

    fun allowedShellCommands(mode: ShellMode = shellMode): Set<String> {
        val key = if (mode == ShellMode.SAFE) KEY_SHELL_SAFE_CMDS else KEY_SHELL_FULL_CMDS
        val saved = prefs.getStringSet(key, null)
        if (saved != null) return saved.toSet()
        return if (mode == ShellMode.SAFE) ShellCommands.SAFE_DEFAULT else ShellCommands.DEFAULT_ALLOWED
    }

    fun setShellMode(rawMode: String?): Map<String, Any?> {
        val next = ShellMode.of(rawMode)
        shellMode = next
        prefs.edit().putString(KEY_SHELL_MODE, next.key).apply()
        emitStatus()
        return statusSnapshot()
    }

    fun setShellAllowedCommands(commands: List<String>): Map<String, Any?> {
        val clean = commands.map { it.trim().lowercase() }.filter { it.isNotEmpty() }.toSet()
        val key = if (shellMode == ShellMode.SAFE) KEY_SHELL_SAFE_CMDS else KEY_SHELL_FULL_CMDS
        prefs.edit().putStringSet(key, clean).apply()
        emitStatus()
        return statusSnapshot()
    }

    fun setShellSdcardAllowed(allowed: Boolean): Map<String, Any?> {
        shellSdcardAllowed = allowed
        prefs.edit().putBoolean(KEY_SHELL_SDCARD, allowed).apply()
        emitStatus()
        return statusSnapshot()
    }

    fun clearShellHistory(): Map<String, Any?> {
        synchronized(shellAuditLog) { shellAuditLog.clear() }
        emitStatus()
        return statusSnapshot()
    }

    private fun shellStatusMap(): Map<String, Any?> {
        val recent = synchronized(shellAuditLog) { shellAuditLog.toList().reversed() }
        return mapOf(
            "mode" to shellMode.key,
            "allowed" to allowedShellCommands(shellMode).sorted(),
            "sdcardAllowed" to (shellMode == ShellMode.FULL || shellSdcardAllowed),
            "sdcardPref" to shellSdcardAllowed,
            "groups" to ShellCommands.GROUPS,
            "commands" to ShellCommands.CATALOG,
            "safeLockedGroups" to ShellCommands.SAFE_LOCKED_GROUPS.sorted(),
            "recent" to recent,
        )
    }

    val shizuku = ShizukuPhoneBridge(appContext)

    val safetyGate = SafetyGate(
        onApprovalRequested = { prompt ->
            postApprovalNotification(prompt)
            emit(mapOf("type" to "approvalRequest", "request" to prompt.toMap()))
            emitStatus()
        },
        onApprovalFinished = { id ->
            cancelApprovalNotification(id)
            emitStatus()
        },
    ).apply {
        mode = SafetyGate.Mode.parse(prefs.getString(KEY_SAFETY_MODE, null))
    }

    val mcpServer = PhoneMcpServer(
        context = appContext,
        safetyGate = safetyGate,
        isEnabled = { enabled },
        onAudit = { tool, summary, outcome ->
            val entry = mapOf(
                "atMs" to System.currentTimeMillis(),
                "tool" to tool,
                "summary" to summary,
                "outcome" to outcome,
            )
            synchronized(auditLog) {
                if (auditLog.size >= 120) auditLog.removeFirst()
                auditLog.addLast(entry)
            }
            emit(mapOf("type" to "audit", "entry" to entry))
        },
        onClientActivity = {
            emitStatus()
        },
        shizuku = shizuku,
        backendModeProvider = { backendMode },
        onToolActivity = { busy ->
            if (busy) {
                activeToolCalls.incrementAndGet()
                mainHandler.removeCallbacks(releaseKeepAliveRunnable)
                AgyService.setPhoneControlActive(appContext, true)
            } else {
                val left = activeToolCalls.decrementAndGet().coerceAtLeast(0)
                if (left == 0 && !hasActiveVirtualDisplays()) {
                    // Keep wake/Wi-Fi locks alive for 25s between consecutive MCP tool steps
                    // while the LLM plans the next action in background.
                    mainHandler.removeCallbacks(releaseKeepAliveRunnable)
                    mainHandler.postDelayed(releaseKeepAliveRunnable, 25_000L)
                }
            }
        },
        shellModeProvider = { shellMode },
        shellAllowedProvider = { allowedShellCommands(shellMode) },
        shellSdcardProvider = { shellMode == ShellMode.FULL || shellSdcardAllowed },
        onShellAudit = { mode, cmd, outcome, exitCode, note ->
            val entry = mapOf<String, Any?>(
                "atMs" to System.currentTimeMillis(),
                "mode" to mode.key,
                "command" to cmd.take(240),
                "outcome" to outcome,
                "exitCode" to exitCode,
                "note" to note,
            )
            synchronized(shellAuditLog) {
                if (shellAuditLog.size >= 60) shellAuditLog.removeFirst()
                shellAuditLog.addLast(entry)
            }
            emitStatus()
        },
    )

    init {
        shizuku.setTransportPreference(backendMode)
        AgyAccessibilityService.addStateListener {
            if (!AgyAccessibilityService.isRunning() && autoRestoreAccessibility) {
                triggerAutoRestoreAccessibilityAsync()
            }
            emitStatus()
        }
        shizuku.addStateListener {
            syncVirtualDisplayKeepAlive()
            emitStatus()
        }
        // Restore live server + config on background worker to avoid main-thread disk/socket I/O.
        worker.execute {
            if (autoRestoreAccessibility && !AgyAccessibilityService.isRunning() && RootAccessibilityKeeper.isRootAvailable()) {
                RootAccessibilityKeeper.restoreAccessibility(appContext, respectCooldown = true)
            }
            if (enabled) {
                ensureStartedAndSynced()
                if (backendMode != PhoneBackendMode.ACCESSIBILITY && shizuku.isPrivilegedReady(backendMode)) {
                    shizuku.ensureService()
                }
            } else {
                writePhoneMcpConfig(installer.homeDir, url = null, token = null, register = false)
            }
            emitStatus()
        }
    }

    private fun triggerAutoRestoreAccessibilityAsync() {
        worker.execute {
            if (!autoRestoreAccessibility || AgyAccessibilityService.isRunning()) return@execute
            if (!RootAccessibilityKeeper.isRootAvailable()) return@execute
            val (ok, _) = RootAccessibilityKeeper.restoreAccessibility(
                appContext,
                forceRebind = AgyAccessibilityService.isEnabledInSettings(appContext),
                respectCooldown = true,
            )
            if (ok) emitStatus()
        }
    }

    fun setAutoRestoreAccessibilityAsync(want: Boolean, callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            synchronized(this) {
                autoRestoreAccessibility = want
                prefs.edit().putBoolean(KEY_AUTO_RESTORE_A11Y, want).apply()
            }
            if (want && !AgyAccessibilityService.isRunning() && RootAccessibilityKeeper.isRootAvailable()) {
                RootAccessibilityKeeper.restoreAccessibility(
                    appContext,
                    forceRebind = AgyAccessibilityService.isEnabledInSettings(appContext),
                    respectCooldown = false,
                )
            }
            val snap = statusSnapshot()
            emitStatus()
            mainHandler.post { callback(snap) }
        }
    }

    fun restoreAccessibilityNowAsync(callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            RootAccessibilityKeeper.invalidateRootCache()
            val (ok, msg) = RootAccessibilityKeeper.restoreAccessibility(
                appContext,
                forceRebind = true,
                respectCooldown = false,
            )
            emitStatus()
            mainHandler.post {
                callback(mapOf("ok" to ok, "message" to msg))
            }
        }
    }

    fun grantAllPermissionsWithRootAsync(callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val res = RootAccessibilityKeeper.grantAllSystemPermissions(appContext)
            emitStatus()
            mainHandler.post { callback(res) }
        }
    }

    fun connectRootPrivilegedAsync(callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            RootAccessibilityKeeper.invalidateRootCache()
            val avail = shizuku.isRootAvailable(forceRefresh = true)
            if (!avail) {
                emitStatus()
                mainHandler.post {
                    callback(mapOf("ok" to false, "message" to "未获取到 Root 权限，请在 KernelSU / Magisk 中授权"))
                }
                return@execute
            }
            val svc = shizuku.ensureRootService()
            emitStatus()
            val ok = svc != null
            val msg = if (ok) {
                "Root 特权引擎已连接（UID 0，无需 Shizuku）"
            } else {
                shizuku.lastErrorMessage ?: "连接 Root 特权引擎失败"
            }
            mainHandler.post { callback(mapOf("ok" to ok, "message" to msg)) }
        }
    }

    private fun hasActiveVirtualDisplays(): Boolean =
        enabled && shizuku.cachedManagedDisplays().isNotEmpty()

    private fun syncVirtualDisplayKeepAlive() {
        if (hasActiveVirtualDisplays()) {
            mainHandler.removeCallbacks(releaseKeepAliveRunnable)
            AgyService.setPhoneControlActive(appContext, true)
        } else if (activeToolCalls.get() <= 0) {
            mainHandler.removeCallbacks(releaseKeepAliveRunnable)
            mainHandler.postDelayed(releaseKeepAliveRunnable, 5_000L)
        }
    }

    private fun postApprovalNotification(prompt: SafetyGate.ApprovalPrompt) {
        // When AGY Go is already in the foreground, the in-app approval banner is directly visible.
        if (PetOverlayService.appInForeground) return
        runCatching {
            val nm = appContext.getSystemService(NotificationManager::class.java) ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    APPROVAL_CHANNEL_ID,
                    "手机操控安全确认",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = "后台操控手机需要人工确认时弹出，可直接点按允许或拒绝而不切离当前应用。"
                }
                nm.createNotificationChannel(channel)
            }
            val notifId = APPROVAL_NOTIF_BASE + (prompt.id.hashCode() and 0x0FFF)
            approvalNotifIds[prompt.id] = notifId

            val approveIntent = Intent(appContext, PhoneApprovalActionReceiver::class.java).apply {
                action = PhoneApprovalActionReceiver.ACTION_APPROVE
                putExtra(PhoneApprovalActionReceiver.EXTRA_APPROVAL_ID, prompt.id)
                putExtra(PhoneApprovalActionReceiver.EXTRA_NOTIFICATION_ID, notifId)
            }
            val approvePi = PendingIntent.getBroadcast(
                appContext,
                notifId * 2,
                approveIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val denyIntent = Intent(appContext, PhoneApprovalActionReceiver::class.java).apply {
                action = PhoneApprovalActionReceiver.ACTION_DENY
                putExtra(PhoneApprovalActionReceiver.EXTRA_APPROVAL_ID, prompt.id)
                putExtra(PhoneApprovalActionReceiver.EXTRA_NOTIFICATION_ID, notifId)
            }
            val denyPi = PendingIntent.getBroadcast(
                appContext,
                notifId * 2 + 1,
                denyIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val openIntent = Intent(appContext, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPi = PendingIntent.getActivity(
                appContext,
                notifId,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(appContext, APPROVAL_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(appContext).setPriority(Notification.PRIORITY_HIGH)
            }
            val title = if (prompt.riskLevel == "protected" || prompt.riskLevel == "sensitive") {
                "高风险操控确认 · AGY Go"
            } else {
                "手机操控确认 · AGY Go"
            }
            val body = "${prompt.summary}（${prompt.reason}）"
            val notif = builder
                .setSmallIcon(R.drawable.ic_stat_agy)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setCategory(Notification.CATEGORY_ALARM)
                .setAutoCancel(true)
                .setContentIntent(openPi)
                .addAction(Notification.Action.Builder(null, "允许", approvePi).build())
                .addAction(Notification.Action.Builder(null, "拒绝", denyPi).build())
                .build()
            nm.notify(notifId, notif)
        }
    }

    private fun cancelApprovalNotification(id: String) {
        val notifId = approvalNotifIds.remove(id) ?: return
        runCatching {
            appContext.getSystemService(NotificationManager::class.java)?.cancel(notifId)
        }
    }

    private fun cancelAllApprovalNotifications() {
        val ids = approvalNotifIds.keys.toList()
        for (id in ids) {
            cancelApprovalNotification(id)
        }
    }

    fun addListener(listener: (Map<String, Any?>) -> Unit) {
        listeners.add(listener)
        listener(mapOf("type" to "status", "status" to statusSnapshot()))
    }

    fun removeListener(listener: (Map<String, Any?>) -> Unit) {
        listeners.remove(listener)
    }

    /**
     * Called by [RuntimeController] right BEFORE launching `agy acp` so `~/.gemini/config/mcp_config.json`
     * always matches the live `PhoneMcpServer` port & Bearer token (or removes any stale dead entry).
     */
    @Synchronized
    fun prepareForEngineLaunch(): Boolean {
        if (enabled) {
            ensureStartedAndSynced()
            return true
        }
        writePhoneMcpConfig(installer.homeDir, url = null, token = null, register = false)
        return false
    }

    @Synchronized
    private fun ensureStartedAndSynced() {
        val port = mcpServer.start()
        if (port > 0) {
            writePhoneMcpConfig(
                homeDir = installer.homeDir,
                url = mcpServer.url(),
                token = mcpServer.authToken,
                register = true,
            )
        }
    }

    fun setEnabled(want: Boolean): Map<String, Any?> {
        val shouldWarmShizuku = synchronized(this) {
            enabled = want
            prefs.edit().putBoolean(KEY_ENABLED, want).apply()
            if (want) {
                ensureStartedAndSynced()
                backendMode != PhoneBackendMode.ACCESSIBILITY && shizuku.isPrivilegedReady(backendMode)
            } else {
                safetyGate.emergencyStop()
                cancelAllApprovalNotifications()
                mainHandler.removeCallbacks(releaseKeepAliveRunnable)
                AgyService.setPhoneControlActive(appContext, false)
                mcpServer.stop()
                shizuku.disconnectService()
                writePhoneMcpConfig(installer.homeDir, url = null, token = null, register = false)
                false
            }
        }
        // Bind Shizuku UserService OUTSIDE PhoneController's monitor to avoid AB-BA deadlocks
        // with main-thread ServiceConnection callbacks.
        if (shouldWarmShizuku && enabled) {
            shizuku.ensureService()
        }
        val snap = statusSnapshot()
        // Notify RuntimeController OUTSIDE PhoneController's lock to avoid AB-BA deadlock.
        RuntimeController.get(appContext).setPhoneControlEnabled(want)
        emitStatus()
        return snap
    }

    fun setEnabledAsync(want: Boolean, callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val snap = setEnabled(want)
            mainHandler.post { callback(snap) }
        }
    }

    fun setSafetyMode(rawMode: String?): Map<String, Any?> {
        val parsed = SafetyGate.Mode.parse(rawMode)
        safetyGate.mode = parsed
        prefs.edit().putString(KEY_SAFETY_MODE, parsed.wire).apply()
        emitStatus()
        return statusSnapshot()
    }

    fun setBackendModeAsync(rawMode: String?, callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val parsed = PhoneBackendMode.parse(rawMode)
            val prevMode = synchronized(this) {
                val old = backendMode
                backendMode = parsed
                prefs.edit().putString(KEY_BACKEND_MODE, parsed.wire).apply()
                old
            }
            shizuku.setTransportPreference(parsed)
            if (prevMode != parsed &&
                (parsed == PhoneBackendMode.ROOT || parsed == PhoneBackendMode.SHIZUKU)
            ) {
                shizuku.disconnectService()
            }
            if (enabled && parsed != PhoneBackendMode.ACCESSIBILITY && shizuku.isPrivilegedReady(parsed)) {
                shizuku.ensureService()
            }
            val snap = statusSnapshot()
            emitStatus()
            mainHandler.post { callback(snap) }
        }
    }

    fun requestShizukuPermission(): Boolean = shizuku.requestPermission()

    fun openShizukuApp(): Boolean = shizuku.openShizukuApp()

    fun listDisplaysAsync(callback: (List<Map<String, Any?>>) -> Unit) {
        worker.execute {
            val list = shizuku.listDisplays(includeForeground = true).map { it.toMap() }
            mainHandler.post { callback(list) }
        }
    }

    fun createVirtualDisplayAsync(
        name: String?,
        width: Int,
        height: Int,
        densityDpi: Int,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        worker.execute {
            val id = shizuku.createVirtualDisplay(name = name, width = width, height = height, densityDpi = densityDpi)
            val created = if (id > 0) shizuku.listDisplays().firstOrNull { it.displayId == id } else null
            emitStatus()
            val result = if (id > 0) {
                mapOf(
                    "ok" to true,
                    "displayId" to id,
                    "display" to (created?.toMap() ?: mapOf("displayId" to id, "name" to (name ?: "虚拟屏 #$id"))),
                )
            } else {
                val detail = shizuku.lastErrorMessage?.takeIf { it.isNotBlank() }
                mapOf(
                    "ok" to false,
                    "error" to (if (detail != null) "创建虚拟屏失败：$detail" else "创建虚拟屏失败，请确认 Shizuku 已运行并授权"),
                )
            }
            mainHandler.post { callback(result) }
        }
    }

    fun releaseDisplayAsync(displayId: Int, callback: (Boolean) -> Unit) {
        worker.execute {
            val ok = shizuku.releaseDisplay(displayId)
            emitStatus()
            mainHandler.post { callback(ok) }
        }
    }

    fun launchAppOnDisplayAsync(queryOrPkg: String, displayId: Int, callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val resolved = shizuku.resolveAppPackage(queryOrPkg)
            val ok = if (resolved != null) {
                shizuku.launchAppOnDisplay(resolved.packageName, displayId)
            } else {
                false
            }
            val res = mapOf(
                "ok" to ok,
                "packageName" to resolved?.packageName,
                "label" to resolved?.label,
            )
            mainHandler.post { callback(res) }
        }
    }

    fun pressKeyOnDisplayAsync(displayId: Int, key: String, callback: (Boolean) -> Unit) {
        worker.execute {
            val ok = shizuku.pressKey(key, displayId)
            mainHandler.post { callback(ok) }
        }
    }

    fun inputTextOnDisplayAsync(displayId: Int, text: String, clear: Boolean, callback: (Boolean) -> Unit) {
        worker.execute {
            val ok = shizuku.inputText(text, clearFirst = clear, displayId = displayId)
            mainHandler.post { callback(ok) }
        }
    }

    fun listInstalledAppsAsync(callback: (List<Map<String, String>>) -> Unit) {
        worker.execute {
            val apps = shizuku.listInstalledApps()
                .sortedBy { it.label.lowercase() }
                .map { mapOf("packageName" to it.packageName, "label" to it.label) }
            mainHandler.post { callback(apps) }
        }
    }

    fun resolveApproval(id: String, approved: Boolean): Boolean {
        cancelApprovalNotification(id)
        val ok = safetyGate.resolve(id, approved)
        emitStatus()
        return ok
    }

    fun emergencyStop() {
        synchronized(this) {
            safetyGate.emergencyStop()
            cancelAllApprovalNotifications()
            mainHandler.removeCallbacks(releaseKeepAliveRunnable)
            AgyService.setPhoneControlActive(appContext, false)
            enabled = false
            prefs.edit().putBoolean(KEY_ENABLED, false).apply()
            mcpServer.stop()
            shizuku.disconnectService()
            writePhoneMcpConfig(installer.homeDir, url = null, token = null, register = false)
        }
        // Notify RuntimeController OUTSIDE PhoneController's lock to avoid AB-BA deadlock.
        RuntimeController.get(appContext).setPhoneControlEnabled(false)
        emitStatus()
    }

    fun emergencyStopAsync(callback: () -> Unit) {
        worker.execute {
            emergencyStop()
            mainHandler.post { callback() }
        }
    }

    fun getAuditLog(): List<Map<String, Any?>> = synchronized(auditLog) { auditLog.toList() }

    fun refreshStatus(): Map<String, Any?> {
        if (autoRestoreAccessibility && !AgyAccessibilityService.isRunning()) {
            triggerAutoRestoreAccessibilityAsync()
        }
        val snap = statusSnapshot()
        emit(mapOf("type" to "status", "status" to snap))
        return snap
    }

    private fun resolveActiveBackend(
        rootReady: Boolean,
        shizukuReady: Boolean,
        a11yRunning: Boolean,
    ): String = when (backendMode) {
        PhoneBackendMode.ROOT -> if (rootReady) "root" else "none"
        PhoneBackendMode.SHIZUKU -> if (shizukuReady) "shizuku" else "none"
        PhoneBackendMode.ACCESSIBILITY -> if (a11yRunning) "accessibility" else "none"
        PhoneBackendMode.AUTO -> when {
            rootReady -> "root"
            shizukuReady -> "shizuku"
            a11yRunning -> "accessibility"
            else -> "none"
        }
    }

    fun runSelfCheck(callback: (Map<String, Any?>) -> Unit) {
        worker.execute {
            val a11yRunning = AgyAccessibilityService.isRunning()
            val a11yEnabledInSettings = AgyAccessibilityService.isEnabledInSettings(appContext)
            val restricted = AgyAccessibilityService.readRestrictedSettings(appContext)
            var shizukuStatus = shizuku.status()
            if (enabled && backendMode != PhoneBackendMode.ACCESSIBILITY && shizuku.isPrivilegedReady(backendMode) && !shizukuStatus.serviceConnected) {
                shizuku.ensureService()
                shizukuStatus = shizuku.status()
            }
            val rootReady = shizukuStatus.rootAvailable && shizukuStatus.rootConnected
            val shizukuReady = shizukuStatus.shizukuReady && shizukuStatus.serviceConnected && !shizukuStatus.usingRoot
            val activeBackend = resolveActiveBackend(rootReady, shizukuReady, a11yRunning)

            val (probeOk, probeDetail) = if (enabled) {
                if (mcpServer.port <= 0) {
                    ensureStartedAndSynced()
                }
                mcpServer.selfProbe()
            } else {
                false to "请先开启「启用 MCP 手机操控」总开关"
            }
            val mcpUrl = if (mcpServer.port > 0) mcpServer.url() else null
            val cfgFile = mcpConfigFile(installer.homeDir)
            val configOk = if (enabled && mcpUrl != null && cfgFile.isFile) {
                try {
                    val root = JSONObject(cfgFile.readText())
                    val phone = root.optJSONObject("mcpServers")?.optJSONObject("phone")
                    phone?.optString("serverUrl") == mcpUrl
                } catch (_: Throwable) {
                    false
                }
            } else {
                false
            }
            val screenCheckOk = when (activeBackend) {
                "root", "shizuku" -> shizuku.listDisplays().isNotEmpty()
                "accessibility" -> try {
                    AgyAccessibilityService.instance?.readScreenTree(maxNodes = 16) != null
                } catch (_: Throwable) {
                    false
                }
                else -> false
            }

            val backendReady = activeBackend != "none"
            val summary = when {
                !enabled -> "手机操控总开关尚未开启"
                !probeOk -> probeDetail
                !configOk -> "MCP 配置文件未同步，请重试开关或重启引擎"
                !backendReady && backendMode == PhoneBackendMode.ROOT && !shizukuStatus.rootAvailable ->
                    "已选仅 Root 后端，但尚未获得 KernelSU / Magisk Root 授权"
                !backendReady && backendMode == PhoneBackendMode.ROOT ->
                    shizuku.lastErrorMessage?.takeIf { it.isNotBlank() }
                        ?: "Root 特权引擎尚未连接，请点击「Root 权限已就绪 · 点击立即启动引擎」"
                !backendReady && backendMode == PhoneBackendMode.SHIZUKU && !shizukuStatus.installed ->
                    "已选仅 Shizuku 后端，但尚未安装 Shizuku"
                !backendReady && backendMode == PhoneBackendMode.SHIZUKU && !shizukuStatus.running ->
                    "Shizuku 服务未启动，请先在 Shizuku 应用中激活"
                !backendReady && backendMode == PhoneBackendMode.SHIZUKU && !shizukuStatus.permissionGranted ->
                    "Shizuku 已运行但尚未授权，请点击「请求 Shizuku 授权」"
                !backendReady && a11yEnabledInSettings ->
                    "无障碍已在系统开启但服务未绑定，请重开无障碍或授权 Shizuku"
                !backendReady && (restricted == AgyAccessibilityService.RESTRICTED_GUARDED || restricted == AgyAccessibilityService.RESTRICTED_ACKNOWLEDGED) ->
                    "无障碍受 Android 受限设置拦截；建议授权 Shizuku，或在「应用信息 › ⋮」允许受限设置"
                !backendReady -> "本地 MCP 已就绪，请授权 Shizuku（推荐，支持虚拟屏）或开启无障碍服务"
                !mcpServer.clientInitialized -> {
                    val label = when (activeBackend) {
                        "root" -> "Root 特权引擎"
                        "shizuku" -> "Shizuku 特权引擎"
                        else -> "无障碍服务"
                    }
                    "操控后端（$label）与本地 MCP 均正常；如当前对话看不到工具，请点击「重载本机引擎立即接入」"
                }
                else -> {
                    val label = when (activeBackend) {
                        "root" -> "Root 特权引擎（免 Shizuku · 支持虚拟屏）"
                        "shizuku" -> "Shizuku 特权引擎（支持虚拟屏后台操控）"
                        else -> "无障碍服务"
                    }
                    "全部正常：$label + 本地 MCP + agy 均已就绪"
                }
            }

            val report = mapOf(
                "ok" to (enabled && probeOk && configOk && backendReady),
                "mcpProbeOk" to probeOk,
                "mcpProbeDetail" to probeDetail,
                "mcpConfigOk" to configOk,
                "mcpConfigPath" to cfgFile.absolutePath,
                "mcpClientConnected" to mcpServer.clientInitialized,
                "accessibilityConnected" to a11yRunning,
                "accessibilityEnabledInSettings" to a11yEnabledInSettings,
                "restrictedSettings" to restricted,
                "shizukuInstalled" to shizukuStatus.installed,
                "shizukuRunning" to shizukuStatus.running,
                "shizukuPermissionGranted" to shizukuStatus.permissionGranted,
                "shizukuServiceConnected" to shizukuStatus.serviceConnected,
                "activeBackend" to activeBackend,
                "screenReadOk" to screenCheckOk,
                "summary" to summary,
            )
            mainHandler.post { callback(report) }
        }
    }

    fun statusSnapshot(): Map<String, Any?> {
        val port = mcpServer.port
        val a11yRunning = AgyAccessibilityService.isRunning()
        val shizukuStatus = shizuku.status()
        val activeBackend = resolveActiveBackend(
            rootReady = shizukuStatus.rootAvailable,
            shizukuReady = shizukuStatus.shizukuReady,
            a11yRunning = a11yRunning,
        )
        val managedDisplays = if (shizukuStatus.serviceConnected) {
            shizuku.cachedManagedDisplays().map { it.toMap() }
        } else {
            emptyList()
        }
        return mapOf(
            "enabled" to enabled,
            "backendMode" to backendMode.wire,
            "activeBackend" to activeBackend,
            "shizukuInstalled" to shizukuStatus.installed,
            "shizukuRunning" to shizukuStatus.running,
            "shizukuPermissionGranted" to shizukuStatus.permissionGranted,
            "rootAvailable" to shizukuStatus.rootAvailable,
            "rootServiceConnected" to shizukuStatus.rootConnected,
            "usingRoot" to shizukuStatus.usingRoot,
            "autoRestoreAccessibility" to autoRestoreAccessibility,
            "shizukuServiceConnected" to shizukuStatus.serviceConnected,
            "shizukuUid" to shizukuStatus.uid,
            "virtualDisplays" to managedDisplays,
            "accessibilityConnected" to a11yRunning,
            "accessibilityEnabledInSettings" to AgyAccessibilityService.isEnabledInSettings(appContext),
            "restrictedSettings" to AgyAccessibilityService.readRestrictedSettings(appContext),
            "safetyMode" to safetyGate.mode.wire,
            "mcpPort" to port,
            "mcpUrl" to if (port > 0) mcpServer.url() else null,
            "mcpToken" to if (port > 0) mcpServer.authToken else null,
            "mcpClientConnected" to mcpServer.clientInitialized,
            "mcpClientName" to mcpServer.lastClientName,
            "mcpConfigPath" to mcpConfigFile(installer.homeDir).absolutePath,
            "pendingApprovals" to safetyGate.pendingPrompts(),
            "shell" to shellStatusMap(),
        )
    }

    private fun emitStatus() {
        emit(mapOf("type" to "status", "status" to statusSnapshot()))
    }

    private fun emit(event: Map<String, Any?>) {
        mainHandler.post {
            for (l in listeners) {
                try {
                    l(event)
                } catch (_: Throwable) {}
            }
        }
    }

    companion object {
        private const val PREFS = "agy_phone_control"
        private const val KEY_ENABLED = "enabled"
        private const val KEY_SAFETY_MODE = "safety_mode"
        private const val KEY_BACKEND_MODE = "backend_mode"
        private const val KEY_AUTO_RESTORE_A11Y = "auto_restore_accessibility"
        private const val KEY_SHELL_MODE = "shell_mode"
        private const val KEY_SHELL_SDCARD = "shell_sdcard_allowed"
        private const val KEY_SHELL_SAFE_CMDS = "shell_allowed_safe"
        private const val KEY_SHELL_FULL_CMDS = "shell_allowed_full"
        private const val APPROVAL_CHANNEL_ID = "agy_phone_approval"
        private const val APPROVAL_NOTIF_BASE = 42000

        @Volatile private var instance: PhoneController? = null

        fun get(context: Context): PhoneController =
            instance ?: synchronized(this) {
                instance ?: PhoneController(context.applicationContext).also { instance = it }
            }

        /** Official Antigravity CLI global MCP configuration file (`~/.gemini/config/mcp_config.json`). */
        fun mcpConfigFile(homeDir: File): File = File(homeDir, ".gemini/config/mcp_config.json")

        /**
         * Writes (or removes) the `phone` Streamable HTTP MCP server entry in Antigravity CLI's
         * official `~/.gemini/config/mcp_config.json` using `serverUrl` (official schema; `httpUrl`
         * is unsupported by Antigravity CLI) and removes any legacy stale `phone` entry from
         * `~/.gemini/antigravity-cli/settings.json`.
         */
        fun writePhoneMcpConfig(
            homeDir: File,
            url: String?,
            token: String?,
            register: Boolean,
        ) {
            try {
                val cfgFile = mcpConfigFile(homeDir)
                cfgFile.parentFile?.mkdirs()
                val root = if (cfgFile.isFile) {
                    try {
                        JSONObject(cfgFile.readText())
                    } catch (_: Exception) {
                        JSONObject()
                    }
                } else {
                    JSONObject()
                }
                val servers = root.optJSONObject("mcpServers") ?: JSONObject()
                if (register && !url.isNullOrBlank() && !token.isNullOrBlank()) {
                    val tools = JSONObject()
                    for (name in PhoneMcpServer.TOOL_NAMES) {
                        tools.put(name, JSONObject().put("eager", true))
                    }
                    servers.put(
                        "phone",
                        JSONObject()
                            .put("serverUrl", url)
                            .put("headers", JSONObject().put("Authorization", "Bearer $token"))
                            .put("timeoutSeconds", 600)
                            .put("tools", tools),
                    )
                } else {
                    servers.remove("phone")
                }
                root.put("mcpServers", servers)
                atomicWriteJson(cfgFile, root)
            } catch (_: Throwable) {}

            // Clean any legacy dead `phone` entry written to settings.json by older builds.
            try {
                val legacyFile = AgyAuthHelper.settingsFile(homeDir)
                if (legacyFile.isFile) {
                    val root = JSONObject(legacyFile.readText())
                    val servers = root.optJSONObject("mcpServers")
                    if (servers != null && servers.has("phone")) {
                        servers.remove("phone")
                        root.put("mcpServers", servers)
                        atomicWriteJson(legacyFile, root)
                    }
                }
            } catch (_: Throwable) {}
        }

        private fun atomicWriteJson(target: File, json: JSONObject) {
            val parent = target.parentFile ?: return
            parent.mkdirs()
            val tmp = File.createTempFile(".${target.name}.", ".tmp", parent)
            try {
                tmp.writeText(json.toString(2))
                tmp.setReadable(false, false)
                tmp.setReadable(true, true)
                tmp.setWritable(false, false)
                tmp.setWritable(true, true)
                if (!tmp.renameTo(target)) {
                    tmp.copyTo(target, overwrite = true)
                    target.setReadable(false, false)
                    target.setReadable(true, true)
                    target.setWritable(false, false)
                    target.setWritable(true, true)
                    tmp.delete()
                }
            } catch (t: Throwable) {
                tmp.delete()
                throw t
            }
        }
    }
}
