package io.github.kailian5922.agy_go

import android.app.AppOpsManager
import android.content.ContextWrapper
import io.github.kailian5922.agy_go.pet.FloatingAskPlace
import io.github.kailian5922.agy_go.phone.AgyAccessibilityService
import io.github.kailian5922.agy_go.phone.PhoneBackendMode
import io.github.kailian5922.agy_go.phone.PhoneController
import io.github.kailian5922.agy_go.phone.PhoneMcpServer
import io.github.kailian5922.agy_go.phone.RutoUiXmlParser
import io.github.kailian5922.agy_go.phone.SafetyGate
import io.github.kailian5922.agy_go.runtime.AgyAuthHelper
import io.github.kailian5922.agy_go.runtime.AgyInstaller
import io.github.kailian5922.agy_go.runtime.AgyProcess
import io.github.kailian5922.agy_go.runtime.GuestWorkspaceSetup
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.Socket
import java.nio.file.Files

class CliToolsAndMcpTest {

    private data class HttpReply(
        val statusLine: String,
        val headers: Map<String, String>,
        val body: String,
    )

    private fun sendRawHttp(port: Int, rawRequest: String): HttpReply {
        Socket("127.0.0.1", port).use { sock ->
            sock.soTimeout = 5_000
            val out = sock.getOutputStream()
            out.write(rawRequest.toByteArray(Charsets.UTF_8))
            out.flush()

            val input = BufferedInputStream(sock.getInputStream())
            val all = ByteArrayOutputStream()
            val buf = ByteArray(4096)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                all.write(buf, 0, n)
            }
            val text = String(all.toByteArray(), Charsets.UTF_8)
            val split = text.indexOf("\r\n\r\n")
            val head = if (split >= 0) text.substring(0, split) else text
            val body = if (split >= 0) text.substring(split + 4) else ""
            val lines = head.split("\r\n")
            val headerMap = mutableMapOf<String, String>()
            for (i in 1 until lines.size) {
                val idx = lines[i].indexOf(':')
                if (idx > 0) {
                    headerMap[lines[i].substring(0, idx).trim().lowercase()] =
                        lines[i].substring(idx + 1).trim()
                }
            }
            return HttpReply(lines.firstOrNull().orEmpty(), headerMap, body)
        }
    }

    @Test
    fun phoneMcpServerHandlesContentLengthChunkedStreamableHttpAndUtf8() {
        val gate = SafetyGate { }
        val server = PhoneMcpServer(
            context = ContextWrapper(null),
            safetyGate = gate,
            isEnabled = { true },
            onAudit = { _, _, _ -> },
        )
        val port = server.start()
        try {
            // 1. Unauthorized fails closed with 401.
            val unauth = sendRawHttp(
                port,
                "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer wrong\r\n\r\n",
            )
            assertTrue(unauth.statusLine.contains("401"))

            // 2. Authorized /health returns 200.
            val health = sendRawHttp(
                port,
                "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n\r\n",
            )
            assertTrue(health.statusLine.contains("200"))
            assertTrue(JSONObject(health.body).getBoolean("ok"))

            // 3. MCP Streamable HTTP: GET /mcp returns 405 (not 404), DELETE /mcp returns 200.
            val getMcp = sendRawHttp(
                port,
                "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n\r\n",
            )
            assertTrue(getMcp.statusLine.contains("405"))
            assertTrue(getMcp.headers["allow"].orEmpty().contains("POST"))

            val delMcp = sendRawHttp(
                port,
                "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n\r\n",
            )
            assertTrue(delMcp.statusLine.contains("200"))

            // 4. POST /mcp with Content-Length: initialize handshake.
            val initBody = """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"""
            val initBytes = initBody.toByteArray(Charsets.UTF_8)
            val initReply = sendRawHttp(
                port,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n" +
                    "Content-Type: application/json\r\nContent-Length: ${initBytes.size}\r\n\r\n$initBody",
            )
            assertTrue(initReply.statusLine.contains("200"))
            val initJson = JSONObject(initReply.body).getJSONObject("result")
            assertEquals("2025-03-26", initJson.getString("protocolVersion"))
            assertEquals("agy-go-phone", initJson.getJSONObject("serverInfo").getString("name"))

            // 5. POST /mcp notification (no id) -> 202 Accepted.
            val notifBody = """{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}"""
            val notifReply = sendRawHttp(
                port,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n" +
                    "Content-Length: ${notifBody.toByteArray(Charsets.UTF_8).size}\r\n\r\n$notifBody",
            )
            assertTrue(notifReply.statusLine.contains("202"))

            // 6. POST /mcp with Transfer-Encoding: chunked -> tools/list returns all 14 phone tools!
            val part1 = """{"jsonrpc":"2.0","id":2,"""
            val part2 = """"method":"tools/list","params":{"note":"中文测试"}}"""
            val b1 = part1.toByteArray(Charsets.UTF_8)
            val b2 = part2.toByteArray(Charsets.UTF_8)
            val chunkedReq = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n" +
                "Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n" +
                "${b1.size.toString(16)}\r\n$part1\r\n" +
                "${b2.size.toString(16)}\r\n$part2\r\n" +
                "0\r\n\r\n"
            val listReply = sendRawHttp(port, chunkedReq)
            assertTrue(listReply.statusLine.contains("200"))
            val tools = JSONObject(listReply.body).getJSONObject("result").getJSONArray("tools")
            assertEquals(16, tools.length())
            val names = (0 until tools.length()).map { tools.getJSONObject(it).getString("name") }
            assertEquals("phone_get_screen", names.first())
            assertTrue(names.contains("phone_double_tap"))
            assertTrue(names.contains("phone_long_press"))
            assertTrue(names.contains("phone_clear_text"))
            assertTrue(names.contains("phone_list_displays"))
            assertTrue(names.contains("phone_create_display"))
            assertTrue(names.contains("phone_release_display"))
            assertTrue(names.contains("phone_shell"))
            assertTrue(names.contains("phone_deliver_file"))
        } finally {
            server.stop()
        }
    }

    @Test
    fun guestWorkspaceSetupDocumentsAndroidBionicToolsAndPhoneMcp() {
        val tmpHome = Files.createTempDirectory("agy-home-test").toFile()
        val tmpWs = File(tmpHome, "workspace").apply { mkdirs() }
        try {
            GuestWorkspaceSetup.writeInstructions(
                homeDir = tmpHome,
                workspaceDir = tmpWs,
                useProot = false,
                phoneStorageMounted = true,
                phoneControlEnabled = true,
            )
            val geminiMd = File(tmpHome, ".gemini/GEMINI.md").readText()
            val agentsMd = File(tmpHome, "AGENTS.md").readText()
            assertEquals(geminiMd, agentsMd)
            assertTrue(geminiMd.contains("/system/bin/sh"))
            assertTrue(geminiMd.contains("bash"))
            assertTrue(geminiMd.contains("toybox"))
            assertTrue(geminiMd.contains("工作区隔离规则"))
            assertFalse(geminiMd.contains("默认工作区目录"))
            assertTrue(geminiMd.contains("手机操控（MCP `phone`）"))
        } finally {
            tmpHome.deleteRecursively()
        }
    }

    @Test
    fun bashShimTranslatesFlagsPreservesQuotingAndPropagatesExitCode() {
        val tmpBin = Files.createTempDirectory("agy-bin-test").toFile()
        try {
            val shim = AgyInstaller.writeBashShim(tmpBin)
            assertTrue(shim.isFile)
            assertTrue(shim.canExecute())
            val scriptText = shim.readText(Charsets.UTF_8)
            assertTrue(scriptText.startsWith("#!/system/bin/sh\n"))
            assertFalse(scriptText.contains("\r"))

            fun runShim(vararg args: String): Pair<Int, String> {
                val cmd = buildList {
                    add("/bin/sh")
                    add(shim.absolutePath)
                    addAll(args)
                }
                val proc = ProcessBuilder(cmd).apply {
                    redirectErrorStream(true)
                    environment()["AGY_SH_BIN"] = "/bin/sh"
                }.start()
                val out = proc.inputStream.bufferedReader().use { it.readText() }
                val code = proc.waitFor()
                return code to out
            }

            // 1. --version succeeds
            val (vCode, vOut) = runShim("--version")
            assertEquals(0, vCode)
            assertTrue(vOut.contains("GNU bash"))

            // 2. bash-only flags (--norc --noprofile -lc) + spacing/quotes preserved
            val (qCode, qOut) = runShim("--norc", "--noprofile", "-lc", "printf '%s|%s' 'hello   world' 'ok'")
            assertEquals(0, qCode)
            assertEquals("hello   world|ok", qOut)

            // 3. Exit code propagation
            val (eCode, eOut) = runShim("-c", "printf 'boom' && exit 7")
            assertEquals(7, eCode)
            assertEquals("boom", eOut)

            // 4. --version AFTER -c is passed through to the command rather than intercepted
            val (pCode, pOut) = runShim("-c", "printf '%s' \"\$0\"", "--version")
            assertEquals(0, pCode)
            assertEquals("--version", pOut)

            // 5. --rcfile <path> and -O <opt> skipped cleanly without consuming -c
            val (rCode, rOut) = runShim("--rcfile", "/nonexistent", "-O", "extglob", "-l", "-c", "printf 'clean'")
            assertEquals(0, rCode)
            assertEquals("clean", rOut)
        } finally {
            tmpBin.deleteRecursively()
        }
    }

    @Test
    fun agyAuthHelperPreservesMcpServersAndRedactsSecrets() {
        val tmpHome = Files.createTempDirectory("agy-auth-test").toFile()
        try {
            val file = AgyAuthHelper.settingsFile(tmpHome)
            file.parentFile?.mkdirs()
            file.writeText("""{"mcpServers":{"custom":{"command":"/system/bin/sh"}}}""")

            val defaultPolicy = AgyAuthHelper.ExecutionPolicy(toolPermission = "proceed-in-sandbox")
            assertFalse(defaultPolicy.allowNonWorkspaceAccess)

            AgyAuthHelper.applySettings(
                tmpHome,
                AgyAuthHelper.AuthConfig(mode = AgyAuthHelper.MODE_OAUTH),
                defaultPolicy,
            )
            val saved = JSONObject(file.readText())
            assertEquals("proceed-in-sandbox", saved.getString("toolPermission"))
            assertFalse(saved.getBoolean("allowNonWorkspaceAccess"))
            assertTrue(saved.getJSONObject("mcpServers").has("custom"))

            val redacted = AgyAuthHelper.redactLine(
                "key=AIzaSyDummySecretKey1234567890 token=ya29.a0AfB_testToken1234567890",
                "AIzaSyDummySecretKey1234567890",
            )
            assertTrue(!redacted.contains("AIzaSyDummySecretKey1234567890"))
            assertTrue(!redacted.contains("ya29.a0AfB_testToken1234567890"))
        } finally {
            tmpHome.deleteRecursively()
        }
    }

    @Test
    fun phoneControllerWritesOfficialMcpConfigWithServerUrlAndCleansLegacySettings() {
        val tmpHome = Files.createTempDirectory("agy-phone-mcp-cfg").toFile()
        try {
            // Seed a legacy stale `phone` entry in settings.json plus an existing custom entry in mcp_config.json.
            val legacy = AgyAuthHelper.settingsFile(tmpHome)
            legacy.parentFile?.mkdirs()
            legacy.writeText("""{"mcpServers":{"phone":{"httpUrl":"http://127.0.0.1:9999/mcp"},"keep":{"command":"echo"}}}""")

            val cfg = PhoneController.mcpConfigFile(tmpHome)
            cfg.parentFile?.mkdirs()
            cfg.writeText("""{"mcpServers":{"context7":{"serverUrl":"https://mcp.example.com/mcp"}}}""")

            PhoneController.writePhoneMcpConfig(
                homeDir = tmpHome,
                url = "http://127.0.0.1:45678/mcp",
                token = "tok_live_123",
                register = true,
            )

            assertTrue(cfg.isFile)
            val saved = JSONObject(cfg.readText()).getJSONObject("mcpServers")
            assertTrue(saved.has("context7"))
            val phone = saved.getJSONObject("phone")
            assertEquals("http://127.0.0.1:45678/mcp", phone.getString("serverUrl"))
            assertFalse(phone.has("httpUrl"))
            assertEquals("Bearer tok_live_123", phone.getJSONObject("headers").getString("Authorization"))
            assertEquals(600, phone.getInt("timeoutSeconds"))
            assertTrue(phone.getJSONObject("tools").getJSONObject("phone_get_screen").getBoolean("eager"))

            // Legacy settings.json `phone` entry is cleaned while custom entries survive.
            val legacyAfter = JSONObject(legacy.readText()).getJSONObject("mcpServers")
            assertFalse(legacyAfter.has("phone"))
            assertTrue(legacyAfter.has("keep"))

            // Unregister removes `phone` from mcp_config.json cleanly.
            PhoneController.writePhoneMcpConfig(tmpHome, null, null, register = false)
            val afterDisable = JSONObject(cfg.readText()).getJSONObject("mcpServers")
            assertFalse(afterDisable.has("phone"))
            assertTrue(afterDisable.has("context7"))
        } finally {
            tmpHome.deleteRecursively()
        }
    }

    @Test
    fun phoneMcpServerSupportsSessionHeaderBatchSelfProbeAndClientTelemetry() {
        val gate = SafetyGate { }
        var notifiedClient: String? = null
        val server = PhoneMcpServer(
            context = ContextWrapper(null),
            safetyGate = gate,
            isEnabled = { true },
            onAudit = { _, _, _ -> },
            onClientActivity = { name -> notifiedClient = name },
        )
        val port = server.start()
        try {
            // Self-probe verifies loopback HTTP without falsely marking agy client connected.
            val (probeOk, probeMsg) = server.selfProbe()
            assertTrue(probeMsg, probeOk)
            assertFalse(server.clientInitialized)

            // Batch JSON-RPC request returns JSON array with both responses + Mcp-Session-Id header.
            val batchBody = """[{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"antigravity-cli","version":"1.6.0"}}},{"jsonrpc":"2.0","id":2,"method":"ping","params":{}}]"""
            val batchBytes = batchBody.toByteArray(Charsets.UTF_8)
            val batchReply = sendRawHttp(
                port,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n" +
                    "Content-Type: application/json\r\nContent-Length: ${batchBytes.size}\r\n\r\n$batchBody",
            )
            assertTrue(batchReply.statusLine.contains("200"))
            assertEquals(server.sessionId, batchReply.headers["mcp-session-id"])
            val arr = JSONArray(batchReply.body)
            assertEquals(2, arr.length())
            assertTrue(server.clientInitialized)
            assertEquals("antigravity-cli", notifiedClient)

            // 202 Accepted for notifications omits Content-Type header (empty body).
            val notif = """{"jsonrpc":"2.0","method":"notifications/initialized"}"""
            val notifReply = sendRawHttp(
                port,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n" +
                    "Content-Length: ${notif.toByteArray(Charsets.UTF_8).size}\r\n\r\n$notif",
            )
            assertTrue(notifReply.statusLine.contains("202"))
            assertFalse(notifReply.headers.containsKey("content-type"))
        } finally {
            server.stop()
        }
    }

    @Test
    fun noProxyLoopbackBypassRestrictedSettingsAndFloatingAskGeometryWorkCorrectly() {
        assertEquals("127.0.0.1,localhost,::1", AgyProcess.mergeNoProxy(null))
        assertEquals(
            "corp.internal,127.0.0.1,localhost,::1",
            AgyProcess.mergeNoProxy("corp.internal, 127.0.0.1 "),
        )
        assertFalse(AgyProcess.shouldForwardAcpLog("2026-12-02T15:42:09.429Z INFO step completed in 1429ms"))
        assertFalse(AgyProcess.shouldForwardAcpLog("INFO port=5037 latency=502ms tokens=504 quota_remaining=95%"))
        assertTrue(AgyProcess.shouldForwardAcpLog("HTTP/2 429 Too Many Requests"))
        assertTrue(AgyProcess.shouldForwardAcpLog("status=503 Service Unavailable"))

        assertEquals(
            AgyAccessibilityService.RESTRICTED_CLEAR,
            AgyAccessibilityService.classifyRestrictedSettings(31, AppOpsManager.MODE_ERRORED, 3),
        )
        assertEquals(
            AgyAccessibilityService.RESTRICTED_GUARDED,
            AgyAccessibilityService.classifyRestrictedSettings(34, AppOpsManager.MODE_ERRORED, 3),
        )
        assertEquals(
            AgyAccessibilityService.RESTRICTED_ACKNOWLEDGED,
            AgyAccessibilityService.classifyRestrictedSettings(34, AppOpsManager.MODE_IGNORED, 4),
        )
        assertEquals(
            AgyAccessibilityService.RESTRICTED_CLEAR,
            AgyAccessibilityService.classifyRestrictedSettings(35, AppOpsManager.MODE_ALLOWED, 3),
        )

        // FloatingAskPlace places bar beside right-docked orb and lifts above soft keyboard.
        val w = FloatingAskPlace.barWidth(
            screenWidth = 1080,
            orbLeft = 900,
            orbRight = 1056,
            dockedRight = true,
            gap = 20,
            margin = 24,
            minWidth = 650,
            maxWidth = 900,
        )
        assertEquals(856, w)

        val pos = FloatingAskPlace.barPosition(
            screenWidth = 1080,
            screenHeight = 2400,
            orbLeft = 900,
            orbRight = 1056,
            orbCenterY = 1200,
            dockedRight = true,
            barWidth = w,
            barHeight = 320,
            gap = 20,
            margin = 24,
            topInset = 90,
            bottomInset = 60,
        )
        assertEquals(24, pos.x)
        assertEquals(1040, pos.y)

        val lifted = FloatingAskPlace.liftForIme(
            restY = 1500,
            currentScreenY = 1500,
            imeOverlap = 420,
            gap = 20,
            minY = 90,
        )
        assertEquals(1060, lifted)
    }

    @Test
    fun prootInstallerParsersSanitizerAndGuestPathsWorkCorrectly() {
        val samplePackages = """
            Package: libtalloc
            Architecture: aarch64
            Version: 2.5.0
            Filename: pool/main/libt/libtalloc/libtalloc_2.5.0_aarch64.deb
            SHA256: 556591f43bb773ad8777e1a29522640866a55f95dab71914418b94a8c58ad5a7

            Package: proot
            Architecture: aarch64
            Version: 5.1.107.102
            Filename: pool/main/p/proot/proot_5.1.107.102_aarch64.deb
            SHA256: 10a394b585c2fc2b2c8502544f4e5f1be581dc8bfff79e8ba62f16207423e030
        """.trimIndent()
        val prootPkg = AgyInstaller.parseTermuxPackageEntry(samplePackages, "proot")
        assertTrue(prootPkg != null)
        assertEquals("5.1.107.102", prootPkg!!.version)
        assertEquals("pool/main/p/proot/proot_5.1.107.102_aarch64.deb", prootPkg.filename)
        assertEquals("10a394b585c2fc2b2c8502544f4e5f1be581dc8bfff79e8ba62f16207423e030", prootPkg.sha256)

        val sampleSums = """
            7b2dced6dd56ad5e4a813fa25c8de307b655fdabc6ea9213175a92c48dabb048 *ubuntu-base-24.04.3-base-arm64.tar.gz
            a91d5a93010193712d346d761372b7c9db6dfcf093893161c64ca107f05914f2 *ubuntu-base-24.04.5-base-arm64.tar.gz
            e77b6f10c2590cef872b33ee9f635a0e3fd1f57fb074c0e52b5c7f56147a0c86 *ubuntu-base-24.04.5-base-amd64.tar.gz
        """.trimIndent()
        val latestArm64 = AgyInstaller.parseLatestUbuntuBaseEntry(sampleSums, "arm64")
        assertTrue(latestArm64 != null)
        assertEquals("ubuntu-base-24.04.5-base-arm64.tar.gz", latestArm64!!.filename)
        assertEquals(5, latestArm64.pointVersion)
        assertEquals("a91d5a93010193712d346d761372b7c9db6dfcf093893161c64ca107f05914f2", latestArm64.sha256)

        assertEquals("usr/bin/bash", AgyInstaller.sanitizeArchiveEntryPath("./usr/bin/bash"))
        assertEquals("etc/resolv.conf", AgyInstaller.sanitizeArchiveEntryPath("/etc/resolv.conf"))
        assertEquals(null, AgyInstaller.sanitizeArchiveEntryPath("../escape"))
        assertEquals(null, AgyInstaller.sanitizeArchiveEntryPath("usr/../../escape"))

        val fakeHome = File("/data/user/0/io.github.kailian5922.agy_go/files/home")
        assertEquals(
            "/data/user/0/io.github.kailian5922.agy_go/files/home/workspace",
            AgyProcess.resolveProotGuestWorkdir(
                "/data/user/0/io.github.kailian5922.agy_go/files/home/workspace",
                fakeHome,
                phoneStorageMounted = false,
            ),
        )
        assertEquals(
            "/storage/emulated/0/Download",
            AgyProcess.resolveProotGuestWorkdir(
                "/storage/emulated/0/Download",
                fakeHome,
                phoneStorageMounted = true,
            ),
        )
        assertEquals(
            "/root/workspace",
            AgyProcess.resolveProotGuestWorkdir(
                "/storage/emulated/0/Download",
                fakeHome,
                phoneStorageMounted = false,
            ),
        )

        val tmpHome = Files.createTempDirectory("agy-proot-doc-test").toFile()
        val tmpWs = File(tmpHome, "workspace").apply { mkdirs() }
        try {
            GuestWorkspaceSetup.writeInstructions(
                homeDir = tmpHome,
                workspaceDir = tmpWs,
                useProot = true,
                phoneStorageMounted = false,
                phoneControlEnabled = false,
            )
            val md = File(tmpHome, ".gemini/GEMINI.md").readText()
            assertTrue(md.contains("Ubuntu 24.04"))
            assertTrue(md.contains("apt"))
        } finally {
            tmpHome.deleteRecursively()
        }
    }

    @Test
    fun safetyGateAndMcpServerEnforceSecurityInvariants() {
        // 1. NFKC / zero-width / spaced CJK keyword normalization.
        assertEquals("付款", SafetyGate.findSensitiveKeyword("确 认\u200B付 款"))
        assertEquals("转账", SafetyGate.findSensitiveKeyword("转\u200B 账"))
        assertEquals("password", SafetyGate.findSensitiveKeyword("Ｐａｓｓｗｏｒｄ"))
        assertTrue(SafetyGate.isProtectedPackage("com.eg.android.AlipayGphone"))
        assertTrue(SafetyGate.isProtectedPackage("com.android.settings"))

        // 2. Protected app read-only screenshot MUST require confirmation even in CONFIRM_SENSITIVE.
        var prompted = false
        lateinit var gate: SafetyGate
        gate = SafetyGate { req ->
            prompted = true
            assertEquals("protected", req.riskLevel)
            gate.resolve(req.id, approved = false, reason = "test denied")
        }
        gate.mode = SafetyGate.Mode.CONFIRM_SENSITIVE
        val decision = gate.evaluateAndAwait(
            tool = "phone_screenshot",
            isMutating = false,
            summary = "截取当前屏幕图像",
            foregroundPackage = "com.eg.android.AlipayGphone",
            timeoutSeconds = 2,
        )
        assertTrue(prompted)
        assertFalse(decision.allowed)

        // 3. PhoneMcpServer rejects DNS-rebinding Host headers, cross-origin Origin headers,
        //    and chunked integer-overflow payloads (0x7fffffff).
        val server = PhoneMcpServer(
            context = ContextWrapper(null),
            safetyGate = SafetyGate { },
            isEnabled = { true },
            onAudit = { _, _, _ -> },
        )
        val port = server.start()
        try {
            val badHost = sendRawHttp(
                port,
                "GET /health HTTP/1.1\r\nHost: evil.attacker.test\r\nAuthorization: Bearer ${server.authToken}\r\n\r\n",
            )
            assertTrue(badHost.statusLine.contains("403"))

            val badOrigin = sendRawHttp(
                port,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.test\r\nAuthorization: Bearer ${server.authToken}\r\nContent-Length: 2\r\n\r\n{}",
            )
            assertTrue(badOrigin.statusLine.contains("403"))

            val overflowChunk = sendRawHttp(
                port,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\nTransfer-Encoding: chunked\r\n\r\n1\r\n{\r\n7fffffff\r\n",
            )
            assertTrue(overflowChunk.statusLine.contains("400"))
        } finally {
            server.stop()
        }
    }

    @Test
    fun rutoShizukuUiParserAppMatcherAndDualBackendMcpWorkCorrectly() {
        // 1. Weighted fuzzy app matching (exact package > exact label > startsWith > contains > package contains).
        val apps = listOf(
            RutoUiXmlParser.InstalledAppEntry("com.tencent.wework", "企业微信"),
            RutoUiXmlParser.InstalledAppEntry("com.tencent.mm", "微信"),
            RutoUiXmlParser.InstalledAppEntry("com.ss.android.ugc.aweme", "抖音"),
            RutoUiXmlParser.InstalledAppEntry("com.ss.android.ugc.aweme.lite", "抖音极速版"),
        )
        assertEquals("com.tencent.mm", RutoUiXmlParser.matchInstalledApp("微信", apps)?.packageName)
        assertEquals("com.tencent.wework", RutoUiXmlParser.matchInstalledApp("com.tencent.wework", apps)?.packageName)
        assertEquals("com.ss.android.ugc.aweme", RutoUiXmlParser.matchInstalledApp("抖音", apps)?.packageName)
        assertEquals("com.ss.android.ugc.aweme.lite", RutoUiXmlParser.matchInstalledApp("极速", apps)?.packageName)
        assertEquals("com.tencent.mm", RutoUiXmlParser.matchInstalledApp("tencent.mm", apps)?.packageName)
        assertEquals(null, RutoUiXmlParser.matchInstalledApp("不存在应用", apps))

        // 2. 0..1000 normalized coordinate scaling & cubic ease trajectory.
        assertEquals(540f, RutoUiXmlParser.resolveCoordinate(500f, 1080, normalized = true), 0.01f)
        assertEquals(1200f, RutoUiXmlParser.resolveCoordinate(500f, 2400, normalized = true), 0.01f)
        assertEquals(1080f, RutoUiXmlParser.resolveCoordinate(1200f, 1080, normalized = true), 0.01f)
        assertEquals(333f, RutoUiXmlParser.resolveCoordinate(333f, 1080, normalized = false), 0.01f)
        assertEquals(0.0, RutoUiXmlParser.cubicEase(0.0), 1e-6)
        assertEquals(0.5, RutoUiXmlParser.cubicEase(0.5), 1e-6)
        assertEquals(1.0, RutoUiXmlParser.cubicEase(1.0), 1e-6)
        assertTrue(RutoUiXmlParser.cubicEase(0.25) < 0.25)
        assertTrue(RutoUiXmlParser.cubicEase(0.75) > 0.75)

        // 3. Keycode resolution.
        assertEquals(4, RutoUiXmlParser.resolveKeyCode("back"))
        assertEquals(3, RutoUiXmlParser.resolveKeyCode("HOME"))
        assertEquals(187, RutoUiXmlParser.resolveKeyCode("recents"))
        assertEquals(66, RutoUiXmlParser.resolveKeyCode("enter"))
        assertEquals(24, RutoUiXmlParser.resolveKeyCode("24"))
        assertEquals(null, RutoUiXmlParser.resolveKeyCode("999"))
        assertEquals(null, RutoUiXmlParser.resolveKeyCode("unknown_key"))

        // 4. Multi-display dumpsys foreground package extraction.
        val sampleDumpsys = """
            Display #0 (activities from top to bottom):
              mResumedActivity: ActivityRecord{abc u0 com.android.launcher3/.Launcher t12}
            Display #3 (activities from top to bottom):
              topResumedActivity=ActivityRecord{def u0 com.tencent.mm/.ui.LauncherUI t45}
        """.trimIndent()
        assertEquals(
            "com.android.launcher3",
            RutoUiXmlParser.parseForegroundPackageForDisplay(sampleDumpsys, 0),
        )
        assertEquals(
            "com.tencent.mm",
            RutoUiXmlParser.parseForegroundPackageForDisplay(sampleDumpsys, 3),
        )
        assertEquals(
            null,
            RutoUiXmlParser.parseForegroundPackageForDisplay(sampleDumpsys, 9),
        )

        // 5. uiautomator XML parsing with bounds center computation & password redaction.
        val sampleXml = """
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
            <hierarchy rotation="0">
              <node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.demo.shop" content-desc="" clickable="false" scrollable="false" focused="false" password="false" bounds="[0,0][1080,2400]">
                <node index="0" text="立即支付" resource-id="com.demo.shop:id/pay_btn" class="android.widget.Button" package="com.demo.shop" content-desc="" clickable="true" scrollable="false" focused="false" password="false" bounds="[100,1800][980,1960]" />
                <node index="1" text="123456" resource-id="com.demo.shop:id/pwd" class="android.widget.EditText" package="com.demo.shop" content-desc="" clickable="true" scrollable="false" focused="true" password="true" bounds="[100,900][980,1040]" />
              </node>
            </hierarchy>
        """.trimIndent()
        val parsed = RutoUiXmlParser.parseUiHierarchyXml(
            xml = sampleXml,
            displayId = 3,
            width = 1080,
            height = 2400,
        )
        assertEquals("com.demo.shop", parsed.getString("package"))
        assertEquals(3, parsed.getInt("displayId"))
        assertEquals("shizuku", parsed.getString("backend"))
        val nodes = parsed.getJSONArray("nodes")
        assertEquals(2, nodes.length())
        val payBtn = nodes.getJSONObject(0)
        assertEquals("立即支付", payBtn.getString("text"))
        assertEquals("pay_btn", payBtn.getString("id"))
        assertEquals(540, payBtn.getInt("cx"))
        assertEquals(1880, payBtn.getInt("cy"))
        val pwdField = nodes.getJSONObject(1)
        assertEquals("[REDACTED]", pwdField.getString("text"))
        assertTrue(pwdField.getBoolean("password"))
        assertTrue(pwdField.getBoolean("editable"))

        val snippet = RutoUiXmlParser.extractSafetySnippetFromXml(sampleXml, tapX = 540, tapY = 1880)
        assertTrue(snippet.startsWith("立即支付"))
        assertTrue(snippet.contains("password"))
        assertFalse(snippet.contains("123456"))

        // 6. PhoneBackendMode parsing & MCP virtual display tool error when Shizuku is unavailable.
        assertEquals(PhoneBackendMode.AUTO, PhoneBackendMode.parse("auto"))
        assertEquals(PhoneBackendMode.SHIZUKU, PhoneBackendMode.parse("SHIZUKU"))
        assertEquals(PhoneBackendMode.ACCESSIBILITY, PhoneBackendMode.parse("accessibility"))
        assertEquals(PhoneBackendMode.AUTO, PhoneBackendMode.parse("invalid"))

        val server = PhoneMcpServer(
            context = ContextWrapper(null),
            safetyGate = SafetyGate { },
            isEnabled = { true },
            onAudit = { _, _, _ -> },
        )
        val port = server.start()
        try {
            val createBody = """{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"phone_create_display","arguments":{"name":"test-vd"}}}"""
            val createBytes = createBody.toByteArray(Charsets.UTF_8)
            val createReply = sendRawHttp(
                port,
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ${server.authToken}\r\n" +
                    "Content-Type: application/json\r\nContent-Length: ${createBytes.size}\r\n\r\n$createBody",
            )
            assertTrue(createReply.statusLine.contains("200"))
            val toolRes = JSONObject(createReply.body).getJSONObject("result")
            assertTrue(toolRes.getBoolean("isError"))
            val errText = toolRes.getJSONArray("content").getJSONObject(0).getString("text")
            assertTrue(errText.contains("Shizuku"))
        } finally {
            server.stop()
        }
    }

    @Test
    fun safetyGateTargetedVsAmbientKeywordsAvoidBilibiliFalsePositives() {
        val bilibiliSearchXml = """
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
            <hierarchy rotation="0">
              <node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="tv.danmaku.bili" content-desc="" clickable="false" scrollable="false" focused="false" password="false" bounds="[0,0][1080,2400]">
                <node index="0" text="搜索视频、番剧" resource-id="tv.danmaku.bili:id/search_input" class="android.widget.EditText" package="tv.danmaku.bili" content-desc="" clickable="true" scrollable="false" focused="true" password="false" bounds="[80,120][860,210]" />
                <node index="1" text="" resource-id="tv.danmaku.bili:id/clear_history" class="android.widget.ImageView" package="tv.danmaku.bili" content-desc="删除" clickable="true" scrollable="false" focused="false" password="false" bounds="[920,300][1020,380]" />
                <node index="2" text="大会员充值" resource-id="tv.danmaku.bili:id/vip" class="android.widget.TextView" package="tv.danmaku.bili" content-desc="" clickable="true" scrollable="false" focused="false" password="false" bounds="[40,500][300,560]" />
              </node>
            </hierarchy>
        """.trimIndent()

        // 1. Tapping the search input extracts search box as target and leaves unrelated "删除"/"充值" in ambient.
        val (searchTarget, searchAmbient) = RutoUiXmlParser.extractSafetySnippetsFromXml(
            bilibiliSearchXml,
            tapX = 400,
            tapY = 160,
        )
        assertTrue(searchTarget.contains("搜索视频"))
        assertFalse(searchTarget.contains("删除"))
        assertTrue(searchAmbient.contains("删除"))
        assertTrue(searchAmbient.contains("大会员充值"))

        var prompted = false
        lateinit var gate: SafetyGate
        gate = SafetyGate { req ->
            prompted = true
            gate.resolve(req.id, approved = false, reason = "test denied")
        }
        gate.mode = SafetyGate.Mode.AUTO_NON_FINANCIAL

        // Tapping search input in Bilibili MUST auto-allow without false-triggering on ambient "删除"/"充值".
        val tapSearchDecision = gate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "点击 (400, 160)",
            foregroundPackage = "tv.danmaku.bili",
            screenSnippet = searchAmbient,
            targetSnippet = searchTarget,
            timeoutSeconds = 2,
        )
        assertTrue(tapSearchDecision.allowed)
        assertFalse(prompted)

        // 2. Tapping directly ON the "删除" trash icon MUST still trigger SafetyGate!
        val (delTarget, delAmbient) = RutoUiXmlParser.extractSafetySnippetsFromXml(
            bilibiliSearchXml,
            tapX = 960,
            tapY = 340,
        )
        assertTrue(delTarget.contains("删除"))
        val tapDeleteDecision = gate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "点击 (960, 340)",
            foregroundPackage = "tv.danmaku.bili",
            screenSnippet = delAmbient,
            targetSnippet = delTarget,
            timeoutSeconds = 2,
        )
        assertFalse(tapDeleteDecision.allowed)
        assertTrue(prompted)

        // 3. High-severity ambient checkout screen ("确认付款") MUST still trigger SafetyGate!
        prompted = false
        val checkoutDecision = gate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "点击 (500, 1000)",
            foregroundPackage = "tv.danmaku.bili",
            screenSnippet = "订单总额 ¥25 确认付款",
            targetSnippet = "确定",
            timeoutSeconds = 2,
        )
        assertFalse(checkoutDecision.allowed)
        assertTrue(prompted)
    }

    @Test
    fun bugAuditRegressionInvariants() {
        // 1. Symlink-safe recursive delete MUST NOT delete files inside symlink targets.
        val outer = Files.createTempDirectory("agy-symlink-safe-test").toFile()
        val externalDir = File(outer, "external_storage").apply { mkdirs() }
        val preciousFile = File(externalDir, "photo.jpg").apply { writeText("keep-me") }
        val runtimeDir = File(outer, "runtime").apply { mkdirs() }
        val innerFile = File(runtimeDir, "temp.txt").apply { writeText("delete-me") }
        val symlink = File(runtimeDir, "手机存储").toPath()
        Files.createSymbolicLink(symlink, externalDir.toPath())
        try {
            AgyInstaller.deleteRecursivelyNoFollow(runtimeDir)
            assertFalse(runtimeDir.exists())
            assertFalse(innerFile.exists())
            assertTrue(externalDir.isDirectory)
            assertTrue(preciousFile.isFile)
            assertEquals("keep-me", preciousFile.readText())
        } finally {
            AgyInstaller.deleteRecursivelyNoFollow(outer)
        }

        // 2. Strict loopback Origin validation blocks prefix-spoofed domains.
        assertTrue(PhoneMcpServer.isAllowedOrigin(null))
        assertTrue(PhoneMcpServer.isAllowedOrigin("http://127.0.0.1:45678"))
        assertTrue(PhoneMcpServer.isAllowedOrigin("http://localhost"))
        assertTrue(PhoneMcpServer.isAllowedOrigin("http://[::1]:9000"))
        assertFalse(PhoneMcpServer.isAllowedOrigin("http://localhost.evil.com"))
        assertFalse(PhoneMcpServer.isAllowedOrigin("http://127.0.0.1.attacker.test"))
        assertFalse(PhoneMcpServer.isAllowedOrigin("http://localhost@evil.com"))
        assertFalse(PhoneMcpServer.isAllowedOrigin("https://localhost"))

        // 3. dumpsys window displays `Display: mDisplayId=<N>` parsing works for virtual displays.
        val windowDisplaysDump = """
            WINDOW MANAGER DISPLAY CONTENTS (dumpsys window displays)
              Display: mDisplayId=0 (organized)
                mCurrentFocus=Window{111 u0 io.github.kailian5922.agy_go/io.github.kailian5922.agy_go.MainActivity}
              Display: mDisplayId=3 (organized)
                mCurrentFocus=Window{222 u0 tv.danmaku.bili/tv.danmaku.bili.MainActivityV2}
        """.trimIndent()
        assertEquals(
            "io.github.kailian5922.agy_go",
            RutoUiXmlParser.parseForegroundPackageForDisplay(windowDisplaysDump, 0),
        )
        assertEquals(
            "tv.danmaku.bili",
            RutoUiXmlParser.parseForegroundPackageForDisplay(windowDisplaysDump, 3),
        )

        // 4. High-severity payment & password nodes past node #48 are still captured in ambient snippet.
        val manyNodesXml = buildString {
            append("""<?xml version="1.0" encoding="UTF-8"?><hierarchy rotation="0">""")
            for (i in 0 until 60) {
                append("""<node index="$i" text="普通列表项 $i" content-desc="" class="android.widget.TextView" package="com.demo.shop" clickable="false" scrollable="false" focused="false" password="false" bounds="[0,${i * 20}][1000,${i * 20 + 18}]" />""")
            }
            append("""<node index="60" text="确认付款" content-desc="" class="android.widget.Button" package="com.demo.shop" clickable="true" scrollable="false" focused="false" password="false" bounds="[100,2100][900,2220]" />""")
            append("""<node index="61" text="" content-desc="" class="android.widget.EditText" package="com.demo.shop" clickable="true" scrollable="false" focused="false" password="true" bounds="[100,1900][900,2000]" />""")
            append("</hierarchy>")
        }
        val (_, ambient) = RutoUiXmlParser.extractSafetySnippetsFromXml(manyNodesXml, tapX = 50, tapY = 5)
        assertTrue(ambient.contains("确认付款"))
        assertTrue(ambient.contains("password"))

        // 5. SafetyGate invokes onApprovalFinished even when an approval times out.
        var finishedId: String? = null
        var requestedId: String? = null
        val timeoutGate = SafetyGate(
            onApprovalRequested = { req -> requestedId = req.id },
            onApprovalFinished = { id -> finishedId = id },
        ).apply { mode = SafetyGate.Mode.CONFIRM_ALL }
        val timedOut = timeoutGate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "点击测试",
            foregroundPackage = "com.example.app",
            timeoutSeconds = 1,
        )
        assertFalse(timedOut.allowed)
        assertTrue(requestedId != null)
        assertEquals(requestedId, finishedId)
    }
}
