package io.github.kailian5922.agy_go.storage

import io.github.kailian5922.agy_go.runtime.AppineRuntime
import io.github.kailian5922.agy_go.runtime.GuestWorkspaceSetup
import io.github.kailian5922.agy_go.runtime.RuntimeBackend
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files

class SafAndDocumentsProviderTest {

    // ── AgyDocumentsProvider ──────────────────────────────────────────────────────────

    @Test
    fun documentsProviderParsesAndValidatesIds() {
        assertEquals("workspace" to "", AgyDocumentsProvider.parseDocumentId("workspace:"))
        assertEquals("home" to "a/b.txt", AgyDocumentsProvider.parseDocumentId("home:a/b.txt"))
        assertEquals("workspace:src/main.kt", AgyDocumentsProvider.buildDocumentId("workspace", "/src/main.kt/"))
        assertNull(AgyDocumentsProvider.parseDocumentId("unknown:foo"))
        assertNull(AgyDocumentsProvider.parseDocumentId("workspace:../secret"))
        assertNull(AgyDocumentsProvider.parseDocumentId("workspace:a\\b"))
        assertNull(AgyDocumentsProvider.parseDocumentId("no-colon"))

        assertTrue(AgyDocumentsProvider.isChildDocumentId("workspace:", "workspace:sub/file.txt"))
        assertTrue(AgyDocumentsProvider.isChildDocumentId("workspace:sub", "workspace:sub/file.txt"))
        assertFalse(AgyDocumentsProvider.isChildDocumentId("workspace:sub", "workspace:sub2/file.txt"))
        assertFalse(AgyDocumentsProvider.isChildDocumentId("workspace:", "home:workspace"))
    }

    @Test
    fun documentsProviderRejectsSymlinkEscapeAndDeletesSymlinkSafely() {
        val tmp = Files.createTempDirectory("agy-doc-provider-test").toFile()
        try {
            val root = File(tmp, "root").apply { mkdirs() }.canonicalFile
            val outside = File(tmp, "outside").apply { mkdirs() }.canonicalFile
            val outsideFile = File(outside, "keep.txt").apply { writeText("do-not-delete") }

            val insideFile = File(root, "ok.txt").apply { writeText("hello") }
            assertNotNull(AgyDocumentsProvider.resolveContainedFile(root, "ok.txt"))
            assertEquals(insideFile.canonicalFile, AgyDocumentsProvider.resolveContainedFile(root, "ok.txt")?.canonicalFile)
            assertNull(AgyDocumentsProvider.resolveContainedFile(root, "../outside/keep.txt"))

            // Symlink inside root pointing outside root must be rejected for read/write containment.
            val escapedLink = File(root, "escape_link")
            Files.createSymbolicLink(escapedLink.toPath(), outside.toPath())
            assertNull(AgyDocumentsProvider.resolveContainedFile(root, "escape_link"))
            assertNull(AgyDocumentsProvider.resolveContainedFile(root, "escape_link/keep.txt"))

            // Deleting a folder containing a symlink must unlink ONLY the symlink and never touch outsideFile!
            val folderWithLink = File(root, "dir_with_link").apply { mkdirs() }
            val nestedLink = File(folderWithLink, "phone_link")
            Files.createSymbolicLink(nestedLink.toPath(), outside.toPath())
            assertTrue(AgyDocumentsProvider.deleteRecursivelySafe(folderWithLink))
            assertFalse(folderWithLink.exists())
            assertTrue(outsideFile.isFile)
            assertEquals("do-not-delete", outsideFile.readText())
        } finally {
            tmp.deleteRecursively()
        }
    }

    @Test
    fun documentsProviderNameSanitizationDeduplicationAndMimeGuess() {
        assertEquals("notes.md", AgyDocumentsProvider.sanitizeDisplayName("  notes.md  "))
        assertNull(AgyDocumentsProvider.sanitizeDisplayName("../evil"))
        assertNull(AgyDocumentsProvider.sanitizeDisplayName("a/b"))
        assertNull(AgyDocumentsProvider.sanitizeDisplayName("."))

        val existing = setOf("notes.md", "notes (1).md")
        assertEquals("notes (2).md", AgyDocumentsProvider.deduplicateName("notes.md") { it in existing })
        assertEquals("fresh.txt", AgyDocumentsProvider.deduplicateName("fresh.txt") { it in existing })

        assertEquals("text/markdown", AgyDocumentsProvider.guessMimeType("README.md"))
        assertEquals("application/json", AgyDocumentsProvider.guessMimeType("config.json"))
        assertEquals("text/plain", AgyDocumentsProvider.guessMimeType("App.kt"))
        assertEquals("image/png", AgyDocumentsProvider.guessMimeType("shot.png"))
        assertEquals("application/octet-stream", AgyDocumentsProvider.guessMimeType("noext"))
    }

