package io.github.kailian5922.agy_go.phone

import android.annotation.SuppressLint
import android.content.AttributionSource
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.Looper
import android.os.Process
import androidx.annotation.Keep
import org.lsposed.hiddenapibypass.HiddenApiBypass
import java.lang.reflect.InvocationTargetException
import kotlin.system.exitProcess

/**
 * Entry point executed as UID 0 via `su -c "CLASSPATH=<apk> exec /system/bin/app_process /system/bin ..."`
 * to host [RutoShizukuUserService] directly with Root privileges — zero Shizuku required.
 *
 * Delivers the [IRutoControlService] IBinder to [RootRutoProvider] via
 * `IActivityManager.getContentProviderExternal` + `IContentProvider.call` (the exact mechanism
 * used by Shizuku and Android's `content call` CLI), because standalone `app_process` processes
 * have no AMS `ProcessRecord` and therefore cannot call `ContentResolver.call()` directly.
 */
@Keep
@SuppressLint("PrivateApi")
object RootRutoMain {

    @Keep
    @JvmStatic
    fun main(args: Array<String>) {
        if (args.size < 2) {
            System.err.println("RootRutoMain: missing <packageName> <token>")
            exitProcess(2)
        }
        val pkgName = args[0]
        val token = args[1]

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            runCatching { HiddenApiBypass.addHiddenApiExemptions("") }
        }

        @Suppress("DEPRECATION")
        Looper.prepareMainLooper()

        val service = try {
            RutoShizukuUserService()
        } catch (t: Throwable) {
            val real = unwrap(t)
            System.err.println("RootRutoMain: init service failed: ${real.javaClass.simpleName}: ${real.message}")
            exitProcess(3)
        }

        val delivered = deliverBinderExternal(pkgName, token, service)
        if (!delivered) {
            System.err.println("RootRutoMain: failed to deliver binder to $pkgName")
            runCatching { service.destroy() }
            exitProcess(4)
        }

        // Also exit cleanly if parent closes stdin pipe.
        Thread({
            runCatching {
                val buf = ByteArray(64)
                while (System.`in`.read(buf) >= 0) Unit
            }
            runCatching { service.destroy() }
            exitProcess(0)
        }, "agy-root-ruto-stdin-watch").apply {
            isDaemon = true
            start()
        }

