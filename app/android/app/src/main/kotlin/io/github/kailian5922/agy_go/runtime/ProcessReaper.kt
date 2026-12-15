package io.github.kailian5922.agy_go.runtime

import java.io.File
import java.util.ArrayDeque
import java.util.concurrent.TimeUnit

/**
 * Non-root-compatible process tree reaper for Android.
 *
 * When the user swipes AGY Go away from Android Recents (`onTaskRemoved`) or the foreground
 * service is torn down (`onDestroy`), simply calling `Process.destroy()` on `proot` / `appine`
 * can leave grandchild shell or `agy` processes orphaned. Reading `/proc/<pid>/stat` for
 * processes owned by our own app UID works on unrooted Android and lets us terminate the full
 * descendant tree leaves-first cleanly (SIGTERM -> brief grace -> SIGKILL).
 */
object ProcessReaper {

    private const val SIGTERM = 15
    private const val SIGKILL = 9

    /**
     * Parses the parent PID (field 4) from a Linux `/proc/<pid>/stat` line.
     * Handles process names (`comm`) containing spaces or parentheses by locating the LAST `)`.
     */
    internal fun parseProcStatParentPid(statLine: String): Int? {
        val closeParen = statLine.lastIndexOf(')')
        if (closeParen < 0 || closeParen + 2 >= statLine.length) return null
        val rest = statLine.substring(closeParen + 1).trimStart()
        val parts = rest.split(Regex("\\s+"))
        // Field 3 is state (parts[0]), field 4 is ppid (parts[1]).
        if (parts.size < 2) return null
        return parts[1].toIntOrNull()
    }

    /**
     * Returns all descendant PIDs of [rootPid] ordered deepest-first (leaves before parents)
     * so terminating them does not race with child reparenting to PID 1.
     */
    internal fun collectDescendantPids(rootPid: Int, parentByPid: Map<Int, Int>): List<Int> {
        if (rootPid <= 0 || parentByPid.isEmpty()) return emptyList()
        val childrenByParent = HashMap<Int, MutableList<Int>>()
        for ((pid, ppid) in parentByPid) {
            if (pid > 0 && ppid > 0 && pid != ppid) {
                childrenByParent.getOrPut(ppid) { ArrayList() }.add(pid)
            }
        }
        val visited = HashSet<Int>()
        val bfsOrder = ArrayList<Int>()
        val queue = ArrayDeque<Int>()
        queue.add(rootPid)
        visited.add(rootPid)
        while (queue.isNotEmpty()) {
            val cur = queue.removeFirst()
            val children = childrenByParent[cur] ?: continue
            for (child in children) {
                if (visited.add(child)) {
                    bfsOrder.add(child)
                    queue.addLast(child)
                }
            }
        }
        return bfsOrder.asReversed()
    }

    /**
     * Reads `/proc/<pid>/stat` entries accessible to our app UID into a `pid -> ppid` map.
     */
    internal fun snapshotReadableParentPids(procRoot: File = File("/proc")): Map<Int, Int> {
        val result = HashMap<Int, Int>()
        val entries = runCatching { procRoot.listFiles() }.getOrNull() ?: return result
        for (entry in entries) {
            val pid = entry.name.toIntOrNull() ?: continue
            if (pid <= 0) continue
            val statFile = File(entry, "stat")
            val line = runCatching { statFile.readText() }.getOrNull() ?: continue
            val ppid = parseProcStatParentPid(line) ?: continue
            result[pid] = ppid
        }
        return result
    }

    /**
     * Best-effort PID extraction for a Java/Android [Process] across API levels 24–35+.
     */
    internal fun extractPid(proc: Process): Int? {
        runCatching {
            val pidMethod = proc.javaClass.getMethod("pid")
            val v = pidMethod.invoke(proc)
            if (v is Number) return v.toInt().takeIf { it > 0 }
        }
        var cls: Class<*>? = proc.javaClass
        while (cls != null) {
            runCatching {
                val field = cls.getDeclaredField("pid")
                field.isAccessible = true
                val v = field.get(proc)
                if (v is Number) return v.toInt().takeIf { it > 0 }
            }
            cls = cls.superclass
        }
        return null
    }

    private fun sendSignal(pid: Int, signal: Int) {
        if (pid <= 0) return
        val sentViaAndroid = runCatching {
            val osProcess = Class.forName("android.os.Process")
            val send = osProcess.getMethod("sendSignal", Int::class.javaPrimitiveType, Int::class.javaPrimitiveType)
            send.invoke(null, pid, signal)
            true
        }.getOrDefault(false)
        if (!sentViaAndroid) {
            runCatching {
                ProcessBuilder("kill", "-$signal", pid.toString()).start().waitFor(200, TimeUnit.MILLISECONDS)
            }
        }
    }

    /**
     * Terminates [proc] and all readable descendant processes cleanly.
     */
    fun terminateProcessTree(proc: Process, graceMs: Long = 1500L) {
        val rootPid = extractPid(proc)
        val descendants = if (rootPid != null) {
            collectDescendantPids(rootPid, snapshotReadableParentPids())
        } else {
            emptyList()
        }

        // Send SIGTERM to descendants first, then destroy root process.
        for (pid in descendants) {
            sendSignal(pid, SIGTERM)
        }
        if (proc.isAlive) {
            runCatching { proc.destroy() }
        }

        val boundedGrace = graceMs.coerceIn(100L, 5000L)
        val exitedGracefully = if (proc.isAlive) {
            runCatching { proc.waitFor(boundedGrace, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        } else {
            true
        }

        // Re-scan remaining descendants and SIGKILL any survivors + root if still alive.
        val survivors = if (rootPid != null) {
            val latest = collectDescendantPids(rootPid, snapshotReadableParentPids())
            (latest + descendants).distinct()
        } else {
            descendants
        }
        for (pid in survivors) {
            if (File("/proc/$pid").exists()) {
                sendSignal(pid, SIGKILL)
            }
        }
        if (!exitedGracefully && proc.isAlive) {
            runCatching { proc.destroyForcibly() }
            runCatching { proc.waitFor(300L, TimeUnit.MILLISECONDS) }
        }
    }
}