    // ── SafMountStore ─────────────────────────────────────────────────────────────────

    @Test
    fun safMountStoreSlugifiesAndSplitsPathsSafely() {
        assertEquals(
            "surfboard",
            SafMountStore.slugifyMountId("Surfboard", "com.getsurfboard.documents", emptySet()),
        )
        assertEquals(
            "surfboard_2",
            SafMountStore.slugifyMountId("Surfboard", "com.getsurfboard.documents", setOf("surfboard")),
        )
        assertEquals(
            "haven_home",
            SafMountStore.slugifyMountId("Haven Home", "com.haven.provider", emptySet()),
        )
        val chineseSlug = SafMountStore.slugifyMountId("我的目录", "com.example.droiddeck.documents", emptySet())
        assertEquals("droiddeck", chineseSlug)
        assertTrue(SafMountStore.isValidMountId(chineseSlug))

        assertEquals("" to emptyList<String>(), SafMountStore.splitSafGuestPath("/mnt/saf"))
        assertEquals(
            "surfboard" to listOf("profiles", "main.conf"),
            SafMountStore.splitSafGuestPath("/mnt/saf/surfboard/profiles/main.conf"),
        )
        assertNull(SafMountStore.splitSafGuestPath("/mnt/saf/../etc/passwd"))
        assertNull(SafMountStore.splitSafGuestPath("/storage/emulated/0"))
        assertNull(SafMountStore.splitRelativePath("BadUpperCase/file"))
    }

    // ── SafBridgeServer binary RPC round-trip ─────────────────────────────────────────

