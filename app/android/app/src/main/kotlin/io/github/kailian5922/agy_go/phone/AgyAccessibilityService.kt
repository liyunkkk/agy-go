package io.github.kailian5922.agy_go.phone

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.app.AppOpsManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.provider.Settings
import android.util.Base64
import android.view.Display
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Android AccessibilityService backing AGY Go's MCP phone-control tools and optional
 * TYPE_ACCESSIBILITY_OVERLAY floating input bar.
 * Only performs actions when invoked by PhoneMcpServer after SafetyGate approval.
 */
class AgyAccessibilityService : AccessibilityService() {

    private val screenshotExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "agy-a11y-shot").apply { isDaemon = true }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        notifyStateChanged()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        if (event.eventType != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) return
        val pkg = event.packageName?.toString()
        if (!pkg.isNullOrBlank() && pkg != "com.android.systemui" && pkg != packageName) {
            lastForegroundPackage = pkg
        }
    }

    override fun onInterrupt() {}

    override fun onUnbind(intent: Intent?): Boolean {
        if (instance === this) {
            instance = null
            notifyStateChanged()
        }
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        if (instance === this) {
            instance = null
            notifyStateChanged()
        }
        screenshotExecutor.shutdownNow()
        super.onDestroy()
    }

    /** Context suitable for attaching a TYPE_ACCESSIBILITY_OVERLAY floating window. */
    fun overlayWindowContext(): Context {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val dm = getSystemService(DisplayManager::class.java)
                val display = dm?.getDisplay(Display.DEFAULT_DISPLAY)
                if (display != null) {
                    return createDisplayContext(display)
                        .createWindowContext(WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY, null)
                }
            } catch (_: Throwable) {}
        }
        return this
    }

    fun foregroundPackage(displayId: Int = Display.DEFAULT_DISPLAY): String? {
        if (displayId != Display.DEFAULT_DISPLAY) {
            val roots = collectRootsForDisplay(displayId)
            try {
                for (r in roots) {
                    val pkg = r.packageName?.toString()
                    if (!pkg.isNullOrBlank() && pkg != "com.android.systemui") return pkg
                }
            } finally {
                for (r in roots) safeRecycle(r)
            }
            return null
        }
        val root = rootInActiveWindow
        if (root != null) {
            try {
                val pkg = root.packageName?.toString()
                if (!pkg.isNullOrBlank()) return pkg
            } finally {
                safeRecycle(root)
            }
        }
        return lastForegroundPackage
    }

    /**
     * Collects window roots for [displayId] using API 30+ `windowsOnAllDisplays` (supporting
     * trusted Shizuku virtual displays) with fallback to `rootInActiveWindow` on display 0.
     * Callers MUST recycle every returned [AccessibilityNodeInfo].
     */
    private fun collectRootsForDisplay(displayId: Int): List<AccessibilityNodeInfo> {
        val roots = ArrayList<AccessibilityNodeInfo>(4)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val perDisplay = windowsOnAllDisplays
                val list = perDisplay.get(displayId)
                if (!list.isNullOrEmpty()) {
                    val ordered = list.sortedWith(
                        compareBy<AccessibilityWindowInfo>(
                            {
                                when (it.type) {
                                    AccessibilityWindowInfo.TYPE_APPLICATION -> 0
                                    AccessibilityWindowInfo.TYPE_INPUT_METHOD -> 1
                                    else -> 2
                                }
                            },
                            { -it.layer },
                        ),
                    )
                    for (win in ordered) {
                        val r = try {
                            win.root
                        } catch (_: Throwable) {
                            null
                        }
                        if (r != null) roots.add(r)
                    }
                    for (win in list) {
                        try {
                            @Suppress("DEPRECATION")
                            win.recycle()
                        } catch (_: Throwable) {}
                    }
                }
            } catch (_: Throwable) {}
        }
        if (roots.isEmpty() && displayId == Display.DEFAULT_DISPLAY) {
            rootInActiveWindow?.let { roots.add(it) }
        }
        return roots
    }

    private fun displayBoundsFor(displayId: Int): Rect? {
        return try {
            val dm = getSystemService(DisplayManager::class.java)
            val d = dm?.getDisplay(displayId) ?: return null
            val mode = d.mode
            if (mode != null && mode.physicalWidth > 0 && mode.physicalHeight > 0) {
                Rect(0, 0, mode.physicalWidth, mode.physicalHeight)
            } else {
                @Suppress("DEPRECATION")
                val metrics = android.util.DisplayMetrics().also { d.getRealMetrics(it) }
                if (metrics.widthPixels > 0 && metrics.heightPixels > 0) {
                    Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
                } else {
                    null
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    /** Captures a compact structured snapshot of interactive & visible UI elements on [displayId]. */
    fun readScreenTree(
        displayId: Int = Display.DEFAULT_DISPLAY,
        maxNodes: Int = 140,
    ): JSONObject {
        val result = JSONObject()
        val displayBounds = displayBoundsFor(displayId)
        val relaxVisibility = displayId != Display.DEFAULT_DISPLAY
        var bestNodes = JSONArray()
        var detectedPkg: String? = null

        val maxPasses = if (displayId != Display.DEFAULT_DISPLAY) 2 else 1
        for (pass in 0 until maxPasses) {
            if (pass > 0) {
                try {
                    Thread.sleep(220L)
                } catch (_: InterruptedException) {
                    break
                }
            }
            val roots = collectRootsForDisplay(displayId)
            val passNodes = JSONArray()
            var passPkg: String? = null
            try {
                val visited = IntArray(1)
                for (r in roots) {
                    val p = r.packageName?.toString()
                    if (passPkg == null && !p.isNullOrBlank() && p != "com.android.systemui") {
                        passPkg = p
                    }
                    collectNodes(
                        r,
                        passNodes,
                        maxNodes,
                        depth = 0,
                        visited = visited,
                        relaxVisibility = relaxVisibility,
                        displayBounds = displayBounds,
                    )
                    if (passNodes.length() >= maxNodes) break
                }
                if (passNodes.length() == 0 && !relaxVisibility && roots.isNotEmpty()) {
                    // Some WebView / custom surfaces mark descendants invisibleToUser on first pass.
                    val fallbackVisited = IntArray(1)
                    for (r in roots) {
                        collectNodes(
                            r,
                            passNodes,
                            maxNodes,
                            depth = 0,
                            visited = fallbackVisited,
                            relaxVisibility = true,
                            displayBounds = displayBounds,
                        )
                        if (passNodes.length() >= maxNodes) break
                    }
                }
            } finally {
                for (r in roots) safeRecycle(r)
            }
            if (passPkg != null && detectedPkg == null) detectedPkg = passPkg
            if (passNodes.length() > bestNodes.length()) {
                bestNodes = passNodes
            }
            // Retry once on virtual displays when very few nodes were returned so lazy
            // Chromium / WebView accessibility trees finish bootstrapping.
            if (bestNodes.length() >= 4) break
        }

        val pkg = detectedPkg
            ?: (if (displayId == Display.DEFAULT_DISPLAY) lastForegroundPackage else null)
            ?: "unknown"
        result.put("package", pkg)
        result.put("displayId", displayId)
        result.put("nodeCount", bestNodes.length())
        result.put("nodes", bestNodes)
        return result
    }

    /**
     * Extracts a compact text snippet for SafetyGate keyword evaluation, prioritizing nodes
     * enclosing an optional target coordinate (x, y) and flagging any visible password fields.
     */
    fun readSafetySnippet(tapX: Float? = null, tapY: Float? = null): String {
        val (target, ambient) = readSafetySnippets(Display.DEFAULT_DISPLAY, tapX, tapY)
        return when {
            target.isNotEmpty() && ambient.isNotEmpty() -> "$target $ambient".take(2048)
            target.isNotEmpty() -> target
            else -> ambient
        }
    }

    fun readSafetySnippets(tapX: Float? = null, tapY: Float? = null): Pair<String, String> =
        readSafetySnippets(Display.DEFAULT_DISPLAY, tapX, tapY)

    /**
     * Extracts `(targetSnippet, ambientSnippet)` on [displayId] so SafetyGate checks strict
     * sensitive keywords against the directly tapped/focused control without false-triggering
     * on unrelated icons elsewhere on the screen.
     */
    fun readSafetySnippets(
        displayId: Int,
        tapX: Float? = null,
        tapY: Float? = null,
    ): Pair<String, String> {
        val roots = collectRootsForDisplay(displayId)
        if (roots.isEmpty()) return "" to ""
        val targetPriority = ArrayList<String>(4)
        val targetParts = ArrayList<String>(12)
        val ambientPriority = ArrayList<String>(8)
        val ambientParts = ArrayList<String>(48)
        val visited = IntArray(1)
        val tx = tapX?.toInt()
        val ty = tapY?.toInt()
        val relaxVisibility = displayId != Display.DEFAULT_DISPLAY
        try {
            for (root in roots) {
                collectSafetyTexts(
                    root,
                    targetPriority,
                    targetParts,
                    ambientPriority,
                    ambientParts,
                    depth = 0,
                    visited = visited,
                    tapX = tx,
                    tapY = ty,
                    relaxVisibility = relaxVisibility,
                )
            }
        } finally {
            for (root in roots) safeRecycle(root)
        }
        val targetOut = (targetPriority + targetParts).joinToString(" ").take(512)
        val ambientOut = (ambientPriority + ambientParts).joinToString(" ").take(2048)
        return targetOut to ambientOut
    }

    fun isFocusedNodePassword(): Boolean {
        val root = rootInActiveWindow ?: return false
        var focus: AccessibilityNodeInfo? = null
        try {
            focus = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            return focus?.isPassword == true
        } finally {
            if (focus != null && focus !== root) safeRecycle(focus)
            safeRecycle(root)
        }
    }

    private fun collectSafetyTexts(
        node: AccessibilityNodeInfo,
        targetPriority: MutableList<String>,
        targetOut: MutableList<String>,
        ambientPriority: MutableList<String>,
        ambientOut: MutableList<String>,
        depth: Int,
        visited: IntArray,
        tapX: Int?,
        tapY: Int?,
        relaxVisibility: Boolean = false,
    ) {
        if (depth > MAX_TREE_DEPTH || visited[0] >= MAX_VISITED_NODES) {
            return
        }
        visited[0]++

        if (node.isVisibleToUser || relaxVisibility) {
            var hit = false
            if (tapX != null && tapY != null) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                hit = rect.contains(tapX, tapY)
            }
            val isTarget = hit || (tapX == null && node.isFocused)
            if (node.isPassword) {
                if (isTarget) {
                    if ("password" !in targetPriority) targetPriority.add("password")
                } else if ("password" !in ambientPriority) {
                    ambientPriority.add("password")
                }
            } else {
                val text = node.text?.toString()?.trim().orEmpty()
                val desc = node.contentDescription?.toString()?.trim().orEmpty()
                if (text.isNotEmpty() || desc.isNotEmpty()) {
                    val combined = if (text.isNotEmpty() && desc.isNotEmpty() && text != desc) {
                        "$text $desc"
                    } else {
                        text.ifEmpty { desc }
                    }.take(80)
                    if (isTarget) {
                        if (SafetyGate.findSensitiveKeyword(combined) != null && targetPriority.size < 8) {
                            targetPriority.add(combined)
                        } else if (targetOut.size < 12) {
                            targetOut.add(combined)
                        }
                    } else if (SafetyGate.findHighSeverityScreenKeyword(combined) != null) {
                        if (ambientPriority.size < 12) ambientPriority.add(combined)
                    } else if (ambientOut.size < 48) {
                        ambientOut.add(combined)
                    }
                }
            }
        }

        val count = node.childCount
        for (i in 0 until count) {
            if (visited[0] >= MAX_VISITED_NODES) break
            val child = node.getChild(i) ?: continue
            try {
                collectSafetyTexts(
                    child,
                    targetPriority,
                    targetOut,
                    ambientPriority,
                    ambientOut,
                    depth + 1,
                    visited,
                    tapX,
                    tapY,
                    relaxVisibility,
                )
            } finally {
                safeRecycle(child)
            }
        }
    }

    private fun collectNodes(
        node: AccessibilityNodeInfo,
        out: JSONArray,
        maxNodes: Int,
        depth: Int,
        visited: IntArray,
        relaxVisibility: Boolean = false,
        displayBounds: Rect? = null,
    ) {
        if (out.length() >= maxNodes || depth > MAX_TREE_DEPTH || visited[0] >= MAX_VISITED_NODES) return
        visited[0]++

        val isPwd = node.isPassword
        val text = if (isPwd) "[REDACTED]" else node.text?.toString()?.trim().orEmpty()
        val rawDesc = node.contentDescription?.toString()?.trim().orEmpty()
        val desc = if (rawDesc.isNotEmpty()) {
            rawDesc
        } else if (text.isEmpty() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            node.hintText?.toString()?.trim().orEmpty()
        } else {
            ""
        }
        val resId = node.viewIdResourceName?.substringAfterLast('/').orEmpty()
        val interactive = node.isClickable || node.isEditable || node.isCheckable || node.isScrollable

        if ((node.isVisibleToUser || relaxVisibility) && (text.isNotEmpty() || desc.isNotEmpty() || interactive)) {
            val rect = Rect()
            node.getBoundsInScreen(rect)
            val withinDisplay = displayBounds == null ||
                (rect.right > 0 && rect.bottom > 0 && rect.left < displayBounds.right && rect.top < displayBounds.bottom)
            if (rect.width() > 0 && rect.height() > 0 && withinDisplay) {
                val obj = JSONObject()
                obj.put("i", out.length())
                if (text.isNotEmpty()) obj.put("text", text.take(120))
                if (desc.isNotEmpty()) obj.put("desc", desc.take(120))
                if (resId.isNotEmpty()) obj.put("id", resId)
                obj.put("cls", node.className?.toString()?.substringAfterLast('.') ?: "View")
                obj.put("cx", rect.centerX())
                obj.put("cy", rect.centerY())
                obj.put("bounds", JSONArray(listOf(rect.left, rect.top, rect.right, rect.bottom)))
                if (node.isClickable) obj.put("clickable", true)
                if (node.isEditable) obj.put("editable", true)
                if (node.isScrollable) obj.put("scrollable", true)
                if (node.isFocused) obj.put("focused", true)
                if (isPwd) obj.put("password", true)
                out.put(obj)
            }
        }

        val count = node.childCount
        for (i in 0 until count) {
            if (out.length() >= maxNodes || visited[0] >= MAX_VISITED_NODES) break
            val child = node.getChild(i) ?: continue
            try {
                collectNodes(child, out, maxNodes, depth + 1, visited, relaxVisibility, displayBounds)
            } finally {
                safeRecycle(child)
            }
        }
    }

    fun tap(x: Float, y: Float, durationMs: Long = 60L): Boolean {
        if (!x.isFinite() || !y.isFinite() || x < 0f || y < 0f) return false
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0, durationMs.coerceIn(20L, 2000L))
        return dispatchAndWait(GestureDescription.Builder().addStroke(stroke).build())
    }

    fun swipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long = 320L): Boolean {
        if (!x1.isFinite() || !y1.isFinite() || !x2.isFinite() || !y2.isFinite() ||
            x1 < 0f || y1 < 0f || x2 < 0f || y2 < 0f
        ) {
            return false
        }
        val path = Path().apply {
            moveTo(x1, y1)
            lineTo(x2, y2)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, durationMs.coerceIn(80L, 3000L))
        return dispatchAndWait(GestureDescription.Builder().addStroke(stroke).build())
    }

    fun inputText(text: String): Boolean {
        val root = rootInActiveWindow ?: return false
        var target: AccessibilityNodeInfo? = null
        try {
            target = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                ?: findFirstEditable(root, depth = 0, visited = IntArray(1))
                ?: return false
            if (!target.isFocused) {
                target.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
            }
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
            }
            return target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        } finally {
            if (target != null && target !== root) safeRecycle(target)
            safeRecycle(root)
        }
    }

    fun pressGlobal(actionName: String): Boolean {
        val code = when (actionName.lowercase()) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recents" -> GLOBAL_ACTION_RECENTS
            "notifications" -> GLOBAL_ACTION_NOTIFICATIONS
            "quick_settings" -> GLOBAL_ACTION_QUICK_SETTINGS
            else -> return false
        }
        return performGlobalAction(code)
    }

    fun captureScreenshotJpegBase64(): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        val latch = CountDownLatch(1)
        val out = AtomicReference<String?>(null)
        takeScreenshot(
            Display.DEFAULT_DISPLAY,
            screenshotExecutor,
            object : TakeScreenshotCallback {
                override fun onSuccess(screenshot: ScreenshotResult) {
                    var hw: Bitmap? = null
                    var soft: Bitmap? = null
                    var resized: Bitmap? = null
                    try {
                        val buffer = screenshot.hardwareBuffer
                        try {
                            hw = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
                            soft = hw?.copy(Bitmap.Config.ARGB_8888, false)
                        } finally {
                            try {
                                buffer.close()
                            } catch (_: Throwable) {}
                            hw?.recycle()
                            hw = null
                        }
                        val src = soft
                        if (src != null) {
                            val maxDim = 1080
                            val scale = minOf(1f, maxDim.toFloat() / maxOf(src.width, src.height))
                            resized = if (scale < 1f) {
                                Bitmap.createScaledBitmap(
                                    src,
                                    (src.width * scale).toInt().coerceAtLeast(1),
                                    (src.height * scale).toInt().coerceAtLeast(1),
                                    true,
                                )
                            } else {
                                src
                            }
                            val baos = ByteArrayOutputStream()
                            resized.compress(Bitmap.CompressFormat.JPEG, 72, baos)
                            out.set(Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP))
                        }
                    } catch (_: Throwable) {
                        out.set(null)
                    } finally {
                        if (resized != null && resized !== soft && !resized.isRecycled) {
                            resized.recycle()
                        }
                        if (soft != null && !soft.isRecycled) {
                            soft.recycle()
                        }
                        if (hw != null && !hw.isRecycled) {
                            hw.recycle()
                        }
                        latch.countDown()
                    }
                }

                override fun onFailure(errorCode: Int) {
                    latch.countDown()
                }
            },
        )
        latch.await(6, TimeUnit.SECONDS)
        return out.get()
    }

    private fun findFirstEditable(
        node: AccessibilityNodeInfo,
        depth: Int,
        visited: IntArray,
    ): AccessibilityNodeInfo? {
        if (depth > MAX_TREE_DEPTH || visited[0] >= MAX_VISITED_NODES) return null
        visited[0]++
        if (node.isEditable && node.isVisibleToUser) return node
        val count = node.childCount
        for (i in 0 until count) {
            if (visited[0] >= MAX_VISITED_NODES) break
            val child = node.getChild(i) ?: continue
            val hit = findFirstEditable(child, depth + 1, visited)
            if (hit != null) {
                if (hit !== child) safeRecycle(child)
                return hit
            }
            safeRecycle(child)
        }
        return null
    }

    private fun dispatchAndWait(gesture: GestureDescription): Boolean {
        val latch = CountDownLatch(1)
        val ok = AtomicBoolean(false)
        val started = dispatchGesture(
            gesture,
            object : GestureResultCallback() {
                override fun onCompleted(gestureDescription: GestureDescription?) {
                    ok.set(true)
                    latch.countDown()
                }

                override fun onCancelled(gestureDescription: GestureDescription?) {
                    ok.set(false)
                    latch.countDown()
                }
            },
            null,
        )
        if (!started) return false
        val completed = latch.await(5, TimeUnit.SECONDS)
        return completed && ok.get()
    }

    @Suppress("DEPRECATION")
    private fun safeRecycle(node: AccessibilityNodeInfo?) {
        if (node == null) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            try {
                node.recycle()
            } catch (_: Throwable) {}
        }
    }

    companion object {
        private const val MAX_TREE_DEPTH = 40
        private const val MAX_VISITED_NODES = 1500
        const val RESTRICTED_GUARDED = "guarded"
        const val RESTRICTED_ACKNOWLEDGED = "acknowledged"
        const val RESTRICTED_CLEAR = "clear"

        private const val OP_RESTRICTED_SETTINGS = "android:access_restricted_settings"
        private const val SOURCE_OTHER = 1
        private const val SOURCE_STORE = 2
        private const val SOURCE_LOCAL_FILE = 3
        private const val SOURCE_DOWNLOADED_FILE = 4

        @Volatile var instance: AgyAccessibilityService? = null
            private set

        @Volatile var lastForegroundPackage: String? = null
            private set

        private val stateListeners = CopyOnWriteArraySet<() -> Unit>()

        fun isRunning(): Boolean = instance != null

        fun addStateListener(listener: () -> Unit) {
            stateListeners.add(listener)
        }

        fun removeStateListener(listener: () -> Unit) {
            stateListeners.remove(listener)
        }

        private fun notifyStateChanged() {
            for (l in stateListeners) {
                try {
                    l()
                } catch (_: Throwable) {}
            }
        }

        /**
         * Returns true when Android Settings lists AGY Go's AccessibilityService as enabled,
         * even if the OS has temporarily failed to bind the service instance.
         */
        fun isEnabledInSettings(context: Context): Boolean {
            return try {
                val enabled = Settings.Secure.getInt(
                    context.contentResolver,
                    Settings.Secure.ACCESSIBILITY_ENABLED,
                    0,
                )
                if (enabled != 1) return false
                val list = Settings.Secure.getString(
                    context.contentResolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                ).orEmpty()
                val full = "${context.packageName}/${AgyAccessibilityService::class.java.name}"
                val shortName = "${context.packageName}/.phone.AgyAccessibilityService"
                list.split(':').any { it.equals(full, ignoreCase = true) || it.equals(shortName, ignoreCase = true) }
            } catch (_: Throwable) {
                false
            }
        }

        /** Pure classifier for Android 13+ restricted settings state (sideloaded APKs). */
        fun classifyRestrictedSettings(sdk: Int, mode: Int?, packageSource: Int?): String? {
            if (sdk < Build.VERSION_CODES.TIRAMISU) return RESTRICTED_CLEAR
            return when (mode) {
                AppOpsManager.MODE_ALLOWED -> RESTRICTED_CLEAR
                AppOpsManager.MODE_ERRORED -> RESTRICTED_GUARDED
                AppOpsManager.MODE_IGNORED -> RESTRICTED_ACKNOWLEDGED
                AppOpsManager.MODE_DEFAULT -> when (packageSource) {
                    SOURCE_LOCAL_FILE, SOURCE_DOWNLOADED_FILE -> RESTRICTED_GUARDED
                    SOURCE_STORE, SOURCE_OTHER -> RESTRICTED_CLEAR
                    else -> null
                }
                else -> null
            }
        }

        fun readRestrictedSettings(context: Context): String? {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return RESTRICTED_CLEAR
            val mode = try {
                val ops = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
                @Suppress("DEPRECATION")
                ops.unsafeCheckOpRawNoThrow(OP_RESTRICTED_SETTINGS, Process.myUid(), context.packageName)
            } catch (_: Throwable) {
                return null
            }
            val source = try {
                context.packageManager.getInstallSourceInfo(context.packageName).packageSource
            } catch (_: Throwable) {
                null
            }
            return classifyRestrictedSettings(Build.VERSION.SDK_INT, mode, source)
        }
    }
}
