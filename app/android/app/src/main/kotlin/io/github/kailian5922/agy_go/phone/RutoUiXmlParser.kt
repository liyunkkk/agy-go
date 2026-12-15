package io.github.kailian5922.agy_go.phone

import org.json.JSONArray
import org.json.JSONObject
import org.w3c.dom.Element
import org.xml.sax.InputSource
import java.io.StringReader
import javax.xml.parsers.DocumentBuilderFactory
import kotlin.math.pow

/**
 * Pure-Kotlin parsing, fuzzy app resolution, and coordinate math helpers adapted from
 * iamr0s/Ruto-GLM (Apache-2.0) for Shizuku-backed phone control and unit testability.
 */
object RutoUiXmlParser {
    private val BOUNDS_REGEX = Regex("""\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]""")
    private val DISPLAY_HEADER_REGEX = Regex("""(?i)\bDisplay(?:\s+#|:\s*mDisplayId=)(\d+)\b""")
    private val DISPLAY_SECTION_SPLIT_REGEX = Regex("""(?=(?i)\bDisplay(?:\s+#|:\s*mDisplayId=)\d+\b)""")
    private val RESUMED_ACTIVITY_REGEX = Regex(
        """(?:topResumedActivity|mResumedActivity|ResumedActivity|mFocusedApp|mCurrentFocus)[^\n]*?\s([a-zA-Z0-9_.]+)/[a-zA-Z0-9_.$]+""",
    )

    data class InstalledAppEntry(
        val packageName: String,
        val label: String,
    )

    /**
     * Weighted fuzzy app matcher adapted from Ruto-GLM `ActivityManagerService.startLabel`:
     * exact package > exact label > label startsWith > label contains > package contains,
     * tie-broken by shorter label length.
     */
    fun matchInstalledApp(query: String, apps: List<InstalledAppEntry>): InstalledAppEntry? {
        val q = query.trim()
        if (q.isEmpty()) return null
        return apps.asSequence()
            .mapNotNull { app ->
                val weight = when {
                    app.packageName.equals(q, ignoreCase = true) -> 1
                    app.label.equals(q, ignoreCase = true) -> 2
                    app.label.startsWith(q, ignoreCase = true) -> 3
                    app.label.contains(q, ignoreCase = true) -> 4
                    app.packageName.contains(q, ignoreCase = true) -> 5
                    else -> null
                }
                if (weight != null) Triple(app, app.label.length, weight) else null
            }
            .sortedWith(compareBy({ it.third }, { it.second }))
            .firstOrNull()
            ?.first
    }

    /**
     * Resolves raw pixel coordinates or 0..1000 AutoGLM/Ruto normalized coordinates against a
     * display's logical dimension.
     */
    fun resolveCoordinate(value: Float, logicalSize: Int, normalized: Boolean): Float {
        if (!value.isFinite()) return Float.NaN
        if (!normalized) return value
        if (logicalSize <= 0) return value
        return (value.coerceIn(0f, 1000f) / 1000f) * logicalSize.toFloat()
    }

    /** Ruto-GLM smooth cubic ease-in-out curve `3x^2 - 2x^3` used for natural swipe trajectories. */
    fun cubicEase(t: Double, k: Double = 1.0): Double {
        val x = t.coerceIn(0.0, 1.0)
        return 3.0 * x.pow(2.0 * k) - 2.0 * x.pow(3.0 * k)
    }

    /**
     * Maps human-readable key names or integer keycodes into Android `KeyEvent.KEYCODE_*` ints.
     * Returns null when unrecognized.
     */
    fun resolveKeyCode(rawKey: String): Int? {
        val key = rawKey.trim().lowercase()
        if (key.isEmpty()) return null
        key.toIntOrNull()?.let { code ->
            if (code in 1..400) return code
        }
        return when (key) {
            "back" -> 4          // KEYCODE_BACK
            "home" -> 3          // KEYCODE_HOME
            "recents", "app_switch", "overview" -> 187 // KEYCODE_APP_SWITCH
            "enter", "return" -> 66 // KEYCODE_ENTER
            "delete", "del", "backspace" -> 67 // KEYCODE_DEL
            "tab" -> 61          // KEYCODE_TAB
            "escape", "esc" -> 111 // KEYCODE_ESCAPE
            "space" -> 62        // KEYCODE_SPACE
            "volume_up" -> 24    // KEYCODE_VOLUME_UP
            "volume_down" -> 25  // KEYCODE_VOLUME_DOWN
            "power" -> 26        // KEYCODE_POWER
            "menu" -> 82         // KEYCODE_MENU
            "search" -> 84       // KEYCODE_SEARCH
            "dpad_up", "up" -> 19
            "dpad_down", "down" -> 20
            "dpad_left", "left" -> 21
            "dpad_right", "right" -> 22
            "dpad_center" -> 23
            else -> null
        }
    }

