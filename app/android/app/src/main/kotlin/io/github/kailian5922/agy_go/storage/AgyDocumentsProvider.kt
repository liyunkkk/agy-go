package io.github.kailian5922.agy_go.storage

import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import android.webkit.MimeTypeMap
import io.github.kailian5922.agy_go.R
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.nio.file.Files
import java.util.Locale

/**
 * Exposes AGY Go's on-device workspaces (`~/workspace` and `~`) to Android's Storage Access
 * Framework (DocumentsUI side-drawer and third-party file managers / code editors).
 *
 * Security invariants:
 * - Every `documentId` is strictly scoped under its root's canonical directory; traversal
 *   (`..`), NUL bytes, and symlinks resolving outside the root are rejected.
 * - Recursive deletion never follows symlinks (so deleting `~/手机存储` only removes the
 *   symlink itself, never touching `/storage/emulated/0`).
 */
class AgyDocumentsProvider : DocumentsProvider() {

    private val ioThread by lazy {
        HandlerThread("agy-doc-provider-io").apply { start() }
    }
    private val ioHandler by lazy { Handler(ioThread.looper) }

    override fun onCreate(): Boolean = true

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val ctx = context ?: return MatrixCursor(projection ?: DEFAULT_ROOT_PROJECTION)
        val result = MatrixCursor(projection ?: DEFAULT_ROOT_PROJECTION)
        val homeDir = File(ctx.filesDir, "home").apply { mkdirs() }
        val workspaceDir = File(homeDir, "workspace").apply { mkdirs() }

