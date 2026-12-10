package io.github.kailian5922.agy_go.runtime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DroidspacesRuntimeTest {

    @Test
    fun parseRunningContainersJson_parsesV7ShowOutput() {
        val raw = """
            {"total":1,"ram_total_kb":11462572,"running":[{"name":"ubuntu","pid":9857,"os":"Ubuntu 24.04.5 LTS","hostname":"ubuntu","ip":"192.168.1.90","uptime":"1d 9h 40m 8s","ram_used_kb":205344}]}
        """.trimIndent()
        val list = DroidspacesRuntime.parseRunningContainersJson(raw)
        assertEquals(1, list.size)
        assertEquals("ubuntu", list[0].name)
        assertEquals("Ubuntu 24.04.5 LTS", list[0].os)
        assertEquals(9857, list[0].pid)
        assertEquals(205344L, list[0].ramUsedKb)
    }

    @Test
    fun buildRunCommand_placesFlagsBeforeRunAndEscapesArgs() {
        val cfg = DroidspacesRuntime.Config(
            containerName = "ubuntu",
            user = "dev",
            binaryPath = "/data/local/Droidspaces/bin/droidspaces",
            agyPath = "/usr/local/bin/agy",
            workdir = "/home/dev/work",
        )
        val cmd = DroidspacesRuntime.buildRunCommand(
            config = cfg,
            guestArgs = listOf("/usr/local/bin/agy", "acp", "--log-file", "/tmp/agy-acp-live.log"),
            guestWorkDir = "/storage/emulated/0/My Projects",
            guestEnv = mapOf("NO_BROWSER" to "1"),
            forwardStdin = true,
            suBinary = "/system/bin/su",
        )
        assertEquals("/system/bin/su", cmd[0])
        assertEquals("-c", cmd[1])
        val shell = cmd[2]
        val runIdx = shell.indexOf(" run -- ")
        assertTrue("Expected ' run -- ' in $shell", runIdx > 0)
        assertTrue(shell.indexOf("--name='ubuntu'") in 0 until runIdx)
        assertTrue(shell.indexOf("--user='dev'") in 0 until runIdx)
        assertTrue(shell.indexOf("--stdin") in 0 until runIdx)
        assertTrue(shell.contains("exec env "))
        assertTrue(shell.contains("/usr/local/bin/agy"))
        assertTrue(shell.contains("NO_BROWSER="))
    }

    @Test
    fun resolveGuestWorkdir_filtersAndroidAppPrivatePaths() {
        val cfg = DroidspacesRuntime.Config(workdir = "/root/workspace")
        assertEquals(
            "/root/workspace",
            DroidspacesRuntime.resolveGuestWorkdir("/data/user/0/io.github.kailian5922.agy_go/files/home/workspace", cfg),
        )
        assertEquals(
            "/storage/emulated/0/Projects",
            DroidspacesRuntime.resolveGuestWorkdir("/storage/emulated/0/Projects", cfg),
        )
        assertEquals(
            "/root/work/agy-go",
            DroidspacesRuntime.resolveGuestWorkdir("/root/work/agy-go", cfg),
        )
    }

    @Test(expected = IllegalArgumentException::class)
    fun validateConfig_rejectsShellInjectionInContainerName() {
        DroidspacesRuntime.validateConfig(
            DroidspacesRuntime.Config(containerName = "ubuntu; rm -rf /"),
        )
    }

    @Test
    fun parseAgyVersionOutput_extractsSemver() {
        assertEquals("1.5.21", DroidspacesRuntime.parseAgyVersionOutput("agy version 1.5.21 (linux/arm64)"))
        assertEquals("2.0.0-beta.1", DroidspacesRuntime.parseAgyVersionOutput("2.0.0-beta.1\n"))
        assertFalse(DroidspacesRuntime.parseAgyVersionOutput("   ") != null)
    }
}
