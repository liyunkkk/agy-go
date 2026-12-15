package io.github.kailian5922.agy_go.phone

import android.accessibilityservice.AccessibilityServiceInfo
import android.annotation.SuppressLint
import android.app.UiAutomation
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.PixelFormat
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.Display
import android.view.InputDevice
import android.view.InputEvent
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.PixelCopy
import android.view.Surface
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import androidx.annotation.Keep
import org.json.JSONArray
import org.json.JSONObject
import org.lsposed.hiddenapibypass.HiddenApiBypass
import java.io.ByteArrayOutputStream
import java.io.File
import java.lang.reflect.Constructor
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.util.UUID
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.system.exitProcess

/**
 * Privileged Shizuku UserService (runs in shell UID 2000 or root UID 0) adapted from
 * iamr0s/Ruto-GLM (Apache-2.0):
 * - VirtualDisplay creation, live surface re-attachment, release, and PixelCopy / screencap capture
 * - Multi-display IInputManager event injection (click, double-click, long-press, cubic-eased swipe, keys)
 * - Activity launching on arbitrary displayId via `am start --display`
 * - Multi-display UI hierarchy dump (in-process UiAutomation + fallback `uiautomator dump`) & foreground resolution
 * - System IME enable/switch (`ime enable/set/disable`) for reliable Unicode/Chinese input
 */
@Keep
@SuppressLint("PrivateApi")
class RutoShizukuUserService : IRutoControlService.Stub {

    private data class ManagedDisplay(
        val displayId: Int,
        val name: String,
        val width: Int,
        val height: Int,
        val densityDpi: Int,
        val virtualDisplay: VirtualDisplay,
        val imageReader: ImageReader,
        @Volatile var activeSurface: Surface,
        @Volatile var hasExternalSurface: Boolean = false,
    )

    private data class ExecDetailedResult(
        val exitCode: Int,
        val stdout: String,
        val stderr: String,
        val timedOut: Boolean,
        val error: String? = null,
    )