    /**
     * Parses `dumpsys activity activities` or `dumpsys window displays` output to extract the
     * resumed/focused app package for a specific `displayId`.
     */
    fun parseForegroundPackageForDisplay(dumpsysOutput: String, displayId: Int): String? {
        if (dumpsysOutput.isBlank()) return null
        val sections = dumpsysOutput.split(DISPLAY_SECTION_SPLIT_REGEX)
        for (section in sections) {
            val header = DISPLAY_HEADER_REGEX.find(section) ?: continue
            val sectionDisplayId = header.groupValues[1].toIntOrNull() ?: continue
            if (sectionDisplayId != displayId) continue
            val match = RESUMED_ACTIVITY_REGEX.find(section)
            if (match != null) {
                val pkg = match.groupValues[1].trim()
                if (pkg.isNotEmpty()) return pkg
            }
        }
        if (displayId == 0) {
            val fallback = RESUMED_ACTIVITY_REGEX.find(dumpsysOutput)
            if (fallback != null) {
                val pkg = fallback.groupValues[1].trim()
                if (pkg.isNotEmpty()) return pkg
            }
        }
        return null
    }

    private fun parseNodeElements(xml: String): List<Element> {
        val factory = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = false
            isValidating = false
            isExpandEntityReferences = false
            for ((feature, value) in listOf(
                "http://apache.org/xml/features/disallow-doctype-decl" to true,
                "http://xml.org/sax/features/external-general-entities" to false,
                "http://xml.org/sax/features/external-parameter-entities" to false,
            )) {
                try {
                    setFeature(feature, value)
                } catch (_: Throwable) {
                    // Android's lightweight XML parser may not recognize Xerces feature URIs.
                }
            }
        }
        val doc = factory.newDocumentBuilder().parse(InputSource(StringReader(xml)))
        val nodeList = doc.getElementsByTagName("node")
        val out = ArrayList<Element>(nodeList.length)
        for (i in 0 until nodeList.length) {
            val el = nodeList.item(i) as? Element ?: continue
            out.add(el)
        }
        return out
    }

    /**
     * Parses `uiautomator dump` XML into the compact AGY Go screen-tree JSON schema used by
     * `phone_get_screen` (redacting any `password="true"` field).
     */
    fun parseUiHierarchyXml(
        xml: String,
        displayId: Int = 0,
        width: Int = 0,
        height: Int = 0,
        fallbackPackage: String? = null,
        maxNodes: Int = 140,
        diagnostic: String? = null,
    ): JSONObject {
        val result = JSONObject()
        val nodes = JSONArray()
        var detectedPkg: String? = null
        var parseError: String? = null

        if (xml.isNotBlank()) {
            try {
                for (el in parseNodeElements(xml)) {
                    if (nodes.length() >= maxNodes) break
                    val pkg = el.getAttribute("package").orEmpty().trim()
                    if (detectedPkg == null && pkg.isNotEmpty() && pkg != "com.android.systemui") {
                        detectedPkg = pkg
                    }
                    val isPwd = el.getAttribute("password") == "true"
                    val text = if (isPwd) "[REDACTED]" else el.getAttribute("text").orEmpty().trim()
                    val desc = el.getAttribute("content-desc").orEmpty().trim()
                    val resId = el.getAttribute("resource-id").orEmpty().substringAfterLast('/')
                    val cls = el.getAttribute("class").orEmpty().substringAfterLast('.').ifEmpty { "View" }
                    val clickable = el.getAttribute("clickable") == "true"
                    val scrollable = el.getAttribute("scrollable") == "true"
                    val focused = el.getAttribute("focused") == "true"
                    val checkable = el.getAttribute("checkable") == "true"
                    val editable = cls.contains("EditText", ignoreCase = true) ||
                        el.getAttribute("editable") == "true"
                    val interactive = clickable || editable || checkable || scrollable

                    val boundsStr = el.getAttribute("bounds").orEmpty()
                    val m = BOUNDS_REGEX.find(boundsStr)
                    if (m != null && (text.isNotEmpty() || desc.isNotEmpty() || interactive)) {
                        val left = m.groupValues[1].toInt()
                        val top = m.groupValues[2].toInt()
                        val right = m.groupValues[3].toInt()
                        val bottom = m.groupValues[4].toInt()
                        if (right > left && bottom > top) {
                            val obj = JSONObject()
                            obj.put("i", nodes.length())
                            if (text.isNotEmpty()) obj.put("text", text.take(120))
                            if (desc.isNotEmpty()) obj.put("desc", desc.take(120))
                            if (resId.isNotEmpty()) obj.put("id", resId)
                            obj.put("cls", cls)
                            obj.put("cx", (left + right) / 2)
                            obj.put("cy", (top + bottom) / 2)
                            obj.put("bounds", JSONArray(listOf(left, top, right, bottom)))
                            if (clickable) obj.put("clickable", true)
                            if (editable) obj.put("editable", true)
                            if (scrollable) obj.put("scrollable", true)
                            if (focused) obj.put("focused", true)
                            if (isPwd) obj.put("password", true)
                            nodes.put(obj)
                        }
                    }
                }
            } catch (t: Throwable) {
                parseError = "xmlParseErr=${t.javaClass.simpleName}:${t.message}"
            }
        }

        result.put("package", detectedPkg ?: fallbackPackage ?: "unknown")
        result.put("displayId", displayId)
        if (width > 0) result.put("width", width)
        if (height > 0) result.put("height", height)
        result.put("backend", "shizuku")
        result.put("nodeCount", nodes.length())
        result.put("nodes", nodes)
        val combinedDiag = listOfNotNull(
            diagnostic?.trim()?.takeIf { it.isNotEmpty() },
            parseError,
        ).joinToString(" | ")
        if (combinedDiag.isNotEmpty() && (nodes.length() == 0 || parseError != null)) {
            result.put("diagnostics", combinedDiag)
        }
        return result
    }

    /** Extracts a compact safety text snippet from parsed UI XML for SafetyGate keyword checks. */
    fun extractSafetySnippetFromXml(xml: String, tapX: Int? = null, tapY: Int? = null): String {
        val (target, ambient) = extractSafetySnippetsFromXml(xml, tapX, tapY)
        return when {
            target.isNotEmpty() && ambient.isNotEmpty() -> "$target $ambient".take(2048)
            target.isNotEmpty() -> target
            else -> ambient
        }
    }

    /**
     * Extracts `(targetSnippet, ambientSnippet)` from UI XML so SafetyGate can apply strict
     * keyword matching on the directly targeted/focused element while applying high-severity
     * confirmation matching to unrelated elements elsewhere on the screen.
     */
    fun extractSafetySnippetsFromXml(
        xml: String,
        tapX: Int? = null,
        tapY: Int? = null,
    ): Pair<String, String> {
        if (xml.isBlank()) return "" to ""
        val targetPriority = ArrayList<String>(4)
        val targetParts = ArrayList<String>(12)
        val ambientPriority = ArrayList<String>(8)
        val ambientParts = ArrayList<String>(48)
        try {
            for (el in parseNodeElements(xml)) {
                val isPwd = el.getAttribute("password") == "true"
                val isFocused = el.getAttribute("focused") == "true"
                val boundsStr = el.getAttribute("bounds").orEmpty()
                val m = if (tapX != null && tapY != null) BOUNDS_REGEX.find(boundsStr) else null
                val hit = m != null &&
                    tapX!! >= m.groupValues[1].toInt() && tapX <= m.groupValues[3].toInt() &&
                    tapY!! >= m.groupValues[2].toInt() && tapY <= m.groupValues[4].toInt()
                val isTarget = hit || (tapX == null && isFocused)

                if (isPwd) {
                    if (isTarget) {
                        if ("password" !in targetPriority) targetPriority.add("password")
                    } else if ("password" !in ambientPriority) {
                        ambientPriority.add("password")
                    }
                    continue
                }
                val text = el.getAttribute("text").orEmpty().trim()
                val desc = el.getAttribute("content-desc").orEmpty().trim()
                if (text.isNotEmpty() || desc.isNotEmpty()) {
                    val combined = if (text.isNotEmpty() && desc.isNotEmpty() && text != desc) {
                        "$text $desc"
                    } else {
                        text.ifEmpty { desc }
                    }.take(80)
                    if (isTarget) {
                        if (SafetyGate.findSensitiveKeyword(combined) != null && targetPriority.size < 8) {
                            targetPriority.add(combined)
                        } else if (targetParts.size < 12) {
                            targetParts.add(combined)
                        }
                    } else if (SafetyGate.findHighSeverityScreenKeyword(combined) != null) {
                        if (ambientPriority.size < 12) ambientPriority.add(combined)
                    } else if (ambientParts.size < 48) {
                        ambientParts.add(combined)
                    }
                }
            }
        } catch (_: Throwable) {}
        val targetOut = (targetPriority + targetParts).joinToString(" ").take(512)
        val ambientOut = (ambientPriority + ambientParts).joinToString(" ").take(2048)
        return targetOut to ambientOut
    }

    /**
     * Escapes an XML attribute value while stripping illegal XML 1.0 control characters
     * (commonly emitted by web/Chromium DOM nodes) so [DocumentBuilderFactory] never fails.
     */
    fun escapeXmlAttr(raw: String?): String {
        if (raw.isNullOrEmpty()) return ""
        val sb = StringBuilder(raw.length + 8)
        var i = 0
        while (i < raw.length) {
            val ch = raw[i]
            when {
                ch == '&' -> sb.append("&amp;")
                ch == '<' -> sb.append("&lt;")
                ch == '>' -> sb.append("&gt;")
                ch == '"' -> sb.append("&quot;")
                ch == '\'' -> sb.append("&apos;")
                ch == '\t' || ch == '\n' || ch == '\r' -> sb.append(' ')
                ch.code < 0x20 || ch == '\uFFFE' || ch == '\uFFFF' -> {
                    // Strip invalid XML 1.0 control/non-character code points.
                }
                Character.isHighSurrogate(ch) -> {
                    if (i + 1 < raw.length && Character.isLowSurrogate(raw[i + 1])) {
                        sb.append(ch)
                        sb.append(raw[i + 1])
                        i++
                    }
                }
                Character.isLowSurrogate(ch) -> {
                    // Strip lone low surrogate.
                }
                else -> sb.append(ch)
            }
            i++
        }
        return sb.toString()
    }

    /** Appends a single self-closing `<node .../>` matching `uiautomator dump` XML schema. */
    fun appendNodeXml(
        out: StringBuilder,
        packageName: String,
        className: String,
        text: String,
        contentDesc: String,
        resourceId: String,
        left: Int,
        top: Int,
        right: Int,
        bottom: Int,
        clickable: Boolean,
        scrollable: Boolean,
        focused: Boolean,
        checkable: Boolean,
        editable: Boolean,
        password: Boolean,
    ) {
        out.append("<node package=\"").append(escapeXmlAttr(packageName))
            .append("\" class=\"").append(escapeXmlAttr(className))
            .append("\" text=\"").append(escapeXmlAttr(text))
            .append("\" content-desc=\"").append(escapeXmlAttr(contentDesc))
            .append("\" resource-id=\"").append(escapeXmlAttr(resourceId))
            .append("\" clickable=\"").append(clickable)
            .append("\" scrollable=\"").append(scrollable)
            .append("\" focused=\"").append(focused)
            .append("\" checkable=\"").append(checkable)
            .append("\" editable=\"").append(editable)
            .append("\" password=\"").append(password)
            .append("\" bounds=\"[").append(left).append(',').append(top)
            .append("][").append(right).append(',').append(bottom)
            .append("]\"/>\n")
    }
}