        Looper.loop()
    }

    private fun deliverBinderExternal(
        pkgName: String,
        token: String,
        service: RutoShizukuUserService,
    ): Boolean {
        val authority = "$pkgName.root_ruto"
        val extras = Bundle().apply {
            putBinder(RootRutoProvider.EXTRA_BINDER, service)
        }
        val clientToken = Binder()
        var am: Any? = null
        var acquired = false

        return try {
            am = resolveActivityManager()
                ?: throw IllegalStateException("Unable to obtain IActivityManager")

            val holder = getContentProviderExternal(am, authority, clientToken)
                ?: throw IllegalStateException("getContentProviderExternal($authority) returned null")
            acquired = true

            val provider = holder.javaClass.getField("provider").get(holder)
                ?: throw IllegalStateException("ContentProviderHolder.provider is null for $authority")

            val reply = invokeProviderCall(
                provider = provider,
                authority = authority,
                method = RootRutoProvider.METHOD_REGISTER_BINDER,
                arg = token,
                extras = extras,
            )

            val hostBinder = reply?.getBinder(RootRutoProvider.EXTRA_HOST_TOKEN_BINDER)
            if (hostBinder != null) {
                runCatching {
                    hostBinder.linkToDeath(
                        IBinder.DeathRecipient {
                            runCatching { service.destroy() }
                            exitProcess(0)
                        },
                        0,
                    )
                }
            }
            reply != null
        } catch (t: Throwable) {
            val real = unwrap(t)
            System.err.println(
                "RootRutoMain: deliverBinderExternal failed: ${real.javaClass.simpleName}: ${real.message}",
            )
            false
        } finally {
            if (acquired && am != null) {
                runCatching { removeContentProviderExternal(am, authority, clientToken) }
            }
        }
    }

    private fun resolveActivityManager(): Any? {
        runCatching {
            val amClass = Class.forName("android.app.ActivityManager")
            amClass.getMethod("getService").invoke(null)?.let { return it }
        }
        runCatching {
            val amnClass = Class.forName("android.app.ActivityManagerNative")
            amnClass.getMethod("getDefault").invoke(null)?.let { return it }
        }
        return null
    }

    private fun getContentProviderExternal(am: Any, authority: String, token: IBinder): Any? {
        val methods = am.javaClass.methods.filter { it.name == "getContentProviderExternal" }
        // Android 10+ (API 29..37+): (String name, int userId, IBinder token, String tag)
        methods.firstOrNull {
            val p = it.parameterTypes
            p.size == 4 &&
                p[0] == String::class.java &&
                p[1] == Int::class.javaPrimitiveType &&
                IBinder::class.java.isAssignableFrom(p[2]) &&
                p[3] == String::class.java
        }?.let { m ->
            return m.invoke(am, authority, 0, token, "*cmd*")
        }
        // Android 9 (API 28): (String name, int userId, IBinder token)
        methods.firstOrNull {
            val p = it.parameterTypes
            p.size == 3 &&
                p[0] == String::class.java &&
                p[1] == Int::class.javaPrimitiveType &&
                IBinder::class.java.isAssignableFrom(p[2])
        }?.let { m ->
            return m.invoke(am, authority, 0, token)
        }
        throw NoSuchMethodException("No matching getContentProviderExternal overload on ${am.javaClass.name}")
    }

    private fun removeContentProviderExternal(am: Any, authority: String, token: IBinder) {
        val asUser = am.javaClass.methods.firstOrNull {
            it.name == "removeContentProviderExternalAsUser" && it.parameterTypes.size == 3
        }
        if (asUser != null) {
            asUser.invoke(am, authority, token, 0)
            return
        }
        val legacy = am.javaClass.methods.firstOrNull {
            it.name == "removeContentProviderExternal" && it.parameterTypes.size == 2
        }
        legacy?.invoke(am, authority, token)
    }

    private fun invokeProviderCall(
        provider: Any,
        authority: String,
        method: String,
        arg: String,
        extras: Bundle,
    ): Bundle? {
        val callMethods = provider.javaClass.methods.filter { it.name == "call" }

        // Android 12+ (API 31..37+): call(AttributionSource, String authority, String method, String arg, Bundle extras)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            callMethods.firstOrNull {
                val p = it.parameterTypes
                p.size == 5 &&
                    p[0] == AttributionSource::class.java &&
                    p[1] == String::class.java &&
                    p[2] == String::class.java &&
                    p[3] == String::class.java &&
                    p[4] == Bundle::class.java
            }?.let { m ->
                var lastErr: Throwable? = null
                for (pkg in listOf("root", "android", null)) {
                    try {
                        val builder = AttributionSource.Builder(Process.myUid())
                        if (pkg != null) builder.setPackageName(pkg)
                        val attr = builder.build()
                        return m.invoke(provider, attr, authority, method, arg, extras) as? Bundle
                    } catch (t: Throwable) {
                        val real = unwrap(t)
                        if (real is SecurityException) {
                            lastErr = real
                            continue
                        }
                        throw real
                    }
                }
                throw lastErr ?: SecurityException("AttributionSource rejected for UID ${Process.myUid()}")
            }
        }

        // Android 11 (API 30): call(String callingPkg, String attributionTag, String authority, String method, String arg, Bundle extras)
        callMethods.firstOrNull {
            val p = it.parameterTypes
            p.size == 6 &&
                p[0] == String::class.java &&
                p[1] == String::class.java &&
                p[2] == String::class.java &&
                p[3] == String::class.java &&
                p[4] == String::class.java &&
                p[5] == Bundle::class.java
        }?.let { m ->
            return m.invoke(provider, "root", null, authority, method, arg, extras) as? Bundle
        }

        // Android 10 (API 29): call(String callingPkg, String authority, String method, String arg, Bundle extras)
        callMethods.firstOrNull {
            val p = it.parameterTypes
            p.size == 5 &&
                p[0] == String::class.java &&
                p[1] == String::class.java &&
                p[2] == String::class.java &&
                p[3] == String::class.java &&
                p[4] == Bundle::class.java
        }?.let { m ->
            return m.invoke(provider, "root", authority, method, arg, extras) as? Bundle
        }

        // Android 9 (API 28): call(String callingPkg, String method, String arg, Bundle extras)
        callMethods.firstOrNull {
            val p = it.parameterTypes
            p.size == 4 &&
                p[0] == String::class.java &&
                p[1] == String::class.java &&
                p[2] == String::class.java &&
                p[3] == Bundle::class.java
        }?.let { m ->
            return m.invoke(provider, "root", method, arg, extras) as? Bundle
        }

        val sigs = callMethods.joinToString("; ") { m ->
            "call(${m.parameterTypes.joinToString(",") { it.simpleName }})"
        }
        throw NoSuchMethodException("No matching IContentProvider.call overload on ${provider.javaClass.name}: [$sigs]")
    }

    private fun unwrap(t: Throwable): Throwable =
        if (t is InvocationTargetException && t.targetException != null) t.targetException else t
}
