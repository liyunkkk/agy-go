package io.github.kailian5922.agy_go.runtime

import android.content.Context
import java.io.File

/**
 * Out-of-process watchdog that reaps the on-device `agy` processes after the app process dies.
 *
 * Why this exists: OEM task cleaners (MIUI `SwipeUpClean`, ColorOS, EMUI) implement the Recents
 * swipe as a hard process kill. `dumpsys activity exit-info` reports
 * `reason=13 (OTHER KILLS BY SYSTEM) description=SwipeUpClean`, and neither `onTaskRemoved` nor
 * `onDestroy` runs, so no in-process cleanup can fire. The engine dies on its own (its ACP stdio
 * pipe closes), but `agy remote-control serve` is a detached daemon and keeps the cloud tunnel and
 * its network wakeups alive, which is the standby drain.
 *
 * The watchdog is spawned through `su` (KernelSU / Magisk daemon), so it lives outside the app's
 * process group and survives the swipe kill. It polls the app PID and, once the app is gone, kills
 * `agy remote-control serve` and `agy acp` on the host (native and PRoot tracees) and inside the
 * Droidspaces container.
 */
object AppLifetimeWatchdog {

    private const val SCRIPT_NAME = "agy-lifetime-watchdog.sh"

    private val lock = Any()
    private var armedKey: String? = null

    /**
     * Arms the watchdog once per app process and execution mode. Safe to call on every process
     * start: repeated calls are ignored while the same mode is already guarded.
     */
    fun arm(
        context: Context,
        useDroidspaces: Boolean,
        droidspacesConfig: DroidspacesRuntime.Config,
    ) {
        val key = if (useDroidspaces) {
            "droidspaces:${droidspacesConfig.effectiveContainerName}:${droidspacesConfig.effectiveUser}"
        } else {
            "host"
        }
        synchronized(lock) {
            if (armedKey == key) return
        }
        val appContext = context.applicationContext ?: context
        val started = runCatching {
            val script = File(appContext.cacheDir, SCRIPT_NAME)
            script.writeText(
                buildScript(
                    appPid = android.os.Process.myPid(),
                    packageName = appContext.packageName,
                    useDroidspaces = useDroidspaces,
                    containerName = droidspacesConfig.effectiveContainerName,
                    containerUser = droidspacesConfig.effectiveUser,
                    droidspacesBinary = droidspacesConfig.effectiveBinaryPath,
                ),
            )
            script.setReadable(true, false)
            script.setExecutable(true, false)
            val su = DroidspacesRuntime.findSuBinary()
            val launcher = ProcessBuilder(
                su,
                "-c",
                "setsid sh ${shellQuote(script.absolutePath)} >/dev/null 2>&1 &",
            )
                .redirectErrorStream(true)
                .start()
            runCatching { launcher.outputStream.close() }
            runCatching { launcher.waitFor(1_500L, java.util.concurrent.TimeUnit.MILLISECONDS) }
            runCatching { launcher.inputStream.close() }
            runCatching { launcher.errorStream.close() }
            true
        }.getOrDefault(false)
        if (started) {
            synchronized(lock) { armedKey = key }
        }
    }

    private fun shellQuote(value: String): String = "'" + value.replace("'", "'\"'\"'") + "'"

    internal fun buildScript(
        appPid: Int,
        packageName: String,
        useDroidspaces: Boolean,
        containerName: String,
        containerUser: String,
        droidspacesBinary: String,
    ): String {
        val dollar = "$"
        val sb = StringBuilder()
        sb.appendLine("#!/system/bin/sh")
        sb.appendLine("# AGY Go lifetime watchdog: reaps agy processes once the app process is gone.")
        sb.appendLine("APP_PID=$appPid")
        sb.appendLine("PKG=$packageName")
        sb.appendLine("while [ -d /proc/${dollar}APP_PID ]; do")
        sb.appendLine("  if ! read -r _s < /proc/${dollar}APP_PID/stat 2>/dev/null; then break; fi")
        sb.appendLine("  case \"${dollar}{_s##*) }\" in Z*) break ;; esac")
        sb.appendLine("  sleep 5")
        sb.appendLine("done")
        sb.appendLine("# A fresh app instance already owns the runtime: leave its daemons alone.")
        sb.appendLine("if pidof \"$dollar" + "PKG\" >/dev/null 2>&1; then exit 0; fi")
        sb.appendLine("# Release any kernel wake lock left behind by a hard-killed active turn.")
        sb.appendLine(KernelWakeLock.buildReleaseShellCommand())
        sb.appendLine("SELF=$dollar" + dollar)
        sb.appendLine("for d in /proc/[0-9]*; do")
        sb.appendLine("  pid=$dollar" + "{d#/proc/}")
        sb.appendLine("  [ \"$dollar" + "pid\" = \"$dollar" + "SELF\" ] && continue")
        sb.appendLine("  c=$dollar" + "(tr '\\0' ' ' < \"$dollar" + "d/cmdline\" 2>/dev/null)")
        sb.appendLine("  case \"$dollar" + "c\" in")
        sb.appendLine("    *remote-control*serve*) kill -9 \"$dollar" + "pid\" 2>/dev/null ;;")
        sb.appendLine("    *\"agy acp\"*) kill -9 \"$dollar" + "pid\" 2>/dev/null ;;")
        sb.appendLine("  esac")
        sb.appendLine("done")
        if (useDroidspaces) {
            sb.appendLine("DS=${shellQuote(droidspacesBinary)}")
            sb.appendLine("if [ -x \"$dollar" + "DS\" ]; then")
            val userArg = if (containerUser.isNotEmpty()) " --user=${shellQuote(containerUser)}" else ""
            sb.appendLine(
                "  \"$dollar" + "DS\" --name=${shellQuote(containerName)}$userArg run -- sh -c " +
                    shellQuote("pkill -9 -f '[r]emote-control serve'; pkill -9 -f '[a]gy acp'"),
            )
            sb.appendLine("fi")
        }
        sb.appendLine("exit 0")
        return sb.toString()
    }
}
