package io.github.kailian5922.agy_go.phone

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.os.IBinder
import android.os.Looper
import androidx.annotation.Keep
import kotlin.system.exitProcess

/**
 * Entry point executed as UID 0 via `su -c "CLASSPATH=<apk> exec /system/bin/app_process /system/bin ..."`
 * to host [RutoShizukuUserService] directly with Root privileges — zero Shizuku required.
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

        @Suppress("DEPRECATION")
        Looper.prepareMainLooper()

        val service = try {
            RutoShizukuUserService()
        } catch (t: Throwable) {
            System.err.println("RootRutoMain: init service failed: ${t.javaClass.simpleName}: ${t.message}")
            exitProcess(3)
        }

        val delivered = deliverBinder(pkgName, token, service)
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

    private fun deliverBinder(pkgName: String, token: String, service: RutoShizukuUserService): Boolean {
        val extras = Bundle().apply {
            putBinder(RootRutoProvider.EXTRA_BINDER, service)
        }
        val authority = "$pkgName.root_ruto"
        val uri = Uri.parse("content://$authority")

        val sysCtx = try {
            val atClass = Class.forName("android.app.ActivityThread")
            val at = atClass.getMethod("currentActivityThread").invoke(null)
                ?: atClass.getMethod("systemMain").invoke(null)
            at?.javaClass?.getMethod("getSystemContext")?.invoke(at) as? Context
        } catch (_: Throwable) {
            null
        } ?: return false

        return try {
            val reply = sysCtx.contentResolver.call(
                uri,
                RootRutoProvider.METHOD_REGISTER_BINDER,
                token,
                extras,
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
            System.err.println("RootRutoMain: contentResolver.call failed: ${t.javaClass.simpleName}: ${t.message}")
            false
        }
    }
}
