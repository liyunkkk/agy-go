package io.github.kailian5922.agy_go.runtime

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class AgyRemoteControlProcessTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun extractRemoteControlUrl_prefersDirectHandoffAndStripsAnsiAndPunctuation() {
        val line = "\u001B[32mOpen https://antigravity.google.com/r/inst-123?p=c%2Fconv-9.\u001B[0m"
        assertEquals(
            "https://antigravity.google.com/r/inst-123?p=c%2Fconv-9",
            AgyRemoteControlProcess.extractRemoteControlUrl(line),
        )
        assertTrue(
            AgyRemoteControlProcess.isDirectSessionUrl(
                "https://antigravity.google.com/r/inst-123",
            ),
        )
        assertEquals(
            "https://antigravity.google.com",
            AgyRemoteControlProcess.extractRemoteControlUrl(
                "Visit https://antigravity.google.com).",
            ),
        )
        assertNull(
            AgyRemoteControlProcess.extractRemoteControlUrl("https://example.com/foo"),
        )
    }

    @Test
    fun detectRemoteControlWarning_handlesNetlinkPolicyAuthNetworkAndIgnoresNonRcCliLines() {
        val netlinkNative = AgyRemoteControlProcess.detectRemoteControlWarning(
            "E1130 00:23:49.475084 897 mesh_routing.go:1414] HandleIncomingHandshake failed: route ip+net: netlinkrib: permission denied",
            executionMode = "native_bionic",
        )
        assertNotNull(netlinkNative)
        assertFalse(netlinkNative!!.debounceOnStartup)
        assertTrue(netlinkNative.message.contains("v1.5.21"))

        val netlinkProot = AgyRemoteControlProcess.detectRemoteControlWarning(
            "E1130 00:23:49.475084 897 mesh_routing.go:1414] HandleIncomingHandshake failed: route ip+net: netlinkrib: permission denied",
            executionMode = "proot",
        )
        assertNotNull(netlinkProot)
        assertTrue(netlinkProot!!.message.contains("PRoot"))

        val notSignedIn = AgyRemoteControlProcess.detectRemoteControlWarning(
            "not signed in: run `agy`, sign in, then run `agy remote-control start`",
        )
        assertNotNull(notSignedIn)
        assertFalse(notSignedIn!!.debounceOnStartup)

        val unauth401 = AgyRemoteControlProcess.detectRemoteControlWarning(
            "E1122 16:35:11.680121 883 errorreport.go:285] UNAUTHENTICATED (code 401): Request had invalid authentication credentials",
        )
        assertNotNull(unauth401)
        assertFalse(unauth401!!.debounceOnStartup)
        assertTrue(unauth401.message.contains("401"))

        val dnsFail = AgyRemoteControlProcess.detectRemoteControlWarning(
            "W1118 09:23:07.111 244 remote_control_v2.go:2126] dial tcp: lookup oauth2.googleapis.com: no such host",
        )
        assertNotNull(dnsFail)
        assertFalse(dnsFail!!.debounceOnStartup)
        assertTrue(dnsFail.message.contains("DNS"))

        val policyOff = AgyRemoteControlProcess.detectRemoteControlWarning(
            "[RemoteControl] Staying disconnected: remote-control-setting-enabled Mendel flag is off",
        )
        assertNotNull(policyOff)
        assertTrue(policyOff!!.debounceOnStartup)
        assertTrue(policyOff.message.contains("Remote Control"))

        // Lines emitted by co-running non-RC `agy` / `agy acp` sessions MUST be ignored.
        assertNull(
            AgyRemoteControlProcess.detectRemoteControlWarning(
                "[RemoteControl] Session toggle is off, staying disconnected",
            ),
        )
        assertNull(
            AgyRemoteControlProcess.detectRemoteControlWarning(
                "[RemoteControl] CLI launched without --remote-control, staying disconnected",
            ),
        )
        assertNull(
            AgyRemoteControlProcess.detectRemoteControlWarning(
                "Headless auth: authenticated as user@example.com",
            ),
        )
    }

    @Test
    fun detectRemoteControlReady_recognizesRemoteControlV2ConnectedAndRejectsDisconnected() {
        // Real upstream `remote_control_v2.go` connected line (from issue #1091)
        assertTrue(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "I1118 22:56:08.380413 244 remote_control_v2.go:2126] [remote-control-abc123-v2] Connection status: Connected",
            ),
        )
        assertTrue(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "[RemoteControl] RemoteControlEnabled value: true",
            ),
        )
        assertTrue(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "TransportMultiplexer upgraded to authenticated WebRTC DataChannel",
            ),
        )
        assertTrue(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "[RemoteControl] Signaling stream connected",
            ),
        )
        assertFalse(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "I1118 23:49:10.875995 244 remote_control_v2.go:2141] [remote-control-abc123-v2] Connection status: Disconnected",
            ),
        )
        assertFalse(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "I1118 23:49:10.875995 244 remote_control_v2.go:2141] [remote-control-abc123-v2] Connection loop exited: context canceled",
            ),
        )
        assertFalse(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "I0919 06:18:17.677391 remote_control_v2.go:2184] Reconnection attempt 4697 failed. Retrying in 5.38s...",
            ),
        )
        assertFalse(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "[RemoteControl] Staying disconnected: flag is off",
            ),
        )
        assertFalse(
            AgyRemoteControlProcess.detectRemoteControlReady(
                "[RemoteControl] RemoteControlEnabled value: false",
            ),
        )
    }

    @Test
    fun detectRemoteControlDisconnected_catchesZombieAuthWipeAndReconnectLoops() {
        assertNotNull(
            AgyRemoteControlProcess.detectRemoteControlDisconnected(
                "I1118 23:49:10.875995 6361 server.go:5783] Remote control disabled, stopping connection",
            ),
        )
        assertNotNull(
            AgyRemoteControlProcess.detectRemoteControlDisconnected(
                "I1118 23:49:10.875995 244 remote_control_v2.go:2141] [remote-control-abc-v2] Connection loop exited: context canceled",
            ),
        )
        assertNotNull(
            AgyRemoteControlProcess.detectRemoteControlDisconnected(
                "I1118 23:49:10.875995 244 remote_control_v2.go:2126] [remote-control-abc-v2] Connection status: Disconnected",
            ),
        )
        assertNotNull(
            AgyRemoteControlProcess.detectRemoteControlDisconnected(
                "I0919 06:18:17.677391 remote_control_v2.go:2184] Reconnection attempt 12 failed. Retrying in 5.38s...",
            ),
        )
        assertNotNull(
            AgyRemoteControlProcess.detectRemoteControlDisconnected(
                "I1118 23:50:07.967599 103 model_configs.go:209] Auth mode is unspecified, skipping fetchAvailableModels",
            ),
        )
        assertNull(
            AgyRemoteControlProcess.detectRemoteControlDisconnected(
                "I1118 22:56:08.380413 244 remote_control_v2.go:2126] [remote-control-abc-v2] Connection status: Connected",
            ),
        )
    }

    @Test
    fun ensureRemoteControlHostname_seedsFromModelReplacesLocalhostAndPreservesCustomKeys() {
        val home = tempFolder.newFolder("home")
        val cfgFile = AgyRemoteControlProcess.configFile(home)
        cfgFile.parentFile!!.mkdirs()
        cfgFile.writeText(
            """{"remoteControlHostname":"desktop-ide","cliRemoteControlHostname":"localhost","otherFlag":true}""",
        )

        val seeded = AgyRemoteControlProcess.ensureRemoteControlHostname(home, "Pixel 9 Pro")
        assertEquals("AGY-Go-Pixel-9-Pro", seeded)

        val saved = JSONObject(cfgFile.readText())
        assertEquals("AGY-Go-Pixel-9-Pro", saved.getString("cliRemoteControlHostname"))
        assertEquals("desktop-ide", saved.getString("remoteControlHostname"))
        assertTrue(saved.getBoolean("otherFlag"))

        // User-customized hostname must never be overwritten.
        saved.put("cliRemoteControlHostname", "my-custom-phone")
        cfgFile.writeText(saved.toString())
        assertEquals(
            "my-custom-phone",
            AgyRemoteControlProcess.ensureRemoteControlHostname(home, "Pixel 9 Pro"),
        )
        assertEquals("my-custom-phone", AgyRemoteControlProcess.readRemoteControlHostname(home))
    }

    @Test
    fun discoverTailableLogFiles_detectsNewAndGrownPreExistingLogsWhileIgnoringAcpLogs() {
        val home = tempFolder.newFolder("home-logs")
        val locations = AgyRemoteControlProcess.candidateLogLocations(home)
        val logDir = locations[0].apply { mkdirs() }
        val rootDir = locations[2].apply { mkdirs() }

        val existingCliLog = File(rootDir, "cli.log").apply { writeText("old line\n") }
        val existingAcpLog = File(logDir, "acp-server-1.log").apply { writeText("acp old\n") }
        val staleCliLog = File(logDir, "cli-old.log").apply { writeText("stale\n") }

        val preSnapshot = AgyRemoteControlProcess.snapshotLogFileOffsets(locations)
        assertTrue(preSnapshot.containsKey(existingCliLog.absolutePath))
        assertTrue(preSnapshot.containsKey(staleCliLog.absolutePath))
        assertFalse(preSnapshot.containsKey(existingAcpLog.absolutePath))

        // Before anything grows or is created, nothing is returned.
        assertTrue(
            AgyRemoteControlProcess.discoverTailableLogFiles(locations, preSnapshot, preSnapshot).isEmpty(),
        )

        // When pre-existing cli.log grows, it IS discovered (instead of being skipped!).
        existingCliLog.appendText("new daemon startup line\n")
        existingAcpLog.appendText("more acp noise\n")
        val grown = AgyRemoteControlProcess.discoverTailableLogFiles(locations, preSnapshot, preSnapshot)
        assertEquals(listOf(existingCliLog.absolutePath), grown.map { it.absolutePath })

        // When a brand-new cli-*.log appears, it takes priority ahead of pre-existing files.
        val freshDaemonLog = File(logDir, "cli-20261203_120000.log").apply { writeText("fresh\n") }
        val discovered = AgyRemoteControlProcess.discoverTailableLogFiles(locations, preSnapshot, preSnapshot)
        assertEquals(freshDaemonLog.absolutePath, discovered.first().absolutePath)
    }

    @Test
    fun extractRemoteControlHostname_andShouldForwardDaemonLog_coverRealCliLines() {
        assertEquals(
            "AGY-Go-Pixel-9",
            AgyRemoteControlProcess.extractRemoteControlHostname(
                "Instance name: AGY-Go-Pixel-9 (find it at https://antigravity.google.com)",
            ),
        )
        assertNull(
            AgyRemoteControlProcess.extractRemoteControlHostname("Hostname: localhost"),
        )
        assertTrue(
            AgyRemoteControlProcess.shouldForwardDaemonLog(
                "I1118 22:56:08.380413 244 remote_control_v2.go:2126] [remote-control-x-v2] Connection status: Connected",
            ),
        )
        assertTrue(
            AgyRemoteControlProcess.shouldForwardDaemonLog(
                "W1118 23:50:07.967599 6535 cache.go:157] Cache(loadCodeAssistResponse): Singleflight refresh failed",
            ),
        )
        assertTrue(
            AgyRemoteControlProcess.shouldForwardDaemonLog(
                "I1118 22:56:06.239581 32 composite_token_storage.go:172] Using file-based token storage",
            ),
        )
    }

    @Test
    fun strayKillGuestArgs_targetsDaemonArgvNotTheWrapper() {
        assertEquals(
            listOf("pkill", "-9", "-f", "[r]emote-control serve"),
            AgyRemoteControlProcess.strayKillGuestArgs(),
        )
    }

    @Test
    fun buildNativeStrayKillCommand_sweepsProcWithoutPkillDependency() {
        val cmd = AgyRemoteControlProcess.buildNativeStrayKillCommand()
        assertEquals("/system/bin/sh", cmd[0])
        assertEquals("-c", cmd[1])
        val script = cmd[2]
        assertTrue(script.contains("/proc/[0-9]*"))
        assertTrue(script.contains("*remote-control*serve*"))
        assertTrue(script.contains("kill -9"))
        assertFalse(script.contains("pkill"))
    }

    @Test
    fun strayKillGuestArgs_surviveDroidspacesShellQuoting() {
        val cfg = DroidspacesRuntime.Config(
            containerName = "ubuntu",
            user = "dev",
            binaryPath = "/data/local/Droidspaces/bin/droidspaces",
            agyPath = "/usr/local/bin/agy",
            workdir = "/home/dev/work",
        )
        val cmd = DroidspacesRuntime.buildRunCommand(
            config = cfg,
            guestArgs = AgyRemoteControlProcess.strayKillGuestArgs(),
            forwardStdin = false,
            suBinary = "/system/bin/su",
        )
        assertEquals("/system/bin/su", cmd[0])
        assertEquals("-c", cmd[1])
        assertTrue(cmd[2].contains("droidspaces"))
        assertTrue(cmd[2].contains("--name='ubuntu'"))
        assertTrue(cmd[2].contains("--user='dev'"))
        assertTrue(cmd[2].contains("pkill"))
        assertTrue(cmd[2].contains("[r]emote-control serve"))
    }
}
