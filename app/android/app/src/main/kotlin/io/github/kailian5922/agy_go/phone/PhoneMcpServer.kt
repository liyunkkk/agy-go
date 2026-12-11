package io.github.kailian5922.agy_go.phone

import android.content.Context
import io.github.kailian5922.agy_go.runtime.DroidspacesRuntime
import io.github.kailian5922.agy_go.runtime.PhoneStorage
import android.content.Intent
import android.os.Build
import android.util.DisplayMetrics
import android.view.WindowManager
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Locale
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

enum class PhoneBackendMode(val wire: String) {
    AUTO("auto"),
    ROOT("root"),
    SHIZUKU("shizuku"),
    ACCESSIBILITY("accessibility");

    companion object {
        fun parse(raw: String?): PhoneBackendMode {
            val clean = raw?.trim().orEmpty()
            return entries.firstOrNull { it.wire.equals(clean, ignoreCase = true) } ?: AUTO
        }
    }
}

/**
 * Standard MCP (Model Context Protocol) Streamable HTTP JSON-RPC 2.0 server listening on
 * `http://127.0.0.1:<port>/mcp` with per-session Bearer token authentication.
 *
 * Supports dual backends:
 * - Privileged Shizuku backend (adapted from iamr0s/Ruto-GLM): multi-display virtual screens,
 *   system-level IInputManager gestures/keys, PixelCopy/screencap screenshots, fuzzy app launch,
 *   and auxiliary IME Unicode text input.
 * - Zero-Shizuku AccessibilityService fallback (`AgyAccessibilityService`) on display 0.
 *
 * Connected directly to Antigravity CLI (`agy acp`) via `~/.gemini/config/mcp_config.json`
 * (`serverUrl`) — zero engine binary patching required.
 */
