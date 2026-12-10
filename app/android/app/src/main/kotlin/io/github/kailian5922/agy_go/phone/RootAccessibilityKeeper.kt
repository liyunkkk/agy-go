package io.github.kailian5922.agy_go.phone

import android.content.Context
import io.github.kailian5922.agy_go.runtime.DroidspacesRuntime
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/**
 * Root-backed helper for:
 * 1. Cached Root (`su -c "id -u"` == `"0"`) availability probing (never blocks UI frames).
 * 2. Automatic restoration & un-sticking of [AgyAccessibilityService] via `settings put secure`
 *    plus lifting Android 13+ `ACCESS_RESTRICTED_SETTINGS` via `appops set`.
 */
object RootAccessibilityKeeper {

    private const val SU_CACHE_MS = 30_000L
    private const val MIN_AUTO_RESTORE_INTERVAL_MS = 8_000L

    @Volatile private var suProbeCache: Pair<Long, Boolean>? = null
    private val lastAutoRestoreMs = AtomicLong(0L)

    fun invalidateRootCache() {
        suProbeCache = null
    }

    fun isRootAvailable(forceRefresh: Boolean = false): Boolean {
        val now = System.currentTimeMillis()
        if (!forceRefresh) {
            suProbeCache?.let { (at, value) ->
                if (now - at < SU_CACHE_MS) return value
            }
        }
        val available = try {
            val suBin = DroidspacesRuntime.findSuBinary()
            val proc = ProcessBuilder(suBin, "-c", "id -u")
                .redirectErrorStream(true)
                .start()
            runCatching { proc.outputStream.close() }
            val text = proc.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val done = proc.waitFor(3, TimeUnit.SECONDS)
            if (!done) proc.destroyForcibly()
            text.lines().lastOrNull { it.isNotBlank() }?.trim() == "0"
        } catch (_: Throwable) {
            false
        }
        suProbeCache = now to available
        return available
    }

    fun serviceComponent(packageName: String): String =
        "$packageName/${AgyAccessibilityService::class.java.name}"

    fun shortServiceComponent(packageName: String): String =
        "$packageName/.phone.${AgyAccessibilityService::class.java.simpleName}"

    internal fun isSameServiceEntry(entry: String, packageName: String): Boolean {
        val trimmed = entry.trim()
        if (trimmed.isEmpty()) return false
        return trimmed == serviceComponent(packageName) ||
            trimmed == shortServiceComponent(packageName)
    }

    /**
     * Merges [serviceComponent] into Android's colon-separated `enabled_accessibility_services`
     * string while preserving all other enabled services and avoiding duplicates.
     */
    internal fun mergeAccessibilityServices(currentRaw: String?, packageName: String): String {
        val full = serviceComponent(packageName)
        val cleaned = currentRaw?.trim().orEmpty()
        val entries = if (cleaned.isEmpty() || cleaned.equals("null", ignoreCase = true)) {
            mutableListOf()
        } else {
            cleaned.split(':')
                .map { it.trim() }
                .filter { it.isNotEmpty() && !it.equals("null", ignoreCase = true) }
                .toMutableList()
        }
        val alreadyPresent = entries.any { isSameServiceEntry(it, packageName) }
        if (!alreadyPresent) {
            entries.add(full)
        }
        return entries.joinToString(":")
    }

    internal fun removeAccessibilityService(currentRaw: String?, packageName: String): String {
        val cleaned = currentRaw?.trim().orEmpty()
        if (cleaned.isEmpty() || cleaned.equals("null", ignoreCase = true)) return ""
        return cleaned.split(':')
            .map { it.trim() }
            .filter {
                it.isNotEmpty() &&
                    !it.equals("null", ignoreCase = true) &&
                    !isSameServiceEntry(it, packageName)
            }
            .joinToString(":")
    }

