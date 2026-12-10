package io.github.kailian5922.agy_go.phone

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.IBinder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicReference

/**
 * Internal UID-0-gated ContentProvider used solely to receive the [IRutoControlService] IBinder
 * from [RootRutoMain] launched via `su -c "CLASSPATH=... app_process ..."`.
 *
 * Security invariants:
 * - Rejects every caller whose Binder calling UID is not 0 (root).
 * - Requires a one-time random session token matched in constant time.
 * - Returns an in-process [hostTokenBinder] so [RootRutoMain] exits immediately if AGY Go dies.
 */
class RootRutoProvider : ContentProvider() {

    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
        if (Binder.getCallingUid() != 0) return null
        if (method != METHOD_REGISTER_BINDER) return null
        val pending = activeHandshake.get() ?: return null
        val provided = arg ?: return null
        val tokenOk = MessageDigest.isEqual(
            provided.toByteArray(Charsets.UTF_8),
            pending.token.toByteArray(Charsets.UTF_8),
        )
        if (!tokenOk) return null
        val binder = extras?.getBinder(EXTRA_BINDER) ?: return null
        pending.binderRef.set(binder)
        pending.latch.countDown()
        return Bundle().apply {
            putBinder(EXTRA_HOST_TOKEN_BINDER, hostTokenBinder)
        }
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? = null

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int = 0

    companion object {
        const val METHOD_REGISTER_BINDER = "register_ruto_binder"
        const val EXTRA_BINDER = "binder"
        const val EXTRA_HOST_TOKEN_BINDER = "host_token_binder"

        class Handshake(val token: String) {
            val latch = CountDownLatch(1)
            val binderRef = AtomicReference<IBinder?>(null)
        }

        private val hostTokenBinder = Binder()
        private val activeHandshake = AtomicReference<Handshake?>(null)

        fun beginHandshake(): Handshake {
            val bytes = ByteArray(24)
            SecureRandom().nextBytes(bytes)
            val token = bytes.joinToString("") { "%02x".format(it) }
            val h = Handshake(token)
            activeHandshake.set(h)
            return h
        }

        fun clearHandshake(handshake: Handshake) {
            activeHandshake.compareAndSet(handshake, null)
        }
    }
}