    @Test
    fun safBridgeServerEnforcesAuthAndServesFullBinaryRpcProtocol() {
        val root = Files.createTempDirectory("agy-saf-rpc-test").toFile()
        val backend = LocalTestSafBackend(root)
        val server = SafBridgeServer(backend, authToken = "test-secret-token-123456")
        try {
            val port = server.ensureStarted()
            assertTrue(port > 0)

            // 1. Wrong token rejected (ack == 1).
            Socket("127.0.0.1", port).use { bad ->
                val out = DataOutputStream(bad.getOutputStream())
                val inp = DataInputStream(bad.getInputStream())
                sendHandshake(out, "wrong-token")
                assertEquals(1, inp.readUnsignedByte())
            }

            // 2. Valid token accepted -> full CRUD + chunked upload + rename + unlink + statfs.
            Socket("127.0.0.1", port).use { sock ->
                val out = DataOutputStream(sock.getOutputStream())
                val inp = DataInputStream(sock.getInputStream())
                sendHandshake(out, "test-secret-token-123456")
                assertEquals(0, inp.readUnsignedByte())

                // MKDIR "surfboard"
                val (mkErr, _) = rpc(out, inp, SafBridgeServer.OP_MKDIR) { w ->
                    w.writeStr("")
                    w.writeStr("surfboard")
                }
                assertEquals(0, mkErr)

                // CREATE_FILE "surfboard/a.txt"
                val (crErr, _) = rpc(out, inp, SafBridgeServer.OP_CREATE_FILE) { w ->
                    w.writeStr("surfboard")
                    w.writeStr("a.txt")
                }
                assertEquals(0, crErr)

                // UPLOAD_BEGIN -> CHUNK x2 -> FINISH(commit=1)
                val (ubErr, ubBody) = rpc(out, inp, SafBridgeServer.OP_UPLOAD_BEGIN) { w ->
                    w.writeStr("surfboard/a.txt")
                }
                assertEquals(0, ubErr)
                val uploadId = ByteBuffer.wrap(ubBody).order(ByteOrder.LITTLE_ENDIAN).long

                val (uc1Err, _) = rpc(out, inp, SafBridgeServer.OP_UPLOAD_CHUNK) { w ->
                    w.writeLongLe(uploadId)
                    w.write("hello ".toByteArray())
                }
                assertEquals(0, uc1Err)
                val (uc2Err, _) = rpc(out, inp, SafBridgeServer.OP_UPLOAD_CHUNK) { w ->
                    w.writeLongLe(uploadId)
                    w.write("saf-bridge!".toByteArray())
                }
                assertEquals(0, uc2Err)
                val (ufErr, ufBody) = rpc(out, inp, SafBridgeServer.OP_UPLOAD_FINISH) { w ->
                    w.writeLongLe(uploadId)
                    w.write(1)
                }
                assertEquals(0, ufErr)
                assertEquals(28, ufBody.size)
                val sizeAfterUpload = ByteBuffer.wrap(ufBody).order(ByteOrder.LITTLE_ENDIAN).getLong(12)
                assertEquals(17L, sizeAfterUpload)

                // READ at offset 6, len 11 -> "saf-bridge!"
                val (rdErr, rdBody) = rpc(out, inp, SafBridgeServer.OP_READ) { w ->
                    w.writeStr("surfboard/a.txt")
                    w.writeLongLe(6L)
                    w.writeIntLe(11)
                }
                assertEquals(0, rdErr)
                assertArrayEquals("saf-bridge!".toByteArray(), rdBody)

                // TRUNCATE to 5 bytes -> "hello"
                val (trErr, _) = rpc(out, inp, SafBridgeServer.OP_TRUNCATE) { w ->
                    w.writeStr("surfboard/a.txt")
                    w.writeLongLe(5L)
                }
                assertEquals(0, trErr)
                assertEquals("hello", File(root, "surfboard/a.txt").readText())

                // RENAME a.txt -> b.txt
                val (rnErr, _) = rpc(out, inp, SafBridgeServer.OP_RENAME) { w ->
                    w.writeStr("surfboard")
                    w.writeStr("a.txt")
                    w.writeStr("surfboard")
                    w.writeStr("b.txt")
                    w.write(0)
                }
                assertEquals(0, rnErr)
                assertEquals("hello", File(root, "surfboard/b.txt").readText())

                // READDIR surfboard
                val (lsErr, lsBody) = rpc(out, inp, SafBridgeServer.OP_READDIR) { w ->
                    w.writeStr("surfboard")
                }
                assertEquals(0, lsErr)
                val lsBuf = ByteBuffer.wrap(lsBody).order(ByteOrder.LITTLE_ENDIAN)
                assertEquals(1, lsBuf.int)
                val nameLen = lsBuf.int
                val nameBytes = ByteArray(nameLen).also { lsBuf.get(it) }
                assertEquals("b.txt", String(nameBytes, Charsets.UTF_8))

                // STATFS
                val (sfErr, sfBody) = rpc(out, inp, SafBridgeServer.OP_STATFS) {}
                assertEquals(0, sfErr)
                assertEquals(24, sfBody.size)

                // UNLINK b.txt -> STAT returns ENOENT
                val (unErr, _) = rpc(out, inp, SafBridgeServer.OP_UNLINK) { w ->
                    w.writeStr("surfboard")
                    w.writeStr("b.txt")
                    w.write(0)
                }
                assertEquals(0, unErr)
                val (stErr, _) = rpc(out, inp, SafBridgeServer.OP_STAT) { w ->
                    w.writeStr("surfboard/b.txt")
                }
                assertEquals(AndroidSafFsBackend.ERRNO_ENOENT, stErr)
            }
        } finally {
            server.close()
            root.deleteRecursively()
        }
    }

    // ── AppineRuntime & GuestWorkspaceSetup SAF integration ───────────────────────────

