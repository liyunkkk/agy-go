package io.github.kailian5922.agy_go

import io.github.kailian5922.agy_go.phone.RutoUiXmlParser
import io.github.kailian5922.agy_go.phone.SafetyGate
import io.github.kailian5922.agy_go.runtime.ProcessReaper
import io.github.kailian5922.agy_go.runtime.ScheduledTaskRunner
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicReference

class DshGoParityTest {

    @Test
    fun processReaperParsesProcStatWithSpacesAndParens() {
        val line = "1234 (appine (v1.4) worker) S 999 1234 999 0 -1 4194304"
        assertEquals(999, ProcessReaper.parseProcStatParentPid(line))
        assertNull(ProcessReaper.parseProcStatParentPid("malformed"))
    }

    @Test
    fun processReaperCollectsDescendantsLeavesFirstWithoutLoops() {
        val parentByPid = mapOf(
            200 to 100,
            201 to 100,
            300 to 200,
            301 to 200,
            400 to 300,
            // Cycle guard
            900 to 901,
            901 to 900,
        )
        val descendants = ProcessReaper.collectDescendantPids(100, parentByPid)
        assertEquals(setOf(200, 201, 300, 301, 400), descendants.toSet())
        // Deepest child 400 must appear before its parent 300, which appears before 200.
        assertTrue(descendants.indexOf(400) < descendants.indexOf(300))
        assertTrue(descendants.indexOf(300) < descendants.indexOf(200))
    }

    @Test
    fun scheduledTaskRunnerBuildsPermissionScopedHeadlessArgs() {
        val reviewArgs = ScheduledTaskRunner.buildHeadlessPromptArgs("hello", "request-review")
        assertEquals(listOf("-p", "hello", "--output-format", "text"), reviewArgs)

        val yoloArgs = ScheduledTaskRunner.buildHeadlessPromptArgs("hello", "always-proceed")
        assertEquals(
            listOf("-p", "hello", "--output-format", "text", "--dangerously-skip-permissions"),
            yoloArgs,
        )
    }

    @Test
    fun scheduledTaskRunnerComputesRecurringAndOneShotTriggers() {
        val now = 1_765_600_000_000L
        assertNull(ScheduledTaskRunner.computeNextTriggerMs("once", now, 9, 0, 1, 6))

        val intervalNext = ScheduledTaskRunner.computeNextTriggerMs("intervalHours", now, 9, 0, 1, 3)
        assertEquals(now + 3 * 3_600_000L, intervalNext)

        val dailyNext = ScheduledTaskRunner.computeNextTriggerMs("daily", now, 9, 30, 1, 6)
        assertNotNull(dailyNext)
        assertTrue(dailyNext!! > now)

        val weeklyNext = ScheduledTaskRunner.computeNextTriggerMs("weekly", now, 8, 0, 1, 6)
        assertNotNull(weeklyNext)
        assertTrue(weeklyNext!! > now)
    }

    @Test
    fun safetyGatePerAppRulesRespectDenyAllowAskAndUnbypassableProtectedFloor() {
        val lastPrompt = AtomicReference<SafetyGate.ApprovalPrompt?>(null)
        lateinit var gate: SafetyGate
        gate = SafetyGate(
            onApprovalRequested = { prompt ->
                lastPrompt.set(prompt)
                gate.resolve(prompt.id, approved = false, reason = "test rejected")
            },
            onApprovalFinished = null,
        )

        // 1. ALWAYS_DENY blocks immediately without even prompting.
        gate.mode = SafetyGate.Mode.AUTO_NON_FINANCIAL
        gate.setAppRule("com.example.secret", SafetyGate.AppRule.ALWAYS_DENY)
        val denyRes = gate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "Tap button",
            foregroundPackage = "com.example.secret",
            timeoutSeconds = 2,
        )
        assertFalse(denyRes.allowed)
        assertNull(lastPrompt.get())

