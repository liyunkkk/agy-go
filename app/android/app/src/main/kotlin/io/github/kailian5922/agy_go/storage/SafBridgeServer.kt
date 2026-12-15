package io.github.kailian5922.agy_go.storage

import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.util.Log
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Semaphore
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * Abstract filesystem backend exposed over [SafBridgeServer] to Appine's `saf_fuse` daemon.
 * Separated from Android `ContentResolver` so the binary RPC protocol and edge cases can be
 * thoroughly tested on the JVM.
 */
interface SafFsBackend {
    data class EntryStat(
        val ino: Long,
        val mode: Int,
        val size: Long,
        val mtimeMs: Long,
    )

    data class DirChild(
        val name: String,
        val stat: EntryStat,
    )

    interface UploadSession : Closeable {
        fun write(chunk: ByteArray)
        fun commit(): EntryStat
        fun abort()
    }

    class SafErrnoException(val errno: Int, message: String? = null) : IOException(message ?: "errno=$errno")

    fun stat(relPath: String): EntryStat
    fun readdir(relPath: String): List<DirChild>
    fun read(relPath: String, offset: Long, size: Int): ByteArray
    fun createFile(parentRelPath: String, name: String): EntryStat
    fun mkdir(parentRelPath: String, name: String): EntryStat
    fun unlink(parentRelPath: String, name: String, isRmdir: Boolean)
    fun rename(
        oldParentRel: String,
        oldName: String,
        newParentRel: String,
        newName: String,
        noReplace: Boolean,
    )
    fun truncate(relPath: String, newSize: Long): EntryStat
    fun beginUpload(relPath: String): UploadSession
    fun statfs(): Triple<Long, Long, Long>
}

/**
 * Android `ContentResolver` / `DocumentsContract` implementation of [SafFsBackend].
 *
 * Key properties:
 * - Zero-copy reads: uses seekable `ParcelFileDescriptor` + `FileChannel.read(buf, offset)`
 *   with a bounded LRU read-handle cache (4s TTL) so large files in DroidDeck/Haven Home/Surfboard
 *   are read in-place without copying directories; gracefully falls back to `InputStream` for
 *   non-seekable cloud providers (e.g. Google Drive).
 * - Short-TTL (2s) per-directory metadata cache keeps `stat`/`lookup` walks fast while
 *   invalidating immediately on any mutation.
 * - POSIX-friendly overwrite rename: deletes colliding target file before `renameDocument` (or
 *   streams into target + deletes source if the provider rejects rename), enabling `sed -i`,
 *   `git`, and atomic editor saves across SAF providers.
 */