class PhoneMcpServer(
    private val context: Context,
    private val safetyGate: SafetyGate,
    private val isEnabled: () -> Boolean,
    private val onAudit: (tool: String, summary: String, outcome: String) -> Unit,
    private val onClientActivity: ((clientName: String?) -> Unit)? = null,
    private val shizuku: ShizukuPhoneBridge? = null,
    private val backendModeProvider: () -> PhoneBackendMode = { PhoneBackendMode.AUTO },
    private val onToolActivity: ((busy: Boolean) -> Unit)? = null,
    private val shellModeProvider: () -> ShellMode = { ShellMode.ORIGINAL },
    private val shellAllowedProvider: () -> Set<String> = { ShellCommands.SAFE_DEFAULT },
    private val shellSdcardProvider: () -> Boolean = { false },
    private val onShellAudit: ((mode: ShellMode, command: String, outcome: String, exitCode: Int?, note: String?) -> Unit)? = null,
) {
    @Volatile var authToken: String = generateToken()
        private set

    @Volatile var sessionId: String = generateToken().take(24)
        private set

    @Volatile var port: Int = -1
        private set

    @Volatile var clientInitialized: Boolean = false
        private set

    @Volatile var lastClientName: String? = null
        private set

    @Volatile var lastClientSeenAtMs: Long = 0L
        private set

    @Volatile private var serverSocket: ServerSocket? = null
    @Volatile private var running = false
    private val lifecycleLock = Any()
    private val activeSockets = ConcurrentHashMap.newKeySet<Socket>()
    @Volatile private var pool: ThreadPoolExecutor = createPool()

    private fun createPool(): ThreadPoolExecutor = ThreadPoolExecutor(
        2,
        8,
        30L,
        TimeUnit.SECONDS,
        ArrayBlockingQueue(32),
        { r -> Thread(r, "agy-phone-mcp-worker").apply { isDaemon = true } },
    ).apply {
        allowCoreThreadTimeOut(true)
    }

    fun url(): String = "http://127.0.0.1:$port/mcp"

    fun start(): Int = synchronized(lifecycleLock) {
        if (running && port > 0) return@synchronized port
        authToken = generateToken()
        sessionId = generateToken().take(24)
        if (pool.isShutdown) {
            pool = createPool()
        }
        val srv = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        serverSocket = srv
        port = srv.localPort
        running = true

        thread(name = "agy-phone-mcp-accept", isDaemon = true) {
            while (running && !srv.isClosed) {
                val client = try {
                    srv.accept()
                } catch (_: Exception) {
                    break
                }
                activeSockets.add(client)
                try {
                    pool.execute { handleHttp(client) }
                } catch (_: RejectedExecutionException) {
                    activeSockets.remove(client)
                    try {
                        writeHttp(client.getOutputStream(), 503, "Service Unavailable", """{"error":"server_busy"}""")
                    } catch (_: Throwable) {}
                    try {
                        client.close()
                    } catch (_: Throwable) {}
                }
            }
        }
        port
    }

    fun stop() = synchronized(lifecycleLock) {
        running = false
        clientInitialized = false
        lastClientName = null
        lastClientSeenAtMs = 0L
        try {
            serverSocket?.close()
        } catch (_: Exception) {}
        serverSocket = null
        port = -1
        for (sock in activeSockets) {
            try {
                sock.close()
            } catch (_: Throwable) {}
        }
        activeSockets.clear()
        pool.shutdownNow()
    }

    /** Runs a real loopback Streamable HTTP initialize + tools/list probe against this server. */
    fun selfProbe(): Pair<Boolean, String> {
        val p = port
        if (!running || p <= 0) return false to "MCP 本地服务未启动"
        return try {
            val initBody = """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"agy-go-self-check","version":"1.0"}}}"""
            val initResp = sendLoopbackPost(p, initBody)
            if (!initResp.first.contains("200")) {
                return false to "initialize 失败（${initResp.first}）"
            }
            val listBody = """{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"""
            val listResp = sendLoopbackPost(p, listBody)
            if (!listResp.first.contains("200")) {
                return false to "tools/list 失败（${listResp.first}）"
            }
            val tools = JSONObject(listResp.second)
                .optJSONObject("result")
                ?.optJSONArray("tools")
                ?.length() ?: 0
            true to "本地 MCP 环回通信正常（$tools 个工具就绪，127.0.0.1:$p）"
        } catch (e: Throwable) {
            false to "本地环回连接异常：${e.message ?: e.javaClass.simpleName}"
        }
    }

    private fun sendLoopbackPost(port: Int, jsonBody: String): Pair<String, String> {
        Socket("127.0.0.1", port).use { sock ->
            sock.soTimeout = 4_000
            val bytes = jsonBody.toByteArray(Charsets.UTF_8)
            val req = "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:$port\r\n" +
                "Authorization: Bearer $authToken\r\n" +
                "Accept: application/json, text/event-stream\r\n" +
                "Content-Type: application/json\r\n" +
                "Content-Length: ${bytes.size}\r\n" +
                "Connection: close\r\n\r\n"
            val out = sock.getOutputStream()
            out.write(req.toByteArray(Charsets.ISO_8859_1))
            out.write(bytes)
            out.flush()
            val raw = sock.getInputStream().readBytes().toString(Charsets.UTF_8)
            val idx = raw.indexOf("\r\n\r\n")
            val head = if (idx >= 0) raw.substring(0, idx) else raw
            val body = if (idx >= 0) raw.substring(idx + 4) else ""
            val statusLine = head.substringBefore("\r\n")
            return statusLine to body
        }
    }

    private fun handleHttp(socket: Socket) {
        activeSockets.add(socket)
        try {
            socket.use { sock ->
                sock.soTimeout = 15_000
                val input = BufferedInputStream(sock.getInputStream())
                val output = sock.getOutputStream()

                val headerBytes = readUntilCrlfCrlf(input) ?: return
                val headerText = String(headerBytes, Charsets.ISO_8859_1)
                val lines = headerText.split("\r\n")
                if (lines.isEmpty()) return

                val reqParts = lines[0].split(" ")
                val method = reqParts.getOrNull(0) ?: ""
                val path = reqParts.getOrNull(1) ?: ""
                val cleanPath = path.substringBefore('?')

                val headers = mutableMapOf<String, String>()
                var contentLengthValues = 0
                var conflictingContentLength = false
                for (i in 1 until lines.size) {
                    val idx = lines[i].indexOf(':')
                    if (idx > 0) {
                        val name = lines[i].substring(0, idx).trim().lowercase(Locale.ROOT)
                        val value = lines[i].substring(idx + 1).trim()
                        if (name == "content-length") {
                            if (contentLengthValues > 0 && headers[name] != value) {
                                conflictingContentLength = true
                            }
                            contentLengthValues++
                        }
                        headers[name] = value
                    }
                }

                if (!isAllowedHostHeader(headers["host"]) || !isAllowedOriginHeader(headers["origin"])) {
                    writeHttp(output, 403, "Forbidden", """{"error":"forbidden_host_or_origin"}""")
                    return
                }

                if (!constantTimeEquals(headers["authorization"], "Bearer $authToken")) {
                    writeHttp(output, 401, "Unauthorized", """{"error":"unauthorized"}""")
                    return
                }

                if (method == "GET" && cleanPath == "/health") {
                    writeHttp(output, 200, "OK", """{"ok":true,"enabled":${isEnabled()}}""")
                    return
                }

                if (cleanPath != "/mcp") {
                    writeHttp(output, 404, "Not Found", """{"error":"not_found"}""")
                    return
                }

                when (method) {
                    "OPTIONS" -> {
                        writeHttp(output, 204, "No Content", "", extraHeaders = "Allow: POST, DELETE, OPTIONS\r\n")
                        return
                    }
                    "GET" -> {
                        // MCP Streamable HTTP spec: return 405 if server does not open an unsolicited SSE stream.
                        writeHttp(
                            output,
                            405,
                            "Method Not Allowed",
                            """{"error":"sse_not_supported"}""",
                            extraHeaders = "Allow: POST, DELETE, OPTIONS\r\n",
                        )
                        return
                    }
                    "DELETE" -> {
                        writeHttp(output, 200, "OK", """{"ok":true}""")
                        return
                    }
                    "POST" -> Unit
                    else -> {
                        writeHttp(
                            output,
                            405,
                            "Method Not Allowed",
                            """{"error":"method_not_allowed"}""",
                            extraHeaders = "Allow: POST, DELETE, OPTIONS\r\n",
                        )
                        return
                    }
                }

                val hasTransferEncoding = headers.containsKey("transfer-encoding")
                val hasContentLength = headers.containsKey("content-length")
                if (conflictingContentLength || (hasTransferEncoding && hasContentLength)) {
                    writeHttp(output, 400, "Bad Request", """{"error":"ambiguous_framing"}""")
                    return
                }

                val isChunked = headers["transfer-encoding"]?.lowercase(Locale.ROOT)?.contains("chunked") == true
                val bodyBytes = if (isChunked) {
                    readChunkedBody(input, MAX_BODY_BYTES) ?: run {
                        writeHttp(output, 400, "Bad Request", """{"error":"invalid_chunked_body"}""")
                        return
                    }
                } else {
                    val contentLength = headers["content-length"]?.toIntOrNull() ?: -1
                    if (contentLength <= 0 || contentLength > MAX_BODY_BYTES) {
                        writeHttp(output, 400, "Bad Request", """{"error":"invalid_content_length"}""")
                        return
                    }
                    readFixedBody(input, contentLength) ?: run {
                        writeHttp(output, 400, "Bad Request", """{"error":"truncated_body"}""")
                        return
                    }
                }

                // Extend timeout while awaiting user SafetyGate confirmation.
                sock.soTimeout = 120_000

                val body = String(bodyBytes, Charsets.UTF_8).trim()
                val extraHeaders = "Mcp-Session-Id: $sessionId\r\n"
                if (body.startsWith("[")) {
                    val batch = try {
                        JSONArray(body)
                    } catch (e: Exception) {
                        writeHttp(output, 200, "OK", rpcError(JSONObject.NULL, -32700, "Parse error: ${e.message}").toString(), extraHeaders)
                        return
                    }
                    if (batch.length() == 0) {
                        writeHttp(output, 200, "OK", rpcError(JSONObject.NULL, -32600, "Invalid Request: empty batch").toString(), extraHeaders)
                        return
                    }
                    if (batch.length() > MAX_BATCH_SIZE) {
                        writeHttp(output, 200, "OK", rpcError(JSONObject.NULL, -32600, "Invalid Request: batch too large").toString(), extraHeaders)
                        return
                    }
                    val replies = JSONArray()
                    for (i in 0 until batch.length()) {
                        val item = batch.optJSONObject(i)
                        if (item == null) {
                            replies.put(rpcError(JSONObject.NULL, -32600, "Invalid Request"))
                            continue
                        }
                        val rep = handleJsonRpcObject(item)
                        if (rep != null) replies.put(rep)
                    }
                    if (replies.length() == 0) {
                        writeHttp(output, 202, "Accepted", "", extraHeaders)
                    } else {
                        writeHttp(output, 200, "OK", replies.toString(), extraHeaders)
                    }
                    return
                }

                val reply = handleJsonRpc(body)
                if (reply == null) {
                    writeHttp(output, 202, "Accepted", "", extraHeaders)
                } else {
                    writeHttp(output, 200, "OK", reply.toString(), extraHeaders)
                }
            }
        } catch (_: Throwable) {
            // Swallow socket timeouts / broken pipes on worker threads.
        } finally {
            activeSockets.remove(socket)
        }
    }

    private fun isAllowedHostHeader(host: String?): Boolean {
        val h = host?.trim()?.lowercase(Locale.ROOT) ?: return false
        val p = port
        return h == "127.0.0.1" ||
            h == "localhost" ||
            h == "[::1]" ||
            (p > 0 && (h == "127.0.0.1:$p" || h == "localhost:$p" || h == "[::1]:$p"))
    }

    internal fun isAllowedOriginHeader(origin: String?): Boolean =
        isAllowedOrigin(origin)

    private fun constantTimeEquals(actual: String?, expected: String): Boolean {
        if (actual == null) return false
        return MessageDigest.isEqual(
            actual.toByteArray(Charsets.UTF_8),
            expected.toByteArray(Charsets.UTF_8),
        )
    }

    private fun handleJsonRpc(raw: String): JSONObject? {
        val req = try {
            JSONObject(raw)
        } catch (e: Exception) {
            return rpcError(JSONObject.NULL, -32700, "Parse error: ${e.message}")
        }
        return handleJsonRpcObject(req)
    }

    private fun handleJsonRpcObject(req: JSONObject): JSONObject? {
        val hasId = req.has("id") && !req.isNull("id")
        val id = if (hasId) req.get("id") else JSONObject.NULL
        val method = req.optString("method", "")
        val params = req.optJSONObject("params") ?: JSONObject()

        if (!hasId) {
            // Notification such as notifications/initialized.
            return null
        }

        return when (method) {
            "initialize" -> {
                val clientInfo = params.optJSONObject("clientInfo")
                val cName = clientInfo?.optString("name")?.takeIf { it.isNotBlank() }
                if (cName != "agy-go-self-check") {
                    clientInitialized = true
                    if (cName != null) lastClientName = cName
                    lastClientSeenAtMs = System.currentTimeMillis()
                    onClientActivity?.invoke(lastClientName)
                }
                rpcResult(
                    id,
                    JSONObject().apply {
                        put("protocolVersion", params.optString("protocolVersion", "2025-03-26"))
                        put(
                            "capabilities",
                            JSONObject().put("tools", JSONObject().put("listChanged", false)),
                        )
                        put(
                            "serverInfo",
                            JSONObject().put("name", "agy-go-phone").put("version", "0.3.0"),
                        )
                        put(
                            "instructions",
                            "Use phone_* tools to inspect and interact with the Android device. " +
                                "When Shizuku is active, you can pass optional displayId (or create a background virtual display via phone_create_display) " +
                                "to automate apps in the background without interrupting the user's main screen, use phone_launch_app with either packageName or fuzzy appName (e.g. '微信'), " +
                                "and pass normalized=true to use 0..1000 coordinates.",
                        )
                    },
                )
            }
            "ping" -> rpcResult(id, JSONObject())
            "tools/list" -> {
                if (lastClientSeenAtMs > 0L) {
                    lastClientSeenAtMs = System.currentTimeMillis()
                }
                rpcResult(id, JSONObject().put("tools", toolCatalog()))
            }
            "tools/call" -> {
                clientInitialized = true
                lastClientSeenAtMs = System.currentTimeMillis()
                onClientActivity?.invoke(lastClientName)
                onToolActivity?.invoke(true)
                try {
                    rpcResult(id, executeToolCall(params))
                } finally {
                    onToolActivity?.invoke(false)
                }
            }
            else -> rpcError(id, -32601, "Method not found: $method")
        }
    }

    private enum class ActiveBackend { SHIZUKU, ACCESSIBILITY, LOCAL }

    private fun resolveDisplayDimensions(displayId: Int, useShizuku: Boolean): Pair<Int, Int> {
        if (useShizuku) {
            shizuku?.getDisplayDimensions(displayId)?.let { return it }
        }
        return try {
            val wm = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val b = wm.maximumWindowMetrics.bounds
                    if (b.width() > 0 && b.height() > 0) return b.width() to b.height()
                } else {
                    val realMetrics = DisplayMetrics()
                    @Suppress("DEPRECATION")
                    wm.defaultDisplay?.getRealMetrics(realMetrics)
                    if (realMetrics.widthPixels > 0 && realMetrics.heightPixels > 0) {
                        return realMetrics.widthPixels to realMetrics.heightPixels
                    }
                }
            }
            val dm = context.resources?.displayMetrics
            val w = dm?.widthPixels ?: 1080
            val h = dm?.heightPixels ?: 2400
            w to h
        } catch (_: Throwable) {
            1080 to 2400
        }
    }

    private fun resolveAppLaunchTarget(args: JSONObject): RutoUiXmlParser.InstalledAppEntry? {
        val rawPkg = args.optStringSafe("packageName", "").trim()
        val rawName = args.optStringSafe("appName", "").trim()
        val query = rawPkg.ifEmpty { rawName }
        if (query.isEmpty()) return null
        shizuku?.resolveAppPackage(query)?.let { return it }
        val pm = try {
            context.packageManager
        } catch (_: Throwable) {
            null
        } ?: return null
        val launchQuery = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val apps = try {
            pm.queryIntentActivities(launchQuery, 0).map { ri ->
                RutoUiXmlParser.InstalledAppEntry(
                    packageName = ri.activityInfo.packageName,
                    label = ri.loadLabel(pm).toString(),
                )
            }
        } catch (_: Throwable) {
            emptyList()
        }
        RutoUiXmlParser.matchInstalledApp(query, apps)?.let { return it }
        if (pm.getLaunchIntentForPackage(query) != null) {
            return RutoUiXmlParser.InstalledAppEntry(query, query)
        }
        return null
    }

    private fun executeToolCall(params: JSONObject): JSONObject {
        val toolName = params.optStringSafe("name", "")
        val args = params.optJSONObject("arguments") ?: JSONObject()

        if (!isEnabled()) {
            onAudit(toolName, "手机操控开关已关闭", "blocked")
            return toolText("Phone control is currently disabled by the user in AGY Go.", isError = true)
        }

        val displayId = args.optInt("displayId", 0).coerceAtLeast(0)
        val mode = backendModeProvider()
        val privilegedReady = shizuku != null && shizuku.isPrivilegedReady(mode)
        val initialA11y = AgyAccessibilityService.instance

        val requiresPrivileged = displayId > 0 || toolName in setOf(
            "phone_create_display",
            "phone_list_displays",
            "phone_release_display",
        )

        val backend: ActiveBackend = when {
            toolName == "phone_list_apps" || toolName == "phone_shell" || toolName == "phone_deliver_file" -> ActiveBackend.LOCAL
            requiresPrivileged -> {
                if (mode == PhoneBackendMode.ACCESSIBILITY) {
                    onAudit(toolName, "当前仅使用无障碍后端，不支持虚拟屏操作", "error")
                    return toolText(
                        "Virtual display operations require Root or Shizuku backend. Switch backend mode to Auto, Root, or Shizuku in Phone Control settings.",
                        isError = true,
                    )
                }
                if (!privilegedReady) {
                    onAudit(toolName, "Root / Shizuku 特权引擎未就绪", "error")
                    return toolText(
                        "Neither Root nor Shizuku privileged engine is ready. Grant Root (recommended) or authorize Shizuku in AGY Go Phone Control settings.",
                        isError = true,
                    )
                }
                ActiveBackend.SHIZUKU
            }
            toolName == "phone_launch_app" -> {
                if (mode != PhoneBackendMode.ACCESSIBILITY && privilegedReady) {
                    ActiveBackend.SHIZUKU
                } else {
                    ActiveBackend.LOCAL
                }
            }
            mode == PhoneBackendMode.ROOT -> {
                if (!privilegedReady) {
                    onAudit(toolName, "Root 特权引擎未授权或未就绪", "error")
                    return toolText(
                        "Root backend is selected, but Root access is unavailable. Grant Root permission in KernelSU / Magisk.",
                        isError = true,
                    )
                }
                ActiveBackend.SHIZUKU
            }
            mode == PhoneBackendMode.SHIZUKU -> {
                if (!privilegedReady) {
                    onAudit(toolName, "Shizuku 未运行或未授权", "error")
                    return toolText(
                        "Shizuku backend is selected, but Shizuku is not running or not authorized.",
                        isError = true,
                    )
                }
                ActiveBackend.SHIZUKU
            }
            mode == PhoneBackendMode.ACCESSIBILITY -> {
                if (initialA11y == null) {
                    onAudit(toolName, "无障碍服务未开启", "error")
                    return toolText(
                        "AGY Go Accessibility Service is not enabled. Ask the user to enable it in Phone Control settings.",
                        isError = true,
                    )
                }
                ActiveBackend.ACCESSIBILITY
            }
            privilegedReady -> ActiveBackend.SHIZUKU
            initialA11y != null -> ActiveBackend.ACCESSIBILITY
            else -> {
                onAudit(toolName, "Root / Shizuku 与无障碍服务均未就绪", "error")
                return toolText(
                    "Neither Root, Shizuku, nor AGY Go Accessibility Service is ready. Grant Root (recommended) or enable Accessibility in Phone Control settings.",
                    isError = true,
                )
            }
        }

        val resolvedLaunchTarget = if (toolName == "phone_launch_app") {
            resolveAppLaunchTarget(args)
        } else {
            null
        }
        val targetPkg = if (toolName == "phone_launch_app") {
            resolvedLaunchTarget?.packageName
                ?: args.optStringSafe("packageName", "").trim().takeIf { it.isNotEmpty() }
                ?: args.optStringSafe("appName", "").trim().takeIf { it.isNotEmpty() }
        } else {
            null
        }

        val fgPkg = when {
            toolName in setOf("phone_list_apps", "phone_list_displays", "phone_create_display", "phone_shell", "phone_deliver_file") -> null
            displayId == 0 && initialA11y != null -> initialA11y.foregroundPackage()
            backend == ActiveBackend.SHIZUKU -> shizuku?.getForegroundPackage(displayId)
            else -> initialA11y?.foregroundPackage()
        }

        val isMutating = toolName !in setOf(
            "phone_get_screen",
            "phone_screenshot",
            "phone_list_apps",
            "phone_list_displays",
            "phone_deliver_file",
        )
        val rawInputText = if (toolName == "phone_input_text") args.optStringSafe("text", "") else ""

        val normalized = args.optBoolean("normalized", false)
        val dims = if (normalized || toolName in setOf("phone_screenshot", "phone_get_screen")) {
            resolveDisplayDimensions(displayId, backend == ActiveBackend.SHIZUKU)
        } else {
            null
        }

        val rawTapX = when (toolName) {
            "phone_tap", "phone_double_tap", "phone_long_press" -> args.optDouble("x", Double.NaN)
            "phone_swipe" -> args.optDouble("x1", Double.NaN)
            else -> Double.NaN
        }.takeIf { it.isFinite() }?.toFloat()
        val rawTapY = when (toolName) {
            "phone_tap", "phone_double_tap", "phone_long_press" -> args.optDouble("y", Double.NaN)
            "phone_swipe" -> args.optDouble("y1", Double.NaN)
            else -> Double.NaN
        }.takeIf { it.isFinite() }?.toFloat()
        val resolvedTapX = if (rawTapX != null && dims != null) {
            RutoUiXmlParser.resolveCoordinate(rawTapX, dims.first, normalized)
        } else {
            rawTapX
        }
        val resolvedTapY = if (rawTapY != null && dims != null) {
            RutoUiXmlParser.resolveCoordinate(rawTapY, dims.second, normalized)
        } else {
            rawTapY
        }

        val (rawTargetSnippet, ambientSnippet) = run {
            val skipSnippet = toolName in setOf(
                "phone_list_apps",
                "phone_list_displays",
                "phone_create_display",
                "phone_release_display",
                "phone_shell",
                "phone_deliver_file",
            )
            if (!skipSnippet) {
                if (displayId == 0 && initialA11y != null) {
                    initialA11y.readSafetySnippets(resolvedTapX, resolvedTapY)
                } else if (backend == ActiveBackend.SHIZUKU) {
                    shizuku?.readSafetySnippets(displayId, resolvedTapX, resolvedTapY) ?: ("" to "")
                } else {
                    "" to ""
                }
            } else {
                "" to ""
            }
        }
        val focusedPassword = toolName == "phone_input_text" && (
            (displayId == 0 && initialA11y?.isFocusedNodePassword() == true) ||
                rawTargetSnippet.contains("password", ignoreCase = true) ||
                rawTargetSnippet.contains("密码")
            )
        val summary = describeToolCall(toolName, args, redactInput = focusedPassword, resolvedTarget = resolvedLaunchTarget)
        val targetSnippet = buildString {
            if (rawTargetSnippet.isNotEmpty()) append(rawTargetSnippet)
            if (rawInputText.isNotEmpty()) {
                if (isNotEmpty()) append(' ')
                append(rawInputText)
            }
            if (focusedPassword) {
                if (isNotEmpty()) append(' ')
                append("password")
            }
        }

        if (toolName != "phone_shell") {
            val decision = safetyGate.evaluateAndAwait(
                tool = toolName,
                isMutating = isMutating,
                summary = summary,
                foregroundPackage = fgPkg,
                screenSnippet = ambientSnippet,
                targetPackage = targetPkg,
                targetSnippet = targetSnippet,
            )
            if (!decision.allowed) {
                onAudit(toolName, "$summary (${decision.reason})", "denied")
                return toolText("Action denied by SafetyGate: ${decision.reason}", isError = true)
            }
        }

        // Fail-closed post-confirmation checks on both backends.
        val svc = AgyAccessibilityService.instance
        if (backend == ActiveBackend.ACCESSIBILITY && svc == null) {
            onAudit(toolName, "无障碍服务在确认期间已断开", "error")
            return toolText("AGY Go Accessibility Service disconnected before execution.", isError = true)
        }
        if (backend == ActiveBackend.SHIZUKU && (shizuku == null || !shizuku.isPrivilegedReady(mode))) {
            onAudit(toolName, "Root / Shizuku 特权服务在确认期间已断开", "error")
            return toolText("Privileged phone control service disconnected before execution.", isError = true)
        }
        if (toolName !in setOf("phone_list_apps", "phone_launch_app", "phone_list_displays", "phone_create_display", "phone_release_display", "phone_shell", "phone_deliver_file")) {
            val postFgPkg = when {
                displayId == 0 && svc != null -> svc.foregroundPackage()
                backend == ActiveBackend.SHIZUKU -> shizuku?.getForegroundPackage(displayId)
                else -> svc?.foregroundPackage()
            }
            val changedToOther = fgPkg != null && postFgPkg != null && postFgPkg != fgPkg &&
                (isMutating || SafetyGate.isProtectedPackage(postFgPkg))
            val becameProtected = fgPkg == null && SafetyGate.isProtectedPackage(postFgPkg)
            if (changedToOther || becameProtected) {
                onAudit(toolName, "$summary (前台应用已切换至 $postFgPkg，已拒绝)", "denied")
                return toolText(
                    "Action aborted fail-closed: foreground app changed from ${fgPkg ?: "unknown"} to $postFgPkg during confirmation.",
                    isError = true,
                )
            }
        }

        return try {
            val out = when (toolName) {
                "phone_get_screen" -> {
                    if (displayId == 0 && svc != null && mode != PhoneBackendMode.SHIZUKU && mode != PhoneBackendMode.ROOT) {
                        val tree = svc.readScreenTree()
                        tree.put("displayId", 0)
                        tree.put("backend", if (backend == ActiveBackend.SHIZUKU) "shizuku+accessibility" else "accessibility")
                        dims?.let {
                            tree.put("width", it.first)
                            tree.put("height", it.second)
                        }
                        toolText(tree.toString())
                    } else if (backend == ActiveBackend.SHIZUKU) {
                        val tree = shizuku!!.readScreenTree(displayId)
                        if (tree != null) {
                            toolText(tree.toString())
                        } else {
                            toolText("Failed to read screen hierarchy via Shizuku on display $displayId.", isError = true)
                        }
                    } else {
                        toolText(svc!!.readScreenTree().toString())
                    }
                }
                "phone_screenshot" -> {
                    val b64 = if (backend == ActiveBackend.SHIZUKU) {
                        shizuku!!.captureScreenshotJpegBase64(displayId)
                            ?: if (displayId == 0) svc?.captureScreenshotJpegBase64() else null
                    } else {
                        svc!!.captureScreenshotJpegBase64()
                    }
                    if (b64 == null) {
                        toolText(
                            if (displayId > 0) {
                                "Screenshot failed on virtual display $displayId (ensure an app is rendered on that display)."
                            } else {
                                "Screenshot failed (authorize Shizuku, or use Android 11+ Accessibility on a non-secure window)."
                            },
                            isError = true,
                        )
                    } else {
                        val meta = JSONObject()
                            .put("displayId", displayId)
                            .put("backend", if (backend == ActiveBackend.SHIZUKU) "shizuku" else "accessibility")
                        dims?.let {
                            meta.put("width", it.first)
                            meta.put("height", it.second)
                        }
                        JSONObject().apply {
                            put(
                                "content",
                                JSONArray()
                                    .put(
                                        JSONObject()
                                            .put("type", "image")
                                            .put("data", b64)
                                            .put("mimeType", "image/jpeg"),
                                    )
                                    .put(
                                        JSONObject()
                                            .put("type", "text")
                                            .put("text", meta.toString()),
                                    ),
                            )
                            put("isError", false)
                        }
                    }
                }
                "phone_tap" -> {
                    val rawX = args.getDouble("x").toFloat()
                    val rawY = args.getDouble("y").toFloat()
                    val x = if (dims != null) RutoUiXmlParser.resolveCoordinate(rawX, dims.first, normalized) else rawX
                    val y = if (dims != null) RutoUiXmlParser.resolveCoordinate(rawY, dims.second, normalized) else rawY
                    if (!x.isFinite() || !y.isFinite() || x < 0f || y < 0f) {
                        toolText("Invalid tap coordinates: ($rawX, $rawY).", isError = true)
                    } else {
                        val dur = args.optLong("durationMs", 60L)
                        val ok = if (backend == ActiveBackend.SHIZUKU) {
                            shizuku!!.tap(x, y, dur, displayId)
                        } else {
                            svc!!.tap(x, y, dur)
                        }
                        toolText(if (ok) "Tapped (${x.toInt()}, ${y.toInt()}) on display $displayId." else "Tap gesture failed.", isError = !ok)
                    }
                }
                "phone_double_tap" -> {
                    val rawX = args.getDouble("x").toFloat()
                    val rawY = args.getDouble("y").toFloat()
                    val x = if (dims != null) RutoUiXmlParser.resolveCoordinate(rawX, dims.first, normalized) else rawX
                    val y = if (dims != null) RutoUiXmlParser.resolveCoordinate(rawY, dims.second, normalized) else rawY
                    if (!x.isFinite() || !y.isFinite() || x < 0f || y < 0f) {
                        toolText("Invalid double-tap coordinates: ($rawX, $rawY).", isError = true)
                    } else {
                        val ok = if (backend == ActiveBackend.SHIZUKU) {
                            shizuku!!.doubleTap(x, y, displayId)
                        } else {
                            val first = svc!!.tap(x, y, 55L)
                            if (first) {
                                Thread.sleep(90L)
                                svc.tap(x, y, 55L)
                            } else {
                                false
                            }
                        }
                        toolText(if (ok) "Double-tapped (${x.toInt()}, ${y.toInt()}) on display $displayId." else "Double-tap failed.", isError = !ok)
                    }
                }
                "phone_long_press" -> {
                    val rawX = args.getDouble("x").toFloat()
                    val rawY = args.getDouble("y").toFloat()
                    val x = if (dims != null) RutoUiXmlParser.resolveCoordinate(rawX, dims.first, normalized) else rawX
                    val y = if (dims != null) RutoUiXmlParser.resolveCoordinate(rawY, dims.second, normalized) else rawY
                    if (!x.isFinite() || !y.isFinite() || x < 0f || y < 0f) {
                        toolText("Invalid long-press coordinates: ($rawX, $rawY).", isError = true)
                    } else {
                        val dur = args.optLong("durationMs", 800L).coerceIn(450L, 3000L)
                        val ok = if (backend == ActiveBackend.SHIZUKU) {
                            shizuku!!.longPress(x, y, dur, displayId)
                        } else {
                            svc!!.tap(x, y, dur)
                        }
                        toolText(if (ok) "Long-pressed (${x.toInt()}, ${y.toInt()}) for ${dur}ms on display $displayId." else "Long-press failed.", isError = !ok)
                    }
                }
                "phone_swipe" -> {
                    val rx1 = args.getDouble("x1").toFloat()
                    val ry1 = args.getDouble("y1").toFloat()
                    val rx2 = args.getDouble("x2").toFloat()
                    val ry2 = args.getDouble("y2").toFloat()
                    val x1 = if (dims != null) RutoUiXmlParser.resolveCoordinate(rx1, dims.first, normalized) else rx1
                    val y1 = if (dims != null) RutoUiXmlParser.resolveCoordinate(ry1, dims.second, normalized) else ry1
                    val x2 = if (dims != null) RutoUiXmlParser.resolveCoordinate(rx2, dims.first, normalized) else rx2
                    val y2 = if (dims != null) RutoUiXmlParser.resolveCoordinate(ry2, dims.second, normalized) else ry2
                    if (!x1.isFinite() || !y1.isFinite() || !x2.isFinite() || !y2.isFinite() ||
                        x1 < 0f || y1 < 0f || x2 < 0f || y2 < 0f
                    ) {
                        toolText("Invalid swipe coordinates.", isError = true)
                    } else {
                        val dur = args.optLong("durationMs", if (backend == ActiveBackend.SHIZUKU) 420L else 320L)
                        val ok = if (backend == ActiveBackend.SHIZUKU) {
                            shizuku!!.swipe(x1, y1, x2, y2, dur, displayId)
                        } else {
                            svc!!.swipe(x1, y1, x2, y2, dur)
                        }
                        toolText(
                            if (ok) "Swiped (${x1.toInt()},${y1.toInt()})->(${x2.toInt()},${y2.toInt()}) on display $displayId." else "Swipe failed.",
                            isError = !ok,
                        )
                    }
                }
                "phone_input_text" -> {
                    val text = args.optStringSafe("text", "")
                    val clearFirst = args.optBoolean("clear", false)
                    val ok = if (backend == ActiveBackend.SHIZUKU) {
                        shizuku!!.inputText(text, clearFirst = clearFirst, displayId = displayId)
                            || (displayId == 0 && svc?.inputText(text) == true)
                    } else {
                        svc!!.inputText(text)
                    }
                    toolText(
                        if (ok) "Entered text (${text.length} chars) on display $displayId."
                        else "Text input failed (ensure an input field is focused first).",
                        isError = !ok,
                    )
                }
                "phone_clear_text" -> {
                    val ok = if (backend == ActiveBackend.SHIZUKU) {
                        shizuku!!.clearText(displayId) || (displayId == 0 && svc?.inputText("") == true)
                    } else {
                        svc!!.inputText("")
                    }
                    toolText(if (ok) "Cleared focused input text." else "Failed to clear text.", isError = !ok)
                }
                "phone_press_key" -> {
                    val key = args.optStringSafe("key", "back")
                    val ok = if (backend == ActiveBackend.SHIZUKU) {
                        shizuku!!.pressKey(key, displayId)
                    } else {
                        svc!!.pressGlobal(key)
                    }
                    toolText(
                        if (ok) "Pressed key '$key' on display $displayId."
                        else "Unsupported or failed key '$key'.",
                        isError = !ok,
                    )
                }
                "phone_launch_app" -> {
                    val resolved = resolvedLaunchTarget
                    val pkg = resolved?.packageName ?: args.optStringSafe("packageName", "").trim()
                    if (pkg.isEmpty()) {
                        toolText("App not found. Specify packageName or appName (e.g. '微信', '设置').", isError = true)
                    } else if (backend == ActiveBackend.SHIZUKU) {
                        val ok = shizuku!!.launchAppOnDisplay(pkg, displayId)
                        if (ok) {
                            toolText("Launched ${resolved?.label ?: pkg} ($pkg) on display $displayId.")
                        } else if (displayId == 0) {
                            val intent = context.packageManager.getLaunchIntentForPackage(pkg)
                            if (intent != null) {
                                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                context.startActivity(intent)
                                toolText("Launched ${resolved?.label ?: pkg} ($pkg) on display 0.")
                            } else {
                                toolText("App '$pkg' not launchable.", isError = true)
                            }
                        } else {
                            toolText("Failed to launch $pkg on virtual display $displayId.", isError = true)
                        }
                    } else {
                        val intent = context.packageManager.getLaunchIntentForPackage(pkg)
                        if (intent == null) {
                            toolText("App package '$pkg' not found or not launchable.", isError = true)
                        } else {
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            context.startActivity(intent)
                            toolText("Launched ${resolved?.label ?: pkg} ($pkg).")
                        }
                    }
                }
                "phone_list_apps" -> {
                    val queryFilter = args.optStringSafe("query", "").trim()
                    val pm = context.packageManager
                    val query = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
                    val apps = pm.queryIntentActivities(query, 0)
                    val arr = JSONArray()
                    for (ri in apps) {
                        val pkg = ri.activityInfo.packageName
                        val label = ri.loadLabel(pm).toString()
                        if (queryFilter.isNotEmpty() &&
                            !label.contains(queryFilter, ignoreCase = true) &&
                            !pkg.contains(queryFilter, ignoreCase = true)
                        ) {
                            continue
                        }
                        arr.put(
                            JSONObject()
                                .put("packageName", pkg)
                                .put("label", label),
                        )
                        if (arr.length() >= 150) break
                    }
                    toolText(arr.toString())
                }
                "phone_list_displays" -> {
                    val displays = shizuku!!.listDisplays(includeForeground = true)
                    val arr = JSONArray()
                    for (d in displays) {
                        arr.put(
                            JSONObject()
                                .put("displayId", d.displayId)
                                .put("name", d.name)
                                .put("width", d.width)
                                .put("height", d.height)
                                .put("densityDpi", d.densityDpi)
                                .put("ownedByAgy", d.ownedByAgy)
                                .put("foregroundPackage", d.foregroundPackage ?: JSONObject.NULL),
                        )
                    }
                    toolText(arr.toString())
                }
                "phone_create_display" -> {
                    val name = args.optStringSafe("name", "").trim().takeIf { it.isNotEmpty() }
                    val w = args.optInt("width", 0)
                    val h = args.optInt("height", 0)
                    val dpi = args.optInt("densityDpi", 0)
                    val createdId = shizuku!!.createVirtualDisplay(name = name, width = w, height = h, densityDpi = dpi)
                    if (createdId <= 0) {
                        val detail = shizuku.lastErrorMessage?.takeIf { it.isNotBlank() }
                        toolText(
                            if (detail != null) "Failed to create virtual display via Shizuku: $detail"
                            else "Failed to create virtual display via Shizuku.",
                            isError = true,
                        )
                    } else {
                        val createdInfo = shizuku.listDisplays().firstOrNull { it.displayId == createdId }
                        val json = JSONObject()
                            .put("displayId", createdId)
                            .put("name", createdInfo?.name ?: (name ?: "virtual-$createdId"))
                            .put("width", createdInfo?.width ?: w)
                            .put("height", createdInfo?.height ?: h)
                            .put("densityDpi", createdInfo?.densityDpi ?: dpi)
                        toolText(json.toString())
                    }
                }
                "phone_release_display" -> {
                    if (displayId <= 0) {
                        toolText("Cannot release default display 0; specify a virtual displayId > 0.", isError = true)
                    } else {
                        val ok = shizuku!!.releaseDisplay(displayId)
                        toolText(
                            if (ok) "Released virtual display $displayId."
                            else "Virtual display $displayId not found or not owned by AGY Go.",
                            isError = !ok,
                        )
                    }
                }
                "phone_shell" -> {
                    val command = args.optStringSafe("command", "").trim()
                    val timeoutSec = args.optInt("timeoutSec", 20).coerceIn(1, 120).toLong()
                    val shellMode = shellModeProvider()
                    if (command.isEmpty()) {
                        toolText("command is required.", isError = true)
                    } else {
                        val verdict = ShellGuard.judge(
                            mode = shellMode,
                            command = command,
                            allowed = shellAllowedProvider(),
                            sdcardOn = shellSdcardProvider(),
                        )
                        when (verdict) {
                            is ShellVerdict.Deny -> {
                                onShellAudit?.invoke(shellMode, command, "denied", null, verdict.reason)
                                toolText(verdict.reason, isError = true)
                            }
                            ShellVerdict.Allow -> {
                                if (!RootAccessibilityKeeper.isRootAvailable()) {
                                    val msg = "Android 宿主机 Root 权限不可用，请先在 KernelSU / Magisk 为 AGY Go 授权 Root。"
                                    onShellAudit?.invoke(shellMode, command, "error", null, msg)
                                    toolText(msg, isError = true)
                                } else {
                                    executeHostRootShell(shellMode, command, timeoutSec)
                                }
                            }
                        }
                    }
                }
                "phone_deliver_file" -> {
                    executeDeliverFile(args)
                }
                else -> toolText("Unknown phone tool: $toolName", isError = true)
            }
            onAudit(toolName, summary, if (out.optBoolean("isError")) "failed" else "ok")
            out
        } catch (e: Throwable) {
            onAudit(toolName, "$summary (${e.message})", "error")
            toolText("Phone tool error: ${e.message}", isError = true)
        }
    }

    private fun describeToolCall(
        name: String,
        args: JSONObject,
        redactInput: Boolean = false,
        resolvedTarget: RutoUiXmlParser.InstalledAppEntry? = null,
    ): String {
        val displayId = args.optInt("displayId", 0).coerceAtLeast(0)
        val dispTag = if (displayId > 0) " [虚拟屏 #$displayId]" else ""
        return when (name) {
            "phone_get_screen" -> "读取屏幕元素树$dispTag"
            "phone_screenshot" -> "截取屏幕图像$dispTag"
            "phone_tap" -> "点击 (${args.optInt("x")}, ${args.optInt("y")})$dispTag"
            "phone_double_tap" -> "双击 (${args.optInt("x")}, ${args.optInt("y")})$dispTag"
            "phone_long_press" -> "长按 (${args.optInt("x")}, ${args.optInt("y")})$dispTag"
            "phone_swipe" -> "滑动 (${args.optInt("x1")},${args.optInt("y1")}) -> (${args.optInt("x2")},${args.optInt("y2")})$dispTag"
            "phone_input_text" -> {
                val raw = args.optStringSafe("text", "")
                val sensitive = redactInput || SafetyGate.findSensitiveKeyword(raw) != null
                if (sensitive) "键入文本 [已脱敏 ${raw.length} 字符]$dispTag" else "键入「${raw.take(24)}」$dispTag"
            }
            "phone_clear_text" -> "清空输入框文本$dispTag"
            "phone_press_key" -> "按下按键 ${args.optStringSafe("key", "")}$dispTag"
            "phone_launch_app" -> {
                val label = resolvedTarget?.label
                    ?: args.optStringSafe("appName", "").ifEmpty { args.optStringSafe("packageName", "") }
                "打开应用 $label$dispTag"
            }
            "phone_list_apps" -> "列出已安装应用"
            "phone_list_displays" -> "列出可用屏幕与虚拟屏"
            "phone_create_display" -> "创建后台虚拟屏幕"
            "phone_release_display" -> "销毁虚拟屏幕 #$displayId"
            "phone_shell" -> "宿主机 Root 命令：${args.optStringSafe("command", "").take(64)}"
            "phone_deliver_file" -> {
                val p = args.optStringSafe("filename", "").ifBlank {
                    args.optStringSafe("path", "").substringAfterLast('/')
                }
                "交付文件：$p"
            }
            else -> name
        }
    }

    private fun JSONObject.optStringSafe(key: String, fallback: String): String =
        if (isNull(key)) fallback else optString(key, fallback)

    private fun toolCatalog(): JSONArray = JSONArray().apply {
        val displayIdProp = JSONObject()
            .put("type", "integer")
            .put("description", "Target display ID (0 = main screen, >0 = background virtual display from phone_create_display).")
        val normalizedProp = JSONObject()
            .put("type", "boolean")
            .put("description", "When true, interpret coordinates in 0..1000 normalized display space instead of raw pixels.")

        put(
            toolDef(
                "phone_get_screen",
                "Read the active Android app package, dimensions, and interactive UI element tree with coordinates.",
                JSONObject().put("displayId", displayIdProp),
            ),
        )
        put(
            toolDef(
                "phone_screenshot",
                "Capture a JPEG screenshot of the main screen or a background virtual display (returns image + logical width/height).",
                JSONObject().put("displayId", displayIdProp),
            ),
        )
        put(
            toolDef(
                "phone_tap",
                "Tap the screen at pixel coordinates (x, y), or 0..1000 coordinates when normalized=true.",
                JSONObject()
                    .put("x", JSONObject().put("type", "number"))
                    .put("y", JSONObject().put("type", "number"))
                    .put("durationMs", JSONObject().put("type", "integer"))
                    .put("displayId", displayIdProp)
                    .put("normalized", normalizedProp),
                listOf("x", "y"),
            ),
        )
        put(
            toolDef(
                "phone_double_tap",
                "Double-tap the screen at coordinates (x, y) on the main or virtual display.",
                JSONObject()
                    .put("x", JSONObject().put("type", "number"))
                    .put("y", JSONObject().put("type", "number"))
                    .put("displayId", displayIdProp)
                    .put("normalized", normalizedProp),
                listOf("x", "y"),
            ),
        )
        put(
            toolDef(
                "phone_long_press",
                "Long-press the screen at coordinates (x, y) for durationMs (default 800ms).",
                JSONObject()
                    .put("x", JSONObject().put("type", "number"))
                    .put("y", JSONObject().put("type", "number"))
                    .put("durationMs", JSONObject().put("type", "integer"))
                    .put("displayId", displayIdProp)
                    .put("normalized", normalizedProp),
                listOf("x", "y"),
            ),
        )
        put(
            toolDef(
                "phone_swipe",
                "Swipe smoothly from (x1, y1) to (x2, y2) on the main or virtual display.",
                JSONObject()
                    .put("x1", JSONObject().put("type", "number"))
                    .put("y1", JSONObject().put("type", "number"))
                    .put("x2", JSONObject().put("type", "number"))
                    .put("y2", JSONObject().put("type", "number"))
                    .put("durationMs", JSONObject().put("type", "integer"))
                    .put("displayId", displayIdProp)
                    .put("normalized", normalizedProp),
                listOf("x1", "y1", "x2", "y2"),
            ),
        )
        put(
            toolDef(
                "phone_input_text",
                "Type Unicode/Chinese/English text into the currently focused field (uses Shizuku auxiliary IME when available, with Accessibility fallback).",
                JSONObject()
                    .put("text", JSONObject().put("type", "string"))
                    .put("clear", JSONObject().put("type", "boolean").put("description", "Clear existing text before typing."))
                    .put("displayId", displayIdProp),
                listOf("text"),
            ),
        )
        put(
            toolDef(
                "phone_clear_text",
                "Clear text in the currently focused input field.",
                JSONObject().put("displayId", displayIdProp),
            ),
        )
        put(
            toolDef(
                "phone_press_key",
                "Press an Android key: back, home, recents, enter, delete, notifications, quick_settings, volume_up, volume_down, power, or numeric KEYCODE.",
                JSONObject()
                    .put("key", JSONObject().put("type", "string"))
                    .put("displayId", displayIdProp),
                listOf("key"),
            ),
        )
        put(
            toolDef(
                "phone_launch_app",
                "Launch an installed Android app by exact packageName OR fuzzy appName (e.g. '微信', '设置', 'Chrome'), optionally onto a background virtual displayId.",
                JSONObject()
                    .put("packageName", JSONObject().put("type", "string"))
                    .put("appName", JSONObject().put("type", "string"))
                    .put("displayId", displayIdProp),
            ),
        )
        put(
            toolDef(
                "phone_list_apps",
                "List installed launchable Android apps and their package names (optionally filtered by query).",
                JSONObject().put("query", JSONObject().put("type", "string")),
            ),
        )
        put(
            toolDef(
                "phone_list_displays",
                "List all physical and AGY-managed background virtual displays with their displayId, resolution, and foreground app (requires Shizuku).",
                JSONObject(),
            ),
        )
        put(
            toolDef(
                "phone_create_display",
                "Create an isolated background virtual display (requires Shizuku) so you can launch and operate apps without disturbing the user's main screen.",
                JSONObject()
                    .put("name", JSONObject().put("type", "string"))
                    .put("width", JSONObject().put("type", "integer"))
                    .put("height", JSONObject().put("type", "integer"))
                    .put("densityDpi", JSONObject().put("type", "integer")),
            ),
        )
        put(
            toolDef(
                "phone_release_display",
                "Release a background virtual display previously created with phone_create_display (requires Root or Shizuku).",
                JSONObject().put("displayId", displayIdProp),
                listOf("displayId"),
            ),
        )
        put(
            toolDef(
                "phone_shell",
                "Execute a command directly on the Android host with Root (su) privileges (e.g. dumpsys, pm, am, settings, sqlite3). Governed by the user's 3-tier Terminal Permission mode (original=off, safe=allowlist, full=unrestricted root).",
                JSONObject()
                    .put("command", JSONObject().put("type", "string").put("description", "Shell command to execute on the Android host via su -c."))
                    .put("timeoutSec", JSONObject().put("type", "integer").put("description", "Timeout in seconds (1..120, default 20).")),
                listOf("command"),
            ),
        )
        put(
            toolDef(
                "phone_deliver_file",
                "Deliver a finished file (e.g. APK, PDF, image, report, zip) to the user as an interactive delivery card in the chat UI. Automatically stages files from either Android host storage or the Droidspaces container so the user can tap to install/open/share/save.",
                JSONObject()
                    .put("path", JSONObject().put("type", "string").put("description", "Absolute path to the file (either on Android host or inside the Droidspaces container)."))
                    .put("description", JSONObject().put("type", "string").put("description", "Short user-facing summary shown under the filename on the delivery card."))
                    .put("filename", JSONObject().put("type", "string").put("description", "Optional display filename override (defaults to basename of path).")),
                listOf("path"),
            ),
        )
    }

    private fun executeDeliverFile(args: JSONObject): JSONObject {
        val rawPath = args.optStringSafe("path", "").trim()
        val description = args.optStringSafe("description", "").trim()
        val overrideName = args.optStringSafe("filename", "").trim()
        if (rawPath.isEmpty()) {
            return toolText("path is required.", isError = true)
        }
        val baseName = (overrideName.ifBlank { rawPath.substringAfterLast('/') }).ifBlank { "deliverable.bin" }
        val safeName = sanitizeDeliverFileName(baseName)
        val deliveredDir = File(context.filesDir, "delivered").apply { mkdirs() }
        pruneDeliveredDir(deliveredDir, maxFiles = 40)

        // Add short timestamp prefix if another file with the same name is older,
        // or overwrite cleanly so repeated deliveries keep predictable filenames.
        val stagedFile = File(deliveredDir, safeName)
        val canonDir = deliveredDir.canonicalPath + File.separator
        if (!stagedFile.canonicalPath.startsWith(canonDir)) {
            return toolText("Invalid delivery filename: $safeName", isError = true)
        }

        val maxBytes = 250L * 1024 * 1024
        val md = MessageDigest.getInstance("SHA-256")
        var totalBytes = 0L

        val hostSrc = File(rawPath)
        if (hostSrc.exists() && hostSrc.isFile && hostSrc.canRead()) {
            val len = hostSrc.length()
            if (len > maxBytes) {
                return toolText("File exceeds 250 MB delivery limit ($len bytes).", isError = true)
            }
            if (hostSrc.canonicalPath != stagedFile.canonicalPath) {
                hostSrc.inputStream().use { input ->
                    FileOutputStream(stagedFile).use { output ->
                        val buf = ByteArray(32 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            totalBytes += n
                            if (totalBytes > maxBytes) {
                                stagedFile.delete()
                                return toolText("File exceeds 250 MB delivery limit.", isError = true)
                            }
                            md.update(buf, 0, n)
                            output.write(buf, 0, n)
                        }
                    }
                }
            } else {
                stagedFile.inputStream().use { input ->
                    val buf = ByteArray(32 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        totalBytes += n
                        md.update(buf, 0, n)
                    }
                }
            }
        } else {
            // Pull file from active Droidspaces container via Root `droidspaces run -- cat <path>`.
            val suBin = DroidspacesRuntime.findSuBinary()
            if (!RootAccessibilityKeeper.isRootAvailable()) {
                return toolText("File not found on Android host ($rawPath) and Root is unavailable to read from Droidspaces container.", isError = true)
            }
            val rtPrefs = context.getSharedPreferences("agy_runtime_prefs", Context.MODE_PRIVATE)
            val dsCfg = DroidspacesRuntime.Config(
                containerName = rtPrefs.getString("droidspaces_container", DroidspacesRuntime.DEFAULT_CONTAINER_NAME)
                    ?: DroidspacesRuntime.DEFAULT_CONTAINER_NAME,
                user = rtPrefs.getString("droidspaces_user", "") ?: "",
                binaryPath = rtPrefs.getString("droidspaces_bin", DroidspacesRuntime.DEFAULT_BINARY_PATH)
                    ?: DroidspacesRuntime.DEFAULT_BINARY_PATH,
                agyPath = rtPrefs.getString("droidspaces_agy_path", DroidspacesRuntime.DEFAULT_AGY_PATH)
                    ?: DroidspacesRuntime.DEFAULT_AGY_PATH,
                workdir = rtPrefs.getString("droidspaces_workdir", DroidspacesRuntime.DEFAULT_WORKDIR)
                    ?: DroidspacesRuntime.DEFAULT_WORKDIR,
            )
            var proc: Process? = null
            try {
                val cmd = DroidspacesRuntime.buildRunCommand(
                    config = dsCfg,
                    guestArgs = listOf("/bin/cat", rawPath),
                    guestWorkDir = "/",
                    guestEnv = emptyMap(),
                    forwardStdin = false,
                    suBinary = suBin,
                )
                proc = ProcessBuilder(cmd).start()
                runCatching { proc.outputStream.close() }
                val errOut = StringBuilder()
                val errReader = Thread({
                    runCatching {
                        proc.errorStream.bufferedReader(Charsets.UTF_8).use { r ->
                            val buf = CharArray(1024)
                            while (true) {
                                val n = r.read(buf)
                                if (n < 0) break
                                if (errOut.length < 4096) errOut.append(buf, 0, n)
                            }
                        }
                    }
                }, "agy-deliver-err").apply {
                    isDaemon = true
                    start()
                }
                var exceeded = false
                val outReader = Thread({
                    runCatching {
                        FileOutputStream(stagedFile).use { output ->
                            val buf = ByteArray(32 * 1024)
                            val input = proc.inputStream
                            while (true) {
                                val n = input.read(buf)
                                if (n < 0) break
                                totalBytes += n
                                if (totalBytes > maxBytes) {
                                    exceeded = true
                                    break
                                }
                                md.update(buf, 0, n)
                                output.write(buf, 0, n)
                            }
                        }
                    }
                }, "agy-deliver-out").apply {
                    isDaemon = true
                    start()
                }
                val finished = proc.waitFor(45, TimeUnit.SECONDS)
                if (!finished) {
                    proc.destroyForcibly()
                    stagedFile.delete()
                    return toolText("Timed out pulling file from Droidspaces container: $rawPath", isError = true)
                }
                outReader.join(3000)
                errReader.join(1000)
                if (exceeded) {
                    stagedFile.delete()
                    return toolText("File exceeds 250 MB delivery limit.", isError = true)
                }
                val code = proc.exitValue()
                if (code != 0 || totalBytes <= 0L) {
                    stagedFile.delete()
                    val detail = errOut.toString().trim().ifEmpty { "exit code $code" }
                    return toolText("Failed to read file from Droidspaces container ($rawPath): $detail", isError = true)
                }
            } catch (t: Throwable) {
                runCatching { proc?.destroyForcibly() }
                stagedFile.delete()
                return toolText("Failed to deliver file: ${t.message ?: t.javaClass.simpleName}", isError = true)
            }
        }

        // Best-effort mirror into /storage/emulated/0/Download/agy-worker/ if accessible on host.
        var downloadMirrorPath: String? = null
        runCatching {
            val outDir = File(PhoneStorage.outputDir())
            if (outDir.exists() || outDir.mkdirs()) {
                val mirror = File(outDir, safeName)
                if (mirror.canonicalPath != stagedFile.canonicalPath) {
                    stagedFile.inputStream().use { input ->
                        FileOutputStream(mirror).use { output ->
                            input.copyTo(output, bufferSize = 32 * 1024)
                        }
                    }
                }
                if (mirror.exists() && mirror.length() == totalBytes) {
                    downloadMirrorPath = mirror.absolutePath
                }
            }
        }

        val sha256 = md.digest().joinToString("") { "%02x".format(it) }
        val mime = inferDeliverMimeType(safeName)
        val payload = JSONObject()
            .put("delivered", true)
            .put("path", rawPath)
            .put("hostPath", stagedFile.absolutePath)
            .put("filename", safeName)
            .put("description", description)
            .put("sizeBytes", totalBytes)
            .put("mimeType", mime)
            .put("sha256", sha256)
        if (downloadMirrorPath != null) {
            payload.put("downloadPath", downloadMirrorPath)
        }
        return toolText(payload.toString())
    }

    private fun sanitizeDeliverFileName(raw: String): String {
        val cleaned = raw
            .replace(Regex("[/\\\\:\\*\\?\"<>|\\x00-\\x1F]"), "_")
            .replace("..", "_")
            .trim()
            .trim('.')
        return cleaned.ifBlank { "deliverable_${System.currentTimeMillis()}.bin" }.take(160)
    }

    private fun pruneDeliveredDir(dir: File, maxFiles: Int) {
        runCatching {
            val files = dir.listFiles()?.filter { it.isFile }?.sortedByDescending { it.lastModified() } ?: return
            for (i in maxFiles until files.size) {
                files[i].delete()
            }
        }
    }

    private fun inferDeliverMimeType(name: String): String {
        return when (name.substringAfterLast('.', "").lowercase(Locale.ROOT)) {
            "apk" -> "application/vnd.android.package-archive"
            "pdf" -> "application/pdf"
            "zip", "gz", "tar", "7z" -> "application/zip"
            "png" -> "image/png"
            "jpg", "jpeg" -> "image/jpeg"
            "webp" -> "image/webp"
            "gif" -> "image/gif"
            "mp4" -> "video/mp4"
            "mp3" -> "audio/mpeg"
            "md", "markdown" -> "text/markdown"
            "html", "htm" -> "text/html"
            "json" -> "application/json"
            "txt", "log", "csv", "yaml", "yml", "xml", "dart", "kt", "py", "sh", "js", "ts" -> "text/plain"
            else -> "application/octet-stream"
        }
    }

    private fun executeHostRootShell(shellMode: ShellMode, command: String, timeoutSec: Long): JSONObject {
        var proc: Process? = null
        val outDir = runCatching { context.cacheDir }.getOrNull()
            ?: File(System.getProperty("java.io.tmpdir") ?: "/data/local/tmp")
        val outFile = File(outDir, ".agy_shell_${System.nanoTime()}.out")
        return try {
            val suBin = DroidspacesRuntime.findSuBinary()
            proc = ProcessBuilder(suBin, "-c", command)
                .redirectErrorStream(true)
                .redirectOutput(outFile)
                .redirectInput(ProcessBuilder.Redirect.from(File("/dev/null")))
                .start()
            val finished = proc.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
            }
            val maxBytes = 64 * 1024
            val rawOut = runCatching {
                if (!outFile.exists()) {
                    ""
                } else if (outFile.length() > maxBytes) {
                    val buf = ByteArray(maxBytes)
                    val n = outFile.inputStream().use { it.read(buf) }
                    String(buf, 0, maxOf(n, 0), Charsets.UTF_8) + "\n…（输出已截断至 64 KB）"
                } else {
                    outFile.readText(Charsets.UTF_8)
                }
            }.getOrDefault("")

            if (!finished) {
                onShellAudit?.invoke(shellMode, command, "timeout", null, "超时 ${timeoutSec}s")
                return toolText("Host root shell timed out after ${timeoutSec}s.\n$rawOut", isError = true)
            }
            val code = proc.exitValue()
            onShellAudit?.invoke(shellMode, command, if (code == 0) "ok" else "failed", code, null)
            val payload = JSONObject()
                .put("exitCode", code)
                .put("mode", shellMode.key)
                .put("output", rawOut)
            toolText(payload.toString(), isError = code != 0)
        } catch (t: Throwable) {
            runCatching { proc?.destroyForcibly() }
            val msg = t.message ?: t.javaClass.simpleName
            onShellAudit?.invoke(shellMode, command, "error", null, msg)
            toolText("Host root shell failed: $msg", isError = true)
        } finally {
            runCatching { outFile.delete() }
        }
    }

    private fun toolDef(
        name: String,
        description: String,
        properties: JSONObject,
        required: List<String> = emptyList(),
    ): JSONObject = JSONObject().apply {
        put("name", name)
        put("description", description)
        put(
            "inputSchema",
            JSONObject()
                .put("type", "object")
                .put("properties", properties)
                .put("required", JSONArray(required)),
        )
    }

    private fun toolText(text: String, isError: Boolean = false): JSONObject = JSONObject().apply {
        put(
            "content",
            JSONArray().put(JSONObject().put("type", "text").put("text", text)),
        )
        put("isError", isError)
    }

    private fun rpcResult(id: Any, result: JSONObject): JSONObject = JSONObject().apply {
        put("jsonrpc", "2.0")
        put("id", id)
        put("result", result)
    }

    private fun rpcError(id: Any, code: Int, message: String): JSONObject = JSONObject().apply {
        put("jsonrpc", "2.0")
        put("id", id)
        put("error", JSONObject().put("code", code).put("message", message))
    }

    private fun readUntilCrlfCrlf(input: BufferedInputStream): ByteArray? {
        val baos = ByteArrayOutputStream()
        var state = 0
        while (baos.size() < 32 * 1024) {
            val b = input.read()
            if (b < 0) return null
            baos.write(b)
            state = when (state) {
                0 -> if (b == '\r'.code) 1 else 0
                1 -> when (b) {
                    '\n'.code -> 2
                    '\r'.code -> 1
                    else -> 0
                }
                2 -> if (b == '\r'.code) 3 else 0
                3 -> when (b) {
                    '\n'.code -> return baos.toByteArray()
                    '\r'.code -> 1
                    else -> 0
                }
                else -> 0
            }
        }
        return null
    }

    private fun readFixedBody(input: BufferedInputStream, contentLength: Int): ByteArray? {
        val out = ByteArrayOutputStream(minOf(contentLength, 8192))
        val scratch = ByteArray(8192)
        var remaining = contentLength
        while (remaining > 0) {
            val n = input.read(scratch, 0, minOf(scratch.size, remaining))
            if (n < 0) return null
            out.write(scratch, 0, n)
            remaining -= n
        }
        return out.toByteArray()
    }

    private fun readChunkedBody(input: BufferedInputStream, maxBytes: Int): ByteArray? {
        val out = ByteArrayOutputStream()
        val scratch = ByteArray(8192)
        while (true) {
            val sizeLine = readCrlfLine(input) ?: return null
            val hex = sizeLine.substringBefore(';').trim()
            val chunkSize = hex.toIntOrNull(16) ?: return null
            if (chunkSize < 0) return null
            if (chunkSize == 0) {
                // Consume bounded trailing headers until blank line.
                var trailers = 0
                while (trailers < MAX_TRAILER_LINES) {
                    val trailer = readCrlfLine(input) ?: return null
                    if (trailer.isEmpty()) return out.toByteArray()
                    trailers++
                }
                return null
            }
            if (chunkSize > maxBytes - out.size()) return null
            var remaining = chunkSize
            while (remaining > 0) {
                val n = input.read(scratch, 0, minOf(scratch.size, remaining))
                if (n < 0) return null
                out.write(scratch, 0, n)
                remaining -= n
            }
            // Consume CRLF terminating this chunk.
            val cr = input.read()
            val lf = input.read()
            if (cr != '\r'.code || lf != '\n'.code) return null
        }
    }

    private fun readCrlfLine(input: BufferedInputStream): String? {
        val baos = ByteArrayOutputStream()
        while (baos.size() < 4096) {
            val b = input.read()
            if (b < 0) return null
            if (b == '\r'.code) {
                val next = input.read()
                if (next == '\n'.code) {
                    return String(baos.toByteArray(), Charsets.ISO_8859_1)
                }
                return null
            }
            baos.write(b)
        }
        return null
    }

    private fun writeHttp(
        output: java.io.OutputStream,
        status: Int,
        reason: String,
        body: String,
        extraHeaders: String = "",
    ) {
        val bytes = body.toByteArray(Charsets.UTF_8)
        val contentType = if (bytes.isNotEmpty()) {
            "Content-Type: application/json; charset=utf-8\r\n"
        } else {
            ""
        }
        val headers = "HTTP/1.1 $status $reason\r\n" +
            contentType +
            "Content-Length: ${bytes.size}\r\n" +
            extraHeaders +
            "Connection: close\r\n\r\n"
        output.write(headers.toByteArray(Charsets.ISO_8859_1))
        if (bytes.isNotEmpty()) output.write(bytes)
        output.flush()
    }

    companion object {
        private const val MAX_BODY_BYTES = 2 * 1024 * 1024
        private const val MAX_BATCH_SIZE = 16
        private const val MAX_TRAILER_LINES = 32

        val TOOL_NAMES = listOf(
            "phone_get_screen",
            "phone_screenshot",
            "phone_tap",
            "phone_double_tap",
            "phone_long_press",
            "phone_swipe",
            "phone_input_text",
            "phone_clear_text",
            "phone_press_key",
            "phone_launch_app",
            "phone_list_apps",
            "phone_list_displays",
            "phone_create_display",
            "phone_release_display",
            "phone_shell",
            "phone_deliver_file",
        )

        internal fun isAllowedOrigin(origin: String?): Boolean {
            if (origin.isNullOrBlank()) return true
            val uri = try {
                URI(origin.trim())
            } catch (_: Throwable) {
                return false
            }
            val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return false
            if (scheme != "http") return false
            if (!uri.userInfo.isNullOrEmpty()) return false
            val host = uri.host?.lowercase(Locale.ROOT) ?: return false
            return host == "127.0.0.1" || host == "localhost" || host == "[::1]"
        }

        private fun generateToken(): String {
            val bytes = ByteArray(24)
            SecureRandom().nextBytes(bytes)
            return bytes.joinToString("") { "%02x".format(it) }
        }
    }
}
