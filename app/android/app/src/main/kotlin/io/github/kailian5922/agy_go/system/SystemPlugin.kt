package io.github.kailian5922.agy_go.system

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.github.kailian5922.agy_go.MainActivity
import io.github.kailian5922.agy_go.R
import io.github.kailian5922.agy_go.notify.LiveActivity
import io.github.kailian5922.agy_go.notify.LiveContent
import io.github.kailian5922.agy_go.runtime.AgyService
import io.github.kailian5922.agy_go.runtime.LaunchStart
import io.github.kailian5922.agy_go.runtime.PhoneStorage
import java.io.BufferedInputStream
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/**
 * Native Android system utilities:
 * - Status bar immersion toggle
 * - Native gallery / camera / document pickers (for multimodal ACP attachments & wallpaper)
 * - Background turn-finished & approval-needed local notifications
 * - Android 16+ Live Activity / capsule notifications (HyperOS / ColorOS / MagicOS / Pixel)
 * - FileProvider PNG/text sharing (for Conversation Share Cards & Markdown/JSON exports)
 * - Self-update APK download + optional SHA-256 verification + PackageInstaller handoff
 * - Chinese ROM background keep-alive diagnostics & direct vendor settings intents
 */
class SystemPlugin(
    private val context: Context,
    private val activityProvider: () -> Activity? = { null },
    messenger: BinaryMessenger,
    private val onSetHideStatusBar: ((Boolean) -> Unit)? = null,
    private val onSetKeepScreenOn: ((Boolean) -> Unit)? = null,
) : MethodChannel.MethodCallHandler {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, METHOD_CHANNEL)
    private val apkDownloadInFlight = AtomicBoolean(false)
    private var pendingPickerResult: MethodChannel.Result? = null
    private var pendingPickerKind: Int = 0
    private var pendingPickerMaxCount: Int = 1
    private var pendingCameraFile: File? = null
    private val copySeq = AtomicInteger(0)

    init {
        channel.setMethodCallHandler(this)
        LiveActivity.refresh(context)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setHideStatusBar" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                mainHandler.post { onSetHideStatusBar?.invoke(enabled) }
                result.success(true)
            }
            "setKeepScreenOn" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                mainHandler.post { onSetKeepScreenOn?.invoke(enabled) }
                result.success(true)
            }
            "setBackgroundKeepAlive" -> {
                val active = call.argument<Boolean>("active")
                val keepEngineAwake = call.argument<Boolean>("keepEngineAwake")
                val silentAudioAntiFreeze = call.argument<Boolean>("silentAudioAntiFreeze")
                val inBackground = call.argument<Boolean>("inBackground")
                AgyService.configureKeepAlive(
                    context = context,
                    turnActive = active,
                    keepEngineAwake = keepEngineAwake,
                    silentAudioAntiFreeze = silentAudioAntiFreeze,
                    inBackground = inBackground,
                )
                result.success(true)
            }
            "getLaunchState" -> {
                result.success(LaunchStart.consumeLaunchState(context))
            }
            "pickImage" -> launchImagePicker(maxCount = 1, requestCode = REQ_PICK_IMAGE, result = result)
            "pickImages" -> {
                val maxCount = (call.argument<Number>("maxCount")?.toInt() ?: DEFAULT_MAX_PICK_IMAGES)
                    .coerceIn(1, MAX_PICK_IMAGES_CAP)
                launchImagePicker(maxCount = maxCount, requestCode = REQ_PICK_IMAGES, result = result)
            }
            "pickFile" -> launchDocumentPicker("*/*", REQ_PICK_FILE, result)
            "capturePhoto" -> launchCameraCapture(result)
            "notifyTurnEvent" -> {
                val title = call.argument<String>("title") ?: "AGY Go"
                val body = call.argument<String>("body") ?: ""
                val urgent = call.argument<Boolean>("urgent") ?: false
                postTurnNotification(title, body, urgent)
                result.success(true)
            }
            "updateLiveActivity" -> {
                val enabled = call.argument<Boolean>("enabled") != false
                val content = LiveContent.fromMap(call.argument<Map<*, *>>("activity"))
                LiveActivity.update(context, enabled = enabled, content = content)
                result.success(true)
            }
            "getLiveActivityStatus" -> {
                thread(name = "agy-live-status", isDaemon = true) {
                    val status = runCatching { LiveActivity.status(context) }.getOrNull()
                    mainHandler.post { result.success(status) }
                }
            }
            "openLiveActivitySettings" -> {
                val opened = startFirstIntent(
                    listOf(
                        LiveActivity.settingsIntent(context),
                        LiveActivity.appNotificationSettingsIntent(context),
                        appDetailsIntent(),
                    ),
                )
                result.success(opened)
            }
            "openNotificationSettings" -> {
                val opened = startFirstIntent(
                    listOf(
                        LiveActivity.appNotificationSettingsIntent(context),
                        appDetailsIntent(),
                    ),
                )
                result.success(opened)
            }
            "previewLiveActivity" -> {
                val accentColor = (call.argument<Any>("accentColor") as? Number)?.toInt()
                thread(name = "agy-live-preview", isDaemon = true) {
                    val posted = runCatching {
                        LiveActivity.postPreview(context, accentColor)
                    }.getOrDefault(false)
                    mainHandler.post { result.success(posted) }
                }
            }
            "getDeviceInfo" -> {
                val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
                val ignoringBattery = pm.isIgnoringBatteryOptimizations(context.packageName)
                val pkgInfo = context.packageManager.getPackageInfo(context.packageName, 0)
                val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    pkgInfo.longVersionCode
                } else {
                    @Suppress("DEPRECATION")
                    pkgInfo.versionCode.toLong()
                }
                val diag = AgyService.diagnostics()
                result.success(
                    mapOf(
                        "manufacturer" to Build.MANUFACTURER,
                        "brand" to Build.BRAND,
                        "model" to Build.MODEL,
                        "sdkInt" to Build.VERSION.SDK_INT,
                        "ignoringBatteryOptimizations" to ignoringBattery,
                        "versionName" to (pkgInfo.versionName ?: "1.0.0"),
                        "versionCode" to versionCode,
                        "foregroundServiceActive" to (diag["foregroundServiceActive"] == true),
                        "wakeLockHeld" to (diag["wakeLockHeld"] == true),
                        "wifiLockHeld" to (diag["wifiLockHeld"] == true),
                        "silentAudioActive" to (diag["silentAudioActive"] == true),
                        "lastForegroundError" to diag["lastForegroundError"],
                    ),
                )
            }
            "requestIgnoreBatteryOptimization" -> {
                val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
                if (pm?.isIgnoringBatteryOptimizations(context.packageName) == true) {
                    result.success(true)
                    return
                }
                try {
                    val intent = Intent(
                        Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:${context.packageName}"),
                    ).apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
                    context.startActivity(intent)
                    result.success(true)
                } catch (_: Throwable) {
                    openAppDetails()
                    result.success(false)
                }
            }
            "openVendorBackgroundSettings" -> {
                val opened = openVendorAutostartSettings()
                result.success(opened)
            }
            "applyShizukuKeepAlive" -> {
                val disablePhantom = call.argument<Boolean>("disablePhantomProcKiller") ?: false
                thread(name = "agy-shizuku-keepalive", isDaemon = true) {
                    val outcome = runCatching {
                        io.github.kailian5922.agy_go.phone.PhoneController.get(context)
                            .shizuku
                            .applySelfKeepAlive(disablePhantomProcKiller = disablePhantom)
                    }.getOrElse { e ->
                        mapOf("ok" to false, "error" to (e.message ?: e.javaClass.simpleName))
                    }
                    mainHandler.post { result.success(outcome) }
                }
            }
            "shareBytes" -> {
                val bytes = call.argument<ByteArray>("bytes")
                val filename = call.argument<String>("filename") ?: "agy-share.png"
                val mimeType = call.argument<String>("mimeType") ?: "image/png"
                val title = call.argument<String>("title") ?: "分享"
                if (bytes == null) {
                    result.error("INVALID_ARGS", "bytes required", null)
                    return
                }
                thread(name = "agy-share-write", isDaemon = true) {
                    try {
                        val outDir = File(context.cacheDir, "shares").apply { mkdirs() }
                        pruneCacheDir(outDir, maxFiles = 20, maxAgeMs = 7L * 24 * 3600 * 1000)
                        val cleaned = filename
                            .replace(Regex("[^A-Za-z0-9._-]"), "_")
                            .trimStart('.')
                            .take(96)
                            .ifBlank { "agy-share_${System.currentTimeMillis()}.bin" }
                        val file = File(outDir, cleaned)
                        val canonDir = outDir.canonicalPath + File.separator
                        if (!file.canonicalPath.startsWith(canonDir)) {
                            throw SecurityException("Invalid share filename")
                        }
                        file.writeBytes(bytes)
                        val uri = FileProvider.getUriForFile(
                            context,
                            "${context.packageName}.fileprovider",
                            file,
                        )
                        val shareIntent = Intent(Intent.ACTION_SEND).apply {
                            type = mimeType
                            putExtra(Intent.EXTRA_STREAM, uri)
                            clipData = ClipData.newRawUri("", uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        val chooser = Intent.createChooser(shareIntent, title).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        mainHandler.post {
                            try {
                                context.startActivity(chooser)
                                result.success(file.absolutePath)
                            } catch (e: Throwable) {
                                result.error("SHARE_FAILED", e.message, null)
                            }
                        }
                    } catch (e: Throwable) {
                        mainHandler.post {
                            result.error("SHARE_FAILED", e.message, null)
                        }
                    }
                }
            }
            "openLocalFile" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                val explicitMime = call.argument<String>("mimeType")?.trim()?.takeIf { it.isNotEmpty() }
                val chooser = call.argument<Boolean>("chooser") ?: false
                if (rawPath.isEmpty()) {
                    result.error("INVALID_ARGS", "path required", null)
                    return
                }
                thread(name = "agy-open-file", isDaemon = true) {
                    try {
                        val src = File(rawPath)
                        if (!src.exists() || !src.isFile || !src.canRead()) {
                            mainHandler.post {
                                result.error("FILE_NOT_FOUND", "文件不存在或无权限读取", null)
                            }
                            return@thread
                        }
                        val fileLen = src.length()
                        if (fileLen > MAX_OPEN_FILE_BYTES) {
                            mainHandler.post {
                                result.error("FILE_TOO_LARGE", "文件超过 250 MB，无法直接调用外部应用打开", null)
                            }
                            return@thread
                        }
                        val outDir = File(context.cacheDir, "opened").apply { mkdirs() }
                        pruneCacheDir(outDir, maxFiles = 20, maxAgeMs = 24L * 3600 * 1000)
                        val safeName = sanitizeSafeFileName(src.name, maxUtf8Bytes = 180, fallbackPrefix = "file")
                        val staged = File(outDir, safeName)
                        val canonDir = outDir.canonicalPath + File.separator
                        if (!staged.canonicalPath.startsWith(canonDir)) {
                            throw SecurityException("Invalid staged filename")
                        }
                        try {
                            src.inputStream().use { input ->
                                FileOutputStream(staged).use { output ->
                                    input.copyTo(output, bufferSize = 32 * 1024)
                                }
                            }
                        } catch (t: Throwable) {
                            staged.delete()
                            throw t
                        }
                        val mime = inferMimeType(src.name, explicitMime)
                        if (!chooser && mime == "application/vnd.android.package-archive") {
                            mainHandler.post {
                                try {
                                    installApkFile(staged)
                                    result.success(true)
                                } catch (e: Throwable) {
                                    result.error("INSTALL_FAILED", e.message, null)
                                }
                            }
                            return@thread
                        }
                        val uri = FileProvider.getUriForFile(
                            context,
                            "${context.packageName}.fileprovider",
                            staged,
                        )
                        val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, mime)
                            clipData = ClipData.newRawUri("", uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        mainHandler.post {
                            try {
                                val targetIntent = if (chooser) {
                                    Intent.createChooser(viewIntent, "选择打开方式").apply {
                                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    }
                                } else {
                                    viewIntent
                                }
                                val host = activityProvider()
                                if (host != null && !chooser) {
                                    targetIntent.removeFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    host.startActivity(targetIntent)
                                } else {
                                    context.startActivity(targetIntent)
                                }
                                result.success(true)
                            } catch (_: android.content.ActivityNotFoundException) {
                                // Retry with generic chooser when exact MIME has no default handler.
                                try {
                                    val fallback = Intent(Intent.ACTION_VIEW).apply {
                                        setDataAndType(uri, "*/*")
                                        clipData = ClipData.newRawUri("", uri)
                                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    }
                                    val fallbackChooser = Intent.createChooser(fallback, "选择打开方式").apply {
                                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    }
                                    context.startActivity(fallbackChooser)
                                    result.success(true)
                                } catch (e: Throwable) {
                                    result.error("NO_APP_FOUND", "没有找到可打开此文件的应用", e.message)
                                }
                            } catch (e: Throwable) {
                                result.error("OPEN_FAILED", e.message, null)
                            }
                        }
                    } catch (e: Throwable) {
                        mainHandler.post {
                            result.error("OPEN_FAILED", e.message, null)
                        }
                    }
                }
            }
            "shareLocalFile" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                val explicitMime = call.argument<String>("mimeType")?.trim()?.takeIf { it.isNotEmpty() }
                val title = call.argument<String>("title")?.trim()?.ifEmpty { "分享文件" } ?: "分享文件"
                if (rawPath.isEmpty()) {
                    result.error("INVALID_ARGS", "path required", null)
                    return
                }
                thread(name = "agy-share-file", isDaemon = true) {
                    try {
                        val src = File(rawPath)
                        if (!src.exists() || !src.isFile || !src.canRead()) {
                            mainHandler.post { result.error("FILE_NOT_FOUND", "文件不存在或无权限读取", null) }
                            return@thread
                        }
                        if (src.length() > MAX_OPEN_FILE_BYTES) {
                            mainHandler.post { result.error("FILE_TOO_LARGE", "文件超过 250 MB", null) }
                            return@thread
                        }
                        val outDir = File(context.cacheDir, "shares").apply { mkdirs() }
                        pruneCacheDir(outDir, maxFiles = 20, maxAgeMs = 24L * 3600 * 1000)
                        val safeName = sanitizeSafeFileName(src.name, maxUtf8Bytes = 180, fallbackPrefix = "share")
                        val staged = File(outDir, safeName)
                        val canonDir = outDir.canonicalPath + File.separator
                        if (!staged.canonicalPath.startsWith(canonDir)) {
                            throw SecurityException("Invalid share filename")
                        }
                        src.inputStream().use { input ->
                            FileOutputStream(staged).use { output ->
                                input.copyTo(output, bufferSize = 32 * 1024)
                            }
                        }
                        val uri = FileProvider.getUriForFile(
                            context,
                            "${context.packageName}.fileprovider",
                            staged,
                        )
                        val mime = inferMimeType(src.name, explicitMime)
                        val shareIntent = Intent(Intent.ACTION_SEND).apply {
                            type = mime
                            putExtra(Intent.EXTRA_STREAM, uri)
                            clipData = ClipData.newRawUri("", uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        val chooserIntent = Intent.createChooser(shareIntent, title).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        mainHandler.post {
                            try {
                                context.startActivity(chooserIntent)
                                result.success(true)
                            } catch (e: Throwable) {
                                result.error("SHARE_FAILED", e.message, null)
                            }
                        }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SHARE_FAILED", e.message, null) }
                    }
                }
            }
            "saveFileToDownloads" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                val preferredName = call.argument<String>("filename")?.trim()?.takeIf { it.isNotEmpty() }
                if (rawPath.isEmpty()) {
                    result.error("INVALID_ARGS", "path required", null)
                    return
                }
                thread(name = "agy-save-download", isDaemon = true) {
                    try {
                        val src = File(rawPath)
                        if (!src.exists() || !src.isFile || !src.canRead()) {
                            mainHandler.post { result.error("FILE_NOT_FOUND", "文件不存在或无权限读取", null) }
                            return@thread
                        }
                        val safeName = sanitizeSafeFileName(
                            preferredName ?: src.name,
                            maxUtf8Bytes = 180,
                            fallbackPrefix = "deliverable",
                        )
                        // First try direct write to /storage/emulated/0/Download/agy-worker/
                        var savedPath: String? = null
                        runCatching {
                            val outDir = File(PhoneStorage.outputDir())
                            if (outDir.exists() || outDir.mkdirs()) {
                                val target = File(outDir, safeName)
                                if (target.canonicalPath != src.canonicalPath) {
                                    src.inputStream().use { input ->
                                        FileOutputStream(target).use { output ->
                                            input.copyTo(output, bufferSize = 32 * 1024)
                                        }
                                    }
                                }
                                if (target.exists() && target.length() == src.length()) {
                                    savedPath = target.absolutePath
                                }
                            }
                        }
                        // Fallback to MediaStore.Downloads on Android 10+ when direct storage write is unavailable.
                        if (savedPath == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            val mime = inferMimeType(safeName, null)
                            val values = ContentValues().apply {
                                put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                                put(MediaStore.Downloads.MIME_TYPE, mime)
                                put(MediaStore.Downloads.RELATIVE_PATH, "Download/agy-worker")
                                put(MediaStore.Downloads.IS_PENDING, 1)
                            }
                            val resolver = context.contentResolver
                            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                                ?: throw IllegalStateException("无法创建下载目录文件")
                            try {
                                resolver.openOutputStream(uri)?.use { out ->
                                    src.inputStream().use { input ->
                                        input.copyTo(out, bufferSize = 32 * 1024)
                                    }
                                } ?: throw IllegalStateException("无法写入下载文件")
                                values.clear()
                                values.put(MediaStore.Downloads.IS_PENDING, 0)
                                resolver.update(uri, values, null, null)
                                savedPath = "/storage/emulated/0/Download/agy-worker/$safeName"
                            } catch (t: Throwable) {
                                runCatching { resolver.delete(uri, null, null) }
                                throw t
                            }
                        }
                        if (savedPath == null) {
                            throw IllegalStateException("没有写入「下载」目录的权限，请先开启所有文件访问权限")
                        }
                        mainHandler.post { result.success(savedPath) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SAVE_FAILED", e.message, null) }
                    }
                }
            }
            "downloadAndInstallApk" -> {
                val url = call.argument<String>("url") ?: ""
                val expectedSha256 = call.argument<String>("sha256")?.lowercase(Locale.ROOT)?.trim()
                if (url.isBlank()) {
                    result.error("INVALID_URL", "Download URL is empty", null)
                    return
                }
                if (!apkDownloadInFlight.compareAndSet(false, true)) {
                    result.error("UPDATE_IN_PROGRESS", "An APK update download is already in progress", null)
                    return
                }
                thread(name = "agy-apk-update", isDaemon = true) {
                    try {
                        val apkFile = downloadApk(url, expectedSha256)
                        verifyDownloadedApk(apkFile)
                        mainHandler.post {
                            try {
                                installApkFile(apkFile)
                                result.success(apkFile.absolutePath)
                            } catch (e: Throwable) {
                                result.error("INSTALL_FAILED", e.message, null)
                            }
                        }
                    } catch (e: Throwable) {
                        mainHandler.post {
                            result.error("UPDATE_FAILED", e.message, null)
                        }
                    } finally {
                        apkDownloadInFlight.set(false)
                    }
                }
            }
            "shareLocalFile" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                val explicitMime = call.argument<String>("mimeType")?.trim()?.takeIf { it.isNotEmpty() }
                val title = call.argument<String>("title")?.trim()?.ifEmpty { null } ?: "分享文件"
                if (rawPath.isEmpty()) {
                    result.error("INVALID_ARGS", "path required", null)
                    return
                }
                thread(name = "agy-share-file", isDaemon = true) {
                    try {
                        val src = java.io.File(rawPath)
                        if (!src.exists() || !src.isFile || !src.canRead()) {
                            mainHandler.post { result.error("FILE_NOT_FOUND", "文件不存在或无权限读取", null) }
                            return@thread
                        }
                        if (src.length() > MAX_APK_BYTES) {
                            mainHandler.post { result.error("FILE_TOO_LARGE", "文件超过 250 MB 限制", null) }
                            return@thread
                        }
                        val outDir = File(context.cacheDir, "shares").apply { mkdirs() }
                        pruneCacheDir(outDir, maxFiles = 20, maxAgeMs = 7L * 24 * 3600 * 1000)
                        val safeName = sanitizeSafeFileName(src.name, maxUtf8Bytes = 180, fallbackPrefix = "share")
                        val staged = File(outDir, safeName)
                        val canonDir = outDir.canonicalPath + File.separator
                        if (!staged.canonicalPath.startsWith(canonDir)) {
                            throw SecurityException("Invalid share filename")
                        }
                        src.inputStream().use { input ->
                            FileOutputStream(staged).use { output ->
                                input.copyTo(output, bufferSize = 32 * 1024)
                            }
                        }
                        val uri = FileProvider.getUriForFile(
                            context,
                            "${context.packageName}.fileprovider",
                            staged,
                        )
                        val mime = inferMimeType(src.name, explicitMime)
                        val shareIntent = Intent(Intent.ACTION_SEND).apply {
                            type = mime
                            putExtra(Intent.EXTRA_STREAM, uri)
                            clipData = ClipData.newRawUri("", uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        val chooser = Intent.createChooser(shareIntent, title).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        mainHandler.post {
                            try {
                                context.startActivity(chooser)
                                result.success(staged.absolutePath)
                            } catch (e: Throwable) {
                                result.error("SHARE_FAILED", e.message, null)
                            }
                        }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SHARE_FAILED", e.message, null) }
                    }
                }
            }
            "saveFileToDownloads" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                val requestedName = call.argument<String>("filename")?.trim()?.takeIf { it.isNotEmpty() }
                if (rawPath.isEmpty()) {
                    result.error("INVALID_ARGS", "path required", null)
                    return
                }
                thread(name = "agy-save-downloads", isDaemon = true) {
                    try {
                        val src = File(rawPath)
                        if (!src.exists() || !src.isFile || !src.canRead()) {
                            mainHandler.post { result.error("FILE_NOT_FOUND", "源文件不存在或不可读", null) }
                            return@thread
                        }
                        val safeName = sanitizeSafeFileName(
                            requestedName ?: src.name,
                            maxUtf8Bytes = 180,
                            fallbackPrefix = "agy_file",
                        )
                        val savedPath = copyToPublicDownloads(src, safeName)
                        mainHandler.post { result.success(savedPath) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SAVE_FAILED", e.message ?: "保存到下载目录失败", null) }
                    }
                }
            }
            "installLocalApk" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                if (rawPath.isEmpty()) {
                    result.error("INVALID_ARGS", "path required", null)
                    return
                }
                thread(name = "agy-install-local-apk", isDaemon = true) {
                    try {
                        val src = File(rawPath)
                        if (!src.exists() || !src.isFile || !src.canRead()) {
                            mainHandler.post { result.error("FILE_NOT_FOUND", "APK 文件不存在或不可读", null) }
                            return@thread
                        }
                        if (src.length() > MAX_APK_BYTES) {
                            mainHandler.post { result.error("FILE_TOO_LARGE", "APK 超过 250 MB 限制", null) }
                            return@thread
                        }
                        val outDir = File(context.cacheDir, "updates").apply { mkdirs() }
                        pruneCacheDir(outDir, maxFiles = 10, maxAgeMs = 48L * 3600 * 1000)
                        val safeName = sanitizeSafeFileName(
                            if (src.name.endsWith(".apk", ignoreCase = true)) src.name else "${src.name}.apk",
                            maxUtf8Bytes = 180,
                            fallbackPrefix = "delivered",
                        )
                        val staged = File(outDir, safeName)
                        src.inputStream().use { input ->
                            FileOutputStream(staged).use { output ->
                                input.copyTo(output, bufferSize = 32 * 1024)
                            }
                        }
                        val archiveInfo = context.packageManager.getPackageArchiveInfo(staged.absolutePath, 0)
                        if (archiveInfo == null) {
                            staged.delete()
                            throw IllegalArgumentException("该文件不是有效的 Android APK 安装包")
                        }
                        mainHandler.post {
                            try {
                                installApkFile(staged)
                                result.success(staged.absolutePath)
                            } catch (e: Throwable) {
                                result.error("INSTALL_FAILED", e.message, null)
                            }
                        }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("INSTALL_FAILED", e.message, null) }
                    }
                }
            }
            "getLauncherIcon" -> {
                result.success(currentLauncherIconId())
            }
            "setLauncherIcon" -> {
                val id = (call.argument<String>("id") ?: "default").trim().lowercase(Locale.ROOT)
                val ok = switchLauncherIcon(id)
                result.success(ok)
            }
            else -> result.notImplemented()
        }
    }

    private fun currentLauncherIconId(): String {
        val pm = context.packageManager
        for ((id, suffix) in LAUNCHER_ALIASES) {
            val cn = ComponentName(context.packageName, "${context.packageName}$suffix")
            val state = runCatching { pm.getComponentEnabledSetting(cn) }.getOrNull()
            if (state == PackageManager.COMPONENT_ENABLED_STATE_ENABLED) {
                return id
            }
        }
        return "default"
    }

    private fun switchLauncherIcon(rawTargetId: String): Boolean {
        val targetId = normalizeLauncherIconId(rawTargetId) ?: return false
        val targetSuffix = LAUNCHER_ALIASES[targetId] ?: return false
        val pm = context.packageManager
        val pkg = context.packageName
        // Enable the target alias FIRST so the launcher icon never briefly disappears if killed midway.
        return runCatching {
            pm.setComponentEnabledSetting(
                ComponentName(pkg, "$pkg$targetSuffix"),
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                PackageManager.DONT_KILL_APP,
            )
            for ((id, suffix) in LAUNCHER_ALIASES) {
                if (id == targetId) continue
                pm.setComponentEnabledSetting(
                    ComponentName(pkg, "$pkg$suffix"),
                    PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                    PackageManager.DONT_KILL_APP,
                )
            }
            true
        }.getOrDefault(false)
    }

    @Suppress("DEPRECATION")
    private fun launchImagePicker(maxCount: Int, requestCode: Int, result: MethodChannel.Result) {
        val activity = activityProvider()
        if (activity == null) {
            result.error("NO_ACTIVITY", "No foreground activity", null)
            return
        }
        pendingPickerResult?.success(null)
        pendingPickerResult = result
        pendingPickerKind = requestCode
        pendingPickerMaxCount = maxCount.coerceAtLeast(1)
        pendingCameraFile = null
        val fallback = buildDocumentImageIntent(allowMultiple = maxCount > 1)
        val primary = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val sysLimit = runCatching { MediaStore.getPickImagesMaxLimit() }
                .getOrDefault(MAX_PICK_IMAGES_CAP)
                .coerceAtLeast(1)
            buildPhotoPickerIntent(maxCount = maxCount, systemMaxLimit = sysLimit)
        } else {
            fallback
        }
        try {
            try {
                activity.startActivityForResult(primary, requestCode)
            } catch (_: android.content.ActivityNotFoundException) {
                if (primary !== fallback) {
                    activity.startActivityForResult(fallback, requestCode)
                } else {
                    throw android.content.ActivityNotFoundException("No image picker found")
                }
            }
        } catch (e: Throwable) {
            pendingPickerResult = null
            pendingPickerKind = 0
            pendingPickerMaxCount = 1
            result.error("PICKER_UNAVAILABLE", e.message, null)
        }
    }

    @Suppress("DEPRECATION")
    private fun launchDocumentPicker(mime: String, requestCode: Int, result: MethodChannel.Result) {
        val activity = activityProvider()
        if (activity == null) {
            result.error("NO_ACTIVITY", "No foreground activity", null)
            return
        }
        pendingPickerResult?.success(null)
        pendingPickerResult = result
        pendingPickerKind = requestCode
        pendingPickerMaxCount = 1
        pendingCameraFile = null
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mime
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            activity.startActivityForResult(intent, requestCode)
        } catch (e: Throwable) {
            pendingPickerResult = null
            pendingPickerKind = 0
            pendingPickerMaxCount = 1
            result.error("PICKER_UNAVAILABLE", e.message, null)
        }
    }

    @Suppress("DEPRECATION")
    private fun launchCameraCapture(result: MethodChannel.Result) {
        val activity = activityProvider()
        if (activity == null) {
            result.error("NO_ACTIVITY", "No foreground activity", null)
            return
        }
        val outDir = File(context.cacheDir, "attachments").apply { mkdirs() }
        pruneCacheDir(outDir, maxFiles = 30, maxAgeMs = 48L * 3600 * 1000)
        val photoFile = File(outDir, "cam_${System.currentTimeMillis()}.jpg")
        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            photoFile,
        )
        pendingPickerResult?.success(null)
        pendingPickerResult = result
        pendingPickerKind = REQ_CAPTURE_PHOTO
        pendingCameraFile = photoFile
        val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
            putExtra(MediaStore.EXTRA_OUTPUT, uri)
            addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            activity.startActivityForResult(intent, REQ_CAPTURE_PHOTO)
        } catch (e: Throwable) {
            pendingPickerResult = null
            pendingPickerKind = 0
            pendingCameraFile = null
            result.error("CAMERA_UNAVAILABLE", e.message, null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_PICK_IMAGE &&
            requestCode != REQ_PICK_IMAGES &&
            requestCode != REQ_PICK_FILE &&
            requestCode != REQ_CAPTURE_PHOTO
        ) {
            return false
        }
        val callback = pendingPickerResult
        val camFile = pendingCameraFile
        val maxCount = pendingPickerMaxCount
        pendingPickerResult = null
        pendingPickerKind = 0
        pendingPickerMaxCount = 1
        pendingCameraFile = null
        if (callback == null) return true

        if (resultCode != Activity.RESULT_OK) {
            camFile?.delete()
            callback.success(if (requestCode == REQ_PICK_IMAGES) emptyList<Map<String, Any?>>() else null)
            return true
        }

        if (requestCode == REQ_CAPTURE_PHOTO) {
            if (camFile == null || !camFile.exists() || camFile.length() == 0L) {
                callback.success(null)
                return true
            }
            thread(name = "agy-cam-read", isDaemon = true) {
                val payload = runCatching {
                    val bytes = if (camFile.length() <= MAX_INLINE_BYTES) camFile.readBytes() else null
                    mapOf(
                        "name" to camFile.name,
                        "path" to camFile.absolutePath,
                        "mimeType" to "image/jpeg",
                        "sizeBytes" to camFile.length(),
                        "bytes" to bytes,
                    )
                }.getOrNull()
                mainHandler.post { callback.success(payload) }
            }
            return true
        }

        if (requestCode == REQ_PICK_IMAGES) {
            val uris = extractPickedUris(data, maxCount)
            if (uris.isEmpty()) {
                callback.success(emptyList<Map<String, Any?>>())
                return true
            }
            thread(name = "agy-doc-copy", isDaemon = true) {
                val items = uris.mapNotNull { uri ->
                    runCatching { copyPickedUri(uri, includeBytes = true) }.getOrNull()
                }
                mainHandler.post { callback.success(items) }
            }
            return true
        }

        val uri = extractPickedUris(data, maxCount = 1).firstOrNull()
        if (uri == null) {
            callback.success(null)
            return true
        }

        thread(name = "agy-doc-copy", isDaemon = true) {
            val payload = runCatching { copyPickedUri(uri, includeBytes = requestCode == REQ_PICK_IMAGE) }.getOrNull()
            mainHandler.post { callback.success(payload) }
        }
        return true
    }

    private fun copyPickedUri(uri: Uri, includeBytes: Boolean): Map<String, Any?>? {
        val resolver = context.contentResolver
        val mime = resolver.getType(uri) ?: if (includeBytes) "image/jpeg" else "application/octet-stream"
        var displayName = "attachment_${System.currentTimeMillis()}"
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) {
                    cursor.getString(idx)?.takeIf { it.isNotBlank() }?.let { displayName = it }
                }
            }
        }
        val safeName = sanitizeSafeFileName(displayName, maxUtf8Bytes = 160, fallbackPrefix = "attachment")
        val outDir = File(context.cacheDir, "attachments").apply { mkdirs() }
        pruneCacheDir(outDir, maxFiles = 40, maxAgeMs = 48L * 3600 * 1000)
        val seq = copySeq.incrementAndGet()
        val outFile = File(outDir, "${System.currentTimeMillis()}_${seq}_$safeName")
        val copied = try {
            resolver.openInputStream(uri)?.use { input ->
                FileOutputStream(outFile).use { out ->
                    val buf = ByteArray(32 * 1024)
                    var total = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > MAX_STAGED_BYTES) {
                            outFile.delete()
                            return null
                        }
                        out.write(buf, 0, n)
                    }
                }
                true
            } ?: false
        } catch (t: Throwable) {
            outFile.delete()
            throw t
        }
        if (!copied) {
            outFile.delete()
            return null
        }

        val bytes = if ((includeBytes || mime.startsWith("image/")) && outFile.length() <= MAX_INLINE_BYTES) {
            outFile.readBytes()
        } else {
            null
        }
        return mapOf(
            "name" to displayName,
            "path" to outFile.absolutePath,
            "mimeType" to mime,
            "sizeBytes" to outFile.length(),
            "bytes" to bytes,
        )
    }

    private fun sanitizeSafeFileName(
        raw: String,
        maxUtf8Bytes: Int,
        fallbackPrefix: String,
    ): String {
        val cleaned = raw
            .replace(Regex("[^A-Za-z0-9._\\-\\u4E00-\\u9FFF]"), "_")
            .trimStart('.')
            .ifBlank { "${fallbackPrefix}_${System.currentTimeMillis()}" }
        if (cleaned.toByteArray(Charsets.UTF_8).size <= maxUtf8Bytes) {
            return cleaned
        }
        val dot = cleaned.lastIndexOf('.')
        val ext = if (dot in 1 until cleaned.length - 1) {
            val candidate = cleaned.substring(dot)
            if (candidate.toByteArray(Charsets.UTF_8).size <= 24) candidate else ""
        } else {
            ""
        }
        val stemBudget = (maxUtf8Bytes - ext.toByteArray(Charsets.UTF_8).size).coerceAtLeast(16)
        val stem = if (ext.isNotEmpty()) cleaned.substring(0, dot) else cleaned
        val sb = StringBuilder()
        var used = 0
        for (ch in stem) {
            val charBytes = ch.toString().toByteArray(Charsets.UTF_8).size
            if (used + charBytes > stemBudget) break
            sb.append(ch)
            used += charBytes
        }
        val truncated = sb.toString().trimEnd('.', '_')
        return (truncated.ifBlank { "${fallbackPrefix}_${System.currentTimeMillis()}" }) + ext
    }

    private fun postTurnNotification(title: String, body: String, urgent: Boolean) {
        try {
            val nm = context.getSystemService(NotificationManager::class.java) ?: return
            val channelId = if (urgent) CHANNEL_URGENT else CHANNEL_DONE
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (nm.getNotificationChannel(channelId) == null) {
                    val ch = NotificationChannel(
                        channelId,
                        if (urgent) "审批与确认提醒" else "回复完成提醒",
                        if (urgent) NotificationManager.IMPORTANCE_HIGH else NotificationManager.IMPORTANCE_DEFAULT,
                    ).apply {
                        description = if (urgent) {
                            "当 Antigravity 需要你确认命令或文件改动时通知"
                        } else {
                            "当后台长任务生成完毕时通知"
                        }
                    }
                    nm.createNotificationChannel(ch)
                }
            }
            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pi = PendingIntent.getActivity(
                context,
                if (urgent) 21 else 22,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, channelId)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            val notif = builder
                .setContentTitle(title)
                .setContentText(body)
                .setSmallIcon(R.drawable.ic_stat_agy)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            nm.notify(if (urgent) 4201 else 4202, notif)
        } catch (_: Throwable) {
            // Ignore when POST_NOTIFICATIONS is not granted on Android 13+.
        }
    }

    private fun downloadApk(urlString: String, expectedSha256: String?): File {
        if (!expectedSha256.isNullOrBlank() && !SHA256_HEX_REGEX.matches(expectedSha256)) {
            throw SecurityException("Invalid expected SHA-256 format")
        }
        val dir = File(context.cacheDir, "updates").apply { mkdirs() }
        val part = File(dir, "agy-go-update.apk.part")
        val target = File(dir, "agy-go-update.apk")
        var currentUrl = validateUpdateUrl(urlString)
        var redirects = 0
        var conn: HttpURLConnection? = null
        try {
            while (true) {
                val c = (currentUrl.openConnection() as HttpURLConnection).apply {
                    connectTimeout = 20_000
                    readTimeout = 60_000
                    instanceFollowRedirects = false
                    setRequestProperty("User-Agent", "agy-go/1.0.0")
                }
                val code = c.responseCode
                if (code in 301..308 && code != 304) {
                    val location = c.getHeaderField("Location")
                    c.disconnect()
                    if (location.isNullOrBlank() || redirects >= MAX_UPDATE_REDIRECTS) {
                        throw SecurityException("APK redirect blocked or exceeded limit ($code)")
                    }
                    val resolved = currentUrl.toURI().resolve(location).toString()
                    currentUrl = validateUpdateUrl(resolved)
                    redirects++
                    continue
                }
                conn = c
                if (code !in 200..299) {
                    throw IllegalStateException("APK download failed with HTTP $code")
                }
                break
            }
            val activeConn = conn
            val contentLength = activeConn.contentLengthLong
            if (contentLength > MAX_APK_BYTES) {
                throw SecurityException("APK size exceeds limit ($contentLength bytes)")
            }
            val digest = MessageDigest.getInstance("SHA-256")
            var totalBytes = 0L
            BufferedInputStream(activeConn.inputStream).use { input ->
                FileOutputStream(part).use { out ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        totalBytes += n
                        if (totalBytes > MAX_APK_BYTES) {
                            throw SecurityException("APK download exceeded maximum allowed size")
                        }
                        out.write(buf, 0, n)
                        digest.update(buf, 0, n)
                    }
                }
            }
            if (!expectedSha256.isNullOrBlank()) {
                val actual = digest.digest().joinToString("") { "%02x".format(it) }
                if (!MessageDigest.isEqual(actual.toByteArray(Charsets.UTF_8), expectedSha256.toByteArray(Charsets.UTF_8))) {
                    part.delete()
                    throw SecurityException("APK SHA-256 mismatch: expected $expectedSha256, got $actual")
                }
            }
            if (target.exists()) target.delete()
            if (!part.renameTo(target)) {
                part.copyTo(target, overwrite = true)
                part.delete()
            }
            return target
        } catch (t: Throwable) {
            part.delete()
            throw t
        } finally {
            conn?.disconnect()
        }
    }

    private fun validateUpdateUrl(raw: String): URL {
        val uri = URI(raw.trim())
        val scheme = uri.scheme?.lowercase(Locale.ROOT)
        if (scheme != "https") {
            throw SecurityException("APK update requires HTTPS URL")
        }
        val host = uri.host?.lowercase(Locale.ROOT)
            ?: throw SecurityException("APK update URL missing host")
        val allowed = host == "github.com" ||
            host == "objects.githubusercontent.com" ||
            host == "release-assets.githubusercontent.com" ||
            host == "github-releases.githubusercontent.com" ||
            host.endsWith(".githubusercontent.com")
        if (!allowed) {
            throw SecurityException("Untrusted APK update host: $host")
        }
        return uri.toURL()
    }

    private fun verifyDownloadedApk(apkFile: File) {
        try {
            val pm = context.packageManager
            @Suppress("DEPRECATION")
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                PackageManager.GET_SIGNING_CERTIFICATES or PackageManager.GET_SIGNATURES
            } else {
                PackageManager.GET_SIGNATURES
            }
            val archiveInfo = pm.getPackageArchiveInfo(apkFile.absolutePath, flags)
                ?: throw SecurityException("Downloaded file is not a valid Android APK")
            if (archiveInfo.packageName != context.packageName) {
                throw SecurityException("APK package mismatch: ${archiveInfo.packageName}")
            }
            val installedInfo = pm.getPackageInfo(context.packageName, flags)
            val installedDigests = signingCertDigests(installedInfo)
            val archiveDigests = signingCertDigests(archiveInfo)
            if (installedDigests.isEmpty() || archiveDigests.isEmpty() ||
                installedDigests.intersect(archiveDigests).isEmpty()
            ) {
                throw SecurityException("APK signing certificate does not match installed app")
            }
        } catch (t: Throwable) {
            apkFile.delete()
            throw t
        }
    }

    private fun signingCertDigests(info: android.content.pm.PackageInfo): Set<String> {
        @Suppress("DEPRECATION")
        val sigs: Array<Signature>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val si = info.signingInfo
            val modern = if (si != null) {
                if (si.hasMultipleSigners()) si.apkContentsSigners else si.signingCertificateHistory
            } else {
                null
            }
            if (modern != null && modern.isNotEmpty()) modern else info.signatures
        } else {
            info.signatures
        }
        if (sigs.isNullOrEmpty()) return emptySet()
        val md = MessageDigest.getInstance("SHA-256")
        return sigs.map { sig ->
            md.reset()
            md.digest(sig.toByteArray()).joinToString("") { "%02x".format(it) }
        }.toSet()
    }

    private fun installApkFile(apkFile: File) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            val permIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}"),
            ).apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
            context.startActivity(permIntent)
            throw IllegalStateException("请先在系统设置中允许 AGY Go 安装未知来源应用，然后重试安装")
        }
        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            apkFile,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(intent)
    }

    private fun copyToPublicDownloads(src: File, filename: String): String {
        val directDir = File(io.github.kailian5922.agy_go.runtime.PhoneStorage.outputDir())
        val directErr: Throwable? = try {
            if (directDir.exists() || directDir.mkdirs()) {
                val dst = uniqueDestinationFile(directDir, filename)
                src.inputStream().use { input ->
                    FileOutputStream(dst).use { output ->
                        input.copyTo(output, bufferSize = 32 * 1024)
                    }
                }
                return dst.absolutePath
            }
            null
        } catch (t: Throwable) {
            t
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = android.content.ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, filename)
                put(MediaStore.Downloads.MIME_TYPE, inferMimeType(filename, null))
                put(MediaStore.Downloads.RELATIVE_PATH, "${android.os.Environment.DIRECTORY_DOWNLOADS}/AGY-Go")
            }
            val resolver = context.contentResolver
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("无法创建下载目录条目", directErr)
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    src.inputStream().use { input ->
                        input.copyTo(out, bufferSize = 32 * 1024)
                    }
                } ?: throw IllegalStateException("无法打开下载目录输出流")
                return "${io.github.kailian5922.agy_go.runtime.PhoneStorage.outputDir()}/$filename"
            } catch (t: Throwable) {
                runCatching { resolver.delete(uri, null, null) }
                throw t
            }
        }
        throw IllegalStateException(
            "无法写入下载目录，请先授予存储权限${directErr?.message?.let { "（$it）" } ?: ""}",
        )
    }

    private fun uniqueDestinationFile(dir: File, filename: String): File {
        val candidate = File(dir, filename)
        if (!candidate.exists()) return candidate
        val dot = filename.lastIndexOf('.')
        val stem = if (dot > 0) filename.substring(0, dot) else filename
        val ext = if (dot > 0) filename.substring(dot) else ""
        for (i in 1..999) {
            val alt = File(dir, "${stem}_$i$ext")
            if (!alt.exists()) return alt
        }
        return File(dir, "${stem}_${System.currentTimeMillis()}$ext")
    }

    private fun pruneCacheDir(dir: File, maxFiles: Int, maxAgeMs: Long) {
        try {
            val files = dir.listFiles()?.filter { it.isFile }?.sortedByDescending { it.lastModified() } ?: return
            val cutoff = System.currentTimeMillis() - maxAgeMs
            for ((idx, f) in files.withIndex()) {
                if (idx >= maxFiles || f.lastModified() < cutoff) {
                    f.delete()
                }
            }
        } catch (_: Throwable) {}
    }

    private fun openVendorAutostartSettings(): Boolean {
        val m = "${Build.MANUFACTURER} ${Build.BRAND}".lowercase(Locale.ROOT)
        val candidates = mutableListOf<ComponentName>()
        when {
            m.contains("xiaomi") || m.contains("redmi") || m.contains("poco") -> {
                candidates.add(ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"))
                candidates.add(ComponentName("com.miui.powerkeeper", "com.miui.powerkeeper.ui.HiddenAppsConfigActivity"))
            }
            m.contains("huawei") || m.contains("honor") -> {
                candidates.add(ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"))
                candidates.add(ComponentName("com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"))
            }
            m.contains("oppo") || m.contains("oneplus") || m.contains("realme") -> {
                candidates.add(ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"))
                candidates.add(ComponentName("com.oplus.battery", "com.oplus.powermanager.fuelgaue.PowerUsageModelActivity"))
            }
            m.contains("vivo") || m.contains("iqoo") -> {
                candidates.add(ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"))
                candidates.add(ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"))
            }
            m.contains("samsung") -> {
                candidates.add(ComponentName("com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity"))
            }
        }

        for (comp in candidates) {
            try {
                val intent = Intent().apply {
                    component = comp
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                if (context.packageManager.resolveActivity(intent, 0) != null) {
                    context.startActivity(intent)
                    return true
                }
            } catch (_: Throwable) {}
        }

        openAppDetails()
        return false
    }

    private fun appDetailsIntent(): Intent = Intent(
        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        Uri.parse("package:${context.packageName}"),
    )

    private fun startFirstIntent(intents: List<Intent>): Boolean {
        val host = activityProvider()
        for (intent in intents) {
            val ok = runCatching {
                if (host != null) {
                    host.startActivity(intent)
                } else {
                    context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                }
            }.isSuccess
            if (ok) return true
        }
        return false
    }

    private fun openAppDetails() {
        startFirstIntent(listOf(appDetailsIntent()))
    }

    private fun inferMimeType(filename: String, explicitMime: String?): String {
        if (!explicitMime.isNullOrBlank()) return explicitMime
        val ext = filename.substringAfterLast('.', "").lowercase(Locale.ROOT)
        if (ext.isNotEmpty()) {
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)?.let { return it }
            return when (ext) {
                "md", "markdown", "txt", "log", "dart", "kt", "kts", "java",
                "py", "js", "ts", "tsx", "jsx", "rs", "go", "c", "cpp", "h",
                "hpp", "sh", "bash", "zsh", "yaml", "yml", "toml", "ini",
                "conf", "cfg", "gradle", "sql", "css", "scss", "csv" -> "text/plain"
                "json" -> "application/json"
                "xml" -> "application/xml"
                "html", "htm" -> "text/html"
                "pdf" -> "application/pdf"
                "apk" -> "application/vnd.android.package-archive"
                "zip" -> "application/zip"
                "png" -> "image/png"
                "jpg", "jpeg" -> "image/jpeg"
                "webp" -> "image/webp"
                "gif" -> "image/gif"
                "mp4" -> "video/mp4"
                "mp3" -> "audio/mpeg"
                else -> "*/*"
            }
        }
        return "*/*"
    }

    fun dispose() {
        AgyService.setTurnActive(context, false)
        channel.setMethodCallHandler(null)
        pendingPickerResult?.success(null)
        pendingPickerResult = null
        pendingCameraFile = null
        mainHandler.removeCallbacksAndMessages(null)
    }

    companion object {
        const val METHOD_CHANNEL = "agy/system"
        private const val REQ_PICK_IMAGE = 0x601
        private const val REQ_PICK_FILE = 0x602
        private const val REQ_CAPTURE_PHOTO = 0x603
        private const val REQ_PICK_IMAGES = 0x604
        private const val DEFAULT_MAX_PICK_IMAGES = 9
        private const val MAX_PICK_IMAGES_CAP = 20
        private const val MAX_INLINE_BYTES = 6L * 1024 * 1024
        private const val MAX_STAGED_BYTES = 40L * 1024 * 1024
        private const val MAX_OPEN_FILE_BYTES = 250L * 1024 * 1024
        private const val MAX_APK_BYTES = 250L * 1024 * 1024
        private const val MAX_UPDATE_REDIRECTS = 5
        private val SHA256_HEX_REGEX = Regex("^[0-9a-f]{64}$")
        private const val CHANNEL_URGENT = "agy_turn_alerts_urgent"
        private const val CHANNEL_DONE = "agy_turn_alerts_done"

        /**
         * Builds the Android 13+ system Photo Picker intent (shows HyperOS / AOSP gallery grid
         * with albums, camera shortcut, and multi-select up to [maxCount]).
         */
        @android.annotation.TargetApi(Build.VERSION_CODES.TIRAMISU)
        internal fun buildPhotoPickerIntent(maxCount: Int, systemMaxLimit: Int): Intent =
            Intent(MediaStore.ACTION_PICK_IMAGES).apply {
                type = "image/*"
                val clamped = minOf(maxCount, systemMaxLimit).coerceAtLeast(1)
                if (clamped > 1) {
                    putExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, clamped)
                }
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }

        internal fun buildDocumentImageIntent(allowMultiple: Boolean): Intent =
            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "image/*"
                if (allowMultiple) {
                    putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                }
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }

        internal fun extractPickedUris(data: Intent?, maxCount: Int): List<Uri> {
            if (data == null || maxCount <= 0) return emptyList()
            val out = LinkedHashSet<Uri>()
            val clip = data.clipData
            if (clip != null && clip.itemCount > 0) {
                for (i in 0 until clip.itemCount) {
                    if (out.size >= maxCount) break
                    clip.getItemAt(i)?.uri?.let { out.add(it) }
                }
            }
            if (out.isEmpty()) {
                data.data?.let { out.add(it) }
            }
            return out.toList()
        }

        internal val LAUNCHER_ALIASES = linkedMapOf(
            "default" to ".LauncherDefault",
            "mallow" to ".LauncherPet",
            "gradient_dark" to ".LauncherAurora",
            "gradient_light" to ".LauncherGradientLight",
            "zenith_dark" to ".LauncherObsidian",
            "zenith_light" to ".LauncherZenithLight",
        )

        internal fun normalizeLauncherIconId(raw: String?): String? {
            val id = raw?.trim()?.lowercase(Locale.ROOT) ?: return null
            val canonical = when (id) {
                "aurora" -> "gradient_dark"
                "obsidian" -> "zenith_dark"
                "pet" -> "mallow"
                else -> id
            }
            return if (LAUNCHER_ALIASES.containsKey(canonical)) canonical else null
        }
    }
}