class AndroidSafFsBackend(
    private val context: Context,
    private val store: SafMountStore,
) : SafFsBackend {

    private data class DocEntry(
        val docId: String,
        val name: String,
        val isDir: Boolean,
        val size: Long,
        val mtimeMs: Long,
        val flags: Int,
        val readOnly: Boolean,
    ) {
        fun toStat(mountId: String): SafFsBackend.EntryStat = SafFsBackend.EntryStat(
            ino = stableIno(mountId, docId),
            mode = if (isDir) (S_IFDIR or 0x1ed) else (S_IFREG or if (readOnly) 0x124 else 0x1a4),
            size = if (isDir) 0L else size.coerceAtLeast(0L),
            mtimeMs = mtimeMs,
        )
    }

    private data class CachedDir(
        val fetchedAtMs: Long,
        val byName: Map<String, DocEntry>,
        val ordered: List<DocEntry>,
    )

    private data class CachedReadHandle(
        val key: String,
        val pfd: ParcelFileDescriptor,
        val fis: FileInputStream,
        @Volatile var lastUsedMs: Long,
    ) : Closeable {
        override fun close() {
            runCatching { fis.close() }
            runCatching { pfd.close() }
        }
    }

    private data class ResolvedDoc(
        val mount: SafMountStore.SafMount,
        val treeUri: Uri,
        val parentDocId: String?,
        val entry: DocEntry,
    )

    private val dirCache = ConcurrentHashMap<String, CachedDir>()
    private val readHandlesLock = Any()
    private val readHandles = LinkedHashMap<String, CachedReadHandle>(8, 0.75f, true)

    fun invalidateAllCaches() {
        dirCache.clear()
        closeAllReadHandles()
    }

    fun closeAllReadHandles() = synchronized(readHandlesLock) {
        for (h in readHandles.values) {
            h.close()
        }
        readHandles.clear()
    }

    private fun invalidateDir(mountId: String, parentDocId: String?) {
        if (parentDocId == null) {
            dirCache.keys.removeIf { it.startsWith("$mountId|") }
        } else {
            dirCache.remove("$mountId|$parentDocId")
        }
    }

    private fun invalidateReadHandle(docKey: String) = synchronized(readHandlesLock) {
        readHandles.remove(docKey)?.close()
    }

    private fun invalidateMountReadHandles(mountId: String) = synchronized(readHandlesLock) {
        val it = readHandles.entries.iterator()
        while (it.hasNext()) {
            val e = it.next()
            if (e.key.startsWith("$mountId|")) {
                e.value.close()
                it.remove()
            }
        }
    }

    override fun stat(relPath: String): SafFsBackend.EntryStat {
        val (mountId, segs) = SafMountStore.splitRelativePath(relPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL, "Invalid path: $relPath")
        if (mountId.isEmpty()) {
            return virtualRootStat()
        }
        val resolved = resolveDoc(mountId, segs)
        return resolved.entry.toStat(mountId)
    }

    override fun readdir(relPath: String): List<SafFsBackend.DirChild> {
        val (mountId, segs) = SafMountStore.splitRelativePath(relPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL, "Invalid path: $relPath")
        if (mountId.isEmpty()) {
            return store.listMounts().map { m ->
                SafFsBackend.DirChild(
                    name = m.id,
                    stat = SafFsBackend.EntryStat(
                        ino = stableIno(m.id, ""),
                        mode = S_IFDIR or 0x1ed,
                        size = 0L,
                        mtimeMs = m.createdAtMs,
                    ),
                )
            }
        }
        val resolved = resolveDoc(mountId, segs)
        if (!resolved.entry.isDir) {
            throw SafFsBackend.SafErrnoException(ERRNO_ENOTDIR)
        }
        val cached = listChildren(resolved.mount, resolved.treeUri, resolved.entry.docId, forceRefresh = true)
        return cached.ordered.map { child ->
            SafFsBackend.DirChild(name = child.name, stat = child.toStat(mountId))
        }
    }

    override fun read(relPath: String, offset: Long, size: Int): ByteArray {
        if (offset < 0L || size < 0) throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (size == 0) return ByteArray(0)
        val (mountId, segs) = SafMountStore.splitRelativePath(relPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (mountId.isEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)
        val resolved = resolveDoc(mountId, segs)
        if (resolved.entry.isDir) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)
        val docUri = DocumentsContract.buildDocumentUriUsingTree(resolved.treeUri, resolved.entry.docId)
        val docKey = "$mountId|${resolved.entry.docId}"
        val capped = size.coerceAtMost(MAX_READ_CHUNK)

        // Fast path: seekable ParcelFileDescriptor + FileChannel.read(buf, offset) (zero copy).
        try {
            val bytes = readViaSeekablePfd(docKey, docUri, offset, capped)
            if (bytes != null) return bytes
        } catch (_: IOException) {
            invalidateReadHandle(docKey)
        } catch (_: SecurityException) {
            throw SafFsBackend.SafErrnoException(ERRNO_EACCES)
        }

        // Fallback for non-seekable virtual/cloud DocumentsProviders (e.g. Google Drive).
        return try {
            val stream = context.contentResolver.openInputStream(docUri)
                ?: throw SafFsBackend.SafErrnoException(ERRNO_ENOENT)
            stream.use { input ->
                skipFully(input, offset)
                val buf = ByteArray(capped)
                var total = 0
                while (total < capped) {
                    val n = input.read(buf, total, capped - total)
                    if (n <= 0) break
                    total += n
                }
                if (total == capped) buf else buf.copyOf(total)
            }
        } catch (e: SafFsBackend.SafErrnoException) {
            throw e
        } catch (_: SecurityException) {
            throw SafFsBackend.SafErrnoException(ERRNO_EACCES)
        } catch (e: Throwable) {
            throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
        }
    }

    private fun readViaSeekablePfd(
        docKey: String,
        docUri: Uri,
        offset: Long,
        size: Int,
    ): ByteArray? {
        val handle = acquireReadHandle(docKey, docUri) ?: return null
        val channel = handle.fis.channel
        val buf = ByteBuffer.allocate(size)
        var total = 0
        var pos = offset
        synchronized(handle) {
            while (total < size) {
                val n = channel.read(buf, pos)
                if (n <= 0) break
                total += n
                pos += n
            }
            handle.lastUsedMs = System.currentTimeMillis()
        }
        val arr = buf.array()
        return if (total == size) arr else arr.copyOf(total)
    }

    private fun acquireReadHandle(docKey: String, docUri: Uri): CachedReadHandle? {
        val now = System.currentTimeMillis()
        synchronized(readHandlesLock) {
            // Evict expired handles opportunistically.
            val it = readHandles.entries.iterator()
            while (it.hasNext()) {
                val e = it.next()
                if (now - e.value.lastUsedMs > READ_HANDLE_TTL_MS) {
                    e.value.close()
                    it.remove()
                }
            }
            readHandles[docKey]?.let { existing ->
                if (existing.pfd.fileDescriptor.valid()) {
                    existing.lastUsedMs = now
                    return existing
                }
                readHandles.remove(docKey)?.close()
            }
        }
        val pfd = context.contentResolver.openFileDescriptor(docUri, "r") ?: return null
        val fis = FileInputStream(pfd.fileDescriptor)
        val created = CachedReadHandle(docKey, pfd, fis, now)
        synchronized(readHandlesLock) {
            while (readHandles.size >= MAX_OPEN_READ_HANDLES) {
                val oldestKey = readHandles.keys.firstOrNull() ?: break
                readHandles.remove(oldestKey)?.close()
            }
            readHandles[docKey] = created
        }
        return created
    }

    override fun createFile(parentRelPath: String, name: String): SafFsBackend.EntryStat {
        validateSegment(name)
        val (mountId, segs) = SafMountStore.splitRelativePath(parentRelPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (mountId.isEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        val parent = resolveDoc(mountId, segs)
        if (parent.mount.readOnly) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        if (!parent.entry.isDir) throw SafFsBackend.SafErrnoException(ERRNO_ENOTDIR)

        // Check existing child first.
        val existing = listChildren(parent.mount, parent.treeUri, parent.entry.docId, forceRefresh = true).byName[name]
        if (existing != null) {
            if (existing.isDir) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)
            return existing.toStat(mountId)
        }

        val parentUri = DocumentsContract.buildDocumentUriUsingTree(parent.treeUri, parent.entry.docId)
        val mime = AgyDocumentsProvider.guessMimeType(name)
        val createdUri = try {
            DocumentsContract.createDocument(context.contentResolver, parentUri, mime, name)
        } catch (_: SecurityException) {
            throw SafFsBackend.SafErrnoException(ERRNO_EACCES)
        } catch (e: Throwable) {
            throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
        } ?: throw SafFsBackend.SafErrnoException(ERRNO_EIO, "createDocument returned null")

        invalidateDir(mountId, parent.entry.docId)
        val createdId = DocumentsContract.getDocumentId(createdUri)
        val entry = querySingleDocument(parent.mount, parent.treeUri, createdId)
            ?: DocEntry(createdId, name, false, 0L, System.currentTimeMillis(), 0, parent.mount.readOnly)
        return entry.toStat(mountId)
    }

    override fun mkdir(parentRelPath: String, name: String): SafFsBackend.EntryStat {
        validateSegment(name)
        val (mountId, segs) = SafMountStore.splitRelativePath(parentRelPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (mountId.isEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        val parent = resolveDoc(mountId, segs)
        if (parent.mount.readOnly) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        if (!parent.entry.isDir) throw SafFsBackend.SafErrnoException(ERRNO_ENOTDIR)

        val existing = listChildren(parent.mount, parent.treeUri, parent.entry.docId, forceRefresh = true).byName[name]
        if (existing != null) {
            throw SafFsBackend.SafErrnoException(ERRNO_EEXIST)
        }

        val parentUri = DocumentsContract.buildDocumentUriUsingTree(parent.treeUri, parent.entry.docId)
        val createdUri = try {
            DocumentsContract.createDocument(context.contentResolver, parentUri, Document.MIME_TYPE_DIR, name)
        } catch (_: SecurityException) {
            throw SafFsBackend.SafErrnoException(ERRNO_EACCES)
        } catch (e: Throwable) {
            throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
        } ?: throw SafFsBackend.SafErrnoException(ERRNO_EIO, "mkdir createDocument returned null")

        invalidateDir(mountId, parent.entry.docId)
        val createdId = DocumentsContract.getDocumentId(createdUri)
        val entry = querySingleDocument(parent.mount, parent.treeUri, createdId)
            ?: DocEntry(createdId, name, true, 0L, System.currentTimeMillis(), 0, parent.mount.readOnly)
        return entry.toStat(mountId)
    }

    override fun unlink(parentRelPath: String, name: String, isRmdir: Boolean) {
        validateSegment(name)
        val (mountId, segs) = SafMountStore.splitRelativePath(parentRelPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (mountId.isEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        val parent = resolveDoc(mountId, segs)
        if (parent.mount.readOnly) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        val child = listChildren(parent.mount, parent.treeUri, parent.entry.docId, forceRefresh = true).byName[name]
            ?: throw SafFsBackend.SafErrnoException(ERRNO_ENOENT)

        if (isRmdir) {
            if (!child.isDir) throw SafFsBackend.SafErrnoException(ERRNO_ENOTDIR)
            val grandChildren = listChildren(parent.mount, parent.treeUri, child.docId, forceRefresh = true)
            if (grandChildren.ordered.isNotEmpty()) {
                throw SafFsBackend.SafErrnoException(ERRNO_ENOTEMPTY)
            }
        } else if (child.isDir) {
            throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)
        }

        invalidateReadHandle("$mountId|${child.docId}")
        val childUri = DocumentsContract.buildDocumentUriUsingTree(parent.treeUri, child.docId)
        val ok = try {
            DocumentsContract.deleteDocument(context.contentResolver, childUri)
        } catch (_: SecurityException) {
            throw SafFsBackend.SafErrnoException(ERRNO_EACCES)
        } catch (e: Throwable) {
            throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
        }
        invalidateDir(mountId, parent.entry.docId)
        if (child.isDir) invalidateDir(mountId, child.docId)
        if (!ok) throw SafFsBackend.SafErrnoException(ERRNO_EIO)
    }

    override fun rename(
        oldParentRel: String,
        oldName: String,
        newParentRel: String,
        newName: String,
        noReplace: Boolean,
    ) {
        validateSegment(oldName)
        validateSegment(newName)
        val (oldMountId, oldSegs) = SafMountStore.splitRelativePath(oldParentRel)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        val (newMountId, newSegs) = SafMountStore.splitRelativePath(newParentRel)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (oldMountId.isEmpty() || newMountId.isEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        if (oldMountId != newMountId) throw SafFsBackend.SafErrnoException(ERRNO_EXDEV)

        val oldParent = resolveDoc(oldMountId, oldSegs)
        val newParent = resolveDoc(newMountId, newSegs)
        if (oldParent.mount.readOnly) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)

        val src = listChildren(oldParent.mount, oldParent.treeUri, oldParent.entry.docId, forceRefresh = true).byName[oldName]
            ?: throw SafFsBackend.SafErrnoException(ERRNO_ENOENT)
        if (oldParent.entry.docId == newParent.entry.docId && oldName == newName) {
            return
        }

        val existingTarget = listChildren(newParent.mount, newParent.treeUri, newParent.entry.docId, forceRefresh = true).byName[newName]
        if (existingTarget != null) {
            if (noReplace) throw SafFsBackend.SafErrnoException(ERRNO_EEXIST)
            if (src.docId == existingTarget.docId) return
            if (src.isDir && !existingTarget.isDir) throw SafFsBackend.SafErrnoException(ERRNO_ENOTDIR)
            if (!src.isDir && existingTarget.isDir) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)
        }

        invalidateMountReadHandles(oldMountId)
        val srcUri = DocumentsContract.buildDocumentUriUsingTree(oldParent.treeUri, src.docId)

        // If replacing an existing regular file with another regular file in the same or another dir,
        // delete target first when possible; fall back to streaming overwrite + deleting source.
        if (existingTarget != null && !existingTarget.isDir) {
            val targetUri = DocumentsContract.buildDocumentUriUsingTree(newParent.treeUri, existingTarget.docId)
            val deletedTarget = runCatching { DocumentsContract.deleteDocument(context.contentResolver, targetUri) }.getOrDefault(false)
            if (!deletedTarget) {
                // Provider refused deleting target: stream source bytes directly into target then delete source.
                copyDocumentBytes(srcUri, targetUri)
                runCatching { DocumentsContract.deleteDocument(context.contentResolver, srcUri) }
                invalidateDir(oldMountId, oldParent.entry.docId)
                invalidateDir(newMountId, newParent.entry.docId)
                return
            }
        } else if (existingTarget != null && existingTarget.isDir) {
            val targetChildren = listChildren(newParent.mount, newParent.treeUri, existingTarget.docId, forceRefresh = true)
            if (targetChildren.ordered.isNotEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_ENOTEMPTY)
            val targetUri = DocumentsContract.buildDocumentUriUsingTree(newParent.treeUri, existingTarget.docId)
            if (!runCatching { DocumentsContract.deleteDocument(context.contentResolver, targetUri) }.getOrDefault(false)) {
                throw SafFsBackend.SafErrnoException(ERRNO_EIO)
            }
        }

        try {
            var currentUri = srcUri
            if (oldParent.entry.docId != newParent.entry.docId) {
                val oldParentUri = DocumentsContract.buildDocumentUriUsingTree(oldParent.treeUri, oldParent.entry.docId)
                val newParentUri = DocumentsContract.buildDocumentUriUsingTree(newParent.treeUri, newParent.entry.docId)
                val moved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    runCatching {
                        DocumentsContract.moveDocument(context.contentResolver, currentUri, oldParentUri, newParentUri)
                    }.getOrNull()
                } else {
                    null
                }
                if (moved != null) {
                    currentUri = moved
                } else if (!src.isDir) {
                    // Fallback for providers that don't implement moveDocument: create + copy + delete.
                    val mime = AgyDocumentsProvider.guessMimeType(newName)
                    val destUri = DocumentsContract.createDocument(context.contentResolver, newParentUri, mime, newName)
                        ?: throw SafFsBackend.SafErrnoException(ERRNO_EIO)
                    copyDocumentBytes(srcUri, destUri)
                    DocumentsContract.deleteDocument(context.contentResolver, srcUri)
                    invalidateDir(oldMountId, oldParent.entry.docId)
                    invalidateDir(newMountId, newParent.entry.docId)
                    return
                } else {
                    throw SafFsBackend.SafErrnoException(ERRNO_EXDEV)
                }
            }

            if (oldName != newName) {
                val renamed = runCatching {
                    DocumentsContract.renameDocument(context.contentResolver, currentUri, newName)
                }.getOrNull()
                if (renamed == null) {
                    if (!src.isDir) {
                        val newParentUri = DocumentsContract.buildDocumentUriUsingTree(newParent.treeUri, newParent.entry.docId)
                        val mime = AgyDocumentsProvider.guessMimeType(newName)
                        val destUri = DocumentsContract.createDocument(context.contentResolver, newParentUri, mime, newName)
                            ?: throw SafFsBackend.SafErrnoException(ERRNO_EIO)
                        copyDocumentBytes(currentUri, destUri)
                        DocumentsContract.deleteDocument(context.contentResolver, currentUri)
                    } else {
                        throw SafFsBackend.SafErrnoException(ERRNO_EIO)
                    }
                }
            }
        } finally {
            invalidateDir(oldMountId, oldParent.entry.docId)
            invalidateDir(newMountId, newParent.entry.docId)
        }
    }

    override fun truncate(relPath: String, newSize: Long): SafFsBackend.EntryStat {
        if (newSize < 0L) throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        val (mountId, segs) = SafMountStore.splitRelativePath(relPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (mountId.isEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)
        val resolved = resolveDoc(mountId, segs)
        if (resolved.mount.readOnly) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        if (resolved.entry.isDir) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)
        val docUri = DocumentsContract.buildDocumentUriUsingTree(resolved.treeUri, resolved.entry.docId)
        invalidateReadHandle("$mountId|${resolved.entry.docId}")

        if (newSize == 0L) {
            openWriteStream(docUri).use { it.flush() }
        } else {
            // Read prefix up to newSize (pad with zeros if growing) and rewrite cleanly.
            val oldBytes = if (resolved.entry.size > 0L) {
                val toRead = minOf(resolved.entry.size, newSize).toInt()
                val buf = ByteArrayOutputStream(toRead)
                var pos = 0L
                while (pos < toRead) {
                    val chunk = read(relPath, pos, minOf(MAX_READ_CHUNK, (toRead - pos).toInt()))
                    if (chunk.isEmpty()) break
                    buf.write(chunk)
                    pos += chunk.size
                }
                buf.toByteArray()
            } else {
                ByteArray(0)
            }
            openWriteStream(docUri).use { out ->
                out.write(oldBytes)
                var pad = newSize - oldBytes.size
                val zeros = ByteArray(8192)
                while (pad > 0L) {
                    val n = minOf(pad, zeros.size.toLong()).toInt()
                    out.write(zeros, 0, n)
                    pad -= n
                }
                out.flush()
            }
        }
        invalidateDir(mountId, resolved.parentDocId)
        val updated = querySingleDocument(resolved.mount, resolved.treeUri, resolved.entry.docId)
            ?: resolved.entry.copy(size = newSize, mtimeMs = System.currentTimeMillis())
        return updated.toStat(mountId)
    }

    override fun beginUpload(relPath: String): SafFsBackend.UploadSession {
        val (mountId, segs) = SafMountStore.splitRelativePath(relPath)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_EINVAL)
        if (mountId.isEmpty() || segs.isEmpty()) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)

        val resolved = try {
            resolveDoc(mountId, segs)
        } catch (e: SafFsBackend.SafErrnoException) {
            if (e.errno != ERRNO_ENOENT) throw e
            val parentRel = (listOf(mountId) + segs.dropLast(1)).joinToString("/")
            createFile(parentRel, segs.last())
            resolveDoc(mountId, segs)
        }
        if (resolved.mount.readOnly) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        if (resolved.entry.isDir) throw SafFsBackend.SafErrnoException(ERRNO_EISDIR)

        val docUri = DocumentsContract.buildDocumentUriUsingTree(resolved.treeUri, resolved.entry.docId)
        invalidateReadHandle("$mountId|${resolved.entry.docId}")
        val rawOut = openWriteStream(docUri)
        val buffered = BufferedOutputStream(rawOut, 64 * 1024)
        var bytesWritten = 0L
        var closed = false

        return object : SafFsBackend.UploadSession {
            override fun write(chunk: ByteArray) {
                if (closed) throw SafFsBackend.SafErrnoException(ERRNO_EBADF)
                try {
                    buffered.write(chunk)
                    bytesWritten += chunk.size
                } catch (e: IOException) {
                    throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
                }
            }

            override fun commit(): SafFsBackend.EntryStat {
                if (!closed) {
                    closed = true
                    try {
                        buffered.flush()
                        buffered.close()
                    } catch (e: IOException) {
                        throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
                    }
                }
                invalidateDir(mountId, resolved.parentDocId)
                invalidateReadHandle("$mountId|${resolved.entry.docId}")
                val updated = querySingleDocument(resolved.mount, resolved.treeUri, resolved.entry.docId)
                    ?: resolved.entry.copy(size = bytesWritten, mtimeMs = System.currentTimeMillis())
                return updated.toStat(mountId)
            }

            override fun abort() {
                if (!closed) {
                    closed = true
                    runCatching { buffered.close() }
                    invalidateDir(mountId, resolved.parentDocId)
                }
            }

            override fun close() = abort()
        }
    }

    override fun statfs(): Triple<Long, Long, Long> {
        val usable = runCatching { context.filesDir.usableSpace }.getOrDefault(16L * 1024 * 1024 * 1024)
        val total = runCatching { context.filesDir.totalSpace }.getOrDefault(64L * 1024 * 1024 * 1024)
        val blocks = (total / 4096L).coerceAtLeast(1024L * 1024L)
        val free = (usable / 4096L).coerceAtLeast(256L * 1024L)
        return Triple(blocks, free, free)
    }

    // ── Convenience helpers for Flutter MethodChannel file browser ───────────────────

    fun listGuestPath(guestPath: String): List<Map<String, Any?>> {
        val (mountId, segs) = SafMountStore.splitSafGuestPath(guestPath)
            ?: throw IllegalArgumentException("无效 SAF 路径: $guestPath")
        val rel = if (mountId.isEmpty()) "" else (listOf(mountId) + segs).joinToString("/")
        val base = guestPath.trimEnd('/')
        return readdir(rel).map { child ->
            val isDir = (child.stat.mode and S_IFMT) == S_IFDIR
            mapOf(
                "name" to child.name,
                "path" to "$base/${child.name}",
                "isDirectory" to isDir,
                "sizeBytes" to child.stat.size,
                "modifiedMs" to child.stat.mtimeMs,
            )
        }
    }

    fun readAllGuestBytes(guestPath: String, maxBytes: Int): ByteArray {
        val (mountId, segs) = SafMountStore.splitSafGuestPath(guestPath)
            ?: throw IllegalArgumentException("无效 SAF 路径: $guestPath")
        if (mountId.isEmpty() || segs.isEmpty()) throw IllegalArgumentException("不能读取目录: $guestPath")
        val rel = (listOf(mountId) + segs).joinToString("/")
        val st = stat(rel)
        if ((st.mode and S_IFMT) == S_IFDIR) throw IllegalArgumentException("不能读取目录: $guestPath")
        if (st.size > maxBytes.toLong()) {
            throw IllegalStateException("文件过大（${"%.1f".format(st.size / (1024.0 * 1024.0))} MB），超出读取限制")
        }
        val out = ByteArrayOutputStream(st.size.toInt().coerceIn(0, maxBytes))
        var offset = 0L
        while (offset <= maxBytes.toLong()) {
            val remaining = (maxBytes.toLong() - offset).toInt().coerceAtMost(MAX_READ_CHUNK)
            if (remaining <= 0) break
            val chunk = read(rel, offset, remaining)
            if (chunk.isEmpty()) break
            out.write(chunk)
            offset += chunk.size
            if (chunk.size < remaining) break
        }
        return out.toByteArray()
    }

    fun writeAllGuestBytes(guestPath: String, bytes: ByteArray) {
        val (mountId, segs) = SafMountStore.splitSafGuestPath(guestPath)
            ?: throw IllegalArgumentException("无效 SAF 路径: $guestPath")
        if (mountId.isEmpty() || segs.isEmpty()) throw IllegalArgumentException("无效 SAF 文件路径: $guestPath")
        val rel = (listOf(mountId) + segs).joinToString("/")
        val session = beginUpload(rel)
        try {
            if (bytes.isNotEmpty()) session.write(bytes)
            session.commit()
        } catch (t: Throwable) {
            session.abort()
            throw t
        }
    }

    fun mkdirGuestPath(parentGuestPath: String, name: String): String {
        val (mountId, segs) = SafMountStore.splitSafGuestPath(parentGuestPath)
            ?: throw IllegalArgumentException("无效 SAF 路径: $parentGuestPath")
        if (mountId.isEmpty()) throw IllegalArgumentException("不能在 /mnt/saf 根目录新建文件夹")
        val parentRel = (listOf(mountId) + segs).joinToString("/")
        mkdir(parentRel, name)
        return "${parentGuestPath.trimEnd('/')}/$name"
    }

    fun deleteGuestPath(guestPath: String) {
        val (mountId, segs) = SafMountStore.splitSafGuestPath(guestPath)
            ?: throw IllegalArgumentException("无效 SAF 路径: $guestPath")
        if (mountId.isEmpty() || segs.isEmpty()) {
            throw IllegalArgumentException("不能直接删除 SAF 挂载根目录，请在位置列表中移除挂载")
        }
        val resolved = resolveDoc(mountId, segs)
        if (resolved.mount.readOnly) throw SafFsBackend.SafErrnoException(ERRNO_EROFS)
        invalidateMountReadHandles(mountId)
        val docUri = DocumentsContract.buildDocumentUriUsingTree(resolved.treeUri, resolved.entry.docId)
        val ok = DocumentsContract.deleteDocument(context.contentResolver, docUri)
        invalidateDir(mountId, resolved.parentDocId)
        if (resolved.entry.isDir) invalidateDir(mountId, resolved.entry.docId)
        if (!ok) throw IOException("删除 SAF 文件失败: $guestPath")
    }

    // ── Internal SAF resolution helpers ──────────────────────────────────────────────

    private fun openWriteStream(docUri: Uri): OutputStream {
        return try {
            context.contentResolver.openOutputStream(docUri, "wt")
                ?: context.contentResolver.openOutputStream(docUri, "w")
                ?: throw SafFsBackend.SafErrnoException(ERRNO_EIO, "openOutputStream returned null")
        } catch (e: SafFsBackend.SafErrnoException) {
            throw e
        } catch (_: SecurityException) {
            throw SafFsBackend.SafErrnoException(ERRNO_EACCES)
        } catch (_: UnsupportedOperationException) {
            context.contentResolver.openOutputStream(docUri, "w")
                ?: throw SafFsBackend.SafErrnoException(ERRNO_EIO)
        } catch (e: Throwable) {
            throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
        }
    }

    private fun copyDocumentBytes(srcUri: Uri, dstUri: Uri) {
        val input = context.contentResolver.openInputStream(srcUri)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_ENOENT)
        input.use { ins ->
            openWriteStream(dstUri).use { outs ->
                ins.copyTo(outs, 64 * 1024)
                outs.flush()
            }
        }
    }

    private fun resolveDoc(mountId: String, segs: List<String>): ResolvedDoc {
        val mount = store.findById(mountId)
            ?: throw SafFsBackend.SafErrnoException(ERRNO_ENOENT, "Unknown SAF mount: $mountId")
        val treeUri = Uri.parse(mount.treeUri)
        val rootDocId = try {
            DocumentsContract.getTreeDocumentId(treeUri)
        } catch (e: Throwable) {
            throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
        }

        if (segs.isEmpty()) {
            val rootEntry = querySingleDocument(mount, treeUri, rootDocId)
                ?: DocEntry(rootDocId, mount.id, true, 0L, mount.createdAtMs, 0, mount.readOnly)
            return ResolvedDoc(mount, treeUri, null, rootEntry.copy(isDir = true))
        }

        var currentDocId = rootDocId
        var parentDocId: String? = null
        var currentEntry: DocEntry? = null
        for (seg in segs) {
            val cached = listChildren(mount, treeUri, currentDocId, forceRefresh = false)
            var match = cached.byName[seg]
            if (match == null && System.currentTimeMillis() - cached.fetchedAtMs > 250L) {
                match = listChildren(mount, treeUri, currentDocId, forceRefresh = true).byName[seg]
            }
            if (match == null) {
                throw SafFsBackend.SafErrnoException(ERRNO_ENOENT, "Not found: $mountId/${segs.joinToString("/")}")
            }
            parentDocId = currentDocId
            currentDocId = match.docId
            currentEntry = match
        }
        return ResolvedDoc(mount, treeUri, parentDocId, currentEntry!!)
    }

    private fun listChildren(
        mount: SafMountStore.SafMount,
        treeUri: Uri,
        parentDocId: String,
        forceRefresh: Boolean,
    ): CachedDir {
        val key = "${mount.id}|$parentDocId"
        val now = System.currentTimeMillis()
        if (!forceRefresh) {
            dirCache[key]?.let { cached ->
                if (now - cached.fetchedAtMs < DIR_CACHE_TTL_MS) {
                    return cached
                }
            }
        }
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        val byName = LinkedHashMap<String, DocEntry>()
        val ordered = ArrayList<DocEntry>()
        try {
            context.contentResolver.query(childrenUri, DOC_PROJECTION, null, null, null)?.use { c ->
                val idxId = c.getColumnIndex(Document.COLUMN_DOCUMENT_ID)
                val idxName = c.getColumnIndex(Document.COLUMN_DISPLAY_NAME)
                val idxMime = c.getColumnIndex(Document.COLUMN_MIME_TYPE)
                val idxSize = c.getColumnIndex(Document.COLUMN_SIZE)
                val idxMtime = c.getColumnIndex(Document.COLUMN_LAST_MODIFIED)
                val idxFlags = c.getColumnIndex(Document.COLUMN_FLAGS)
                while (c.moveToNext()) {
                    val docId = if (idxId >= 0) c.getString(idxId) else null
                    val rawName = if (idxName >= 0) c.getString(idxName) else null
                    if (docId.isNullOrEmpty() || rawName.isNullOrEmpty()) continue
                    if (rawName == "." || rawName == ".." || rawName.contains('/') || rawName.contains('\u0000')) {
                        continue
                    }
                    val mime = if (idxMime >= 0) c.getString(idxMime).orEmpty() else ""
                    val isDir = mime == Document.MIME_TYPE_DIR
                    val size = if (idxSize >= 0 && !c.isNull(idxSize)) c.getLong(idxSize) else 0L
                    val mtime = if (idxMtime >= 0 && !c.isNull(idxMtime)) c.getLong(idxMtime) else 0L
                    val flags = if (idxFlags >= 0 && !c.isNull(idxFlags)) c.getInt(idxFlags) else 0
                    val entry = DocEntry(
                        docId = docId,
                        name = rawName,
                        isDir = isDir,
                        size = size,
                        mtimeMs = mtime,
                        flags = flags,
                        readOnly = mount.readOnly,
                    )
                    if (!byName.containsKey(rawName)) {
                        byName[rawName] = entry
                        ordered.add(entry)
                    }
                }
            } ?: throw SafFsBackend.SafErrnoException(ERRNO_EACCES, "Query returned null cursor")
        } catch (e: SafFsBackend.SafErrnoException) {
            throw e
        } catch (_: SecurityException) {
            throw SafFsBackend.SafErrnoException(ERRNO_EACCES)
        } catch (e: Throwable) {
            throw SafFsBackend.SafErrnoException(ERRNO_EIO, e.message)
        }
        val fresh = CachedDir(System.currentTimeMillis(), byName, ordered)
        dirCache[key] = fresh
        return fresh
    }

    private fun querySingleDocument(
        mount: SafMountStore.SafMount,
        treeUri: Uri,
        docId: String,
    ): DocEntry? {
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
        return try {
            context.contentResolver.query(docUri, DOC_PROJECTION, null, null, null)?.use { c ->
                if (!c.moveToFirst()) return null
                val idxName = c.getColumnIndex(Document.COLUMN_DISPLAY_NAME)
                val idxMime = c.getColumnIndex(Document.COLUMN_MIME_TYPE)
                val idxSize = c.getColumnIndex(Document.COLUMN_SIZE)
                val idxMtime = c.getColumnIndex(Document.COLUMN_LAST_MODIFIED)
                val idxFlags = c.getColumnIndex(Document.COLUMN_FLAGS)
                val name = (if (idxName >= 0) c.getString(idxName) else null).orEmpty().ifEmpty { mount.id }
                val mime = if (idxMime >= 0) c.getString(idxMime).orEmpty() else ""
                val isDir = mime == Document.MIME_TYPE_DIR
                val size = if (idxSize >= 0 && !c.isNull(idxSize)) c.getLong(idxSize) else 0L
                val mtime = if (idxMtime >= 0 && !c.isNull(idxMtime)) c.getLong(idxMtime) else 0L
                val flags = if (idxFlags >= 0 && !c.isNull(idxFlags)) c.getInt(idxFlags) else 0
                DocEntry(docId, name, isDir, size, mtime, flags, mount.readOnly)
            }
        } catch (_: Throwable) {
            null
        }
    }

    companion object {
        private const val DIR_CACHE_TTL_MS = 2_000L
        private const val READ_HANDLE_TTL_MS = 4_000L
        private const val MAX_OPEN_READ_HANDLES = 4
        const val MAX_READ_CHUNK = 512 * 1024

        const val S_IFMT = 0xF000
        const val S_IFDIR = 0x4000
        const val S_IFREG = 0x8000

        // Standard Linux errno constants (identical on x86_64 and aarch64).
        const val ERRNO_ENOENT = 2
        const val ERRNO_EIO = 5
        const val ERRNO_EBADF = 9
        const val ERRNO_EACCES = 13
        const val ERRNO_EEXIST = 17
        const val ERRNO_EXDEV = 18
        const val ERRNO_ENOTDIR = 20
        const val ERRNO_EISDIR = 21
        const val ERRNO_EINVAL = 22
        const val ERRNO_EROFS = 30
        const val ERRNO_ENOSYS = 38
        const val ERRNO_ENOTEMPTY = 39

        private val DOC_PROJECTION = arrayOf(
            Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE,
            Document.COLUMN_SIZE,
            Document.COLUMN_LAST_MODIFIED,
            Document.COLUMN_FLAGS,
        )

        fun virtualRootStat(): SafFsBackend.EntryStat = SafFsBackend.EntryStat(
            ino = 1L,
            mode = S_IFDIR or 0x1ed,
            size = 0L,
            mtimeMs = 0L,
        )

        /** Deterministic 64-bit FNV-1a inode number (always >= 2). */
        fun stableIno(mountId: String, docId: String): Long {
            var hash = -3750763034362895579L // 0xcbf29ce484222325
            for (b in mountId.toByteArray(Charsets.UTF_8)) {
                hash = hash xor (b.toLong() and 0xffL)
                hash *= 1099511628211L
            }
            hash = hash xor 0x1fL
            hash *= 1099511628211L
            for (b in docId.toByteArray(Charsets.UTF_8)) {
                hash = hash xor (b.toLong() and 0xffL)
                hash *= 1099511628211L
            }
            val positive = hash and Long.MAX_VALUE
            return if (positive < 2L) positive + 2L else positive
        }

        private fun validateSegment(name: String) {
            if (name.isEmpty() || name == "." || name == ".." || name.contains('/') || name.contains('\u0000')) {
                throw SafFsBackend.SafErrnoException(ERRNO_EINVAL, "Invalid entry name")
            }
        }

        private fun skipFully(input: InputStream, bytesToSkip: Long) {
            var remaining = bytesToSkip
            val scratch = ByteArray(8192)
            while (remaining > 0L) {
                val skipped = input.skip(remaining)
                if (skipped > 0L) {
                    remaining -= skipped
                    continue
                }
                val n = input.read(scratch, 0, minOf(remaining, scratch.size.toLong()).toInt())
                if (n <= 0) break
                remaining -= n
            }
        }
    }
}