    private val serviceContext: Context?
    private val uidContext: Context?
    private val managedDisplays = ConcurrentHashMap<Int, ManagedDisplay>()
    private val pixelCopyThread = HandlerThread("agy-ruto-pixelcopy").apply { start() }
    private val pixelCopyHandler = Handler(pixelCopyThread.looper)
    /** Dedicated non-blocked Looper strictly for UiAutomation accessibility event callbacks. */
    private val uiAutoThread = HandlerThread("agy-ruto-uiauto-cb").apply { start() }
    /**
     * Single-threaded non-Binder worker owning the reusable UiAutomation connection so
     * `Binder.getCallingUid()` is always `Process.myUid()` (shell 2000 / root 0) rather than
     * the incoming app Binder caller UID (`10xxx`).
     */
    private val uiAutoWorker = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "agy-ruto-uiauto-work").apply { isDaemon = true }
    }
    private var persistentUiAuto: UiAutomation? = null
    private var persistentUiAutoCtor: String = ""
    private var persistentUiAutoFlags: Int = -1
    private var persistentUiAutoIdleTask: ScheduledFuture<*>? = null
    private val uiAutoEventSeq = AtomicLong(0L)
    private val clipboardLock = Any()
    private val clipboardGen = AtomicLong(0L)

    @Volatile private var hiddenApiStatus: String = "n/a"
    @Volatile private var lastError: String? = null

    @Keep
    constructor(context: Context) : super() {
        initHiddenApiBypass()
        serviceContext = context
        uidContext = resolveUidContext(context)
    }

    @Keep
    constructor() : super() {
        initHiddenApiBypass()
        val fallback = resolveSystemContext()
        serviceContext = fallback
        uidContext = resolveUidContext(fallback)
    }

    override fun getLastError(): String? = lastError

    private fun initHiddenApiBypass() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            hiddenApiStatus = try {
                val ok = HiddenApiBypass.addHiddenApiExemptions("L", "")
                if (ok) {
                    "ok"
                } else {
                    val ok2 = HiddenApiBypass.setHiddenApiExemptions("L")
                    if (ok2) "ok(set)" else "returned-false"
                }
            } catch (t: Throwable) {
                val root = unwrapThrowable(t)
                val msg = "err:${root.javaClass.simpleName}:${root.message}"
                runCatching { Log.w(TAG, "HiddenApiBypass failed: $msg", root) }
                msg
            }
        } else {
            hiddenApiStatus = "api<28"
        }
    }

    private fun resolveActivityThread(): Any? {
        return try {
            val atClass = Class.forName("android.app.ActivityThread")
            atClass.getMethod("currentActivityThread").invoke(null)
                ?: atClass.getMethod("systemMain").invoke(null)
        } catch (_: Throwable) {
            null
        }
    }

    private fun resolveSystemContext(): Context? {
        return try {
            val at = resolveActivityThread() ?: return null
            at.javaClass.getMethod("getSystemContext").invoke(at) as? Context
        } catch (_: Throwable) {
            null
        }
    }

    /**
     * Resolves a Context whose `packageName` / `opPackageName` matches [Process.myUid]
     * (e.g. `com.android.shell` for Shizuku ADB UID 2000), ported from iamr0s/Ruto-GLM
     * (`NewProcess.getUIDContext`). Without this, `DisplayManager.createVirtualDisplay`
     * fails Android's `AppOpsManager.checkPackage(uid=2000, appPackage)` SecurityException.
     */
    private fun resolveUidContext(rawContext: Context?): Context? {
        val at = resolveActivityThread()
        val sysCtx = (try {
            at?.javaClass?.getMethod("getSystemContext")?.invoke(at) as? Context
        } catch (_: Throwable) {
            null
        }) ?: rawContext ?: return null

        val uid = Process.myUid()
        val uidPackages = try {
            sysCtx.packageManager?.getPackagesForUid(uid)?.toList().orEmpty()
        } catch (_: Throwable) {
            emptyList()
        }
        val targetPkg = uidPackages.firstOrNull()
            ?: (if (uid == Process.SHELL_UID) "com.android.shell" else null)
            ?: return sysCtx

        if (rawContext != null &&
            rawContext.packageName == targetPkg &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || rawContext.opPackageName == targetPkg)
        ) {
            return rawContext
        }

        // Strategy 1: Exact Ruto-GLM / AndroidAppProcess ContextImpl.createAppContext(at, loadedApk)
        // which initializes both opPackageName and Android 12+ AttributionSource for com.android.shell.
        try {
            val pkgCtx = sysCtx.createPackageContext(
                targetPkg,
                Context.CONTEXT_IGNORE_SECURITY or Context.CONTEXT_INCLUDE_CODE,
            )
            var impl: Context = pkgCtx
            while (impl is android.content.ContextWrapper) {
                impl = impl.baseContext ?: break
            }
            if (at != null) {
                val loadedApk = (try {
                    at.javaClass.getMethod(
                        "peekPackageInfo",
                        String::class.java,
                        Boolean::class.javaPrimitiveType,
                    ).invoke(at, targetPkg, true)
                } catch (_: Throwable) {
                    null
                }) ?: (try {
                    impl.javaClass.getDeclaredField("mPackageInfo").apply { isAccessible = true }.get(impl)
                } catch (_: Throwable) {
                    null
                })
                if (loadedApk != null) {
                    val createAppCtx = impl.javaClass.getDeclaredMethod(
                        "createAppContext",
                        at.javaClass,
                        loadedApk.javaClass,
                    ).apply { isAccessible = true }
                    val appCtx = createAppCtx.invoke(null, at, loadedApk) as? Context
                    if (appCtx != null) return appCtx
                }
            }
            // Strategy 2: PackageContext directly (patch mOpPackageName/mBasePackageName if needed).
            patchContextPackageFields(impl, targetPkg)
            return pkgCtx
        } catch (t: Throwable) {
            lastError = "resolveUidContext($targetPkg) failed: ${t.javaClass.simpleName}: ${t.message}"
        }

        // Strategy 3: Patch opPackageName directly on a cloned package context if possible.
        return try {
            val pkgCtx = sysCtx.createPackageContext(targetPkg, Context.CONTEXT_IGNORE_SECURITY)
            patchContextPackageFields(pkgCtx, targetPkg)
            pkgCtx
        } catch (_: Throwable) {
            sysCtx
        }
    }

    private fun patchContextPackageFields(ctx: Context, targetPkg: String) {
        var impl: Context = ctx
        while (impl is android.content.ContextWrapper) {
            impl = impl.baseContext ?: break
        }
        for (fieldName in arrayOf("mBasePackageName", "mOpPackageName")) {
            try {
                val f = impl.javaClass.getDeclaredField(fieldName)
                f.isAccessible = true
                f.set(impl, targetPkg)
            } catch (_: Throwable) {}
        }
    }

    // ── Hidden framework reflection caches ───────────────────────────────────────────

    private val inputManager: Any? by lazy {
        try {
            val sm = Class.forName("android.os.ServiceManager")
            val binder = sm.getMethod("getService", String::class.java).invoke(null, Context.INPUT_SERVICE) as? IBinder
                ?: return@lazy null
            val stub = Class.forName("android.hardware.input.IInputManager\$Stub")
            stub.getMethod("asInterface", IBinder::class.java).invoke(null, binder)
        } catch (_: Throwable) {
            null
        }
    }

    private val setDisplayIdMethod: Method? by lazy {
        try {
            InputEvent::class.java.getMethod("setDisplayId", Int::class.javaPrimitiveType)
        } catch (_: Throwable) {
            null
        }
    }

    private val injectToTargetMethod: Method? by lazy {
        val mgr = inputManager ?: return@lazy null
        try {
            mgr.javaClass.getMethod(
                "injectInputEventToTarget",
                InputEvent::class.java,
                Int::class.javaPrimitiveType,
                Int::class.javaPrimitiveType,
            )
        } catch (_: Throwable) {
            null
        }
    }

    private val injectLegacyMethod: Method? by lazy {
        val mgr = inputManager ?: return@lazy null
        try {
            mgr.javaClass.getMethod(
                "injectInputEvent",
                InputEvent::class.java,
                Int::class.javaPrimitiveType,
            )
        } catch (_: Throwable) {
            null
        }
    }

    private val displayManagerGlobal: Any? by lazy {
        try {
            val cls = Class.forName("android.hardware.display.DisplayManagerGlobal")
            cls.getMethod("getInstance").invoke(null)
        } catch (_: Throwable) {
            null
        }
    }

    private val windowManager: Any? by lazy {
        try {
            val sm = Class.forName("android.os.ServiceManager")
            val binder = sm.getMethod("getService", String::class.java).invoke(null, Context.WINDOW_SERVICE) as? IBinder
                ?: return@lazy null
            val stub = Class.forName("android.view.IWindowManager\$Stub")
            stub.getMethod("asInterface", IBinder::class.java).invoke(null, binder)
        } catch (_: Throwable) {
            null
        }
    }

    private val setDisplayImePolicyMethod: Method? by lazy {
        val wm = windowManager ?: return@lazy null
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                wm.javaClass.getMethod(
                    "setDisplayImePolicy",
                    Int::class.javaPrimitiveType,
                    Int::class.javaPrimitiveType,
                )
            } else {
                wm.javaClass.getMethod(
                    "setShouldShowIme",
                    Int::class.javaPrimitiveType,
                    Boolean::class.javaPrimitiveType,
                )
            }
        } catch (_: Throwable) {
            null
        }
    }

    private data class DisplayMetricsInfo(
        val displayId: Int,
        val name: String,
        val width: Int,
        val height: Int,
        val densityDpi: Int,
        val physicalId: String?,
    )

    @SuppressLint("PrivateApi")
    private fun queryDisplayInfo(displayId: Int): DisplayMetricsInfo? {
        managedDisplays[displayId]?.let { m ->
            return DisplayMetricsInfo(m.displayId, m.name, m.width, m.height, m.densityDpi, null)
        }
        try {
            val dmg = displayManagerGlobal
            if (dmg != null) {
                val info = dmg.javaClass.getMethod("getDisplayInfo", Int::class.javaPrimitiveType)
                    .invoke(dmg, displayId)
                if (info != null) {
                    val cls = info.javaClass
                    val w = (cls.getField("logicalWidth").get(info) as? Int) ?: 0
                    val h = (cls.getField("logicalHeight").get(info) as? Int) ?: 0
                    val dpi = (cls.getField("logicalDensityDpi").get(info) as? Int) ?: 320
                    val name = (cls.getField("name").get(info) as? String)?.takeIf { it.isNotBlank() }
                        ?: if (displayId == Display.DEFAULT_DISPLAY) "主屏幕" else "屏幕 #$displayId"
                    val physId = extractPhysicalDisplayId(info, displayId)
                    if (w > 0 && h > 0) {
                        return DisplayMetricsInfo(displayId, name, w, h, dpi, physId)
                    }
                }
            }
        } catch (_: Throwable) {}

        // Fallback via public DisplayManager if DisplayManagerGlobal reflection fails.
        try {
            val dm = (uidContext ?: serviceContext)?.getSystemService(DisplayManager::class.java)
            val d = dm?.getDisplay(displayId)
            if (d != null) {
                val mode = d.mode
                @Suppress("DEPRECATION")
                val metrics = android.util.DisplayMetrics().also { d.getRealMetrics(it) }
                val w = if (mode != null && mode.physicalWidth > 0) mode.physicalWidth else metrics.widthPixels
                val h = if (mode != null && mode.physicalHeight > 0) mode.physicalHeight else metrics.heightPixels
                val dpi = metrics.densityDpi.takeIf { it > 0 } ?: 320
                val name = d.name?.takeIf { it.isNotBlank() } ?: "屏幕 #$displayId"
                return DisplayMetricsInfo(displayId, name, w, h, dpi, null)
            }
        } catch (_: Throwable) {}

        return null
    }

    @SuppressLint("PrivateApi")
    private fun extractPhysicalDisplayId(displayInfo: Any, displayId: Int): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return displayId.toString()
        return try {
            val addr = displayInfo.javaClass.getField("address").get(displayInfo) ?: return null
            if (!addr.javaClass.name.endsWith("Physical")) return null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                addr.javaClass.getMethod("getPhysicalDisplayId").invoke(addr)?.toString()
            } else {
                val f = addr.javaClass.getDeclaredField("mPhysicalDisplayId").apply { isAccessible = true }
                f.get(addr)?.toString()
            }
        } catch (_: Throwable) {
            null
        }
    }

    // ── Lifecycle ────────────────────────────────────────────────────────────────────

    override fun destroy() {
        try {
            uiAutoWorker.submit { disconnectPersistentUiAutomationOnWorker() }.get(1200, TimeUnit.MILLISECONDS)
        } catch (_: Throwable) {}
        try {
            uiAutoWorker.shutdownNow()
        } catch (_: Throwable) {}
        for (entry in managedDisplays.values) {
            try {
                entry.virtualDisplay.release()
            } catch (_: Throwable) {}
            try {
                entry.imageReader.close()
            } catch (_: Throwable) {}
        }
        managedDisplays.clear()
        try {
            pixelCopyThread.quitSafely()
        } catch (_: Throwable) {}
        try {
            uiAutoThread.quitSafely()
        } catch (_: Throwable) {}
        exitProcess(0)
    }

    override fun isAlive(): Boolean = true

    // ── Display management ───────────────────────────────────────────────────────────

    override fun listDisplaysJson(): String {
        val ids = LinkedHashSet<Int>()
        ids.add(Display.DEFAULT_DISPLAY)
        try {
            val dmg = displayManagerGlobal
            if (dmg != null) {
                val raw = dmg.javaClass.getMethod("getDisplayIds").invoke(dmg) as? IntArray
                if (raw != null) {
                    for (id in raw) ids.add(id)
                }
            }
        } catch (_: Throwable) {
            try {
                val dm = (uidContext ?: serviceContext)?.getSystemService(DisplayManager::class.java)
                dm?.displays?.forEach { ids.add(it.displayId) }
            } catch (_: Throwable) {}
        }
        ids.addAll(managedDisplays.keys)

        val arr = JSONArray()
        for (id in ids) {
            val info = queryDisplayInfo(id) ?: continue
            val managed = managedDisplays[id]
            arr.put(
                JSONObject()
                    .put("displayId", id)
                    .put("name", info.name)
                    .put("width", info.width)
                    .put("height", info.height)
                    .put("densityDpi", info.densityDpi)
                    .put("ownedByAgy", managed != null)
                    .put("previewAttached", managed?.hasExternalSurface == true),
            )
        }
        return arr.toString()
    }

    override fun createVirtualDisplay(
        name: String?,
        width: Int,
        height: Int,
        densityDpi: Int,
        surface: Surface?,
    ): Int {
        lastError = null
        val contexts = buildList {
            uidContext?.let { add(it) }
            if (serviceContext != null && serviceContext !== uidContext) {
                add(serviceContext)
            }
        }
        if (contexts.isEmpty()) {
            lastError = "No Context available in Shizuku UserService (uid=${Process.myUid()})"
            return -1
        }
        val base = queryDisplayInfo(Display.DEFAULT_DISPLAY)
        val rawW = (if (width > 0) width else (base?.width ?: 1080)).coerceIn(360, 2560)
        val rawH = (if (height > 0) height else (base?.height ?: 2400)).coerceIn(360, 3200)
        val w = rawW and 1.inv()
        val h = rawH and 1.inv()
        val dpi = (if (densityDpi > 0) densityDpi else (base?.densityDpi ?: 420)).coerceIn(120, 640)
        val displayName = name?.trim()?.takeIf { it.isNotEmpty() }
            ?: "agy-virtual-${System.currentTimeMillis() % 100000}"

        val reader = try {
            ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        } catch (t: Throwable) {
            lastError = "ImageReader(${w}x$h) failed: ${t.javaClass.simpleName}: ${t.message}"
            return -1
        }
        val targetSurface = surface ?: reader.surface

        // Flag cascade adapted from Genymobile/scrcpy + iamr0s/Ruto-GLM:
        // - Prefer TRUSTED + OWN_DISPLAY_GROUP + ALWAYS_UNLOCKED (+ OWN_FOCUS on API 34+) so the
        //   virtual screen owns independent window focus and honors DISPLAY_IME_POLICY_LOCAL
        //   without popping soft keyboards onto the user's real main screen.
        // - Avoid VIRTUAL_DISPLAY_FLAG_PUBLIC first since Android 12+ enforces MediaProjection /
        //   CAPTURE_VIDEO_OUTPUT on PUBLIC for non-root shell contexts.
        val baseFlags = DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY or
            VIRTUAL_DISPLAY_FLAG_SUPPORTS_TOUCH or
            VIRTUAL_DISPLAY_FLAG_ROTATES_WITH_CONTENT or
            VIRTUAL_DISPLAY_FLAG_DESTROY_CONTENT_ON_REMOVAL
        val trustedApi33 = baseFlags or
            VIRTUAL_DISPLAY_FLAG_TRUSTED or
            VIRTUAL_DISPLAY_FLAG_OWN_DISPLAY_GROUP or
            VIRTUAL_DISPLAY_FLAG_ALWAYS_UNLOCKED or
            VIRTUAL_DISPLAY_FLAG_TOUCH_FEEDBACK_DISABLED
        val trustedApi34 = trustedApi33 or
            VIRTUAL_DISPLAY_FLAG_OWN_FOCUS or
            VIRTUAL_DISPLAY_FLAG_DEVICE_DISPLAY_GROUP

        val flagCandidates = buildList {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                add(trustedApi34)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                add(trustedApi33)
            }
            add(DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY or VIRTUAL_DISPLAY_FLAG_SUPPORTS_TOUCH or VIRTUAL_DISPLAY_FLAG_TRUSTED)
            add(DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY or VIRTUAL_DISPLAY_FLAG_TRUSTED)
            add(DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY)
            add(0)
            add(DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC or DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY)
        }

        var created: VirtualDisplay? = null
        val errors = ArrayList<String>(4)
        outer@ for (ctx in contexts) {
            val dm = try {
                ctx.getSystemService(DisplayManager::class.java)
            } catch (t: Throwable) {
                errors.add("getDisplayManager(${ctx.packageName}): ${t.message}")
                null
            } ?: continue
            for (flags in flagCandidates) {
                try {
                    created = dm.createVirtualDisplay(displayName, w, h, dpi, targetSurface, flags)
                    if (created != null) break@outer
                } catch (t: Throwable) {
                    val cause = t.cause ?: t
                    errors.add("pkg=${ctx.packageName},f=$flags:${cause.javaClass.simpleName}:${cause.message}")
                }
            }
        }
        if (created == null) {
            try {
                reader.close()
            } catch (_: Throwable) {}
            if (surface != null) {
                try {
                    surface.release()
                } catch (_: Throwable) {}
            }
            lastError = "uid=${Process.myUid()} " + errors.distinct().take(3).joinToString(" | ")
            return -1
        }

        val id = created.display.displayId
        managedDisplays[id] = ManagedDisplay(
            displayId = id,
            name = displayName,
            width = w,
            height = h,
            densityDpi = dpi,
            virtualDisplay = created,
            imageReader = reader,
            activeSurface = targetSurface,
            hasExternalSurface = surface != null,
        )
        // Confine IME strictly to the virtual display so focusing text fields in the virtual
        // screen NEVER pops up the soft keyboard on the user's real main screen (display 0).
        setDisplayImePolicy(id, DISPLAY_IME_POLICY_LOCAL)
        return id
    }

    override fun setDisplaySurface(displayId: Int, surface: Surface?): Boolean {
        val managed = managedDisplays[displayId] ?: run {
            if (surface != null) {
                try {
                    surface.release()
                } catch (_: Throwable) {}
            }
            return false
        }
        return synchronized(managed) {
            if (managedDisplays[displayId] !== managed) {
                if (surface != null) {
                    try {
                        surface.release()
                    } catch (_: Throwable) {}
                }
                return@synchronized false
            }
            val prevSurface = managed.activeSurface
            val prevWasExternal = managed.hasExternalSurface
            try {
                val target = surface ?: managed.imageReader.surface
                managed.virtualDisplay.surface = target
                managed.activeSurface = target
                managed.hasExternalSurface = surface != null
                if (prevWasExternal && prevSurface !== target && prevSurface !== managed.imageReader.surface) {
                    try {
                        prevSurface.release()
                    } catch (_: Throwable) {}
                }
                true
            } catch (_: Throwable) {
                if (surface != null && surface !== managed.activeSurface && surface !== managed.imageReader.surface) {
                    try {
                        surface.release()
                    } catch (_: Throwable) {}
                }
                false
            }
        }
    }

    override fun releaseDisplay(displayId: Int): Boolean {
        val managed = managedDisplays.remove(displayId) ?: return false
        synchronized(managed) {
            val prevSurface = managed.activeSurface
            val prevWasExternal = managed.hasExternalSurface
            try {
                managed.virtualDisplay.release()
            } catch (_: Throwable) {}
            if (prevWasExternal && prevSurface !== managed.imageReader.surface) {
                try {
                    prevSurface.release()
                } catch (_: Throwable) {}
            }
            try {
                managed.imageReader.close()
            } catch (_: Throwable) {}
        }
        return true
    }

    override fun isManagedDisplay(displayId: Int): Boolean = managedDisplays.containsKey(displayId)

    // ── Screen observation ───────────────────────────────────────────────────────────

    override fun captureDisplayJpeg(displayId: Int, maxDim: Int, quality: Int): ByteArray? {
        val safeMaxDim = maxDim.coerceIn(320, 2160)
        val safeQuality = quality.coerceIn(35, 95)
        val rawBitmap = captureBitmap(displayId) ?: return null
        var scaled: Bitmap? = null
        return try {
            val scale = minOf(1f, safeMaxDim.toFloat() / maxOf(rawBitmap.width, rawBitmap.height))
            scaled = if (scale < 1f) {
                Bitmap.createScaledBitmap(
                    rawBitmap,
                    (rawBitmap.width * scale).toInt().coerceAtLeast(1),
                    (rawBitmap.height * scale).toInt().coerceAtLeast(1),
                    true,
                )
            } else {
                rawBitmap
            }
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, safeQuality, out)
            out.toByteArray()
        } catch (_: Throwable) {
            null
        } finally {
            if (scaled != null && scaled !== rawBitmap && !scaled.isRecycled) {
                scaled.recycle()
            }
            if (!rawBitmap.isRecycled) {
                rawBitmap.recycle()
            }
        }
    }

    private fun captureBitmap(displayId: Int): Bitmap? {
        val managed = managedDisplays[displayId]
        if (managed != null) {
            val captured = synchronized(managed) {
                if (managedDisplays[displayId] !== managed) {
                    null
                } else {
                    // 1. PixelCopy directly from the virtual display's active Surface (Ruto-GLM strategy).
                    val copied = pixelCopySurface(managed.activeSurface, managed.width, managed.height)
                    if (copied != null) {
                        copied
                    } else if (!managed.hasExternalSurface) {
                        // 2. Fallback: read latest RGBA image from ImageReader when headless.
                        readImageReaderBitmap(managed.imageReader)
                    } else {
                        null
                    }
                }
            }
            if (captured != null) return captured
        }
        return shellScreencap(displayId)
    }

    private fun pixelCopySurface(surface: Surface, width: Int, height: Int): Bitmap? {
        if (!surface.isValid || width <= 0 || height <= 0) return null
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val latch = CountDownLatch(1)
        val resultCode = AtomicInteger(-1)
        val timedOut = AtomicBoolean(false)
        return try {
            PixelCopy.request(
                surface,
                Rect(0, 0, width, height),
                bitmap,
                { code ->
                    resultCode.set(code)
                    latch.countDown()
                    // If the caller already timed out, safely recycle here on the PixelCopy thread
                    // AFTER RenderThread has finished writing to the bitmap's native memory.
                    if (timedOut.get() && !bitmap.isRecycled) {
                        bitmap.recycle()
                    }
                },
                pixelCopyHandler,
            )
            val done = latch.await(3, TimeUnit.SECONDS)
            if (done && resultCode.get() == PixelCopy.SUCCESS) {
                bitmap
            } else {
                if (done) {
                    if (!bitmap.isRecycled) bitmap.recycle()
                } else {
                    timedOut.set(true)
                    // Handle race where callback finished right before timedOut.set(true).
                    if (latch.count == 0L && !bitmap.isRecycled) {
                        pixelCopyHandler.post {
                            if (!bitmap.isRecycled) bitmap.recycle()
                        }
                    }
                }
                null
            }
        } catch (_: Throwable) {
            if (!bitmap.isRecycled) bitmap.recycle()
            null
        }
    }

    private fun readImageReaderBitmap(reader: ImageReader): Bitmap? {
        val image = try {
            reader.acquireLatestImage()
        } catch (_: Throwable) {
            null
        } ?: return null
        var full: Bitmap? = null
        return try {
            val plane = image.planes[0]
            val buffer = plane.buffer
            val pixelStride = plane.pixelStride
            val rowStride = plane.rowStride
            val width = image.width
            val height = image.height
            val rowPadding = rowStride - pixelStride * width
            val paddedWidth = width + rowPadding / pixelStride
            val neededBytes = paddedWidth.toLong() * height.toLong() * pixelStride.toLong()
            if (rowPadding == 0 || buffer.remaining().toLong() >= neededBytes) {
                full = Bitmap.createBitmap(paddedWidth, height, Bitmap.Config.ARGB_8888)
                full.copyPixelsFromBuffer(buffer)
                if (paddedWidth == width) {
                    val out = full
                    full = null
                    out
                } else {
                    val cropped = Bitmap.createBitmap(full, 0, 0, width, height)
                    full.recycle()
                    full = null
                    cropped
                }
            } else {
                // Tight trailing row: copy row-by-row into a tightly packed RGBA buffer.
                val rowBytes = width * pixelStride
                val packed = ByteArray(rowBytes * height)
                val origPos = buffer.position()
                for (y in 0 until height) {
                    val rowStart = origPos + y * rowStride
                    if (rowStart + rowBytes > buffer.limit()) break
                    buffer.position(rowStart)
                    buffer.get(packed, y * rowBytes, rowBytes)
                }
                val bmp = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                bmp.copyPixelsFromBuffer(java.nio.ByteBuffer.wrap(packed))
                bmp
            }
        } catch (_: Throwable) {
            if (full != null && !full.isRecycled) full.recycle()
            null
        } finally {
            try {
                image.close()
            } catch (_: Throwable) {}
        }
    }

    private fun shellScreencap(displayId: Int): Bitmap? {
        val info = queryDisplayInfo(displayId)
        val physId = info?.physicalId
        val cmdCandidates = buildList {
            if (!physId.isNullOrBlank()) {
                add(listOf("screencap", "-d", physId, "-p"))
            }
            if (displayId > 0) {
                add(listOf("screencap", "-d", displayId.toString(), "-p"))
            }
            if (displayId == Display.DEFAULT_DISPLAY) {
                add(listOf("screencap", "-p"))
            }
        }
        for (cmd in cmdCandidates) {
            val bytes = execBytes(cmd, timeoutSec = 6)
            if (bytes != null && bytes.size > 128) {
                val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                if (bmp != null) return bmp
            }
        }
        return null
    }

    override fun getForegroundPackage(displayId: Int): String? {
        val acts = execString(listOf("dumpsys", "activity", "activities"), timeoutSec = 4)
        if (!acts.isNullOrBlank()) {
            RutoUiXmlParser.parseForegroundPackageForDisplay(acts, displayId)?.let { return it }
        }
        val wins = execString(listOf("dumpsys", "window", "displays"), timeoutSec = 4)
        if (!wins.isNullOrBlank()) {
            RutoUiXmlParser.parseForegroundPackageForDisplay(wins, displayId)?.let { return it }
        }
        return null
    }

    override fun dumpUiHierarchyXml(displayId: Int): String? {
        val callerUid = Binder.getCallingUid()
        val diag = ArrayList<String>(12)
        diag.add("sdk=${Build.VERSION.SDK_INT},uid=${Process.myUid()},caller=$callerUid,hiddenApi=$hiddenApiStatus")

        // Primary: persistent in-process UiAutomation executed on a dedicated non-Binder worker
        // thread (with cleared calling identity) so `UiAutomationConnection.mOwningUid` always
        // sees shell UID 2000 / root UID 0 rather than the app's Binder caller UID (`10xxx`),
        // and WMS interactive-window tracking stays warm across calls.
        var uiAutoConnectFailed = false
        val viaUiAuto: String? = try {
            uiAutoWorker.submit(
                Callable {
                    val token = Binder.clearCallingIdentity()
                    try {
                        val outcome = dumpUiHierarchyViaUiAutomationOnWorker(displayId, diag)
                        uiAutoConnectFailed = outcome.second
                        outcome.first
                    } finally {
                        Binder.restoreCallingIdentity(token)
                    }
                },
            ).get(9, TimeUnit.SECONDS)
        } catch (t: Throwable) {
            uiAutoConnectFailed = true
            val root = unwrapThrowable(t)
            diag.add("uiAutoWorkerErr=${root.javaClass.simpleName}:${root.message}")
            null
        }

        if (!viaUiAuto.isNullOrBlank() && viaUiAuto.contains("<node ")) {
            lastError = null
            return viaUiAuto
        }

        // Fallback: shell `uiautomator dump` (useful on display 0 if UiAutomation couldn't
        // connect or returned 0 nodes; on display > 0 stock AOSP `uiautomator` lacks `--display-id`,
        // so only attempt if UiAutomation itself failed to connect).
        var fallbackContent: String? = null
        if (displayId == Display.DEFAULT_DISPLAY || uiAutoConnectFailed) {
            // Release our persistent UiAutomation connection first so `uiautomator` CLI does not
            // collide with `IllegalStateException: UiAutomationService already registered`.
            try {
                uiAutoWorker.submit { disconnectPersistentUiAutomationOnWorker() }.get(1500, TimeUnit.MILLISECONDS)
            } catch (_: Throwable) {}

            val unique = UUID.randomUUID().toString().take(8)
            val tmp = File("/data/local/tmp/agy_ui_dump_${displayId}_$unique.xml")
            try {
                tmp.delete()
            } catch (_: Throwable) {}
            val cmd = if (displayId == Display.DEFAULT_DISPLAY) {
                listOf("uiautomator", "dump", tmp.absolutePath)
            } else {
                listOf("uiautomator", "dump", "--display-id", displayId.toString(), tmp.absolutePath)
            }
            // Stock `uiautomator dump` calls `waitForIdle(1000, 10000)` (10s); give display 0 12s
            // so we capture its real stderr ("ERROR: could not get idle state") instead of killing early.
            val execTimeoutSec = if (displayId == Display.DEFAULT_DISPLAY) 12L else 5L
            val res = execDetailed(cmd, timeoutSec = execTimeoutSec)
            fallbackContent = try {
                if (tmp.isFile && tmp.length() > 0L) tmp.readText(Charsets.UTF_8) else null
            } catch (t: Throwable) {
                diag.add("dumpReadErr=${t.javaClass.simpleName}:${t.message}")
                null
            } finally {
                try {
                    tmp.delete()
                } catch (_: Throwable) {}
            }
            if (fallbackContent != null && fallbackContent.contains("<node ")) {
                lastError = null
                return fallbackContent
            }
            val outSnippet = res.stdout.trim().replace('\n', ' ').take(160)
            val errSnippet = res.stderr.trim().replace('\n', ' ').take(180)
            diag.add(
                buildString {
                    append("uiautomator(exit=${res.exitCode}")
                    if (res.timedOut) append(",timedOut=${execTimeoutSec}s")
                    if (!res.error.isNullOrBlank()) append(",err=${res.error}")
                    if (errSnippet.isNotEmpty()) append(",stderr=$errSnippet")
                    if (outSnippet.isNotEmpty()) append(",stdout=$outSnippet")
                    append(')')
                },
            )
        } else {
            diag.add("uiautomator=skipped(display=$displayId,uiAutoConnected)")
        }

        val summary = diag.joinToString(" | ").take(1200)
        lastError = summary
        runCatching { Log.w(TAG, "dumpUiHierarchyXml(display=$displayId) returned 0 nodes: $summary") }
        return fallbackContent ?: viaUiAuto
    }

    @SuppressLint("PrivateApi")
    private fun dumpUiHierarchyViaUiAutomationOnWorker(
        displayId: Int,
        diag: MutableList<String>,
    ): Pair<String?, Boolean> {
        var retriedFresh = false
        while (true) {
            val (uiAuto, justConnected) = ensurePersistentUiAutomationOnWorker(diag)
            if (uiAuto == null) {
                return null to true
            }
            scheduleUiAutoIdleDisconnectOnWorker()

            try {
                // Ensure interactive-window tracking is active before querying displays.
                val appliedFlags = ensureUiAutoServiceFlags(uiAuto, diag)
                if (justConnected) {
                    diag.add("uiAuto=fresh($persistentUiAutoCtor,connFlags=$persistentUiAutoFlags,svcFlags=${appliedFlags?.let { "0x${it.toString(16)}" } ?: "null"})")
                    // When no AccessibilityService is enabled, WMS asynchronously computes and
                    // pushes interactive window lists after setServiceInfo(FLAG_RETRIEVE_INTERACTIVE_WINDOWS).
                    try {
                        Thread.sleep(150L)
                    } catch (_: InterruptedException) {}
                } else {
                    diag.add("uiAuto=warm($persistentUiAutoCtor,svcFlags=${appliedFlags?.let { "0x${it.toString(16)}" } ?: "null"})")
                }

                val dims = queryDisplayInfo(displayId)
                val displayBounds = if (dims != null && dims.width > 0 && dims.height > 0) {
                    Rect(0, 0, dims.width, dims.height)
                } else {
                    null
                }
                val relaxVisibility = displayId != Display.DEFAULT_DISPLAY

                var bestXml: String? = null
                var bestCount = 0
                var lastPassDiag = ""
                val maxAttempts = if (justConnected) 4 else 3

                for (attempt in 0 until maxAttempts) {
                    if (attempt > 0) {
                        val waitMs = when (attempt) {
                            1 -> 180L
                            2 -> 240L
                            else -> 320L
                        }
                        try {
                            Thread.sleep(waitMs)
                        } catch (_: InterruptedException) {
                            break
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            try {
                                uiAuto.clearCache()
                            } catch (_: Throwable) {}
                        }
                    }

                    val passDiag = ArrayList<String>(6)
                    val roots = collectUiAutoRootsForDisplay(uiAuto, displayId, passDiag)
                    val sb = StringBuilder(4096)
                    sb.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<hierarchy rotation=\"0\">\n")
                    val emitted = IntArray(1)
                    val visited = IntArray(1)
                    val droppedVis = IntArray(1)
                    val droppedBounds = IntArray(1)
                    try {
                        for (r in roots) {
                            appendAccessibilitySubtreeXml(
                                node = r,
                                out = sb,
                                emitted = emitted,
                                visited = visited,
                                droppedVis = droppedVis,
                                droppedBounds = droppedBounds,
                                depth = 0,
                                relaxVisibility = relaxVisibility,
                                displayBounds = displayBounds,
                            )
                            if (emitted[0] >= 360) break
                        }
                        // If nodes were visited but strict visibility/bounds filters dropped all of
                        // them (common on virtual displays or custom WebView/OEM surfaces), retry
                        // with both visibility & displayBounds relaxed so valid nodes are preserved.
                        if (emitted[0] == 0 && roots.isNotEmpty() && visited[0] > 0) {
                            val fallbackVisited = IntArray(1)
                            val ignoreVis = IntArray(1)
                            val ignoreBounds = IntArray(1)
                            for (r in roots) {
                                appendAccessibilitySubtreeXml(
                                    node = r,
                                    out = sb,
                                    emitted = emitted,
                                    visited = fallbackVisited,
                                    droppedVis = ignoreVis,
                                    droppedBounds = ignoreBounds,
                                    depth = 0,
                                    relaxVisibility = true,
                                    displayBounds = null,
                                )
                                if (emitted[0] >= 360) break
                            }
                            if (emitted[0] > 0) {
                                passDiag.add("relaxedPass=${emitted[0]}")
                            }
                        }
                    } finally {
                        for (r in roots) {
                            safeRecycleNode(r)
                        }
                    }
                    sb.append("</hierarchy>\n")
                    passDiag.add("roots=${roots.size},visited=${visited[0]},emitted=${emitted[0]},dropVis=${droppedVis[0]},dropBnd=${droppedBounds[0]}")
                    lastPassDiag = passDiag.joinToString(",")

                    if (emitted[0] > bestCount) {
                        bestCount = emitted[0]
                        bestXml = sb.toString()
                    }
                    if (bestCount >= 4) break
                }

                if (bestCount > 0) {
                    return bestXml to false
                }

                diag.add("pass[$lastPassDiag]")
                // If we reused a warm connection and got 0 nodes, reconnect once cleanly in case
                // the accessibility connection went stale after system/app state transitions.
                if (!justConnected && !retriedFresh) {
                    retriedFresh = true
                    diag.add("warm0->reconnect")
                    disconnectPersistentUiAutomationOnWorker()
                    continue
                }
                return bestXml to false
            } catch (t: Throwable) {
                val root = unwrapThrowable(t)
                diag.add("queryErr=${root.javaClass.simpleName}:${root.message}")
                disconnectPersistentUiAutomationOnWorker()
                if (!justConnected && !retriedFresh) {
                    retriedFresh = true
                    continue
                }
                return null to true
            }
        }
    }

    @SuppressLint("PrivateApi")
    private fun ensurePersistentUiAutomationOnWorker(
        diag: MutableList<String>,
    ): Pair<UiAutomation?, Boolean> {
        val existing = persistentUiAuto
        if (existing != null) {
            val alive = try {
                // Calling getServiceInfo() verifies `mConnectionState == CONNECTED`.
                existing.serviceInfo
                true
            } catch (t: Throwable) {
                val root = unwrapThrowable(t)
                diag.add("warmStale=${root.javaClass.simpleName}:${root.message}")
                false
            }
            if (alive) {
                return existing to false
            }
            disconnectPersistentUiAutomationOnWorker()
        }

        val iConnClass = try {
            Class.forName("android.app.IUiAutomationConnection")
        } catch (t: Throwable) {
            val root = unwrapThrowable(t)
            diag.add("iConnClassErr=${root.javaClass.simpleName}:${root.message}")
            return null to false
        }
        val connClass = try {
            Class.forName("android.app.UiAutomationConnection")
        } catch (t: Throwable) {
            val root = unwrapThrowable(t)
            diag.add("connClassErr=${root.javaClass.simpleName}:${root.message}")
            return null to false
        }

        val flagCandidates = intArrayOf(UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES, 0)
        for ((flagIdx, flags) in flagCandidates.withIndex()) {
            val conn = instantiateUiAutomationConnection(connClass, diag) ?: return null to false
            val (uiAuto, ctorLabel) = instantiateUiAutomation(iConnClass, conn, diag) ?: return null to false
            val connected = connectUiAutomation(uiAuto, flags, diag)
            if (connected) {
                persistentUiAuto = uiAuto
                persistentUiAutoCtor = ctorLabel
                persistentUiAutoFlags = flags
                try {
                    uiAuto.setOnAccessibilityEventListener { ev ->
                        if (ev != null) {
                            val type = ev.eventType
                            if (type == AccessibilityEvent.TYPE_WINDOWS_CHANGED ||
                                type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
                                type == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED
                            ) {
                                uiAutoEventSeq.incrementAndGet()
                            }
                        }
                    }
                } catch (t: Throwable) {
                    val root = unwrapThrowable(t)
                    diag.add("eventListenerErr=${root.javaClass.simpleName}:${root.message}")
                }
                return uiAuto to true
            }
            disconnectUiAutomationQuietly(uiAuto)
            // If another UiAutomation client is holding the system slot, retrying with flags=0
            // won't bypass exclusivity; wait briefly once then stop.
            if (flagIdx == 0 && diag.any { it.contains("already registered", ignoreCase = true) }) {
                try {
                    Thread.sleep(250L)
                } catch (_: InterruptedException) {}
            }
        }
        return null to false
    }

    @SuppressLint("PrivateApi")
    private fun instantiateUiAutomationConnection(
        connClass: Class<*>,
        diag: MutableList<String>,
    ): Any? {
        try {
            val ctor = connClass.getDeclaredConstructor()
            ctor.isAccessible = true
            return ctor.newInstance()
        } catch (t1: Throwable) {
            val r1 = unwrapThrowable(t1)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    return HiddenApiBypass.newInstance(connClass)
                }
            } catch (t2: Throwable) {
                val r2 = unwrapThrowable(t2)
                diag.add("connNewErr=${r1.javaClass.simpleName}:${r1.message};hab=${r2.javaClass.simpleName}:${r2.message}")
                return null
            }
            diag.add("connNewErr=${r1.javaClass.simpleName}:${r1.message}")
            return null
        }
    }

    @SuppressLint("PrivateApi")
    private fun instantiateUiAutomation(
        iConnClass: Class<*>,
        conn: Any,
        diag: MutableList<String>,
    ): Pair<UiAutomation, String>? {
        val attempts = ArrayList<String>(4)
        val looper = uiAutoThread.looper

        // Candidate 1: (Looper, IUiAutomationConnection) — works on Android 8–16 and uses our
        // non-blocked HandlerThread Looper.
        try {
            val ctor = findUiAutoConstructor(Looper::class.java, iConnClass)
            if (ctor != null) {
                return (ctor.newInstance(looper, conn) as UiAutomation) to "Looper"
            }
            attempts.add("Looper:missing")
        } catch (t: Throwable) {
            val r = unwrapThrowable(t)
            attempts.add("Looper:${r.javaClass.simpleName}:${r.message}")
        }

        // Candidate 2: private (int displayId, Looper, IUiAutomationConnection) on Android 14–16.
        try {
            val ctor = findUiAutoConstructor(Int::class.javaPrimitiveType!!, Looper::class.java, iConnClass)
            if (ctor != null) {
                return (ctor.newInstance(Display.DEFAULT_DISPLAY, looper, conn) as UiAutomation) to "Int,Looper"
            }
            attempts.add("Int,Looper:missing")
        } catch (t: Throwable) {
            val r = unwrapThrowable(t)
            attempts.add("Int,Looper:${r.javaClass.simpleName}:${r.message}")
        }

        // Candidate 3: (Context, IUiAutomationConnection) — Android 14+ public-internal constructor.
        val ctx = uidContext ?: serviceContext
        if (ctx != null) {
            try {
                val ctor = findUiAutoConstructor(Context::class.java, iConnClass)
                if (ctor != null) {
                    return (ctor.newInstance(ctx, conn) as UiAutomation) to "Context"
                }
                attempts.add("Context:missing")
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                attempts.add("Context:${r.javaClass.simpleName}:${r.message}")
            }
        } else {
            attempts.add("Context:null")
        }

        val discovered = describeUiAutoConstructors()
        diag.add("ctorFailed=[${attempts.joinToString(";")}],availCtors=[$discovered]")
        return null
    }

    @SuppressLint("PrivateApi")
    private fun findUiAutoConstructor(vararg paramTypes: Class<*>): Constructor<*>? {
        try {
            return UiAutomation::class.java.getDeclaredConstructor(*paramTypes).apply { isAccessible = true }
        } catch (_: Throwable) {}
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                return HiddenApiBypass.getDeclaredConstructor(UiAutomation::class.java, *paramTypes)
                    .apply { isAccessible = true }
            } catch (_: Throwable) {}
        }
        return null
    }

    @SuppressLint("PrivateApi")
    private fun describeUiAutoConstructors(): String {
        val list = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                HiddenApiBypass.getDeclaredMethods(UiAutomation::class.java)
                    .filterIsInstance<Constructor<*>>()
            } else {
                UiAutomation::class.java.declaredConstructors.toList()
            }
        } catch (_: Throwable) {
            runCatching { UiAutomation::class.java.declaredConstructors.toList() }.getOrDefault(emptyList())
        }
        return list.joinToString(",") { ctor ->
            "(${ctor.parameterTypes.joinToString(",") { it.simpleName }})"
        }
    }

    @SuppressLint("PrivateApi")
    private fun findUiAutoMethod(name: String, vararg paramTypes: Class<*>): Method? =
        findClassMethod(UiAutomation::class.java, name, *paramTypes)

    @SuppressLint("PrivateApi")
    private fun findClassMethod(clazz: Class<*>, name: String, vararg paramTypes: Class<*>): Method? {
        try {
            return clazz.getDeclaredMethod(name, *paramTypes).apply { isAccessible = true }
        } catch (_: Throwable) {}
        try {
            return clazz.getMethod(name, *paramTypes).apply { isAccessible = true }
        } catch (_: Throwable) {}
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                return HiddenApiBypass.getDeclaredMethod(clazz, name, *paramTypes)
                    .apply { isAccessible = true }
            } catch (_: Throwable) {}
        }
        return null
    }

    @SuppressLint("PrivateApi")
    private fun connectUiAutomation(
        uiAuto: UiAutomation,
        flags: Int,
        diag: MutableList<String>,
    ): Boolean {
        val attempts = ArrayList<String>(3)
        // Prefer connectWithTimeout(flags, 3500L) on Android 14+, then connect(flags), then connect().
        val mTimeout = findUiAutoMethod("connectWithTimeout", Int::class.javaPrimitiveType!!, Long::class.javaPrimitiveType!!)
        if (mTimeout != null) {
            try {
                mTimeout.invoke(uiAuto, flags, 3_500L)
                return true
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                attempts.add("connectWithTimeout($flags):${r.javaClass.simpleName}:${r.message}")
                // A real runtime/connection failure (e.g. TimeoutException / SecurityException /
                // already registered) won't be fixed by calling connect(flags) on the same object.
                diag.add("connectErr=[${attempts.joinToString(";")}]")
                return false
            }
        }
        val mFlags = findUiAutoMethod("connect", Int::class.javaPrimitiveType!!)
        if (mFlags != null) {
            try {
                mFlags.invoke(uiAuto, flags)
                return true
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                attempts.add("connect($flags):${r.javaClass.simpleName}:${r.message}")
                diag.add("connectErr=[${attempts.joinToString(";")}]")
                return false
            }
        }
        val mNoArg = findUiAutoMethod("connect")
        if (mNoArg != null) {
            try {
                mNoArg.invoke(uiAuto)
                return true
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                attempts.add("connect():${r.javaClass.simpleName}:${r.message}")
                diag.add("connectErr=[${attempts.joinToString(";")}]")
                return false
            }
        }
        val connectMethods = try {
            val all = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                HiddenApiBypass.getDeclaredMethods(UiAutomation::class.java).filterIsInstance<Method>()
            } else {
                UiAutomation::class.java.declaredMethods.toList()
            }
            all.filter { it.name.contains("connect", ignoreCase = true) }
                .joinToString(",") { "${it.name}(${it.parameterTypes.joinToString(",") { p -> p.simpleName }})" }
        } catch (_: Throwable) {
            "unknown"
        }
        diag.add("connectMissing(flags=$flags,avail=[$connectMethods])")
        return false
    }

    private fun ensureUiAutoServiceFlags(
        uiAuto: UiAutomation,
        diag: MutableList<String>,
    ): Int? {
        val desiredFlags = AccessibilityServiceInfo.DEFAULT or
            AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS or
            AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS or
            AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS
        return try {
            val current = uiAuto.serviceInfo
            val needsUpdate = current == null ||
                (current.flags and desiredFlags) != desiredFlags ||
                current.eventTypes == 0
            if (needsUpdate) {
                val info = current ?: AccessibilityServiceInfo()
                info.eventTypes = AccessibilityEvent.TYPES_ALL_MASK
                if (info.feedbackType == 0) {
                    info.feedbackType = AccessibilityServiceInfo.FEEDBACK_GENERIC
                }
                info.flags = info.flags or desiredFlags
                uiAuto.serviceInfo = info
            }
            uiAuto.serviceInfo?.flags ?: desiredFlags
        } catch (t: Throwable) {
            val r = unwrapThrowable(t)
            diag.add("svcInfoErr=${r.javaClass.simpleName}:${r.message}")
            null
        }
    }

    private fun scheduleUiAutoIdleDisconnectOnWorker() {
        try {
            persistentUiAutoIdleTask?.cancel(false)
            persistentUiAutoIdleTask = uiAutoWorker.schedule(
                {
                    val token = Binder.clearCallingIdentity()
                    try {
                        disconnectPersistentUiAutomationOnWorker()
                    } finally {
                        Binder.restoreCallingIdentity(token)
                    }
                },
                UI_AUTO_IDLE_DISCONNECT_MS,
                TimeUnit.MILLISECONDS,
            )
        } catch (_: Throwable) {}
    }

    private fun disconnectPersistentUiAutomationOnWorker() {
        try {
            persistentUiAutoIdleTask?.cancel(false)
        } catch (_: Throwable) {}
        persistentUiAutoIdleTask = null
        val cur = persistentUiAuto
        persistentUiAuto = null
        persistentUiAutoCtor = ""
        persistentUiAutoFlags = -1
        if (cur != null) {
            disconnectUiAutomationQuietly(cur)
        }
    }

    private fun disconnectUiAutomationQuietly(uiAuto: UiAutomation) {
        try {
            val m = findUiAutoMethod("disconnect")
            m?.invoke(uiAuto)
        } catch (_: Throwable) {}
    }

    private fun obtainWindowRoot(win: AccessibilityWindowInfo): AccessibilityNodeInfo? {
        try {
            win.root?.let { return it }
        } catch (_: Throwable) {}
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            for (prefetch in intArrayOf(
                AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_HYBRID,
                0,
            )) {
                try {
                    win.getRoot(prefetch)?.let { return it }
                } catch (_: Throwable) {}
            }
        }
        return null
    }

    private fun collectUiAutoRootsForDisplay(
        uiAuto: UiAutomation,
        displayId: Int,
        passDiag: MutableList<String>,
    ): List<AccessibilityNodeInfo> {
        val roots = ArrayList<AccessibilityNodeInfo>(4)

        // Path 1 (API 30+): UiAutomation.getWindowsOnAllDisplays() — primary multi-display API.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val allDisplays = uiAuto.windowsOnAllDisplays
                val bucketSummary = ArrayList<String>(allDisplays.size())
                val matchedWindows = ArrayList<AccessibilityWindowInfo>(4)
                val seenWindowIds = HashSet<Int>()
                val toRecycle = ArrayList<AccessibilityWindowInfo>(8)

                for (idx in 0 until allDisplays.size()) {
                    val dKey = allDisplays.keyAt(idx)
                    val list = allDisplays.valueAt(idx) ?: continue
                    bucketSummary.add("$dKey:${list.size}w")
                    for (win in list) {
                        toRecycle.add(win)
                        val winDisplay = try {
                            win.displayId
                        } catch (_: Throwable) {
                            dKey
                        }
                        if ((dKey == displayId || winDisplay == displayId) && seenWindowIds.add(win.id)) {
                            matchedWindows.add(win)
                        }
                    }
                }
                passDiag.add("allDisplays={${bucketSummary.joinToString(",")}}")

                if (matchedWindows.isNotEmpty()) {
                    val ordered = matchedWindows.sortedWith(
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
                    var nullRoots = 0
                    for (win in ordered) {
                        val r = obtainWindowRoot(win)
                        if (r != null) roots.add(r) else nullRoots++
                    }
                    if (nullRoots > 0) {
                        passDiag.add("winNullRoots=$nullRoots/${ordered.size}")
                    }
                }
                for (win in toRecycle) {
                    safeRecycleWindow(win)
                }
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                passDiag.add("allDisplaysErr=${r.javaClass.simpleName}:${r.message}")
            }
        }

        // Path 2 (API 30+ fallback): AccessibilityInteractionClient.getWindowsOnDisplay(connId, displayId).
        if (roots.isEmpty() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val connIdMethod = findUiAutoMethod("getConnectionId")
                val connId = (connIdMethod?.invoke(uiAuto) as? Int) ?: -1
                if (connId >= 0) {
                    val aicClass = Class.forName("android.view.accessibility.AccessibilityInteractionClient")
                    val getInst = findClassMethod(aicClass, "getInstance")
                    val getOnDisplay = findClassMethod(
                        aicClass,
                        "getWindowsOnDisplay",
                        Int::class.javaPrimitiveType!!,
                        Int::class.javaPrimitiveType!!,
                    )
                    val aic = getInst?.invoke(null)
                    @Suppress("UNCHECKED_CAST")
                    val wins = if (aic != null && getOnDisplay != null) {
                        getOnDisplay.invoke(aic, connId, displayId) as? List<AccessibilityWindowInfo>
                    } else {
                        null
                    }
                    if (!wins.isNullOrEmpty()) {
                        passDiag.add("aicDispWins=${wins.size}")
                        val ordered = wins.sortedWith(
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
                            obtainWindowRoot(win)?.let { roots.add(it) }
                        }
                        for (win in wins) {
                            safeRecycleWindow(win)
                        }
                    }
                }
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                passDiag.add("aicErr=${r.javaClass.simpleName}:${r.message}")
            }
        }

        // Path 3: Display 0 fallback via `uiAuto.windows`.
        if (roots.isEmpty() && displayId == Display.DEFAULT_DISPLAY) {
            try {
                val wins = uiAuto.windows
                if (!wins.isNullOrEmpty()) {
                    passDiag.add("defWins=${wins.size}")
                    val ordered = wins.sortedByDescending { it.layer }
                    for (win in ordered) {
                        obtainWindowRoot(win)?.let { roots.add(it) }
                    }
                    for (win in wins) {
                        safeRecycleWindow(win)
                    }
                }
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                passDiag.add("defWinsErr=${r.javaClass.simpleName}:${r.message}")
            }
        }

        // Path 4: `rootInActiveWindow` — always valid on display 0; on display > 0 only accept
        // if its owning AccessibilityWindowInfo actually belongs to `displayId` (never leak display 0).
        if (roots.isEmpty()) {
            try {
                val active = uiAuto.rootInActiveWindow
                if (active != null) {
                    if (displayId == Display.DEFAULT_DISPLAY) {
                        passDiag.add("src=activeRoot")
                        roots.add(active)
                    } else {
                        val activeWin = try {
                            active.window
                        } catch (_: Throwable) {
                            null
                        }
                        val activeDisp = try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && activeWin != null) {
                                activeWin.displayId
                            } else {
                                -1
                            }
                        } catch (_: Throwable) {
                            -1
                        }
                        safeRecycleWindow(activeWin)
                        passDiag.add("activeRootDisp=$activeDisp")
                        if (activeDisp == displayId) {
                            roots.add(active)
                        } else {
                            safeRecycleNode(active)
                        }
                    }
                } else {
                    passDiag.add("activeRoot=null")
                }
            } catch (t: Throwable) {
                val r = unwrapThrowable(t)
                passDiag.add("activeRootErr=${r.javaClass.simpleName}:${r.message}")
            }
        }
        return roots
    }

    @Suppress("DEPRECATION")
    private fun safeRecycleNode(node: AccessibilityNodeInfo?) {
        if (node == null) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            try {
                node.recycle()
            } catch (_: Throwable) {}
        }
    }

    @Suppress("DEPRECATION")
    private fun safeRecycleWindow(win: AccessibilityWindowInfo?) {
        if (win == null) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            try {
                win.recycle()
            } catch (_: Throwable) {}
        }
    }

    private fun unwrapThrowable(t: Throwable): Throwable {
        var cur = t
        var hops = 0
        while (hops < 4) {
            val next = when (cur) {
                is InvocationTargetException -> cur.targetException
                else -> cur.cause
            } ?: break
            if (next === cur) break
            cur = next
            hops++
        }
        return cur
    }

    private fun appendAccessibilitySubtreeXml(
        node: AccessibilityNodeInfo,
        out: StringBuilder,
        emitted: IntArray,
        visited: IntArray,
        droppedVis: IntArray,
        droppedBounds: IntArray,
        depth: Int,
        relaxVisibility: Boolean,
        displayBounds: Rect?,
    ) {
        if (depth > 48 || visited[0] >= 2500 || emitted[0] >= 360) return
        visited[0]++

        val isPwd = node.isPassword
        val text = if (isPwd) "" else node.text?.toString()?.trim().orEmpty()
        val rawDesc = node.contentDescription?.toString()?.trim().orEmpty()
        val desc = if (rawDesc.isNotEmpty()) {
            rawDesc
        } else if (text.isEmpty() && !isPwd && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            node.hintText?.toString()?.trim().orEmpty()
        } else {
            ""
        }
        val resId = node.viewIdResourceName.orEmpty()
        val cls = node.className?.toString().orEmpty().ifEmpty { "android.view.View" }
        val pkg = node.packageName?.toString().orEmpty()
        val interactive = node.isClickable || node.isEditable || node.isCheckable || node.isScrollable

        val hasPayload = text.isNotEmpty() || desc.isNotEmpty() || interactive || isPwd
        if (hasPayload) {
            if (!node.isVisibleToUser && !relaxVisibility) {
                droppedVis[0]++
            } else {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                val withinDisplay = displayBounds == null ||
                    (rect.right > 0 && rect.bottom > 0 && rect.left < displayBounds.right && rect.top < displayBounds.bottom)
                if (rect.width() > 0 && rect.height() > 0 && withinDisplay) {
                    RutoUiXmlParser.appendNodeXml(
                        out = out,
                        packageName = pkg,
                        className = cls,
                        text = text.take(180),
                        contentDesc = desc.take(180),
                        resourceId = resId,
                        left = rect.left,
                        top = rect.top,
                        right = rect.right,
                        bottom = rect.bottom,
                        clickable = node.isClickable,
                        scrollable = node.isScrollable,
                        focused = node.isFocused,
                        checkable = node.isCheckable,
                        editable = node.isEditable,
                        password = isPwd,
                    )
                    emitted[0]++
                } else {
                    droppedBounds[0]++
                }
            }
        }

        val childCount = node.childCount
        for (i in 0 until childCount) {
            if (visited[0] >= 2500 || emitted[0] >= 360) break
            val child = try {
                node.getChild(i)
            } catch (_: Throwable) {
                null
            } ?: continue
            try {
                appendAccessibilitySubtreeXml(
                    node = child,
                    out = out,
                    emitted = emitted,
                    visited = visited,
                    droppedVis = droppedVis,
                    droppedBounds = droppedBounds,
                    depth = depth + 1,
                    relaxVisibility = relaxVisibility,
                    displayBounds = displayBounds,
                )
            } finally {
                safeRecycleNode(child)
            }
        }
    }

    // ── Input injection (ported from Ruto-GLM InputManagerService) ───────────────────

    private fun injectEvent(event: InputEvent, displayId: Int): Boolean {
        if (displayId != Display.DEFAULT_DISPLAY) {
            try {
                setDisplayIdMethod?.invoke(event, displayId)
            } catch (_: Throwable) {}
        }
        val mgr = inputManager ?: return false
        return try {
            val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && injectToTargetMethod != null) {
                injectToTargetMethod!!.invoke(mgr, event, INJECT_MODE_WAIT_FOR_FINISH, Process.INVALID_UID) as? Boolean
            } else if (injectLegacyMethod != null) {
                injectLegacyMethod!!.invoke(mgr, event, INJECT_MODE_WAIT_FOR_FINISH) as? Boolean
            } else {
                false
            }
            ok == true
        } catch (_: Throwable) {
            false
        }
    }

    private fun sendTouch(x: Float, y: Float, action: Int, displayId: Int, downTime: Long): Boolean {
        val now = SystemClock.uptimeMillis()
        val ev = MotionEvent.obtain(downTime, now, action, x, y, 0)
        ev.source = InputDevice.SOURCE_TOUCHSCREEN
        return try {
            injectEvent(ev, displayId)
        } finally {
            ev.recycle()
        }
    }

    override fun injectTouchMotion(
        x: Float,
        y: Float,
        action: Int,
        downTime: Long,
        displayId: Int,
    ): Boolean {
        if (!x.isFinite() || !y.isFinite() || x < 0f || y < 0f) return false
        val effectiveDown = if (downTime > 0L) downTime else SystemClock.uptimeMillis()
        return sendTouch(x, y, action, displayId, effectiveDown)
    }

    override fun tap(x: Float, y: Float, durationMs: Long, displayId: Int): Boolean {
        if (!x.isFinite() || !y.isFinite() || x < 0f || y < 0f) return false
        val hold = durationMs.coerceIn(20L, 2000L)
        val downTime = SystemClock.uptimeMillis()
        if (sendTouch(x, y, MotionEvent.ACTION_DOWN, displayId, downTime)) {
            SystemClock.sleep(hold)
            return sendTouch(x, y, MotionEvent.ACTION_UP, displayId, downTime)
        }
        return execExitZero(buildInputCmd(displayId, "tap", x.toInt().toString(), y.toInt().toString()))
    }

    override fun doubleTap(x: Float, y: Float, displayId: Int): Boolean {
        if (!tap(x, y, 60L, displayId)) return false
        SystemClock.sleep(90L)
        return tap(x, y, 60L, displayId)
    }

    override fun longPress(x: Float, y: Float, durationMs: Long, displayId: Int): Boolean {
        val hold = durationMs.coerceIn(450L, 3000L)
        return tap(x, y, hold, displayId)
    }

    override fun swipe(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long,
        displayId: Int,
    ): Boolean {
        if (!x1.isFinite() || !y1.isFinite() || !x2.isFinite() || !y2.isFinite() ||
            x1 < 0f || y1 < 0f || x2 < 0f || y2 < 0f
        ) {
            return false
        }
        val dur = durationMs.coerceIn(80L, 3000L)
        val downTime = SystemClock.uptimeMillis()
        if (sendTouch(x1, y1, MotionEvent.ACTION_DOWN, displayId, downTime)) {
            // Smooth cubic-eased trajectory adapted from Ruto-GLM InputManagerService.swipe.
            val rampDuration = (dur * 9.0 / 11.0).coerceAtLeast(40.0)
            val stepMs = 12L
            while (true) {
                val elapsed = SystemClock.uptimeMillis() - downTime
                if (elapsed >= dur) break
                val progress = (elapsed.toDouble() / rampDuration).coerceIn(0.0, 1.0)
                val eased = RutoUiXmlParser.cubicEase(progress)
                val curX = x1 + (x2 - x1) * eased.toFloat()
                val curY = y1 + (y2 - y1) * eased.toFloat()
                sendTouch(curX, curY, MotionEvent.ACTION_MOVE, displayId, downTime)
                SystemClock.sleep(stepMs)
            }
            sendTouch(x2, y2, MotionEvent.ACTION_MOVE, displayId, downTime)
            return sendTouch(x2, y2, MotionEvent.ACTION_UP, displayId, downTime)
        }
        return execExitZero(
            buildInputCmd(
                displayId,
                "swipe",
                x1.toInt().toString(),
                y1.toInt().toString(),
                x2.toInt().toString(),
                y2.toInt().toString(),
                dur.toString(),
            ),
        )
    }

    override fun pressKey(keyCode: Int, displayId: Int): Boolean {
        if (keyCode <= 0) return false
        val downTime = SystemClock.uptimeMillis()
        val down = KeyEvent(downTime, downTime, KeyEvent.ACTION_DOWN, keyCode, 0).apply {
            source = InputDevice.SOURCE_KEYBOARD
        }
        val up = KeyEvent(downTime, downTime + 40L, KeyEvent.ACTION_UP, keyCode, 0).apply {
            source = InputDevice.SOURCE_KEYBOARD
        }
        if (injectEvent(down, displayId)) {
            SystemClock.sleep(40L)
            return injectEvent(up, displayId)
        }
        return execExitZero(buildInputCmd(displayId, "keyevent", keyCode.toString()))
    }

    // ── App launching & IME / status bar ─────────────────────────────────────────────

    override fun launchActivityOnDisplay(componentName: String?, displayId: Int): Boolean {
        val clean = componentName?.trim().orEmpty()
        if (clean.isEmpty()) return false
        val primary = buildList {
            add("am")
            add("start")
            add("--display")
            add(displayId.toString())
            add("-a")
            add("android.intent.action.MAIN")
            add("-c")
            add("android.intent.category.LAUNCHER")
            add("-f")
            add("0x10200000") // FLAG_ACTIVITY_NEW_TASK | FLAG_ACTIVITY_RESET_TASK_IF_NEEDED
            add("-n")
            add(clean)
        }
        if (execExitZero(primary, timeoutSec = 6)) return true
        // Retry without launcher category for non-standard exported activities.
        val fallback = listOf("am", "start", "--display", displayId.toString(), "-n", clean)
        return execExitZero(fallback, timeoutSec = 6)
    }

    override fun getDefaultIme(): String? {
        return execString(listOf("settings", "get", "secure", "default_input_method"), timeoutSec = 3)
            ?.trim()
            ?.takeIf { it.isNotEmpty() && it != "null" }
    }

    override fun setImeEnabled(imeId: String?, enabled: Boolean): Boolean {
        val clean = imeId?.trim().orEmpty()
        if (clean.isEmpty()) return false
        return execExitZero(listOf("ime", if (enabled) "enable" else "disable", clean), timeoutSec = 3)
    }

    override fun switchIme(imeId: String?): Boolean {
        val clean = imeId?.trim().orEmpty()
        if (clean.isEmpty()) return false
        return execExitZero(listOf("ime", "set", clean), timeoutSec = 3)
    }

    override fun inputAsciiText(text: String?, displayId: Int): Boolean {
        val safeText = text.orEmpty()
        if (safeText.isEmpty()) return true
        // `input text` accepts %s for spaces and ASCII chars only.
        val encoded = safeText.replace(" ", "%s")
        return execExitZero(buildInputCmd(displayId, "text", encoded), timeoutSec = 5)
    }

    override fun expandStatusBar(quickSettings: Boolean): Boolean {
        val sub = if (quickSettings) "expand-settings" else "expand-notifications"
        return execExitZero(listOf("cmd", "statusbar", sub), timeoutSec = 3)
    }

    override fun setDisplayImePolicy(displayId: Int, imePolicy: Int): Boolean {
        if (displayId <= Display.DEFAULT_DISPLAY) return false
        val wm = windowManager ?: return false
        val method = setDisplayImePolicyMethod ?: return false
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                method.invoke(wm, displayId, imePolicy)
            } else {
                if (imePolicy == DISPLAY_IME_POLICY_HIDE) return false
                method.invoke(wm, displayId, imePolicy == DISPLAY_IME_POLICY_LOCAL)
            }
            true
        } catch (t: Throwable) {
            val cause = t.cause ?: t
            lastError = "setDisplayImePolicy($displayId,$imePolicy): ${cause.javaClass.simpleName}: ${cause.message}"
            false
        }
    }

    override fun pasteTextViaClipboard(text: String?, clearFirst: Boolean, displayId: Int): Boolean =
        synchronized(clipboardLock) {
            val safeText = text.orEmpty()
            val clearHelper: () -> Boolean = {
                val now = SystemClock.uptimeMillis()
                val ctrlMeta = KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON
                val selDown = KeyEvent(now, now, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_A, 0, ctrlMeta).apply {
                    source = InputDevice.SOURCE_KEYBOARD
                }
                val selUp = KeyEvent(now, now + 30L, KeyEvent.ACTION_UP, KeyEvent.KEYCODE_A, 0, ctrlMeta).apply {
                    source = InputDevice.SOURCE_KEYBOARD
                }
                if (injectEvent(selDown, displayId)) {
                    SystemClock.sleep(30L)
                    injectEvent(selUp, displayId)
                    SystemClock.sleep(40L)
                    val deleted = pressKey(KeyEvent.KEYCODE_DEL, displayId)
                    SystemClock.sleep(40L)
                    deleted
                } else {
                    false
                }
            }

            // When clearing only (empty text), bypass clipboard entirely and return real clear status.
            if (safeText.isEmpty()) {
                return@synchronized if (clearFirst) clearHelper() else true
            }

            val ctx = uidContext ?: serviceContext ?: return@synchronized false
            val myGen = clipboardGen.incrementAndGet()
            val latch = CountDownLatch(1)
            val clipSet = AtomicBoolean(false)
            val previousClip = AtomicReference<ClipData?>(null)
            pixelCopyHandler.post {
                try {
                    val cm = ctx.getSystemService(ClipboardManager::class.java)
                    if (cm != null) {
                        try {
                            previousClip.set(cm.primaryClip)
                        } catch (_: Throwable) {}
                        cm.setPrimaryClip(ClipData.newPlainText("agy_input", safeText))
                        clipSet.set(true)
                    }
                } catch (_: Throwable) {
                    clipSet.set(false)
                } finally {
                    latch.countDown()
                }
            }
            latch.await(2, TimeUnit.SECONDS)
            if (!clipSet.get()) return@synchronized false

            try {
                if (clearFirst) {
                    clearHelper()
                }
                val pasted = pressKey(KeyEvent.KEYCODE_PASTE, displayId)
                SystemClock.sleep(120L)
                pasted
            } finally {
                val prev = previousClip.get()
                pixelCopyHandler.postDelayed({
                    if (clipboardGen.get() != myGen) return@postDelayed
                    try {
                        val cm = ctx.getSystemService(ClipboardManager::class.java) ?: return@postDelayed
                        if (prev != null) {
                            cm.setPrimaryClip(prev)
                        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            cm.clearPrimaryClip()
                        }
                    } catch (_: Throwable) {}
                }, 250L)
            }
        }

    // ── Subprocess helpers ───────────────────────────────────────────────────────────

    private fun buildInputCmd(displayId: Int, vararg args: String): List<String> = buildList {
        add("input")
        if (displayId != Display.DEFAULT_DISPLAY) {
            add("-d")
            add(displayId.toString())
        }
        addAll(args)
    }

    private fun execExitZero(cmd: List<String>, timeoutSec: Long = 5): Boolean {
        var proc: java.lang.Process? = null
        return try {
            val started = ProcessBuilder(cmd).redirectErrorStream(true).start()
            proc = started
            runCatching { started.outputStream.close() }
            val drain = Thread {
                try {
                    val buf = ByteArray(4096)
                    while (started.inputStream.read(buf) >= 0) {
                        // Discard output so the child cannot deadlock on a full pipe buffer.
                    }
                } catch (_: Throwable) {}
            }.apply {
                isDaemon = true
                start()
            }
            val finished = started.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                started.destroyForcibly()
                runCatching { started.inputStream.close() }
                drain.join(500)
                return false
            }
            drain.join(500)
            started.exitValue() == 0
        } catch (_: Throwable) {
            runCatching { proc?.destroyForcibly() }
            false
        } finally {
            proc?.let { p ->
                runCatching { p.inputStream.close() }
                runCatching { p.errorStream.close() }
                runCatching { p.outputStream.close() }
            }
        }
    }

    override fun applyPackageKeepAlive(
        packageName: String?,
        appUid: Int,
        disablePhantomProcKiller: Boolean,
    ): String {
        val pkg = packageName?.trim().orEmpty()
        if (!SAFE_PACKAGE_REGEX.matches(pkg)) {
            return JSONObject().put("ok", false).put("error", "Invalid package name").toString()
        }
        val steps = org.json.JSONArray()

        fun runStep(id: String, label: String, cmd: List<String>, fallbackCmd: List<String>? = null) {
            var out = execString(cmd, timeoutSec = 6)
            if (out == null && fallbackCmd != null) {
                out = execString(fallbackCmd, timeoutSec = 6)
            }
            val ok = out != null
            steps.put(
                JSONObject()
                    .put("id", id)
                    .put("label", label)
                    .put("ok", ok)
                    .put("detail", (out ?: "").trim().take(160)),
            )
        }

        runStep(
            "doze_whitelist",
            "Doze 电池优化白名单",
            listOf("dumpsys", "deviceidle", "whitelist", "+$pkg"),
            fallbackCmd = listOf("cmd", "deviceidle", "whitelist", "+$pkg"),
        )
        runStep(
            "appops_bg",
            "允许后台运行 (RUN_IN_BACKGROUND)",
            listOf("cmd", "appops", "set", pkg, "RUN_IN_BACKGROUND", "allow"),
        )
        runStep(
            "appops_any_bg",
            "解除后台限制 (RUN_ANY_IN_BACKGROUND)",
            listOf("cmd", "appops", "set", pkg, "RUN_ANY_IN_BACKGROUND", "allow"),
        )
        runStep(
            "appops_wakelock",
            "放行后台唤醒锁 (WAKE_LOCK)",
            listOf("cmd", "appops", "set", pkg, "WAKE_LOCK", "allow"),
        )
        runStep(
            "appops_fgs",
            "放行前台保活服务 (START_FOREGROUND)",
            listOf("cmd", "appops", "set", pkg, "START_FOREGROUND", "allow"),
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            runStep(
                "appops_power_exempt",
                "豁免缓存冻结与后台限电 (POWER_RESTRICTIONS)",
                listOf("cmd", "appops", "set", pkg, "SYSTEM_EXEMPT_FROM_POWER_RESTRICTIONS", "allow"),
            )
            runStep(
                "appops_hibernation_exempt",
                "豁免应用休眠 (HIBERNATION)",
                listOf("cmd", "appops", "set", pkg, "SYSTEM_EXEMPT_FROM_HIBERNATION", "allow"),
            )
            runStep(
                "appops_bg_start_exempt",
                "放行后台组件启动 (BG_START_RESTRICTION)",
                listOf("cmd", "appops", "set", pkg, "SYSTEM_EXEMPT_FROM_ACTIVITY_BG_START_RESTRICTION", "allow"),
            )
        }
        runStep(
            "am_active",
            "取消非活跃冻结标记 (am set-inactive false)",
            listOf("am", "set-inactive", pkg, "false"),
        )
        runStep(
            "standby_exempted",
            "设为最高待机豁免桶 (standby-bucket exempted)",
            listOf("am", "set-standby-bucket", pkg, "exempted"),
            fallbackCmd = listOf("am", "set-standby-bucket", pkg, "active"),
        )
        if (appUid > 10000) {
            runStep(
                "netpolicy_whitelist",
                "后台联网白名单 (netpolicy)",
                listOf("cmd", "netpolicy", "add", "restrict-background-whitelist", appUid.toString()),
            )
        }
        if (disablePhantomProcKiller) {
            runStep(
                "phantom_sync_lock",
                "锁定 device_config 防止云端重置子进程上限",
                listOf("device_config", "set_sync_disabled_for_tests", "persistent"),
            )
            runStep(
                "phantom_max_procs",
                "解除幽灵子进程数量上限 (max_phantom_processes)",
                listOf("device_config", "put", "activity_manager", "max_phantom_processes", "2147483647"),
            )
            runStep(
                "phantom_procs",
                "停用子进程限制（防杀 agy / Appine 子进程）",
                listOf("settings", "put", "global", "settings_enable_monitor_phantom_procs", "false"),
            )
        }

        var passed = 0
        for (i in 0 until steps.length()) {
            if (steps.getJSONObject(i).optBoolean("ok")) passed++
        }
        return JSONObject()
            .put("ok", passed > 0)
            .put("passedCount", passed)
            .put("totalCount", steps.length())
            .put("steps", steps)
            .toString()
    }

    private fun execString(cmd: List<String>, timeoutSec: Long = 5): String? {
        val bytes = execBytes(cmd, timeoutSec) ?: return null
        return String(bytes, Charsets.UTF_8)
    }

    private fun execDetailed(cmd: List<String>, timeoutSec: Long = 5): ExecDetailedResult {
        var proc: java.lang.Process? = null
        return try {
            val started = ProcessBuilder(cmd).start()
            proc = started
            runCatching { started.outputStream.close() }
            val outBuf = ByteArrayOutputStream()
            val errBuf = ByteArrayOutputStream()
            val maxOutBytes = 64 * 1024
            val maxErrBytes = 8 * 1024

            fun drainCapped(stream: java.io.InputStream, dest: ByteArrayOutputStream, cap: Int) {
                try {
                    val chunk = ByteArray(2048)
                    while (true) {
                        val n = stream.read(chunk)
                        if (n < 0) break
                        val remaining = cap - dest.size()
                        if (remaining > 0) {
                            dest.write(chunk, 0, minOf(n, remaining))
                        }
                    }
                } catch (_: Throwable) {}
            }

            val outThread = Thread({ drainCapped(started.inputStream, outBuf, maxOutBytes) }, "agy-exec-out").apply {
                isDaemon = true
                start()
            }
            val errThread = Thread({ drainCapped(started.errorStream, errBuf, maxErrBytes) }, "agy-exec-err").apply {
                isDaemon = true
                start()
            }

            val finished = started.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                started.destroyForcibly()
                runCatching { started.inputStream.close() }
                runCatching { started.errorStream.close() }
                outThread.join(500)
                errThread.join(500)
                return ExecDetailedResult(
                    exitCode = -1,
                    stdout = outBuf.toString(Charsets.UTF_8.name()),
                    stderr = errBuf.toString(Charsets.UTF_8.name()),
                    timedOut = true,
                )
            }
            outThread.join(1000)
            errThread.join(1000)
            ExecDetailedResult(
                exitCode = started.exitValue(),
                stdout = outBuf.toString(Charsets.UTF_8.name()),
                stderr = errBuf.toString(Charsets.UTF_8.name()),
                timedOut = false,
            )
        } catch (t: Throwable) {
            runCatching { proc?.destroyForcibly() }
            val root = unwrapThrowable(t)
            ExecDetailedResult(
                exitCode = -1,
                stdout = "",
                stderr = "",
                timedOut = false,
                error = "${root.javaClass.simpleName}:${root.message}",
            )
        } finally {
            proc?.let { p ->
                runCatching { p.inputStream.close() }
                runCatching { p.errorStream.close() }
                runCatching { p.outputStream.close() }
            }
        }
    }

    private fun execBytes(cmd: List<String>, timeoutSec: Long = 5): ByteArray? {
        var proc: java.lang.Process? = null
        return try {
            val started = ProcessBuilder(cmd).start()
            proc = started
            runCatching { started.outputStream.close() }
            val out = ByteArrayOutputStream()
            val reader = Thread {
                try {
                    started.inputStream.copyTo(out)
                } catch (_: Throwable) {}
            }.apply {
                isDaemon = true
                start()
            }
            val errDrain = Thread {
                try {
                    val buf = ByteArray(2048)
                    while (started.errorStream.read(buf) >= 0) {
                        // Drain stderr to avoid child pipe deadlock.
                    }
                } catch (_: Throwable) {}
            }.apply {
                isDaemon = true
                start()
            }
            val finished = started.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                started.destroyForcibly()
                runCatching { started.inputStream.close() }
                runCatching { started.errorStream.close() }
                reader.join(500)
                errDrain.join(500)
                return null
            }
            reader.join(1500)
            errDrain.join(500)
            if (reader.isAlive) {
                runCatching { started.inputStream.close() }
                reader.join(500)
                if (reader.isAlive) return null
            }
            if (started.exitValue() == 0) out.toByteArray() else null
        } catch (_: Throwable) {
            runCatching { proc?.destroyForcibly() }
            null
        } finally {
            proc?.let { p ->
                runCatching { p.inputStream.close() }
                runCatching { p.errorStream.close() }
                runCatching { p.outputStream.close() }
            }
        }
    }

    companion object {
        private const val TAG = "AgyShizuku"
        private const val UI_AUTO_IDLE_DISCONNECT_MS = 30_000L
        private val SAFE_PACKAGE_REGEX = Regex("^[a-zA-Z][a-zA-Z0-9_.]*$")
        private const val INJECT_MODE_WAIT_FOR_FINISH = 2
        private const val VIRTUAL_DISPLAY_FLAG_SUPPORTS_TOUCH = 1 shl 6
        private const val VIRTUAL_DISPLAY_FLAG_ROTATES_WITH_CONTENT = 1 shl 7
        private const val VIRTUAL_DISPLAY_FLAG_DESTROY_CONTENT_ON_REMOVAL = 1 shl 8
        private const val VIRTUAL_DISPLAY_FLAG_TRUSTED = 1 shl 10
        private const val VIRTUAL_DISPLAY_FLAG_OWN_DISPLAY_GROUP = 1 shl 11
        private const val VIRTUAL_DISPLAY_FLAG_ALWAYS_UNLOCKED = 1 shl 12
        private const val VIRTUAL_DISPLAY_FLAG_TOUCH_FEEDBACK_DISABLED = 1 shl 13
        private const val VIRTUAL_DISPLAY_FLAG_OWN_FOCUS = 1 shl 14
        private const val VIRTUAL_DISPLAY_FLAG_DEVICE_DISPLAY_GROUP = 1 shl 15

        const val DISPLAY_IME_POLICY_LOCAL = 0
        const val DISPLAY_IME_POLICY_FALLBACK_DISPLAY = 1
        const val DISPLAY_IME_POLICY_HIDE = 2
    }
}