        addRootRow(
            cursor = result,
            rootId = ROOT_WORKSPACE,
            title = "AGY Go 工作区",
            summary = "~/workspace",
            dir = workspaceDir,
        )
        addRootRow(
            cursor = result,
            rootId = ROOT_HOME,
            title = "AGY Go 主目录",
            summary = "~",
            dir = homeDir,
        )
        return result
    }

    private fun addRootRow(
        cursor: MatrixCursor,
        rootId: String,
        title: String,
        summary: String,
        dir: File,
    ) {
        var flags = Root.FLAG_SUPPORTS_CREATE or
            Root.FLAG_LOCAL_ONLY or
            Root.FLAG_SUPPORTS_IS_CHILD or
            Root.FLAG_SUPPORTS_SEARCH
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            flags = flags or Root.FLAG_SUPPORTS_RECENTS
        }
        cursor.newRow().apply {
            add(Root.COLUMN_ROOT_ID, rootId)
            add(Root.COLUMN_DOCUMENT_ID, buildDocumentId(rootId, ""))
            add(Root.COLUMN_TITLE, title)
            add(Root.COLUMN_SUMMARY, summary)
            add(Root.COLUMN_FLAGS, flags)
            add(Root.COLUMN_AVAILABLE_BYTES, dir.usableSpace)
            add(Root.COLUMN_MIME_TYPES, "*/*")
            add(Root.COLUMN_ICON, R.mipmap.ic_launcher)
        }
    }

    override fun queryDocument(documentId: String, projection: Array<out String>?): Cursor {
        val result = MatrixCursor(projection ?: DEFAULT_DOCUMENT_PROJECTION)
        val resolved = resolveDocument(documentId)
        includeFileRow(result, resolved.rootId, resolved.documentId, resolved.file, resolved.isRoot)
        return result
    }

    override fun queryChildDocuments(
        parentDocumentId: String,
        projection: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val ctx = context ?: throw FileNotFoundException("Provider context unavailable")
        val parent = resolveDocument(parentDocumentId)
        if (!parent.file.isDirectory) {
            throw FileNotFoundException("Not a directory: $parentDocumentId")
        }
        val result = MatrixCursor(projection ?: DEFAULT_DOCUMENT_PROJECTION)
        val children = parent.file.listFiles().orEmpty()
            .filter { child ->
                // Never expose symlinks whose canonical target escapes the root directory.
                isContainedWithinRoot(parent.rootCanonical, child)
            }
            .sortedWith(compareBy<File>({ !it.isDirectory }, { it.name.lowercase(Locale.ROOT) }))

        for (child in children) {
            val childRel = if (parent.relPath.isEmpty()) child.name else "${parent.relPath}/${child.name}"
            val childDocId = buildDocumentId(parent.rootId, childRel)
            includeFileRow(result, parent.rootId, childDocId, child, isRoot = false)
        }

        val notifyUri = DocumentsContract.buildChildDocumentsUri(authorityFor(ctx), parentDocumentId)
        result.setNotificationUri(ctx.contentResolver, notifyUri)
        return result
    }

    override fun querySearchDocuments(
        rootId: String,
        query: String,
        projection: Array<out String>?,
    ): Cursor {
        val result = MatrixCursor(projection ?: DEFAULT_DOCUMENT_PROJECTION)
        val needle = query.trim().lowercase(Locale.ROOT)
        if (needle.isEmpty()) return result
        val rootDir = rootDirFor(rootId) ?: throw FileNotFoundException("Unknown root: $rootId")
        val rootCanonical = rootDir.canonicalFile
        val queue = ArrayDeque<Pair<File, String>>()
        queue.add(rootCanonical to "")
        var matches = 0
        var visited = 0
        while (queue.isNotEmpty() && matches < 64 && visited < 1500) {
            val (dir, rel) = queue.removeFirst()
            val children = dir.listFiles().orEmpty()
            for (child in children) {
                visited++
                if (visited >= 1500 || matches >= 64) break
                if (Files.isSymbolicLink(child.toPath())) continue
                if (!isContainedWithinRoot(rootCanonical, child)) continue
                val childRel = if (rel.isEmpty()) child.name else "$rel/${child.name}"
                if (child.name.lowercase(Locale.ROOT).contains(needle)) {
                    includeFileRow(
                        cursor = result,
                        rootId = rootId,
                        docId = buildDocumentId(rootId, childRel),
                        file = child,
                        isRoot = false,
                    )
                    matches++
                }
                if (child.isDirectory && child.name !in SEARCH_SKIP_DIRS) {
                    queue.add(child to childRel)
                }
            }
        }
        return result
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean {
        return isChildDocumentId(parentDocumentId, documentId)
    }

    override fun getDocumentType(documentId: String): String {
        val resolved = resolveDocument(documentId)
        return if (resolved.file.isDirectory) Document.MIME_TYPE_DIR else guessMimeType(resolved.file.name)
    }

    override fun openDocument(
        documentId: String,
        mode: String,
        signal: CancellationSignal?,
    ): ParcelFileDescriptor {
        val ctx = context ?: throw FileNotFoundException("Provider context unavailable")
        val resolved = resolveDocument(documentId)
        if (resolved.file.isDirectory) {
            throw FileNotFoundException("Cannot open directory as file: $documentId")
        }
        val accessMode = ParcelFileDescriptor.parseMode(mode)
        val isWrite = mode.contains('w') || mode.contains('t') || mode.contains('a')
        return if (isWrite) {
            try {
                ParcelFileDescriptor.open(resolved.file, accessMode, ioHandler) {
                    notifyParentChanged(ctx, resolved.parentDocumentId)
                }
            } catch (e: IOException) {
                throw FileNotFoundException("Failed to open $documentId for write: ${e.message}")
            }
        } else {
            ParcelFileDescriptor.open(resolved.file, accessMode)
        }
    }

    override fun createDocument(
        parentDocumentId: String,
        mimeType: String,
        displayName: String,
    ): String {
        val ctx = context ?: throw FileNotFoundException("Provider context unavailable")
        val parent = resolveDocument(parentDocumentId)
        if (!parent.file.isDirectory) {
            throw FileNotFoundException("Parent is not a directory: $parentDocumentId")
        }
        val isDir = mimeType == Document.MIME_TYPE_DIR
        val safeBase = sanitizeDisplayName(displayName)
            ?: throw FileNotFoundException("Invalid display name: $displayName")
        val finalName = deduplicateName(safeBase) { candidate -> File(parent.file, candidate).exists() }
        val target = File(parent.file, finalName)
        val created = if (isDir) {
            target.mkdir()
        } else {
            try {
                target.createNewFile()
            } catch (e: IOException) {
                throw FileNotFoundException("Failed to create file $finalName: ${e.message}")
            }
        }
        if (!created) {
            throw FileNotFoundException("Failed to create $finalName under $parentDocumentId")
        }
        notifyParentChanged(ctx, parentDocumentId)
        val rel = if (parent.relPath.isEmpty()) finalName else "${parent.relPath}/$finalName"
        return buildDocumentId(parent.rootId, rel)
    }

    override fun renameDocument(documentId: String, displayName: String): String {
        val ctx = context ?: throw FileNotFoundException("Provider context unavailable")
        val resolved = resolveDocument(documentId)
        if (resolved.isRoot) {
            throw FileNotFoundException("Cannot rename root directory")
        }
        val parentFile = resolved.file.parentFile
            ?: throw FileNotFoundException("No parent directory for $documentId")
        val safeName = sanitizeDisplayName(displayName)
            ?: throw FileNotFoundException("Invalid display name: $displayName")
        if (safeName == resolved.file.name) {
            return documentId
        }
        val finalName = deduplicateName(safeName) { candidate -> File(parentFile, candidate).exists() }
        val target = File(parentFile, finalName)
        if (!resolved.file.renameTo(target)) {
            throw FileNotFoundException("Failed to rename $documentId to $finalName")
        }
        notifyParentChanged(ctx, resolved.parentDocumentId)
        val parentRel = resolved.relPath.substringBeforeLast('/', "")
        val newRel = if (parentRel.isEmpty()) finalName else "$parentRel/$finalName"
        return buildDocumentId(resolved.rootId, newRel)
    }

    override fun deleteDocument(documentId: String) {
        val ctx = context ?: throw FileNotFoundException("Provider context unavailable")
        val resolved = resolveDocument(documentId)
        if (resolved.isRoot) {
            throw FileNotFoundException("Cannot delete root directory")
        }
        if (!deleteRecursivelySafe(resolved.file)) {
            throw FileNotFoundException("Failed to delete $documentId")
        }
        notifyParentChanged(ctx, resolved.parentDocumentId)
    }

    override fun removeDocument(documentId: String, parentDocumentId: String) {
        deleteDocument(documentId)
    }

    private fun includeFileRow(
        cursor: MatrixCursor,
        rootId: String,
        docId: String,
        file: File,
        isRoot: Boolean,
    ) {
        val isDir = file.isDirectory
        var flags = 0
        if (isDir) {
            if (file.canWrite()) {
                flags = flags or Document.FLAG_DIR_SUPPORTS_CREATE
            }
        } else if (file.canWrite()) {
            flags = flags or Document.FLAG_SUPPORTS_WRITE
        }
        if (!isRoot && file.parentFile?.canWrite() == true) {
            flags = flags or Document.FLAG_SUPPORTS_DELETE or Document.FLAG_SUPPORTS_RENAME
        }
        val displayName = when {
            isRoot && rootId == ROOT_WORKSPACE -> "AGY Go 工作区"
            isRoot && rootId == ROOT_HOME -> "AGY Go 主目录"
            else -> file.name
        }
        cursor.newRow().apply {
            add(Document.COLUMN_DOCUMENT_ID, docId)
            add(Document.COLUMN_DISPLAY_NAME, displayName)
            add(Document.COLUMN_SIZE, if (isDir) 0L else file.length())
            add(Document.COLUMN_MIME_TYPE, if (isDir) Document.MIME_TYPE_DIR else guessMimeType(file.name))
            add(Document.COLUMN_LAST_MODIFIED, file.lastModified())
            add(Document.COLUMN_FLAGS, flags)
            add(Document.COLUMN_ICON, if (isRoot) R.mipmap.ic_launcher else 0)
        }
    }

    private fun notifyParentChanged(ctx: Context, parentDocumentId: String?) {
        val parent = parentDocumentId ?: return
        runCatching {
            val uri = DocumentsContract.buildChildDocumentsUri(authorityFor(ctx), parent)
            ctx.contentResolver.notifyChange(uri, null)
        }
    }

    private data class ResolvedDoc(
        val rootId: String,
        val rootCanonical: File,
        val relPath: String,
        val documentId: String,
        val file: File,
        val isRoot: Boolean,
        val parentDocumentId: String?,
    )

    private fun rootDirFor(rootId: String): File? {
        val ctx = context ?: return null
        val home = File(ctx.filesDir, "home").apply { mkdirs() }
        return when (rootId) {
            ROOT_WORKSPACE -> File(home, "workspace").apply { mkdirs() }
            ROOT_HOME -> home
            else -> null
        }
    }

    private fun resolveDocument(documentId: String): ResolvedDoc {
        val (rootId, rel) = parseDocumentId(documentId)
            ?: throw FileNotFoundException("Malformed documentId: $documentId")
        val rootDir = rootDirFor(rootId)
            ?: throw FileNotFoundException("Unknown root: $rootId")
        val rootCanonical = rootDir.canonicalFile
        val target = resolveContainedFile(rootCanonical, rel)
            ?: throw FileNotFoundException("Path outside root or invalid: $documentId")
        if (!target.exists() && !Files.isSymbolicLink(target.toPath())) {
            throw FileNotFoundException("Document not found: $documentId")
        }
        val isRoot = rel.isEmpty()
        val parentDocId = if (isRoot) {
            null
        } else {
            buildDocumentId(rootId, rel.substringBeforeLast('/', ""))
        }
        return ResolvedDoc(
            rootId = rootId,
            rootCanonical = rootCanonical,
            relPath = rel,
            documentId = buildDocumentId(rootId, rel),
            file = target,
            isRoot = isRoot,
            parentDocumentId = parentDocId,
        )
    }

    companion object {
        const val ROOT_WORKSPACE = "workspace"
        const val ROOT_HOME = "home"

        private val SEARCH_SKIP_DIRS = setOf(".git", "node_modules", ".dart_tool", ".gradle", "build")

        private val DEFAULT_ROOT_PROJECTION = arrayOf(
            Root.COLUMN_ROOT_ID,
            Root.COLUMN_MIME_TYPES,
            Root.COLUMN_FLAGS,
            Root.COLUMN_ICON,
            Root.COLUMN_TITLE,
            Root.COLUMN_SUMMARY,
            Root.COLUMN_DOCUMENT_ID,
            Root.COLUMN_AVAILABLE_BYTES,
        )

        private val DEFAULT_DOCUMENT_PROJECTION = arrayOf(
            Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_MIME_TYPE,
            Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_LAST_MODIFIED,
            Document.COLUMN_FLAGS,
            Document.COLUMN_SIZE,
            Document.COLUMN_ICON,
        )

        fun authorityFor(context: Context): String = "${context.packageName}.documents"

        fun buildDocumentId(rootId: String, relativePath: String): String {
            val clean = relativePath.trim('/')
            return if (clean.isEmpty()) "$rootId:" else "$rootId:$clean"
        }

        fun parseDocumentId(documentId: String): Pair<String, String>? {
            val colon = documentId.indexOf(':')
            if (colon <= 0) return null
            val rootId = documentId.substring(0, colon)
            if (rootId != ROOT_WORKSPACE && rootId != ROOT_HOME) return null
            val rel = documentId.substring(colon + 1).trim('/')
            if (rel.contains('\u0000') || rel.contains('\\')) return null
            if (rel.isNotEmpty() && rel.split('/').any { it.isEmpty() || it == "." || it == ".." }) {
                return null
            }
            return rootId to rel
        }

        fun isChildDocumentId(parentDocumentId: String, documentId: String): Boolean {
            val (pRoot, pRel) = parseDocumentId(parentDocumentId) ?: return false
            val (cRoot, cRel) = parseDocumentId(documentId) ?: return false
            if (pRoot != cRoot) return false
            if (pRel.isEmpty()) return true
            return cRel == pRel || cRel.startsWith("$pRel/")
        }

        fun isContainedWithinRoot(rootCanonical: File, candidate: File): Boolean {
            return try {
                val canonical = candidate.canonicalFile
                val rootPath = rootCanonical.path.trimEnd(File.separatorChar)
                canonical.path == rootPath || canonical.path.startsWith("$rootPath${File.separatorChar}")
            } catch (_: IOException) {
                false
            }
        }

        fun resolveContainedFile(rootCanonical: File, relativePath: String): File? {
            if (relativePath.contains('\u0000') || relativePath.contains('\\')) return null
            val clean = relativePath.trim('/')
            if (clean.isEmpty()) return rootCanonical
            if (clean.split('/').any { it.isEmpty() || it == "." || it == ".." }) return null
            val target = File(rootCanonical, clean)
            if (!isContainedWithinRoot(rootCanonical, target)) return null
            return target
        }

        fun sanitizeDisplayName(raw: String): String? {
            val clean = raw.trim()
            if (clean.isEmpty() || clean == "." || clean == "..") return null
            if (clean.contains('/') || clean.contains('\\') || clean.contains('\u0000')) return null
            return clean
        }

        fun deduplicateName(baseName: String, exists: (String) -> Boolean): String {
            if (!exists(baseName)) return baseName
            val dot = baseName.lastIndexOf('.')
            val hasExt = dot > 0 && dot < baseName.length - 1
            val stem = if (hasExt) baseName.substring(0, dot) else baseName
            val ext = if (hasExt) baseName.substring(dot) else ""
            for (i in 1..999) {
                val candidate = "$stem ($i)$ext"
                if (!exists(candidate)) return candidate
            }
            return "${stem}_${System.currentTimeMillis()}$ext"
        }

        fun deleteRecursivelySafe(target: File): Boolean {
            val path = target.toPath()
            if (Files.isSymbolicLink(path)) {
                return target.delete()
            }
            if (target.isDirectory) {
                val children = target.listFiles().orEmpty()
                for (child in children) {
                    if (!deleteRecursivelySafe(child)) return false
                }
            }
            return target.delete()
        }

        fun guessMimeType(fileName: String): String {
            val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            if (ext.isEmpty()) return "application/octet-stream"
            val knownCode = when (ext) {
                "md", "markdown" -> "text/markdown"
                "json" -> "application/json"
                "yaml", "yml", "toml", "ini", "conf", "cfg", "properties", "env",
                "kt", "kts", "java", "dart", "rs", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx",
                "c", "cc", "cpp", "h", "hpp", "go", "sh", "bash", "zsh", "sql", "gradle", "txt", "log",
                -> "text/plain"
                "html", "htm" -> "text/html"
                "css" -> "text/css"
                "xml" -> "application/xml"
                "svg" -> "image/svg+xml"
                "png" -> "image/png"
                "jpg", "jpeg" -> "image/jpeg"
                "webp" -> "image/webp"
                "gif" -> "image/gif"
                "pdf" -> "application/pdf"
                "zip" -> "application/zip"
                "apk" -> "application/vnd.android.package-archive"
                else -> null
            }
            if (knownCode != null) return knownCode
            return try {
                MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
            } catch (_: Throwable) {
                "application/octet-stream"
            }
        }
    }
}