/**
 * Token-authenticated loopback TCP binary RPC server bridging Appine's `saf_fuse` Rust daemon
 * to Kotlin's [SafFsBackend].
 *
 * Security:
 * - Binds strictly to `127.0.0.1:<ephemeral>`.
 * - Every TCP client must authenticate with the 32-byte hex [authToken] (passed to `appine-run`
 *   via `AGY_SAF_BRIDGE_TOKEN` environment variable, never argv) using constant-time comparison.
 */
class SafBridgeServer(
    private val backend: SafFsBackend,
    val authToken: String = generateToken(),
) : Closeable {

    @Volatile private var serverSocket: ServerSocket? = null
    @Volatile private var stopping = false
    private val activeClients = ConcurrentHashMap.newKeySet<Socket>()
    private val clientSlots = Semaphore(MAX_CLIENTS)
    private val nextUploadId = AtomicLong(1L)

    val port: Int get() = serverSocket?.localPort ?: -1
    val isRunning: Boolean get() = serverSocket?.let { !it.isClosed } == true && !stopping

    @Synchronized
    fun ensureStarted(): Int {
        if (isRunning) return port
        stopping = false
        val server = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        serverSocket = server
        thread(name = "agy-saf-bridge-accept", isDaemon = true) {
            while (!stopping && !server.isClosed) {
                val client = try {
                    server.accept()
                } catch (_: Throwable) {
                    break
                }
                if (!clientSlots.tryAcquire()) {
                    runCatching { client.close() }
                    continue
                }
                activeClients.add(client)
                thread(name = "agy-saf-bridge-client", isDaemon = true) {
                    try {
                        handleClient(client)
                    } finally {
                        activeClients.remove(client)
                        runCatching { client.close() }
                        clientSlots.release()
                    }
                }
            }
        }
        return server.localPort
    }

    override fun close() {
        stopping = true
        runCatching { serverSocket?.close() }
        serverSocket = null
        for (c in activeClients) {
            runCatching { c.close() }
        }
        activeClients.clear()
    }

    private fun handleClient(socket: Socket) {
        runCatching { socket.tcpNoDelay = true }
        val input = BufferedInputStream(socket.getInputStream(), 64 * 1024)
        val output = BufferedOutputStream(socket.getOutputStream(), 64 * 1024)
        val uploads = HashMap<Long, SafFsBackend.UploadSession>()
        try {
            if (!authenticate(input, output)) {
                return
            }
            while (!stopping && !socket.isClosed) {
                val op = input.read()
                if (op < 0) break
                val reqLen = readIntLe(input)
                if (reqLen < 0 || reqLen > MAX_FRAME_BYTES) {
                    writeResponse(output, AndroidSafFsBackend.ERRNO_EINVAL, ByteArray(0))
                    break
                }
                val reqBytes = readExact(input, reqLen)
                val (errno, respBytes) = try {
                    0 to dispatch(op, reqBytes, uploads)
                } catch (e: SafFsBackend.SafErrnoException) {
                    e.errno to ByteArray(0)
                } catch (t: Throwable) {
                    runCatching { Log.w(TAG, "SAF RPC op=$op failed: ${t.message}", t) }
                    AndroidSafFsBackend.ERRNO_EIO to ByteArray(0)
                }
                writeResponse(output, errno, respBytes)
            }
        } catch (_: EOFException) {
            // Normal client disconnect.
        } catch (_: IOException) {
            // Socket closed / reset.
        } finally {
            for (u in uploads.values) {
                runCatching { u.abort() }
            }
            uploads.clear()
        }
    }

    private fun authenticate(input: InputStream, output: OutputStream): Boolean {
        val magic = readExact(input, 4)
        val version = input.read()
        if (version < 0) return false
        val tokenLen = readUShortLe(input)
        if (tokenLen <= 0 || tokenLen > 256) {
            output.write(1)
            output.flush()
            return false
        }
        val received = readExact(input, tokenLen)
        val magicOk = magic.contentEquals(MAGIC)
        val versionOk = version == PROTOCOL_VERSION
        val tokenOk = MessageDigest.isEqual(received, authToken.toByteArray(Charsets.UTF_8))
        if (!magicOk || !versionOk || !tokenOk) {
            output.write(1)
            output.flush()
            return false
        }
        output.write(0)
        output.flush()
        return true
    }

    private fun dispatch(
        op: Int,
        payload: ByteArray,
        uploads: MutableMap<Long, SafFsBackend.UploadSession>,
    ): ByteArray {
        val r = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN)
        return when (op) {
            OP_STAT -> {
                val path = readString(r)
                encodeStat(backend.stat(path))
            }
            OP_READDIR -> {
                val path = readString(r)
                val entries = backend.readdir(path)
                val out = ByteArrayOutputStream(4 + entries.size * 48)
                writeIntLe(out, entries.size)
                for (child in entries) {
                    writeString(out, child.name)
                    out.write(encodeStat(child.stat))
                }
                out.toByteArray()
            }
            OP_READ -> {
                val path = readString(r)
                val offset = readLong(r)
                val size = readInt(r)
                backend.read(path, offset, size)
            }
            OP_CREATE_FILE -> {
                val parent = readString(r)
                val name = readString(r)
                encodeStat(backend.createFile(parent, name))
            }
            OP_MKDIR -> {
                val parent = readString(r)
                val name = readString(r)
                encodeStat(backend.mkdir(parent, name))
            }
            OP_UNLINK -> {
                val parent = readString(r)
                val name = readString(r)
                val isRmdir = readByte(r) != 0
                backend.unlink(parent, name, isRmdir)
                ByteArray(0)
            }
            OP_RENAME -> {
                val oldParent = readString(r)
                val oldName = readString(r)
                val newParent = readString(r)
                val newName = readString(r)
                val noReplace = readByte(r) != 0
                backend.rename(oldParent, oldName, newParent, newName, noReplace)
                ByteArray(0)
            }
            OP_TRUNCATE -> {
                val path = readString(r)
                val newSize = readLong(r)
                encodeStat(backend.truncate(path, newSize))
            }
            OP_UPLOAD_BEGIN -> {
                val path = readString(r)
                val session = backend.beginUpload(path)
                val id = nextUploadId.getAndIncrement()
                uploads[id] = session
                ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(id).array()
            }
            OP_UPLOAD_CHUNK -> {
                val id = readLong(r)
                val session = uploads[id] ?: throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EBADF)
                val remaining = r.remaining()
                val chunk = ByteArray(remaining)
                r.get(chunk)
                if (chunk.isNotEmpty()) {
                    session.write(chunk)
                }
                ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(chunk.size).array()
            }
            OP_UPLOAD_FINISH -> {
                val id = readLong(r)
                val commit = readByte(r) != 0
                val session = uploads.remove(id)
                    ?: throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EBADF)
                if (commit) {
                    encodeStat(session.commit())
                } else {
                    session.abort()
                    ByteArray(0)
                }
            }
            OP_STATFS -> {
                val (blocks, bfree, bavail) = backend.statfs()
                ByteBuffer.allocate(24)
                    .order(ByteOrder.LITTLE_ENDIAN)
                    .putLong(blocks)
                    .putLong(bfree)
                    .putLong(bavail)
                    .array()
            }
            else -> throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_ENOSYS)
        }
    }

    private fun writeResponse(output: OutputStream, errno: Int, payload: ByteArray) {
        val header = ByteBuffer.allocate(8)
            .order(ByteOrder.LITTLE_ENDIAN)
            .putInt(errno)
            .putInt(payload.size)
            .array()
        output.write(header)
        if (payload.isNotEmpty()) {
            output.write(payload)
        }
        output.flush()
    }

    companion object {
        private const val TAG = "AgySafBridge"
        private const val MAX_CLIENTS = 16
        private const val MAX_FRAME_BYTES = 4 * 1024 * 1024
        val MAGIC = byteArrayOf('A'.code.toByte(), 'G'.code.toByte(), 'S'.code.toByte(), 'F'.code.toByte())
        const val PROTOCOL_VERSION = 1

        const val OP_STAT = 1
        const val OP_READDIR = 2
        const val OP_READ = 3
        const val OP_CREATE_FILE = 4
        const val OP_MKDIR = 5
        const val OP_UNLINK = 6
        const val OP_RENAME = 7
        const val OP_TRUNCATE = 8
        const val OP_UPLOAD_BEGIN = 9
        const val OP_UPLOAD_CHUNK = 10
        const val OP_UPLOAD_FINISH = 11
        const val OP_STATFS = 12

        const val ENV_TOKEN = "AGY_SAF_BRIDGE_TOKEN"

        fun generateToken(): String {
            val bytes = ByteArray(24)
            SecureRandom().nextBytes(bytes)
            return bytes.joinToString("") { "%02x".format(it) }
        }

        fun encodeStat(st: SafFsBackend.EntryStat): ByteArray = ByteBuffer.allocate(28)
            .order(ByteOrder.LITTLE_ENDIAN)
            .putLong(st.ino)
            .putInt(st.mode)
            .putLong(st.size)
            .putLong(st.mtimeMs)
            .array()

        private fun readExact(input: InputStream, count: Int): ByteArray {
            val buf = ByteArray(count)
            var offset = 0
            while (offset < count) {
                val n = input.read(buf, offset, count - offset)
                if (n < 0) throw EOFException("Unexpected EOF after $offset/$count bytes")
                offset += n
            }
            return buf
        }

        private fun readUShortLe(input: InputStream): Int {
            val b = readExact(input, 2)
            return (b[0].toInt() and 0xff) or ((b[1].toInt() and 0xff) shl 8)
        }

        private fun readIntLe(input: InputStream): Int {
            val b = readExact(input, 4)
            return (b[0].toInt() and 0xff) or
                ((b[1].toInt() and 0xff) shl 8) or
                ((b[2].toInt() and 0xff) shl 16) or
                ((b[3].toInt() and 0xff) shl 24)
        }

        private fun readByte(r: ByteBuffer): Int {
            if (r.remaining() < 1) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EINVAL)
            return r.get().toInt() and 0xff
        }

        private fun readInt(r: ByteBuffer): Int {
            if (r.remaining() < 4) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EINVAL)
            return r.int
        }

        private fun readLong(r: ByteBuffer): Long {
            if (r.remaining() < 8) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EINVAL)
            return r.long
        }

        private fun readString(r: ByteBuffer): String {
            val len = readInt(r)
            if (len < 0 || len > r.remaining()) {
                throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EINVAL)
            }
            val bytes = ByteArray(len)
            r.get(bytes)
            return String(bytes, Charsets.UTF_8)
        }

        private fun writeIntLe(out: ByteArrayOutputStream, v: Int) {
            out.write(v and 0xff)
            out.write((v ushr 8) and 0xff)
            out.write((v ushr 16) and 0xff)
            out.write((v ushr 24) and 0xff)
        }

        private fun writeString(out: ByteArrayOutputStream, s: String) {
            val bytes = s.toByteArray(Charsets.UTF_8)
            writeIntLe(out, bytes.size)
            out.write(bytes)
        }
    }
}
