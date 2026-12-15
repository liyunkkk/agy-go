package io.github.kailian5922.agy_go.storage

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.util.Locale

/**
 * Persistent registry of Android Storage Access Framework (`ACTION_OPEN_DOCUMENT_TREE`) mounts
 * mapped into Appine's Host-FUSE namespace at `/mnt/saf/<id>`.
 *
 * Allows zero-copy mounting of third-party `DocumentsProvider` roots (e.g. DroidDeck, Haven Home,
 * Surfboard, Google Drive, USB OTG) outside `/storage/emulated/0`.
 */
class SafMountStore(private val context: Context) {

    data class SafMount(
        val id: String,
        val treeUri: String,
        val displayName: String,
        val authority: String,
        val readOnly: Boolean,
        val createdAtMs: Long,
    ) {
        val guestPath: String get() = "$GUEST_ROOT/$id"

        fun toMap(): Map<String, Any?> = mapOf(
            "id" to id,
            "treeUri" to treeUri,
            "displayName" to displayName,
            "authority" to authority,
            "guestPath" to guestPath,
            "readOnly" to readOnly,
            "createdAtMs" to createdAtMs,
        )

        fun toJson(): JSONObject = JSONObject()
            .put("id", id)
            .put("treeUri", treeUri)
            .put("displayName", displayName)
            .put("authority", authority)
            .put("readOnly", readOnly)
            .put("createdAtMs", createdAtMs)

        companion object {
            fun fromJson(obj: JSONObject): SafMount? {
                val id = obj.optString("id", "").trim()
                val uri = obj.optString("treeUri", "").trim()
                if (!isValidMountId(id) || uri.isEmpty()) return null
                return SafMount(
                    id = id,
                    treeUri = uri,
                    displayName = obj.optString("displayName", id).ifBlank { id },
                    authority = obj.optString("authority", ""),
                    readOnly = obj.optBoolean("readOnly", false),
                    createdAtMs = obj.optLong("createdAtMs", 0L),
                )
            }
        }
    }

    private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val lock = Any()
    private val mounts = LinkedHashMap<String, SafMount>()

    init {
        loadFromPrefs()
    }

