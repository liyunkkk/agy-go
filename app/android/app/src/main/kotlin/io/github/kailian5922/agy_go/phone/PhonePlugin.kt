package io.github.kailian5922.agy_go.phone

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.view.MotionEvent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * Flutter MethodChannel / EventChannel adapter (`agy/phone`, `agy/phone/events`) backed by the
 * process-wide [PhoneController] singleton. Disposing this plugin on Activity teardown detaches
 * only the Flutter sink and preview textures without stopping the active MCP server.
 */
class PhonePlugin(
    private val context: Context,
    messenger: BinaryMessenger,
    private val textureRegistry: TextureRegistry? = null,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private data class PreviewTextureBinding(
        val displayId: Int,
        val width: Int,
        val height: Int,
        val producer: TextureRegistry.SurfaceProducer,
        @Volatile var released: Boolean = false,
    )

    private val controller = PhoneController.get(context)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL)
    private val previewTextures = ConcurrentHashMap<Long, PreviewTextureBinding>()
    private val gestureDownTimes = ConcurrentHashMap<Int, Long>()
    private val previewExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "agy-vdisplay-preview").apply { isDaemon = true }
    }

    @Volatile private var eventSink: EventChannel.EventSink? = null
    @Volatile private var disposed: Boolean = false

    private val listener: (Map<String, Any?>) -> Unit = { event ->
        if (!disposed) {
            mainHandler.post {
                if (disposed) return@post
                try {
                    eventSink?.success(event)
                } catch (_: Throwable) {}
            }
        }
    }

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    private fun runOnPreviewExecutor(task: () -> Unit): Boolean {
        if (previewExecutor.isShutdown) return false
        return try {
            previewExecutor.execute(task)
            true
        } catch (_: RejectedExecutionException) {
            false
        }
    }

    /** Called by MainActivity.onResume() so returning from Accessibility Settings updates immediately. */
    fun onResume() {
        controller.refreshStatus()
    }

    private fun attachDisplayPreview(
        displayId: Int,
        reqWidth: Int,
        reqHeight: Int,
        result: MethodChannel.Result,
    ) {
        val registry = textureRegistry
        if (disposed || registry == null || displayId <= 0) {
            result.success(null)
            return
        }
        val safeW = reqWidth.coerceIn(120, 3200)
        val safeH = reqHeight.coerceIn(120, 3200)

        // Detach any stale preview binding for the same virtual display first.
        for ((existingId, existing) in previewTextures.entries.toList()) {
            if (existing.displayId == displayId) {
                detachDisplayPreviewInternal(existingId)
            }
        }

        val producer = try {
            registry.createSurfaceProducer(TextureRegistry.SurfaceLifecycle.resetInBackground)
        } catch (_: Throwable) {
            try {
                registry.createSurfaceProducer()
            } catch (e: Throwable) {
                result.error("PREVIEW_TEXTURE_FAILED", e.message, null)
                return
            }
        }
        producer.setSize(safeW, safeH)
        val textureId = producer.id()
        val binding = PreviewTextureBinding(
            displayId = displayId,
            width = safeW,
            height = safeH,
            producer = producer,
        )
        previewTextures[textureId] = binding

        producer.setCallback(
            object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    if (disposed || binding.released) return
                    producer.setSize(binding.width, binding.height)
                    val surface = try {
                        producer.surface
                    } catch (_: Throwable) {
                        null
                    } ?: return
                    runOnPreviewExecutor {
                        if (!disposed && !binding.released) {
                            controller.shizuku.setDisplaySurface(binding.displayId, surface)
                        }
                    }
                }

                override fun onSurfaceCleanup() {
                    if (binding.released) return
                    runOnPreviewExecutor {
                        if (!binding.released && previewTextures[textureId] === binding) {
                            controller.shizuku.setDisplaySurface(binding.displayId, null)
                        }
                    }
                }
            },
        )

        val surface = try {
            producer.surface
        } catch (e: Throwable) {
            previewTextures.remove(textureId)
            runCatching { producer.release() }
            result.error("PREVIEW_SURFACE_FAILED", e.message, null)
            return
        }
        runOnPreviewExecutor {
            if (!disposed && !binding.released) {
                controller.shizuku.setDisplaySurface(displayId, surface)
            }
        }
        result.success(
            mapOf(
                "textureId" to textureId,
                "width" to safeW,
                "height" to safeH,
            ),
        )
    }

    private fun detachDisplayPreviewInternal(textureId: Long) {
        val binding = previewTextures.remove(textureId) ?: return
        binding.released = true
        runCatching { binding.producer.setCallback(null) }
        val scheduled = runOnPreviewExecutor {
            controller.shizuku.setDisplaySurface(binding.displayId, null)
            mainHandler.post {
                runCatching { binding.producer.release() }
            }
        }
        if (!scheduled) {
            mainHandler.post {
                runCatching { binding.producer.release() }
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> result.success(controller.statusSnapshot())
            "setEnabled" -> {
                val want = call.argument<Boolean>("enabled") ?: false
                controller.setEnabledAsync(want) { snap ->
                    result.success(snap)
                }
            }
            "setSafetyMode" -> {
                result.success(controller.setSafetyMode(call.argument<String>("mode")))
            }
            "setAppRule" -> {
                val pkg = call.argument<String>("packageName") ?: ""
                val rule = call.argument<String>("rule")
                result.success(controller.setAppRule(pkg, rule))
            }
            "setBackendMode" -> {
                controller.setBackendModeAsync(call.argument<String>("mode")) { snap ->
                    result.success(snap)
                }
            }
            "requestShizukuPermission" -> {
                result.success(controller.requestShizukuPermission())
            }
            "openShizukuApp" -> {
                result.success(controller.openShizukuApp())
            }
            "connectRootPrivileged" -> {
                controller.connectRootPrivilegedAsync { res ->
                    result.success(res)
                }
            }
            "setAutoRestoreAccessibility" -> {
                val want = call.argument<Boolean>("enabled") ?: false
                controller.setAutoRestoreAccessibilityAsync(want) { snap ->
                    result.success(snap)
                }
            }
            "restoreAccessibilityNow" -> {
                controller.restoreAccessibilityNowAsync { res ->
                    result.success(res)
                }
            }
            "grantAllPermissionsWithRoot" -> {
                controller.grantAllPermissionsWithRootAsync { res ->
                    result.success(res)
                }
            }
            "setShellMode" -> {
                result.success(controller.setShellMode(call.argument<String>("mode")))
            }
            "setShellAllowedCommands" -> {
                val rawList = call.argument<List<*>>("commands") ?: emptyList<Any>()
                val cmds = rawList.mapNotNull { it?.toString() }
                result.success(controller.setShellAllowedCommands(cmds))
            }
            "setShellSdcardAllowed" -> {
                val allow = call.argument<Boolean>("allowed") ?: false
                result.success(controller.setShellSdcardAllowed(allow))
            }
            "clearShellHistory" -> {
                result.success(controller.clearShellHistory())
            }
            "listDisplays" -> {
                controller.listDisplaysAsync { displays ->
                    result.success(displays)
                }
            }
            "createVirtualDisplay" -> {
                val name = call.argument<String>("name")
                val width = call.argument<Int>("width") ?: 0
                val height = call.argument<Int>("height") ?: 0
                val densityDpi = call.argument<Int>("densityDpi") ?: 0
                controller.createVirtualDisplayAsync(name, width, height, densityDpi) { res ->
                    result.success(res)
                }
            }
            "releaseDisplay" -> {
                val displayId = call.argument<Int>("displayId") ?: -1
                controller.releaseDisplayAsync(displayId) { ok ->
                    result.success(ok)
                }
            }
            "attachDisplayPreview" -> {
                val displayId = call.argument<Int>("displayId") ?: -1
                val width = call.argument<Int>("width") ?: 1080
                val height = call.argument<Int>("height") ?: 2400
                attachDisplayPreview(displayId, width, height, result)
            }
            "detachDisplayPreview" -> {
                val textureId = (call.argument<Any>("textureId") as? Number)?.toLong() ?: -1L
                if (textureId >= 0L) {
                    detachDisplayPreviewInternal(textureId)
                }
                result.success(true)
            }
            "injectDisplayTouch" -> {
                val displayId = call.argument<Int>("displayId") ?: -1
                val x = (call.argument<Any>("x") as? Number)?.toFloat() ?: 0f
                val y = (call.argument<Any>("y") as? Number)?.toFloat() ?: 0f
                val action = call.argument<Int>("action") ?: MotionEvent.ACTION_DOWN
                if (displayId > 0 &&
                    (action == MotionEvent.ACTION_DOWN ||
                        action == MotionEvent.ACTION_MOVE ||
                        action == MotionEvent.ACTION_UP ||
                        action == MotionEvent.ACTION_CANCEL)
                ) {
                    val downTime = if (action == MotionEvent.ACTION_DOWN) {
                        SystemClock.uptimeMillis().also { gestureDownTimes[displayId] = it }
                    } else {
                        gestureDownTimes[displayId] ?: SystemClock.uptimeMillis()
                    }
                    runOnPreviewExecutor {
                        controller.shizuku.injectTouchMotion(x, y, action, downTime, displayId)
                    }
                }
                result.success(true)
            }
            "launchAppOnDisplay" -> {
                val query = call.argument<String>("query") ?: ""
                val displayId = call.argument<Int>("displayId") ?: 0
                controller.launchAppOnDisplayAsync(query, displayId) { res ->
                    result.success(res)
                }
            }
            "pressKeyOnDisplay" -> {
                val displayId = call.argument<Int>("displayId") ?: 0
                val key = call.argument<String>("key") ?: "back"
                controller.pressKeyOnDisplayAsync(displayId, key) { ok ->
                    result.success(ok)
                }
            }
            "inputTextOnDisplay" -> {
                val displayId = call.argument<Int>("displayId") ?: 0
                val text = call.argument<String>("text") ?: ""
                val clear = call.argument<Boolean>("clear") ?: false
                controller.inputTextOnDisplayAsync(displayId, text, clear) { ok ->
                    result.success(ok)
                }
            }
            "listInstalledApps" -> {
                controller.listInstalledAppsAsync { apps ->
                    result.success(apps)
                }
            }
            "resolveApproval" -> {
                val id = call.argument<String>("id") ?: ""
                val approved = call.argument<Boolean>("approved") ?: false
                result.success(controller.resolveApproval(id, approved))
            }
            "emergencyStop" -> {
                controller.emergencyStopAsync {
                    result.success(null)
                }
            }
            "openAccessibilitySettings" -> {
                val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                try {
                    context.startActivity(intent)
                    result.success(true)
                } catch (e: Throwable) {
                    result.error("OPEN_SETTINGS_FAILED", e.message, null)
                }
            }
            "openAppDetails" -> {
                val intent = Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${context.packageName}"),
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                try {
                    context.startActivity(intent)
                    result.success(true)
                } catch (e: Throwable) {
                    result.error("OPEN_DETAILS_FAILED", e.message, null)
                }
            }
            "runSelfCheck" -> {
                controller.runSelfCheck { report ->
                    result.success(report)
                }
            }
            "getAuditLog" -> {
                result.success(controller.getAuditLog())
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        controller.addListener(listener)
    }

    override fun onCancel(arguments: Any?) {
        controller.removeListener(listener)
        eventSink = null
    }

    fun dispose() {
        disposed = true
        controller.removeListener(listener)
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        // Clear pending status/event callbacks BEFORE scheduling preview detach + producer.release(),
        // so producer.release() runs on Main Thread right after setDisplaySurface(null) finishes.
        mainHandler.removeCallbacksAndMessages(null)
        for (textureId in previewTextures.keys.toList()) {
            detachDisplayPreviewInternal(textureId)
        }
        previewExecutor.shutdown()
    }

    companion object {
        const val METHOD_CHANNEL = "agy/phone"
        const val EVENT_CHANNEL = "agy/phone/events"
    }
}
