package io.github.kailian5922.agy_go.runtime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class AppineRuntimeTest {

    @Test
    fun runtimeBackendWireRoundTripAndFallback() {
        assertEquals(RuntimeBackend.APPINE, RuntimeBackend.fromWire("appine"))
        assertEquals(RuntimeBackend.NATIVE_BIONIC, RuntimeBackend.fromWire("native_bionic"))
        assertEquals(RuntimeBackend.NATIVE_BIONIC, RuntimeBackend.fromWire("native"))
        assertEquals(RuntimeBackend.PROOT, RuntimeBackend.fromWire("proot"))
        assertEquals(RuntimeBackend.APPINE, RuntimeBackend.fromWire(null))
        assertEquals(RuntimeBackend.APPINE, RuntimeBackend.fromWire("unknown"))
        assertNull(RuntimeBackend.fromWireOrNull("unknown"))
        assertTrue(RuntimeBackend.APPINE.isLinuxContainer)
        assertTrue(RuntimeBackend.PROOT.isLinuxContainer)
        assertFalse(RuntimeBackend.NATIVE_BIONIC.isLinuxContainer)
    }

    @Test
    fun deviceSupportRequiresApi30AndArm64() {
        assertTrue(AppineRuntime.isSupportedOnDevice(sdkInt = 30, supportedAbis = arrayOf("arm64-v8a")))
        assertTrue(AppineRuntime.isSupportedOnDevice(sdkInt = 35, supportedAbis = arrayOf("arm64-v8a", "armeabi-v7a")))
        assertFalse(AppineRuntime.isSupportedOnDevice(sdkInt = 29, supportedAbis = arrayOf("arm64-v8a")))
        assertFalse(AppineRuntime.isSupportedOnDevice(sdkInt = 34, supportedAbis = arrayOf("x86_64")))
        assertFalse(AppineRuntime.isSupportedOnDevice(sdkInt = 34, supportedAbis = arrayOf("armeabi-v7a")))
    }

    @Test
    fun defaultBackendPrefersAppineWithGracefulFallbacks() {
        assertEquals(
            RuntimeBackend.APPINE,
            AppineRuntime.defaultBackendForDevice(appineSupported = true, nativeSupported = true, prootSupported = true),
        )
        assertEquals(
            RuntimeBackend.NATIVE_BIONIC,
            AppineRuntime.defaultBackendForDevice(appineSupported = false, nativeSupported = true, prootSupported = true),
        )
        assertEquals(
            RuntimeBackend.PROOT,
            AppineRuntime.defaultBackendForDevice(appineSupported = false, nativeSupported = false, prootSupported = true),
        )
    }

    @Test
    fun buildBindSpecsDeduplicatesOverlappingHomeAndStoragePaths() {
        val homeDir = File("/data/user/0/io.github.kailian5922.agy_go/files/home")
        val existingDirs = setOf(
            "/storage/emulated/0",
            "/storage/emulated/0/Documents/proj",
            "/data/local/custom-ws",
            homeDir.absolutePath + "/workspace",
        )
        val binds = AppineRuntime.buildBindSpecs(
            homeDir = homeDir,
            phoneStorageMounted = true,
            phoneStorageHostRoot = "/storage/emulated/0",
            extraWorkspaceBinds = listOf(
                "/storage/emulated/0/Documents/proj", // covered by /storage/emulated/0
                homeDir.absolutePath + "/workspace", // covered by homeDir
                "/data/local/custom-ws", // outside both -> kept
                "/bad/../traversal", // rejected
                "/bad:colon", // rejected
                "relative/path", // rejected
                "/nonexistent/dir", // filtered out
            ),
            existsCheck = { it in existingDirs },
        )

        assertEquals(
            listOf(
                "${homeDir.absolutePath}:/root",
                "${homeDir.absolutePath}:${homeDir.absolutePath}",
                "/storage/emulated/0:/sdcard",
                "/storage/emulated/0:/storage/emulated/0",
                "/data/local/custom-ws:/data/local/custom-ws",
            ),
            binds,
        )
    }

    @Test
    fun buildCommandConstructsStableCliContractForAppineRunner() {
        val homeDir = File("/data/user/0/app/files/home")
        val storeDir = File("/data/user/0/app/files/runtime/appine/store")
        val cmd = AppineRuntime.buildCommand(
            runnerExe = "/data/app/lib/arm64/libappine_run.so",
            storeDir = storeDir,
            homeDir = homeDir,
            guestWorkDir = "/storage/emulated/0/Projects",
            phoneStorageMounted = true,
            phoneStorageHostRoot = "/storage/emulated/0",
            extraWorkspaceBinds = emptyList(),
            guestEnv = listOf("NO_BROWSER=1"),
            guestArgs = listOf(AppineRuntime.GUEST_AGY_PATH, "acp", "--log-file", "/root/.cache/agy.log"),
            usePty = false,
            tier = 1,
            hostEnvProvider = { key -> if (key == "HTTPS_PROXY") "http://127.0.0.1:7890" else null },
            existsCheck = { it == "/storage/emulated/0" },
        )

        assertEquals("/data/app/lib/arm64/libappine_run.so", cmd[0])
        assertTrue(cmd.contains("--tier") && cmd[cmd.indexOf("--tier") + 1] == "1")
        assertTrue(cmd.contains("--no-pty"))
        assertTrue(cmd.contains("--rootfs") && cmd[cmd.indexOf("--rootfs") + 1] == storeDir.absolutePath)
        assertTrue(cmd.contains("${homeDir.absolutePath}:/root"))
        assertTrue(cmd.contains("${homeDir.absolutePath}:${homeDir.absolutePath}"))
        assertTrue(cmd.contains("/storage/emulated/0:/sdcard"))
        assertTrue(cmd.contains("/storage/emulated/0:/storage/emulated/0"))
        assertTrue(cmd.contains("--workdir") && cmd[cmd.indexOf("--workdir") + 1] == "/storage/emulated/0/Projects")
        assertTrue(cmd.contains("HOME=/root"))
        assertTrue(cmd.contains("SHELL=/bin/bash"))
        assertTrue(cmd.contains("TMPDIR=/root/.cache/tmp"))
        assertTrue(cmd.contains("ANTIGRAVITY_APP_DATA_DIR=/root/.gemini/antigravity-cli"))
        assertTrue(cmd.any { it.startsWith("PATH=") && it.contains("/root/.gemini/antigravity-cli/bin") && it.contains("/root/.gemini/antigravity/bin") })
        assertTrue(cmd.contains("SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"))
        assertTrue(cmd.contains("HTTPS_PROXY=http://127.0.0.1:7890"))
        assertTrue(cmd.contains("AGY_PHONE_STORAGE=/sdcard"))
        assertTrue(cmd.contains("NO_BROWSER=1"))

        val sepIdx = cmd.indexOf("--")
        assertTrue(sepIdx > 0)
        assertEquals(
            listOf("/usr/local/bin/agy", "acp", "--log-file", "/root/.cache/agy.log"),
            cmd.subList(sepIdx + 1, cmd.size),
        )
    }

    @Test
    fun resolveGuestWorkdirKeepsHostPathsAndFallsBackSafely() {
        val homeDir = File("/data/user/0/app/files/home")
        assertEquals(
            "/data/user/0/app/files/home/workspace",
            AppineRuntime.resolveGuestWorkdir(
                requestedDir = "/data/user/0/app/files/home/workspace",
                homeDir = homeDir,
                phoneStorageMounted = false,
                phoneStorageHostRoot = "/storage/emulated/0",
            ),
        )
        assertEquals(
            "/storage/emulated/0/Download",
            AppineRuntime.resolveGuestWorkdir(
                requestedDir = "/storage/emulated/0/Download",
                homeDir = homeDir,
                phoneStorageMounted = true,
                phoneStorageHostRoot = "/storage/emulated/0",
            ),
        )
        assertEquals(
            "/root/workspace",
            AppineRuntime.resolveGuestWorkdir(
                requestedDir = "/storage/emulated/0/Download",
                homeDir = homeDir,
                phoneStorageMounted = false,
                phoneStorageHostRoot = "/storage/emulated/0",
            ),
        )
    }

    @Test
    fun debian13ConfigIncludesDnsStubAndTrixieSources() {
        assertEquals("nameserver 127.0.0.53\n", AppineRuntime.DEBIAN13_RESOLV_CONF)
        assertTrue(AppineRuntime.DEBIAN13_APT_SOURCES.contains("Suites: trixie trixie-updates"))
        assertTrue(AppineRuntime.DEBIAN13_APT_SOURCES.contains("Suites: trixie-security"))
        assertEquals(64, AppineRuntime.DEBIAN13_ROOTFS_SHA256.length)
    }

    @Test
    fun guestWorkspaceSetupWritesAppineDebian13Instructions() {
        val tmp = Files.createTempDirectory("agy-appine-ws-test").toFile()
        try {
            val ws = File(tmp, "workspace").apply { mkdirs() }
            GuestWorkspaceSetup.writeInstructions(
                homeDir = tmp,
                workspaceDir = ws,
                backend = RuntimeBackend.APPINE,
                phoneStorageMounted = true,
                phoneControlEnabled = false,
            )
            val geminiMd = File(tmp, ".gemini/GEMINI.md").readText()
            assertTrue(geminiMd.contains("Debian 13 (trixie)"))
            assertTrue(geminiMd.contains("Appine"))
            assertTrue(geminiMd.contains("127.0.0.53"))
            assertTrue(geminiMd.contains("/sdcard"))
        } finally {
            tmp.deleteRecursively()
        }
    }
}