    private fun loadFromPrefs() {
        synchronized(lock) {
            mounts.clear()
            val raw = prefs.getString(KEY_MOUNTS_JSON, null) ?: return
            try {
                val arr = JSONArray(raw)
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val m = SafMount.fromJson(obj) ?: continue
                    mounts[m.id] = m
                }
            } catch (_: Throwable) {
                // Keep empty on corrupt prefs.
            }
        }
    }

    private fun persistLocked() {
        val arr = JSONArray()
        for (m in mounts.values) {
            arr.put(m.toJson())
        }
        prefs.edit().putString(KEY_MOUNTS_JSON, arr.toString()).apply()
    }

    fun listMounts(): List<SafMount> = synchronized(lock) { mounts.values.toList() }

    fun findById(id: String): SafMount? = synchronized(lock) { mounts[id] }

    /**
     * Takes a persistable SAF URI permission on [treeUri] and registers (or updates) the mount.
     * Throws [IllegalArgumentException] if the user picks AGY Go's own DocumentsProvider.
     */
    fun registerTreeUri(treeUri: Uri, intentFlags: Int): SafMount {
        val authority = treeUri.authority.orEmpty()
        if (authority == AgyDocumentsProvider.authorityFor(context)) {
            throw IllegalArgumentException("不能将 AGY Go 自身目录挂载为外部 SAF 目录，请直接添加默认工作区")
        }

        val rwFlags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        val requestedFlags = intentFlags and rwFlags
        var readOnly = false
        try {
            if (requestedFlags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION != 0) {
                context.contentResolver.takePersistableUriPermission(treeUri, rwFlags)
            } else {
                context.contentResolver.takePersistableUriPermission(
                    treeUri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
                readOnly = true
            }
        } catch (_: SecurityException) {
            // Fallback to read-only persistable grant if provider refuses write persistence.
            runCatching {
                context.contentResolver.takePersistableUriPermission(
                    treeUri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            }
            readOnly = true
        }

        val displayName = resolveTreeDisplayName(treeUri, authority)
        val uriString = treeUri.toString()

        return synchronized(lock) {
            val existing = mounts.values.firstOrNull { it.treeUri == uriString }
            if (existing != null) {
                val updated = existing.copy(
                    displayName = displayName,
                    readOnly = readOnly,
                )
                mounts[existing.id] = updated
                persistLocked()
                return@synchronized updated
            }
            val id = slugifyMountId(displayName, authority, mounts.keys)
            val created = SafMount(
                id = id,
                treeUri = uriString,
                displayName = displayName,
                authority = authority,
                readOnly = readOnly,
                createdAtMs = System.currentTimeMillis(),
            )
            mounts[id] = created
            persistLocked()
            created
        }
    }

    fun removeMount(id: String): Boolean {
        val removed = synchronized(lock) {
            val target = mounts.remove(id) ?: return false
            persistLocked()
            target to mounts.values.any { it.treeUri == target.treeUri }
        }
        val (target, stillReferenced) = removed
        if (!stillReferenced) {
            runCatching {
                val uri = Uri.parse(target.treeUri)
                context.contentResolver.releasePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            }
        }
        return true
    }

    private fun resolveTreeDisplayName(treeUri: Uri, authority: String): String {
        try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
            context.contentResolver.query(
                docUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val name = cursor.getString(0)?.trim()
                    if (!name.isNullOrEmpty()) return name
                }
            }
            val cleanedDocId = docId.substringAfterLast(':').trim('/').substringAfterLast('/').trim()
            if (cleanedDocId.isNotEmpty()) return cleanedDocId
        } catch (_: Throwable) {}
        val seg = treeUri.lastPathSegment?.substringAfterLast(':')?.trim('/')?.substringAfterLast('/')
        if (!seg.isNullOrBlank()) return seg
        return authority.substringBefore('.').ifBlank { "saf" }
    }

    companion object {
        const val GUEST_ROOT = "/mnt/saf"
        private const val PREFS_NAME = "agy_saf_mounts"
        private const val KEY_MOUNTS_JSON = "mounts_json"
        private val VALID_ID_REGEX = Regex("^[a-z0-9][a-z0-9._-]{0,47}$")

        fun isValidMountId(id: String): Boolean = VALID_ID_REGEX.matches(id)

        fun isSafGuestPath(path: String): Boolean {
            val clean = path.trim()
            return clean == GUEST_ROOT || clean.startsWith("$GUEST_ROOT/")
        }

        /**
         * Splits a guest path under `/mnt/saf` into `(mountId, relativeSegments)`.
         * Returns `"" to emptyList()` for the virtual `/mnt/saf` root itself, or `null` if invalid.
         */
        fun splitSafGuestPath(guestPath: String): Pair<String, List<String>>? {
            val clean = guestPath.trim().trimEnd('/')
            if (clean == GUEST_ROOT) return "" to emptyList()
            if (!clean.startsWith("$GUEST_ROOT/")) return null
            val rel = clean.substring(GUEST_ROOT.length + 1)
            return splitRelativePath(rel)
        }

        /**
         * Splits a bridge-relative path (`""`, `"surfboard"`, or `"surfboard/a/b.conf"`) into
         * `(mountId, segments)`, rejecting traversal (`..`, `.`, empty segments, NUL).
         */
        fun splitRelativePath(relPath: String): Pair<String, List<String>>? {
            if (relPath.contains('\u0000') || relPath.contains('\\')) return null
            val clean = relPath.trim('/')
            if (clean.isEmpty()) return "" to emptyList()
            val parts = clean.split('/')
            if (parts.any { it.isEmpty() || it == "." || it == ".." }) return null
            val mountId = parts[0]
            if (!isValidMountId(mountId)) return null
            return mountId to parts.drop(1)
        }

        /**
         * Produces a stable, POSIX-safe ASCII mount slug (e.g. `surfboard`, `haven_home`,
         * `droiddeck`) deduplicated against [existingIds].
         */
        fun slugifyMountId(
            displayName: String,
            authority: String,
            existingIds: Set<String>,
        ): String {
            fun sanitizeAscii(raw: String): String {
                val sb = StringBuilder(raw.length)
                var prevSep = false
                for (ch in raw.lowercase(Locale.ROOT)) {
                    when {
                        ch in 'a'..'z' || ch in '0'..'9' -> {
                            sb.append(ch)
                            prevSep = false
                        }
                        ch == '-' || ch == '_' || ch == ' ' || ch == '.' -> {
                            if (sb.isNotEmpty() && !prevSep) {
                                sb.append('_')
                                prevSep = true
                            }
                        }
                    }
                    if (sb.length >= 36) break
                }
                return sb.toString().trim('_')
            }

            val fromName = sanitizeAscii(displayName)
            val fromAuthority = authority
                .split('.')
                .filter { it.isNotBlank() && it !in setOf("com", "org", "net", "io", "android", "documents", "provider", "fileprovider", "externalstorage") }
                .lastOrNull()
                ?.let(::sanitizeAscii)
                .orEmpty()

            val base = when {
                fromName.length >= 2 -> fromName
                fromAuthority.length >= 2 && fromName.isNotEmpty() -> "${fromAuthority}_$fromName"
                fromAuthority.length >= 2 -> fromAuthority
                else -> {
                    val digest = MessageDigest.getInstance("SHA-256")
                        .digest("$authority|$displayName".toByteArray(Charsets.UTF_8))
                    val hex = digest.take(4).joinToString("") { "%02x".format(it) }
                    "saf_$hex"
                }
            }.take(40)

            val cleanBase = if (isValidMountId(base)) base else "saf_dir"
            if (cleanBase !in existingIds) return cleanBase
            for (i in 2..999) {
                val candidate = "${cleanBase.take(42)}_$i"
                if (candidate !in existingIds) return candidate
            }
            return "${cleanBase.take(36)}_${System.currentTimeMillis() % 100000}"
        }
    }
}
