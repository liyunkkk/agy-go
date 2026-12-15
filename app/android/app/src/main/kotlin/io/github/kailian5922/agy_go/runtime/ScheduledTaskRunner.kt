package io.github.kailian5922.agy_go.runtime

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import io.github.kailian5922.agy_go.MainActivity
import io.github.kailian5922.agy_go.R
import io.github.kailian5922.agy_go.storage.SafBridgeServer
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.util.Calendar
import java.util.concurrent.TimeUnit

/**
 * Local headless runner and Android [AlarmManager] scheduler for AGY Go automated tasks.
 *
 * Uses `AlarmManager.setAndAllowWhileIdle` (zero special exact-alarm permissions needed on
 * Android 12–16) and executes `agy -p <prompt> --output-format text` on the currently
 * configured runtime backend (Appine Debian / PRoot Ubuntu / Native Bionic).
 */
object ScheduledTaskRunner {

    private const val PREFS_NAME = "agy_schedules_native"
    private const val K_REGISTERED_IDS = "registered_ids"
    private const val K_PENDING_RUN_LOGS = "pending_run_logs"
    private const val CHANNEL_ID = "agy_schedules"
    private const val MAX_OUTPUT_CHARS = 32_768
    private const val RUN_TIMEOUT_SECONDS = 300L
    private const val MAX_PENDING_LOGS = 40

    internal const val ACTION_RUN_SCHEDULE = "io.github.kailian5922.agy_go.ACTION_RUN_SCHEDULE"
    internal const val EXTRA_TASK_ID = "task_id"
    internal const val EXTRA_NAME = "name"
    internal const val EXTRA_PROMPT = "prompt"
    internal const val EXTRA_WORKSPACE = "workspace"
    internal const val EXTRA_PERMISSION = "permission"
    internal const val EXTRA_FREQUENCY = "frequency"
    internal const val EXTRA_HOUR = "hour"
    internal const val EXTRA_MINUTE = "minute"
    internal const val EXTRA_WEEKDAY = "weekday"
    internal const val EXTRA_INTERVAL_HOURS = "interval_hours"