    @Test
    fun appineRuntimeBuildsSafBindAndPreservesSafWorkdir() {
        val homeDir = File("/data/user/0/io.github.kailian5922.agy_go/files/home")
        val storeDir = File("/data/user/0/io.github.kailian5922.agy_go/files/appine/store")

        assertEquals(
            "/mnt/saf/surfboard/profiles",
            AppineRuntime.resolveGuestWorkdir(
                requestedDir = "/mnt/saf/surfboard/profiles/",
                homeDir = homeDir,
                phoneStorageMounted = false,
            ),
        )
        assertEquals(
            "/root/workspace",
            AppineRuntime.resolveGuestWorkdir(
                requestedDir = "/mnt/saf/../etc",
                homeDir = homeDir,
                phoneStorageMounted = false,
            ),
        )

        val cmd = AppineRuntime.buildCommand(
            runnerExe = "/app/lib/arm64/libappine_run.so",
            storeDir = storeDir,
            homeDir = homeDir,
            guestWorkDir = "/mnt/saf/surfboard",
            extraWorkspaceBinds = listOf("/mnt/saf/surfboard", "/data/local/custom"),
            safBridgePort = 41234,
            guestArgs = listOf("/usr/local/bin/agy", "acp"),
            existsCheck = { true },
        )

        val safBindIdx = cmd.indexOf("--saf-bind")
        assertTrue("expected --saf-bind in $cmd", safBindIdx >= 0)
        assertEquals("127.0.0.1:41234:/mnt/saf", cmd[safBindIdx + 1])
        assertTrue("expected AGY_SAF_ROOT env in $cmd", cmd.contains("AGY_SAF_ROOT=/mnt/saf"))
        assertFalse(
            "SAF paths must never appear in regular host --bind",
            cmd.any { it.contains("/mnt/saf/surfboard:/mnt/saf/surfboard") },
        )
        assertTrue(
            "non-SAF custom bind should remain",
            cmd.contains("/data/local/custom:/data/local/custom"),
        )
    }

    @Test
    fun guestWorkspaceSetupDocumentsAppineSafMounts() {
        val tmp = Files.createTempDirectory("agy-guest-setup-saf").toFile()
        try {
            val home = File(tmp, "home").apply { mkdirs() }
            val ws = File(home, "workspace").apply { mkdirs() }
            val mounts = listOf(
                SafMountStore.SafMount(
                    id = "surfboard",
                    treeUri = "content://com.getsurfboard.documents/tree/primary",
                    displayName = "Surfboard",
                    authority = "com.getsurfboard.documents",
                    readOnly = false,
                    createdAtMs = 1L,
                ),
            )
            GuestWorkspaceSetup.writeInstructions(
                homeDir = home,
                workspaceDir = ws,
                backend = RuntimeBackend.APPINE,
                phoneStorageMounted = false,
                phoneControlEnabled = false,
                safMounts = mounts,
            )
            val geminiMd = File(home, ".gemini/GEMINI.md").readText()
            assertTrue(geminiMd.contains("/mnt/saf/surfboard"))
            assertTrue(geminiMd.contains("Surfboard"))
        } finally {
            tmp.deleteRecursively()
        }
    }

    // ── Local filesystem SafFsBackend & wire helpers for JVM tests ────────────────────

    private class LocalTestSafBackend(private val root: File) : SafFsBackend {
        private fun resolve(rel: String): File {
            val clean = rel.trim('/')
            return if (clean.isEmpty()) root else File(root, clean)
        }

        private fun statFile(f: File, rel: String): SafFsBackend.EntryStat {
            if (!f.exists()) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_ENOENT)
            val mode = if (f.isDirectory) (AndroidSafFsBackend.S_IFDIR or 0x1ed) else (AndroidSafFsBackend.S_IFREG or 0x1a4)
            return SafFsBackend.EntryStat(
                ino = AndroidSafFsBackend.stableIno("test", rel),
                mode = mode,
                size = if (f.isDirectory) 0L else f.length(),
                mtimeMs = f.lastModified(),
            )
        }

        override fun stat(relPath: String): SafFsBackend.EntryStat = statFile(resolve(relPath), relPath)