    /**
     * Restores [AgyAccessibilityService] using Root (`su`).
     *
     * When [respectCooldown] is true (automatic disconnect/resume hooks), enforces a minimum
     * interval to avoid thrashing if the user intentionally disabled accessibility.
     */
    fun restoreAccessibility(
        context: Context,
        forceRebind: Boolean = false,
        respectCooldown: Boolean = false,
    ): Pair<Boolean, String> {
        if (AgyAccessibilityService.isRunning() && !forceRebind) {
            return true to "无障碍服务已在运行中"
        }
        if (respectCooldown) {
            val now = System.currentTimeMillis()
            val prev = lastAutoRestoreMs.get()
            if (now - prev < MIN_AUTO_RESTORE_INTERVAL_MS) {
                return false to "自动恢复冷却中"
            }
            if (!lastAutoRestoreMs.compareAndSet(prev, now)) {
                return false to "自动恢复并发跳过"
            }
        }
        if (!isRootAvailable()) {
            return false to "未检测到 Root 权限，请在 KernelSU / Magisk 中授权"
        }

        val pkg = context.packageName
        val suBin = DroidspacesRuntime.findSuBinary()
        val (readCode, currentRaw) = runSu(suBin, "settings get secure enabled_accessibility_services", 5L)
        if (readCode != 0) {
            return false to "读取系统无障碍配置失败（exit $readCode）"
        }

        val merged = mergeAccessibilityServices(currentRaw, pkg)
        val removed = removeAccessibilityService(currentRaw, pkg)
        val alreadyListed = currentRaw.split(':').any { isSameServiceEntry(it, pkg) }

        val script = buildString {
            // Lift Android 13+ sideload restricted settings guard so Accessibility binds cleanly.
            append("appops set ").append(DroidspacesRuntime.shellQuote(pkg))
                .append(" ACCESS_RESTRICTED_SETTINGS allow >/dev/null 2>&1 || true; ")
            if (alreadyListed && (!AgyAccessibilityService.isRunning() || forceRebind)) {
                // Toggle off briefly so AccessibilityManagerService rebinds a stuck service.
                append("settings put secure enabled_accessibility_services ")
                    .append(DroidspacesRuntime.shellQuote(removed)).append("; ")
                append("sleep 0.25; ")
            }
            append("settings put secure enabled_accessibility_services ")
                .append(DroidspacesRuntime.shellQuote(merged)).append("; ")
            append("settings put secure accessibility_enabled 1")
        }

        val (writeCode, writeOut) = runSu(suBin, script, 8L)
        if (writeCode != 0) {
            return false to "Root 写入无障碍设置失败（exit $writeCode）：${writeOut.trim().take(120)}"
        }
        return true to "已通过 Root 恢复无障碍服务"
    }

    /**
     * Grants AGY Go's full Android permission suite silently via Root (`su`):
     * - `MANAGE_EXTERNAL_STORAGE` (all files access)
     * - `SYSTEM_ALERT_WINDOW` (overlay)
     * - `ACCESS_RESTRICTED_SETTINGS` (Android 13+ sideload guard)
     * - `WRITE_SECURE_SETTINGS`, `POST_NOTIFICATIONS`, `READ/WRITE_EXTERNAL_STORAGE`
     * - Battery optimization Doze whitelist (`dumpsys deviceidle whitelist +pkg`)
     * - Automatically enables and binds [AgyAccessibilityService]
     */
    fun grantAllSystemPermissions(context: Context): Map<String, Any?> {
        invalidateRootCache()
        if (!isRootAvailable(forceRefresh = true)) {
            return mapOf(
                "ok" to false,
                "passedCount" to 0,
                "totalCount" to 0,
                "message" to "未获取到 Root 权限，请在 KernelSU / Magisk 中授权",
            )
        }
        val pkg = context.packageName
        val qPkg = DroidspacesRuntime.shellQuote(pkg)
        val suBin = DroidspacesRuntime.findSuBinary()

        val steps = listOf(
            "所有文件访问" to "appops set $qPkg MANAGE_EXTERNAL_STORAGE allow",
            "悬浮窗权限" to "appops set $qPkg SYSTEM_ALERT_WINDOW allow",
            "解除受限设置" to "appops set $qPkg ACCESS_RESTRICTED_SETTINGS allow",
            "忽略电池优化" to "dumpsys deviceidle whitelist +$qPkg",
            "后台运行许可" to "appops set $qPkg RUN_ANY_IN_BACKGROUND allow",
            "安全设置写入" to "pm grant $qPkg android.permission.WRITE_SECURE_SETTINGS",
            "系统通知权限" to "pm grant $qPkg android.permission.POST_NOTIFICATIONS",
            "存储读写权限" to "pm grant $qPkg android.permission.READ_EXTERNAL_STORAGE; pm grant $qPkg android.permission.WRITE_EXTERNAL_STORAGE",
        )
        var passed = 0
        val stepResults = mutableListOf<Map<String, Any?>>()
        for ((label, cmd) in steps) {
            val (code, out) = runSu(suBin, cmd, 6L)
            val ok = code == 0
            if (ok) passed++
            stepResults.add(
                mapOf(
                    "label" to label,
                    "ok" to ok,
                    "detail" to out.trim().take(120),
                ),
            )
        }
        val (a11yOk, a11yMsg) = restoreAccessibility(
            context = context,
            forceRebind = true,
            respectCooldown = false,
        )
        if (a11yOk) passed++
        stepResults.add(
            mapOf(
                "label" to "开启并绑定无障碍",
                "ok" to a11yOk,
                "detail" to a11yMsg,
            ),
        )
        val total = stepResults.size
        return mapOf(
            "ok" to (passed > 0),
            "passedCount" to passed,
            "totalCount" to total,
            "steps" to stepResults,
            "message" to "Root 一键授权完成（$passed/$total 项生效）",
        )
    }

    private fun runSu(suBin: String, command: String, timeoutSec: Long): Pair<Int, String> {
        var proc: Process? = null
        return try {
            proc = ProcessBuilder(suBin, "-c", command).redirectErrorStream(true).start()
            runCatching { proc.outputStream.close() }
            val out = proc.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val finished = proc.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                return -1 to "Root 命令超时"
            }
            proc.exitValue() to out
        } catch (t: Throwable) {
            runCatching { proc?.destroyForcibly() }
            -1 to (t.message ?: t.javaClass.simpleName)
        }
    }
}