    data class RunResult(
        val ok: Boolean,
        val exitCode: Int,
        val output: String,
        val error: String?,
        val durationMs: Long,
        val startedAtMs: Long,
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "ok" to ok,
            "exitCode" to exitCode,
            "output" to output,
            "error" to error,
            "durationMs" to durationMs,
            "startedAtMs" to startedAtMs,
        )
    }

    /**
     * Pure command-argument builder for headless `agy -p` execution, applying independent
     * per-task permission policy (`always-proceed` -> `--dangerously-skip-permissions`).
     */
    internal fun buildHeadlessPromptArgs(
        prompt: String,
        permissionWire: String,
    ): List<String> = buildList {
        add("-p")
        add(prompt)
        add("--output-format")
        add("text")
        if (permissionWire.trim().equals("always-proceed", ignoreCase = true)) {
            add("--dangerously-skip-permissions")
        }
    }

    /**
     * Computes the next trigger epoch millis strictly after [nowMs] for recurring schedules.
     * Returns `null` for `once` tasks so they do not reschedule after firing.
     */
    internal fun computeNextTriggerMs(
        frequency: String,
        nowMs: Long,
        hour: Int,
        minute: Int,
        weekday: Int,
        intervalHours: Int,
    ): Long? {
        val h = hour.coerceIn(0, 23)
        val m = minute.coerceIn(0, 59)
        return when (frequency) {
            "once" -> null
            "intervalHours" -> nowMs + intervalHours.coerceIn(1, 168) * 3_600_000L
            "daily" -> {
                val cal = Calendar.getInstance().apply {
                    timeInMillis = nowMs
                    set(Calendar.HOUR_OF_DAY, h)
                    set(Calendar.MINUTE, m)
                    set(Calendar.SECOND, 0)
                    set(Calendar.MILLISECOND, 0)
                    if (timeInMillis <= nowMs) add(Calendar.DAY_OF_YEAR, 1)
                }
                cal.timeInMillis
            }
            "weekly" -> {
                // Dart DateTime weekday: 1=Mon..7=Sun -> Calendar: Mon=2..Sat=7, Sun=1.
                val calDow = if (weekday == 7) Calendar.SUNDAY else weekday.coerceIn(1, 6) + 1
                val cal = Calendar.getInstance().apply {
                    timeInMillis = nowMs
                    set(Calendar.HOUR_OF_DAY, h)
                    set(Calendar.MINUTE, m)
                    set(Calendar.SECOND, 0)
                    set(Calendar.MILLISECOND, 0)
                    val diff = (calDow - get(Calendar.DAY_OF_WEEK) + 7) % 7
                    add(Calendar.DAY_OF_YEAR, diff)
                    if (timeInMillis <= nowMs) add(Calendar.DAY_OF_YEAR, 7)
                }
                cal.timeInMillis
            }
            else -> null
        }
    }

    fun runPromptOnce(
        context: Context,
        installer: AgyInstaller,
        authConfig: AgyAuthHelper.AuthConfig,
        backend: RuntimeBackend,
        phoneStorageMounted: Boolean,
        extraWorkspaceBinds: List<String>,
        taskId: String,
        name: String,
        prompt: String,
        workspacePath: String,
        permissionWire: String,
        postNotification: Boolean = true,
        safBridgePort: Int? = null,
        safBridgeToken: String? = null,
    ): RunResult {
        val startedAtMs = System.currentTimeMillis()
        val cleanPrompt = prompt.trim()
        if (cleanPrompt.isEmpty()) {
            return RunResult(
                ok = false,
                exitCode = -1,
                output = "",
                error = "任务提示词为空",
                durationMs = 0L,
                startedAtMs = startedAtMs,
            )
        }
        val activeBackend = when (backend) {
            RuntimeBackend.APPINE -> if (installer.isAppineAvailable()) RuntimeBackend.APPINE else RuntimeBackend.NATIVE_BIONIC
            RuntimeBackend.PROOT -> if (installer.isProotAvailable()) RuntimeBackend.PROOT else RuntimeBackend.NATIVE_BIONIC
            RuntimeBackend.NATIVE_BIONIC -> RuntimeBackend.NATIVE_BIONIC
        }
        if (!installer.isInstalled(activeBackend)) {
            return RunResult(
                ok = false,
                exitCode = -1,
                output = "",
                error = "本机 agy 尚未安装（当前后端：${activeBackend.wireValue}）",
                durationMs = System.currentTimeMillis() - startedAtMs,
                startedAtMs = startedAtMs,
            )
        }

        return try {
            installer.ensureDirectories()
            val requestedDir = workspacePath.trim().takeIf { it.startsWith("/") }?.let(::File)
            val startDir = if (requestedDir != null && requestedDir.isDirectory) {
                requestedDir
            } else {
                installer.workspaceDir
            }
            val agyArgs = buildHeadlessPromptArgs(cleanPrompt, permissionWire)
            val extraGuestEnv = buildList {
                add("NO_BROWSER=1")
                for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                    add("$k=$v")
                }
            }
            val cmd = when (activeBackend) {
                RuntimeBackend.APPINE -> {
                    val guestCwd = AppineRuntime.resolveGuestWorkdir(
                        requestedDir = workspacePath,
                        homeDir = installer.homeDir,
                        phoneStorageMounted = phoneStorageMounted,
                    )
                    AgyProcess.buildAppineCommand(
                        installer = installer,
                        guestWorkDir = guestCwd,
                        phoneStorageMounted = phoneStorageMounted,
                        extraWorkspaceBinds = extraWorkspaceBinds,
                        safBridgePort = safBridgePort.takeIf { !safBridgeToken.isNullOrBlank() },
                        guestEnv = extraGuestEnv,
                        guestArgs = listOf(AppineRuntime.GUEST_AGY_PATH) + agyArgs,
                    )
                }
                RuntimeBackend.PROOT -> {
                    val guestCwd = AgyProcess.resolveProotGuestWorkdir(
                        requestedDir = workspacePath,
                        homeDir = installer.homeDir,
                        phoneStorageMounted = phoneStorageMounted,
                    )
                    AgyProcess.buildProotCommand(
                        installer = installer,
                        guestWorkDir = guestCwd,
                        phoneStorageMounted = phoneStorageMounted,
                        extraWorkspaceBinds = extraWorkspaceBinds,
                        guestEnv = extraGuestEnv,
                        guestArgs = listOf(installer.resolveProotAgyGuestPath()) + agyArgs,
                    )
                }
                RuntimeBackend.NATIVE_BIONIC -> listOf(installer.agyBinary.absolutePath) + agyArgs
            }

            val pb = ProcessBuilder(cmd).apply {
                directory(startDir)
                redirectErrorStream(true)
                val devNull = File("/dev/null")
                if (devNull.exists()) {
                    redirectInput(ProcessBuilder.Redirect.from(devNull))
                }
                val env = environment()
                env["HOME"] = installer.homeDir.absolutePath
                env["USER"] = "agy"
                env["SHELL"] = if (activeBackend.isLinuxContainer) "/bin/sh" else "/system/bin/sh"
                env["TMPDIR"] = File(context.cacheDir, "tmp").apply { mkdirs() }.absolutePath
                env["XDG_CONFIG_HOME"] = File(installer.homeDir, ".config").absolutePath
                env["XDG_CACHE_HOME"] = File(installer.homeDir, ".cache").absolutePath
                env["XDG_DATA_HOME"] = File(installer.homeDir, ".local/share").absolutePath
                env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
                env["NO_BROWSER"] = "1"
                val loopbackBypass = AgyProcess.mergeNoProxy(env["NO_PROXY"] ?: env["no_proxy"])
                env["NO_PROXY"] = loopbackBypass
                env["no_proxy"] = loopbackBypass
                val currentPath = env["PATH"] ?: "/system/bin:/system/xbin"
                env["PATH"] = "${installer.binDir.absolutePath}:$currentPath"
                if (activeBackend == RuntimeBackend.APPINE &&
                    safBridgePort != null &&
                    safBridgePort > 0 &&
                    !safBridgeToken.isNullOrBlank()
                ) {
                    env[SafBridgeServer.ENV_TOKEN] = safBridgeToken
                }
                if (activeBackend == RuntimeBackend.PROOT) {
                    AgyProcess.applyProotHostEnvironment(context, installer, env)
                }
                for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                    env[k] = v
                }
            }

            val proc = pb.start()
            val sb = StringBuilder()
            val readerThread = Thread({
                runCatching {
                    BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).use { reader ->
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (sb.length < MAX_OUTPUT_CHARS) {
                                sb.append(AgyAuthHelper.redactLine(line, authConfig.apiKey))
                                sb.append('\n')
                            }
                        }
                    }
                }
            }, "agy-sched-reader").apply { isDaemon = true }
            readerThread.start()

            val finished = proc.waitFor(RUN_TIMEOUT_SECONDS, TimeUnit.SECONDS)
            if (!finished) {
                ProcessReaper.terminateProcessTree(proc, graceMs = 500L)
                runCatching { readerThread.join(400L) }
                val res = RunResult(
                    ok = false,
                    exitCode = -1,
                    output = sb.toString().trim(),
                    error = "执行超时（超过 ${RUN_TIMEOUT_SECONDS}s）",
                    durationMs = System.currentTimeMillis() - startedAtMs,
                    startedAtMs = startedAtMs,
                )
                if (postNotification) notifyCompletion(context, taskId, name, res)
                return res
            }
            runCatching { readerThread.join(1000L) }
            val code = proc.exitValue()
            val output = sb.toString().trim()
            val ok = code == 0
            val res = RunResult(
                ok = ok,
                exitCode = code,
                output = output,
                error = if (ok) null else (output.lines().lastOrNull { it.isNotBlank() } ?: "退出码 $code"),
                durationMs = System.currentTimeMillis() - startedAtMs,
                startedAtMs = startedAtMs,
            )
            if (postNotification) notifyCompletion(context, taskId, name, res)
            res
        } catch (t: Throwable) {
            val res = RunResult(
                ok = false,
                exitCode = -1,
                output = "",
                error = t.message ?: t.javaClass.simpleName,
                durationMs = System.currentTimeMillis() - startedAtMs,
                startedAtMs = startedAtMs,
            )
            if (postNotification) notifyCompletion(context, taskId, name, res)
            res
        }
    }

    fun syncAlarms(context: Context, tasks: List<Map<String, Any?>>) {
        val appCtx = context.applicationContext ?: context
        val alarmManager = appCtx.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val prefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val prevIds = prefs.getStringSet(K_REGISTERED_IDS, emptySet())?.toSet() ?: emptySet()
        for (oldId in prevIds) {
            runCatching {
                alarmManager.cancel(buildAlarmPendingIntent(appCtx, oldId, null))
            }
        }
        val activeIds = HashSet<String>()
        val now = System.currentTimeMillis()
        for (task in tasks) {
            val id = (task["id"] as? String)?.trim().orEmpty()
            val triggerAtMs = (task["triggerAtMs"] as? Number)?.toLong() ?: continue
            if (id.isEmpty() || triggerAtMs <= now - 5_000L) continue
            val pi = buildAlarmPendingIntent(appCtx, id, task)
            scheduleSingleAlarm(alarmManager, triggerAtMs.coerceAtLeast(now + 1000L), pi)
            activeIds.add(id)
        }
        prefs.edit().putStringSet(K_REGISTERED_IDS, activeIds).apply()
    }

    internal fun rescheduleAlarm(context: Context, intent: Intent, nextTriggerAtMs: Long) {
        val appCtx = context.applicationContext ?: context
        val alarmManager = appCtx.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val id = intent.getStringExtra(EXTRA_TASK_ID) ?: return
        val taskMap = mapOf<String, Any?>(
            "id" to id,
            "name" to (intent.getStringExtra(EXTRA_NAME) ?: "定时任务"),
            "prompt" to (intent.getStringExtra(EXTRA_PROMPT) ?: ""),
            "workspacePath" to (intent.getStringExtra(EXTRA_WORKSPACE) ?: ""),
            "permission" to (intent.getStringExtra(EXTRA_PERMISSION) ?: "request-review"),
            "frequency" to (intent.getStringExtra(EXTRA_FREQUENCY) ?: "daily"),
            "hour" to intent.getIntExtra(EXTRA_HOUR, 9),
            "minute" to intent.getIntExtra(EXTRA_MINUTE, 0),
            "weekday" to intent.getIntExtra(EXTRA_WEEKDAY, 1),
            "intervalHours" to intent.getIntExtra(EXTRA_INTERVAL_HOURS, 6),
        )
        val pi = buildAlarmPendingIntent(appCtx, id, taskMap)
        scheduleSingleAlarm(alarmManager, nextTriggerAtMs, pi)
    }

    private fun scheduleSingleAlarm(
        alarmManager: AlarmManager,
        triggerAtMs: Long,
        pi: PendingIntent,
    ) {
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            } else {
                alarmManager.set(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            }
        }
    }

    private fun buildAlarmPendingIntent(
        context: Context,
        taskId: String,
        task: Map<String, Any?>?,
    ): PendingIntent {
        val intent = Intent(context, ScheduledTaskReceiver::class.java).apply {
            action = ACTION_RUN_SCHEDULE
            putExtra(EXTRA_TASK_ID, taskId)
            if (task != null) {
                putExtra(EXTRA_NAME, task["name"] as? String ?: "定时任务")
                putExtra(EXTRA_PROMPT, task["prompt"] as? String ?: "")
                putExtra(EXTRA_WORKSPACE, task["workspacePath"] as? String ?: "")
                putExtra(EXTRA_PERMISSION, task["permission"] as? String ?: "request-review")
                putExtra(EXTRA_FREQUENCY, task["frequency"] as? String ?: "daily")
                putExtra(EXTRA_HOUR, (task["hour"] as? Number)?.toInt() ?: 9)
                putExtra(EXTRA_MINUTE, (task["minute"] as? Number)?.toInt() ?: 0)
                putExtra(EXTRA_WEEKDAY, (task["weekday"] as? Number)?.toInt() ?: 1)
                putExtra(EXTRA_INTERVAL_HOURS, (task["intervalHours"] as? Number)?.toInt() ?: 6)
            }
        }
        val reqCode = (taskId.hashCode() and 0x7fffffff) % 900_000 + 10_000
        return PendingIntent.getBroadcast(
            context,
            reqCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    fun recordBackgroundRun(context: Context, taskId: String, result: RunResult) {
        val appCtx = context.applicationContext ?: context
        val prefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        synchronized(this) {
            val raw = prefs.getString(K_PENDING_RUN_LOGS, null)
            val arr = runCatching { if (raw != null) JSONArray(raw) else JSONArray() }.getOrDefault(JSONArray())
            val obj = JSONObject().apply {
                put("taskId", taskId)
                put("runId", "bg_${result.startedAtMs}")
                put("startedAtMs", result.startedAtMs)
                put("durationMs", result.durationMs)
                put("ok", result.ok)
                put("output", result.output)
                put("error", result.error)
            }
            arr.put(obj)
            val trimmed = JSONArray()
            val start = (arr.length() - MAX_PENDING_LOGS).coerceAtLeast(0)
            for (i in start until arr.length()) {
                trimmed.put(arr.get(i))
            }
            prefs.edit().putString(K_PENDING_RUN_LOGS, trimmed.toString()).apply()
        }
    }

    fun takeBackgroundRuns(context: Context): List<Map<String, Any?>> {
        val appCtx = context.applicationContext ?: context
        val prefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val raw: String?
        synchronized(this) {
            raw = prefs.getString(K_PENDING_RUN_LOGS, null)
            if (raw != null) {
                prefs.edit().remove(K_PENDING_RUN_LOGS).apply()
            }
        }
        if (raw.isNullOrBlank()) return emptyList()
        val out = ArrayList<Map<String, Any?>>()
        runCatching {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                out.add(
                    mapOf(
                        "taskId" to obj.optString("taskId", ""),
                        "runId" to obj.optString("runId", ""),
                        "startedAtMs" to obj.optLong("startedAtMs", 0L),
                        "durationMs" to obj.optLong("durationMs", 0L),
                        "ok" to obj.optBoolean("ok", false),
                        "output" to obj.optString("output", ""),
                        "error" to obj.optString("error", "").takeIf { it.isNotEmpty() },
                    ),
                )
            }
        }
        return out
    }

    private fun notifyCompletion(
        context: Context,
        taskId: String,
        name: String,
        result: RunResult,
    ) {
        runCatching {
            val appCtx = context.applicationContext ?: context
            val nm = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "AGY 定时任务",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply {
                    description = "本地定时自动化任务完成通知"
                }
                nm.createNotificationChannel(ch)
            }
            val openIntent = Intent(appCtx, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPi = PendingIntent.getActivity(
                appCtx,
                0,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val title = if (result.ok) "定时任务已完成：$name" else "定时任务失败：$name"
            val summary = if (result.ok) {
                result.output.lineSequence().firstOrNull { it.isNotBlank() }?.take(120) ?: "执行成功"
            } else {
                (result.error ?: "执行出错").take(120)
            }
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(appCtx, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(appCtx)
            }
            val notification = builder
                .setContentTitle(title)
                .setContentText(summary)
                .setSmallIcon(R.drawable.ic_stat_agy)
                .setAutoCancel(true)
                .setContentIntent(openPi)
                .build()
            val notifId = 5100 + ((taskId.hashCode() and 0x7fffffff) % 900)
            nm.notify(notifId, notification)
        }
    }
}