        override fun readdir(relPath: String): List<SafFsBackend.DirChild> {
            val dir = resolve(relPath)
            if (!dir.isDirectory) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_ENOTDIR)
            return dir.listFiles().orEmpty().sortedBy { it.name }.map { f ->
                val childRel = if (relPath.isEmpty()) f.name else "$relPath/${f.name}"
                SafFsBackend.DirChild(f.name, statFile(f, childRel))
            }
        }

        override fun read(relPath: String, offset: Long, size: Int): ByteArray {
            val f = resolve(relPath)
            if (!f.isFile) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_ENOENT)
            val all = f.readBytes()
            val start = offset.toInt().coerceAtMost(all.size)
            val end = (start + size).coerceAtMost(all.size)
            return all.copyOfRange(start, end)
        }

        override fun createFile(parentRelPath: String, name: String): SafFsBackend.EntryStat {
            val rel = if (parentRelPath.isEmpty()) name else "$parentRelPath/$name"
            val f = resolve(rel)
            if (!f.exists()) f.createNewFile()
            return statFile(f, rel)
        }

        override fun mkdir(parentRelPath: String, name: String): SafFsBackend.EntryStat {
            val rel = if (parentRelPath.isEmpty()) name else "$parentRelPath/$name"
            val f = resolve(rel)
            if (!f.mkdir()) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EEXIST)
            return statFile(f, rel)
        }

        override fun unlink(parentRelPath: String, name: String, isRmdir: Boolean) {
            val rel = if (parentRelPath.isEmpty()) name else "$parentRelPath/$name"
            val f = resolve(rel)
            if (!f.exists()) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_ENOENT)
            if (!f.delete()) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_ENOTEMPTY)
        }

        override fun rename(
            oldParentRel: String,
            oldName: String,
            newParentRel: String,
            newName: String,
            noReplace: Boolean,
        ) {
            val src = resolve(if (oldParentRel.isEmpty()) oldName else "$oldParentRel/$oldName")
            val dst = resolve(if (newParentRel.isEmpty()) newName else "$newParentRel/$newName")
            if (noReplace && dst.exists()) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EEXIST)
            if (!src.renameTo(dst)) throw SafFsBackend.SafErrnoException(AndroidSafFsBackend.ERRNO_EIO)
        }

        override fun truncate(relPath: String, newSize: Long): SafFsBackend.EntryStat {
            val f = resolve(relPath)
            val cur = f.readBytes()
            val next = cur.copyOf(newSize.toInt())
            f.writeBytes(next)
            return statFile(f, relPath)
        }

        override fun beginUpload(relPath: String): SafFsBackend.UploadSession {
            val f = resolve(relPath)
            val buf = ByteArrayOutputStream()
            return object : SafFsBackend.UploadSession {
                override fun write(chunk: ByteArray) = buf.write(chunk)
                override fun commit(): SafFsBackend.EntryStat {
                    f.writeBytes(buf.toByteArray())
                    return statFile(f, relPath)
                }
                override fun abort() {}
                override fun close() {}
            }
        }

        override fun statfs(): Triple<Long, Long, Long> = Triple(1024L, 512L, 512L)
    }

    private fun sendHandshake(out: DataOutputStream, token: String) {
        val tok = token.toByteArray(Charsets.UTF_8)
        out.write(SafBridgeServer.MAGIC)
        out.write(SafBridgeServer.PROTOCOL_VERSION)
        out.write(tok.size and 0xff)
        out.write((tok.size ushr 8) and 0xff)
        out.write(tok)
        out.flush()
    }

    private fun ByteArrayOutputStream.writeIntLe(v: Int) {
        write(v and 0xff)
        write((v ushr 8) and 0xff)
        write((v ushr 16) and 0xff)
        write((v ushr 24) and 0xff)
    }

    private fun ByteArrayOutputStream.writeLongLe(v: Long) {
        val b = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(v).array()
        write(b)
    }

    private fun ByteArrayOutputStream.writeStr(s: String) {
        val bytes = s.toByteArray(Charsets.UTF_8)
        writeIntLe(bytes.size)
        write(bytes)
    }

    private fun rpc(
        out: DataOutputStream,
        inp: DataInputStream,
        op: Int,
        build: (ByteArrayOutputStream) -> Unit,
    ): Pair<Int, ByteArray> {
        val payload = ByteArrayOutputStream().apply(build).toByteArray()
        out.write(op)
        val lenBuf = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(payload.size).array()
        out.write(lenBuf)
        if (payload.isNotEmpty()) out.write(payload)
        out.flush()

        val respHdr = ByteArray(8)
        inp.readFully(respHdr)
        val bb = ByteBuffer.wrap(respHdr).order(ByteOrder.LITTLE_ENDIAN)
        val errno = bb.int
        val respLen = bb.int
        val body = ByteArray(respLen)
        if (respLen > 0) inp.readFully(body)
        return errno to body
    }
}
