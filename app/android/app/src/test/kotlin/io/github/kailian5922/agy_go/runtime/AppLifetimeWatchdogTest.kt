package io.github.kailian5922.agy_go.runtime

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AppLifetimeWatchdogTest {

    @Test
    fun buildScript_watchesTheAppPidAndSweepsHostProcesses() {
        val script = AppLifetimeWatchdog.buildScript(
            appPid = 4321,
            packageName = "io.github.kailian5922.agy_go",
            useDroidspaces = false,
            containerName = "ubuntu",
            containerUser = "",
            droidspacesBinary = "/data/local/Droidspaces/bin/droidspaces",
        )
        assertTrue(script.startsWith("#!/system/bin/sh"))
        assertTrue(script.contains("APP_PID=4321"))
        assertTrue(script.contains("[ -d /proc/"))
        assertTrue(script.contains("/stat"))
        assertTrue(script.contains("Z*) break"))
        assertFalse(script.contains("awk"))
        assertTrue(script.contains("pidof"))
        assertTrue(script.contains(KernelWakeLock.WAKE_UNLOCK_PATH))
        assertTrue(script.contains(KernelWakeLock.LOCK_NAME))
        assertTrue(script.contains("*remote-control*serve*"))
        assertTrue(script.contains("\"agy acp\""))
        assertTrue(script.contains("kill -9"))
        assertFalse(script.contains("--name="))
    }

    @Test
    fun buildScript_addsContainerSweepForDroidspaces() {
        val script = AppLifetimeWatchdog.buildScript(
            appPid = 99,
            packageName = "io.github.kailian5922.agy_go",
            useDroidspaces = true,
            containerName = "ubuntu",
            containerUser = "dev",
            droidspacesBinary = "/data/local/Droidspaces/bin/droidspaces",
        )
        assertTrue(script.contains("DS='/data/local/Droidspaces/bin/droidspaces'"))
        assertTrue(script.contains("--name='ubuntu'"))
        assertTrue(script.contains("--user='dev'"))
        assertTrue(script.contains("run -- sh -c"))
        assertTrue(script.contains("pkill -9 -f"))
        assertTrue(script.contains("[r]emote-control serve"))
        assertTrue(script.contains("[a]gy acp"))
    }

    @Test
    fun buildScript_skipsSweepWhenAnotherAppInstanceIsAlive() {
        val script = AppLifetimeWatchdog.buildScript(
            appPid = 7,
            packageName = "io.github.kailian5922.agy_go",
            useDroidspaces = true,
            containerName = "ubuntu",
            containerUser = "",
            droidspacesBinary = "/data/local/Droidspaces/bin/droidspaces",
        )
        val guardIndex = script.indexOf("pidof")
        val sweepIndex = script.indexOf("for d in /proc/[0-9]*")
        assertTrue(guardIndex in 1 until sweepIndex)
        assertTrue(script.contains("exit 0"))
    }
}