        // 2. ALLOW_NON_SENSITIVE auto-allows normal non-sensitive actions even in CONFIRM_ALL mode.
        gate.mode = SafetyGate.Mode.CONFIRM_ALL
        gate.setAppRule("tv.danmaku.bili", SafetyGate.AppRule.ALLOW_NON_SENSITIVE)
        val allowRes = gate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "Tap play video",
            foregroundPackage = "tv.danmaku.bili",
            timeoutSeconds = 2,
        )
        assertTrue(allowRes.allowed)
        assertNull(lastPrompt.get())

        // 3. ALWAYS_ASK forces prompt even in AUTO_NON_FINANCIAL mode.
        gate.mode = SafetyGate.Mode.AUTO_NON_FINANCIAL
        gate.setAppRule("com.example.notes", SafetyGate.AppRule.ALWAYS_ASK)
        val askRes = gate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "Tap note",
            foregroundPackage = "com.example.notes",
            timeoutSeconds = 2,
        )
        assertFalse(askRes.allowed)
        assertNotNull(lastPrompt.get())
        lastPrompt.set(null)

        // 4. CRITICAL INVARIANT: ALLOW_NON_SENSITIVE can NEVER bypass protected banking/payment apps!
        gate.setAppRule("com.eg.android.alipaygphone", SafetyGate.AppRule.ALLOW_NON_SENSITIVE)
        val protectedRes = gate.evaluateAndAwait(
            tool = "phone_screenshot",
            isMutating = false,
            summary = "Read screen",
            foregroundPackage = "com.eg.android.alipaygphone",
            timeoutSeconds = 2,
        )
        assertFalse(protectedRes.allowed)
        assertEquals("protected", lastPrompt.get()?.riskLevel)
        lastPrompt.set(null)

        // 5. CRITICAL INVARIANT: ALLOW_NON_SENSITIVE can NEVER bypass sensitive keywords!
        val sensitiveRes = gate.evaluateAndAwait(
            tool = "phone_tap",
            isMutating = true,
            summary = "点击确认付款",
            foregroundPackage = "tv.danmaku.bili",
            timeoutSeconds = 2,
        )
        assertFalse(sensitiveRes.allowed)
        assertEquals("sensitive", lastPrompt.get()?.riskLevel)
    }

    @Test
    fun rutoUiXmlSerializerRoundTripsVirtualDisplayChromeNodesWithControlChars() {
        val sb = StringBuilder()
        sb.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<hierarchy rotation=\"0\">\n")
        RutoUiXmlParser.appendNodeXml(
            out = sb,
            packageName = "com.chrome.beta",
            className = "android.widget.EditText",
            text = "Debian 13 \"trixie\" & <release>\u0007\u0000",
            contentDesc = "Search or type URL",
            resourceId = "com.chrome.beta:id/url_bar",
            left = 40,
            top = 80,
            right = 1000,
            bottom = 180,
            clickable = true,
            scrollable = false,
            focused = true,
            checkable = false,
            editable = true,
            password = false,
        )
        RutoUiXmlParser.appendNodeXml(
            out = sb,
            packageName = "com.chrome.beta",
            className = "android.widget.EditText",
            text = "secret123",
            contentDesc = "",
            resourceId = "com.chrome.beta:id/pwd",
            left = 40,
            top = 220,
            right = 1000,
            bottom = 320,
            clickable = true,
            scrollable = false,
            focused = false,
            checkable = false,
            editable = true,
            password = true,
        )
        sb.append("</hierarchy>\n")

        val parsed = RutoUiXmlParser.parseUiHierarchyXml(
            xml = sb.toString(),
            displayId = 6,
            width = 1080,
            height = 2400,
        )
        assertEquals("com.chrome.beta", parsed.getString("package"))
        assertEquals(6, parsed.getInt("displayId"))
        assertEquals(2, parsed.getInt("nodeCount"))
        val nodes = parsed.getJSONArray("nodes")
        val first = nodes.getJSONObject(0)
        assertEquals("Debian 13 \"trixie\" & <release>", first.getString("text"))
        assertEquals("url_bar", first.getString("id"))
        assertTrue(first.getBoolean("editable"))
        val second = nodes.getJSONObject(1)
        assertEquals("[REDACTED]", second.getString("text"))
        assertTrue(second.getBoolean("password"))

        val (targetSnip, _) = RutoUiXmlParser.extractSafetySnippetsFromXml(
            xml = sb.toString(),
            tapX = 200,
            tapY = 260,
        )
        assertTrue(targetSnip.contains("password"))
    }

    @Test
    fun launcherIconNormalizationAndAliasesCoverAllSixIcons() {
        val aliases = io.github.kailian5922.agy_go.system.SystemPlugin.LAUNCHER_ALIASES
        assertEquals(
            setOf(
                "default",
                "mallow",
                "gradient_dark",
                "gradient_light",
                "zenith_dark",
                "zenith_light",
            ),
            aliases.keys,
        )
        // Legacy component names preserved for seamless in-place upgrades.
        assertEquals(".LauncherAurora", aliases["gradient_dark"])
        assertEquals(".LauncherObsidian", aliases["zenith_dark"])
        assertEquals(".LauncherPet", aliases["mallow"])

        assertEquals(
            "gradient_dark",
            io.github.kailian5922.agy_go.system.SystemPlugin.normalizeLauncherIconId("aurora"),
        )
        assertEquals(
            "zenith_dark",
            io.github.kailian5922.agy_go.system.SystemPlugin.normalizeLauncherIconId("OBSIDIAN"),
        )
        assertEquals(
            "mallow",
            io.github.kailian5922.agy_go.system.SystemPlugin.normalizeLauncherIconId(" pet "),
        )
        assertEquals(
            "zenith_light",
            io.github.kailian5922.agy_go.system.SystemPlugin.normalizeLauncherIconId("zenith_light"),
        )
        assertNull(
            io.github.kailian5922.agy_go.system.SystemPlugin.normalizeLauncherIconId("aurum_dark"),
        )
    }

    @Test
    fun runtimeControllerValidatesPluginArgsAndTranslatesContainerPaths() {
        val valid = io.github.kailian5922.agy_go.runtime.RuntimeController.validatePluginCommandArgs(
            listOf("  INSTALL ", "firebase@antigravity-plugins-official"),
        )
        assertEquals(listOf("install", "firebase@antigravity-plugins-official"), valid)

        val rejected = runCatching {
            io.github.kailian5922.agy_go.runtime.RuntimeController.validatePluginCommandArgs(
                listOf("exec", "rm -rf /"),
            )
        }
        assertTrue(rejected.isFailure)

        val rejectedControl = runCatching {
            io.github.kailian5922.agy_go.runtime.RuntimeController.validatePluginCommandArgs(
                listOf("install", "foo\nbar"),
            )
        }
        assertTrue(rejectedControl.isFailure)

        assertEquals(
            "/root/workspace/my-plugin",
            io.github.kailian5922.agy_go.runtime.RuntimeController.translatePluginArgForBackend(
                arg = "/data/user/0/io.github.kailian5922.agy_go/files/home/workspace/my-plugin",
                homePath = "/data/user/0/io.github.kailian5922.agy_go/files/home",
                isLinuxContainer = true,
            ),
        )
        assertEquals(
            "/root/.gemini/config/plugins/demo",
            io.github.kailian5922.agy_go.runtime.RuntimeController.translatePluginArgForBackend(
                arg = "~/.gemini/config/plugins/demo",
                homePath = "/data/user/0/pkg/files/home",
                isLinuxContainer = true,
            ),
        )
        assertEquals(
            "https://github.com/google-gemini/gemini-skills",
            io.github.kailian5922.agy_go.runtime.RuntimeController.translatePluginArgForBackend(
                arg = "https://github.com/google-gemini/gemini-skills",
                homePath = "/data/user/0/pkg/files/home",
                isLinuxContainer = true,
            ),
        )
    }

    @Test
    fun rutoUiXmlParserSurfacesDiagnosticsOnEmptyOrMalformedXml() {
        val emptyWithDiag = RutoUiXmlParser.parseUiHierarchyXml(
            xml = "",
            displayId = 7,
            width = 1080,
            height = 2400,
            fallbackPackage = "com.android.settings",
            diagnostic = "sdk=35,uid=2000 | uiAuto=fresh(Looper) | pass[allDisplays={0:2w},roots=0]",
        )
        assertEquals(0, emptyWithDiag.getInt("nodeCount"))
        assertEquals("com.android.settings", emptyWithDiag.getString("package"))
        assertTrue(emptyWithDiag.getString("diagnostics").contains("allDisplays={0:2w}"))

        val malformed = RutoUiXmlParser.parseUiHierarchyXml(
            xml = "<hierarchy><node broken",
            displayId = 0,
            diagnostic = "uiautomator(exit=1,stderr=ERROR: could not get idle state.)",
        )
        assertEquals(0, malformed.getInt("nodeCount"))
        val diagText = malformed.getString("diagnostics")
        assertTrue(diagText.contains("could not get idle state"))
        assertTrue(diagText.contains("xmlParseErr="))

        val okXml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <hierarchy rotation="0">
              <node package="com.android.settings" class="android.widget.TextView" text="WLAN" content-desc="" resource-id="title" clickable="true" scrollable="false" focused="false" checkable="false" editable="false" password="false" bounds="[0,100][500,220]"/>
            </hierarchy>
        """.trimIndent()
        val okParsed = RutoUiXmlParser.parseUiHierarchyXml(
            xml = okXml,
            displayId = 7,
            diagnostic = "stale diagnostic should be omitted when nodes exist",
        )
        assertEquals(1, okParsed.getInt("nodeCount"))
        assertFalse(okParsed.has("diagnostics"))
    }
}



