package io.github.kailian5922.agy_go.runtime

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Discovers and safely deletes empty `Untitled Conversation` sessions from on-device Antigravity
 * CLI storage using the official `agy conversations list` / `agy conversations clean -y <ids...>`
 * subcommands together with full on-disk index cleanup across BOTH `~/.gemini/antigravity-cli`
 * and `~/.gemini/antigravity`:
 *  - `conversations/<id>.db` (+ `-wal`, `-shm`) and `conversations/<id>.pb`
 *  - `brain/<id>/`, `annotations/<id>.pbtxt`, `presence/<id>.lock`
 *  - `cache/conversation_metadata.json`
 *  - `jetbox_summaries_proto.pb` and `agyhub_summaries_proto.pb` (#1984 residual proto maps)
 *  - `conversation_summaries.db` (SQLite summary index used by CLI & Remote Control Web UI)
 */
object ConversationCleaner {

    private val SAFE_ID_REGEX = Regex("^[A-Za-z0-9_-]{8,128}$")
    private val CLI_LIST_ROW_REGEX = Regex(
        "^([A-Za-z0-9_-]{8,128})\\s+(\\d+(?:\\.\\d+)?\\s*(?:B|KB|KiB|MB|MiB|GB|GiB))\\s+(\\d{4}-\\d{2}-\\d{2}\\s+\\d{2}:\\d{2}(?::\\d{2})?)\\s+(active|idle)\\s*(.*)$",
        RegexOption.IGNORE_CASE,
    )
    private const val MAX_EMPTY_LEGACY_PB_BYTES = 4096L
    // A freshly opened `session/new` draft where the client applied preferred model / thinking effort
    // via `session/setConfigOption` can record 1-3 metadata-only steps (`USER_SETTINGS_CHANGE` /
    // `CONVERSATION_HISTORY`) without any user prompt or turn execution (`executor_metadata`,
    // `last_user_input_time`, `PLANNER_RESPONSE`, or transcript turns).
    private const val MAX_EMPTY_CONFIG_STEPS = 4

    data class CleanResult(
        val requested: Int,
        val cleanedIds: List<String>,
        val skippedNonEmpty: Int,
        val cliExitCode: Int,
        val output: String,
    )

    data class ScanResult(
        val emptyIds: List<String>,
        val totalDiscovered: Int,
        val skippedNonEmpty: Int,
    )

    internal data class CliListedConversation(
        val id: String,
        val sizeBytes: Long,
        val active: Boolean,
        val title: String,
    )

    internal data class SummaryRecord(
        val title: String? = null,
        val stepCount: Int? = null,
        val parentConversationId: String? = null,
        val hasUserInput: Boolean = false,
    )

    fun scanEmptyConversations(
        context: Context,
        installer: AgyInstaller,
        authConfig: AgyAuthHelper.AuthConfig,
        useProot: Boolean,
        excludeIds: Set<String> = emptySet(),
        knownNonEmptyIds: Set<String> = emptySet(),
        extraCandidateIds: Set<String> = emptySet(),
        useDroidspaces: Boolean = false,
        droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(),
    ): ScanResult {
        val cliDataDirs = dataDirsFor(installer.homeDir)
        val canRunCli = useDroidspaces || canRunCli(installer, useProot)
        val cliListed = if (canRunCli) {
            runCliList(context, installer, authConfig, useProot, useDroidspaces, droidspacesConfig)
        } else {
            emptyList()
        }
        val sqliteSummaries = HashMap<String, SummaryRecord>()
        for (dir in cliDataDirs) {
            val rows = readSummariesSqliteDb(File(dir, "conversation_summaries.db"))
            for ((id, rec) in rows) {
                sqliteSummaries[id] = mergeSummaryRecord(sqliteSummaries[id], rec)
            }
        }
        return discoverEmptyIds(
            dataDirs = cliDataDirs,
            cliListed = cliListed,
            sqliteSummaries = sqliteSummaries,
            excludeIds = excludeIds,
            knownNonEmptyIds = knownNonEmptyIds,
            extraCandidateIds = extraCandidateIds,
            sqliteContentChecker = { dbFile -> hasSqliteConversationContent(dbFile) },
        )
    }

    fun clean(
        context: Context,
        installer: AgyInstaller,
        authConfig: AgyAuthHelper.AuthConfig,
        useProot: Boolean,
        sessionIds: List<String>,
        onlyEmpty: Boolean,
        useDroidspaces: Boolean = false,
        droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(),
    ): CleanResult {
        val validIds = sessionIds
            .map { it.trim() }
            .filter { SAFE_ID_REGEX.matches(it) }
            .distinct()
        if (validIds.isEmpty()) {
            return CleanResult(
                requested = 0,
                cleanedIds = emptyList(),
                skippedNonEmpty = 0,
                cliExitCode = 0,
                output = "",
            )
        }

        val cliDataDirs = dataDirsFor(installer.homeDir)
        val targetIds = if (onlyEmpty) {
            val summaries = collectAllSummaries(cliDataDirs)
            validIds.filter { id ->
                isSafeEmptyConversation(
                    dataDirs = cliDataDirs,
                    id = id,
                    summary = summaries[id],
                    cliEntry = null,
                    sqliteContentChecker = { dbFile -> hasSqliteConversationContent(dbFile) },
                )
            }
        } else {
            validIds
        }
        val skipped = validIds.size - targetIds.size
        if (targetIds.isEmpty()) {
            return CleanResult(
                requested = validIds.size,
                cleanedIds = emptyList(),
                skippedNonEmpty = skipped,
                cliExitCode = 0,
                output = "",
            )
        }

        // Run official `agy conversations clean -y <ids...>` in bounded batches.
        var lastExit = 0
        val outBuf = StringBuilder()
        val cliReady = useDroidspaces || canRunCli(installer, useProot)
        if (cliReady) {
            for (batch in targetIds.chunked(40)) {
                val (code, out) = runCliCleanBatch(
                    context = context,
                    installer = installer,
                    authConfig = authConfig,
                    useProot = useProot,
                    ids = batch,
                    useDroidspaces = useDroidspaces,
                    droidspacesConfig = droidspacesConfig,
                )
                lastExit = code
                if (out.isNotBlank()) {
                    if (outBuf.isNotEmpty()) outBuf.append('\n')
                    outBuf.append(out.trim())
                }
            }
        }

        // Clean up #1984 / #1479 leftovers across brain/, conversations/, metadata JSON,
        // summary proto maps, and SQLite conversation_summaries.db so cleaned sessions never
        // resurrect in the official Web UI or after restart.
        val targetSet = targetIds.toSet()
        for (dataDir in cliDataDirs) {
            for (id in targetIds) {
                runCatching { File(dataDir, "brain/$id").deleteRecursively() }
                runCatching { File(dataDir, "annotations/$id.pbtxt").delete() }
                runCatching { File(dataDir, "presence/$id.lock").delete() }
                // Remove residual DB/WAL/SHM/JOURNAL/PB files if CLI skipped orphans or lacked `clean`.
                runCatching { File(dataDir, "conversations/$id.db").delete() }
                runCatching { File(dataDir, "conversations/$id.db-wal").delete() }
                runCatching { File(dataDir, "conversations/$id.db-shm").delete() }
                runCatching { File(dataDir, "conversations/$id.db-journal").delete() }
                runCatching { File(dataDir, "conversations/$id.pb").delete() }
                runCatching { File(dataDir, "conversations_precompact/$id.db").delete() }
            }
            pruneMetadataJson(File(dataDir, "cache/conversation_metadata.json"), targetSet)
            pruneSummaryProtoMap(File(dataDir, "jetbox_summaries_proto.pb"), targetSet)
            pruneSummaryProtoMap(File(dataDir, "agyhub_summaries_proto.pb"), targetSet)
            pruneSummariesSqliteDb(File(dataDir, "conversation_summaries.db"), targetSet)
        }

        return CleanResult(
            requested = validIds.size,
            cleanedIds = targetIds,
            skippedNonEmpty = skipped,
            cliExitCode = lastExit,
            output = outBuf.toString(),
        )
    }

    internal fun dataDirsFor(homeDir: File): List<File> = listOf(
        File(homeDir, ".gemini/antigravity-cli"),
        File(homeDir, ".gemini/antigravity"),
    ).filter { it.isDirectory }

    private fun canRunCli(installer: AgyInstaller, useProot: Boolean): Boolean =
        if (useProot) {
            installer.isProotAvailable()
        } else {
            installer.agyBinary.exists() && installer.agyBinary.canExecute()
        }

    internal fun isUntitledTitle(raw: String?): Boolean {
        val clean = raw?.trim() ?: return true
        if (clean.isEmpty()) return true
        val lower = clean.lowercase()
        return lower == "untitled conversation" ||
            lower == "(untitled)" ||
            lower == "untitled" ||
            clean == "新对话"
    }

    internal fun discoverEmptyIds(
        dataDirs: List<File>,
        cliListed: List<CliListedConversation> = emptyList(),
        sqliteSummaries: Map<String, SummaryRecord> = emptyMap(),
        excludeIds: Set<String> = emptySet(),
        knownNonEmptyIds: Set<String> = emptySet(),
        extraCandidateIds: Set<String> = emptySet(),
        sqliteContentChecker: (File) -> Boolean = { false },
    ): ScanResult {
        val allSummaries = LinkedHashMap<String, SummaryRecord>()
        for ((id, rec) in sqliteSummaries) {
            if (SAFE_ID_REGEX.matches(id)) {
                allSummaries[id] = mergeSummaryRecord(allSummaries[id], rec)
            }
        }
        val fileSummaries = collectFileSummaries(dataDirs)
        for ((id, rec) in fileSummaries) {
            allSummaries[id] = mergeSummaryRecord(allSummaries[id], rec)
        }

        val cliById = LinkedHashMap<String, CliListedConversation>()
        for (item in cliListed) {
            if (SAFE_ID_REGEX.matches(item.id)) {
                cliById[item.id] = item
            }
        }

        val allIds = LinkedHashSet<String>()
        allIds.addAll(allSummaries.keys)
        allIds.addAll(cliById.keys)
        for (dir in dataDirs) {
            File(dir, "conversations").listFiles()?.forEach { f ->
                if (!f.isFile) return@forEach
                val id = when {
                    f.name.endsWith(".db") -> f.name.removeSuffix(".db")
                    f.name.endsWith(".pb") -> f.name.removeSuffix(".pb")
                    else -> null
                }
                if (id != null && SAFE_ID_REGEX.matches(id)) {
                    allIds.add(id)
                }
            }
            File(dir, "brain").listFiles()?.forEach { f ->
                if (f.isDirectory && SAFE_ID_REGEX.matches(f.name)) {
                    allIds.add(f.name)
                }
            }
        }
        for (id in extraCandidateIds) {
            val trimmed = id.trim()
            if (SAFE_ID_REGEX.matches(trimmed)) {
                allIds.add(trimmed)
            }
        }

        val emptyIds = ArrayList<String>()
        var skippedNonEmpty = 0
        for (id in allIds) {
            if (id in excludeIds || id in knownNonEmptyIds) {
                skippedNonEmpty++
                continue
            }
            val safe = isSafeEmptyConversation(
                dataDirs = dataDirs,
                id = id,
                summary = allSummaries[id],
                cliEntry = cliById[id],
                sqliteContentChecker = sqliteContentChecker,
            )
            if (safe) {
                emptyIds.add(id)
            } else {
                skippedNonEmpty++
            }
        }
        return ScanResult(
            emptyIds = emptyIds,
            totalDiscovered = allIds.size,
            skippedNonEmpty = skippedNonEmpty,
        )
    }

    internal fun isSafeEmptyConversation(
        dataDirs: List<File>,
        id: String,
        summary: SummaryRecord?,
        cliEntry: CliListedConversation?,
        sqliteContentChecker: (File) -> Boolean = { false },
    ): Boolean {
        if (cliEntry != null) {
            if (cliEntry.active) return false
            if (!isUntitledTitle(cliEntry.title)) return false
        }
        if (summary != null) {
            if (!summary.parentConversationId.isNullOrBlank()) return false
            if (!isUntitledTitle(summary.title)) return false
            if (summary.hasUserInput) return false
            if ((summary.stepCount ?: 0) > MAX_EMPTY_CONFIG_STEPS) return false
        }
        if (!isSafeEmptyOnDisk(dataDirs, id)) return false
        for (dir in dataDirs) {
            val dbFile = File(dir, "conversations/$id.db")
            if (dbFile.isFile && sqliteContentChecker(dbFile)) {
                return false
            }
            val pbFile = File(dir, "conversations/$id.pb")
            if (pbFile.isFile && !dbFile.isFile && pbFile.length() > MAX_EMPTY_LEGACY_PB_BYTES) {
                return false
            }
        }
        return true
    }

    /**
     * Conservative on-disk guard: returns false if any real transcript turn, step output,
     * message artifact, or user-visible artifact exists under `brain/<id>/`, preventing
     * accidental deletion of a conversation that actually contains user/agent messages.
     */
    internal fun isSafeEmptyOnDisk(dataDirs: List<File>, id: String): Boolean {
        for (dataDir in dataDirs) {
            val brain = File(dataDir, "brain/$id")
            if (!brain.isDirectory) continue
            val transcript = File(brain, ".system_generated/logs/transcript.jsonl")
            if (transcriptHasRealMessages(transcript)) return false
            val fullTranscript = File(brain, ".system_generated/logs/transcript_full.jsonl")
            if (transcriptHasRealMessages(fullTranscript)) return false
            val stepsDir = File(brain, ".system_generated/steps")
            if (stepsDir.isDirectory && (stepsDir.list()?.isNotEmpty() == true)) return false
            val messagesDir = File(brain, ".system_generated/messages")
            if (messagesDir.isDirectory && (messagesDir.list()?.isNotEmpty() == true)) return false
            // Protect any non-hidden user artifacts directly in brain/<id>/ (e.g. plan/walkthrough .md).
            val visibleEntries = brain.listFiles()?.filter { entry ->
                !entry.name.startsWith(".") &&
                    entry.name != "scratch" &&
                    (entry.isFile || (entry.isDirectory && entry.list()?.isNotEmpty() == true))
            }.orEmpty()
            if (visibleEntries.isNotEmpty()) return false
        }
        return true
    }

    internal fun transcriptHasRealMessages(file: File): Boolean {
        if (!file.isFile || file.length() <= 2L) return false
        return try {
            var hasRealTurn = false
            file.bufferedReader(Charsets.UTF_8).useLines { lines ->
                for (raw in lines) {
                    val line = raw.trim()
                    if (line.isEmpty()) continue
                    val json = try {
                        JSONObject(line)
                    } catch (_: Throwable) {
                        // Unparseable non-empty line -> conservatively protect.
                        hasRealTurn = true
                        break
                    }
                    val type = json.optString("type", "").uppercase()
                    if (type == "USER_SETTINGS_CHANGE" ||
                        type == "CONVERSATION_HISTORY" ||
                        type == "CORTEX_STEP_TYPE_CONVERSATION_HISTORY"
                    ) {
                        continue
                    }
                    hasRealTurn = true
                    break
                }
            }
            hasRealTurn
        } catch (_: Throwable) {
            true
        }
    }

    internal fun parseCliConversationsList(output: String): List<CliListedConversation> {
        if (output.isBlank()) return emptyList()
        val result = ArrayList<CliListedConversation>()
        for (rawLine in output.lineSequence()) {
            val line = rawLine.trim()
            if (line.isEmpty()) continue
            val match = CLI_LIST_ROW_REGEX.matchEntire(line) ?: continue
            val id = match.groupValues[1].trim()
            val sizeBytes = parseHumanSizeBytes(match.groupValues[2])
            val status = match.groupValues[4].lowercase()
            val title = match.groupValues[5].trim()
            result.add(
                CliListedConversation(
                    id = id,
                    sizeBytes = sizeBytes,
                    active = status == "active",
                    title = title,
                ),
            )
        }
        return result
    }

    private fun parseHumanSizeBytes(raw: String): Long {
        val m = Regex("^(\\d+(?:\\.\\d+)?)\\s*([A-Za-z]+)$").matchEntire(raw.trim()) ?: return 0L
        val num = m.groupValues[1].toDoubleOrNull() ?: return 0L
        val mult = when (m.groupValues[2].uppercase()) {
            "B" -> 1.0
            "KB", "KIB" -> 1024.0
            "MB", "MIB" -> 1024.0 * 1024.0
            "GB", "GIB" -> 1024.0 * 1024.0 * 1024.0
            else -> 1.0
        }
        return (num * mult).toLong()
    }

    private fun collectAllSummaries(dataDirs: List<File>): Map<String, SummaryRecord> {
        val out = collectFileSummaries(dataDirs).toMutableMap()
        for (dir in dataDirs) {
            for ((id, rec) in readSummariesSqliteDb(File(dir, "conversation_summaries.db"))) {
                out[id] = mergeSummaryRecord(out[id], rec)
            }
        }
        return out
    }

    private fun collectFileSummaries(dataDirs: List<File>): Map<String, SummaryRecord> {
        val out = LinkedHashMap<String, SummaryRecord>()
        for (dir in dataDirs) {
            for ((id, rec) in readMetadataJsonEntries(File(dir, "cache/conversation_metadata.json"))) {
                out[id] = mergeSummaryRecord(out[id], rec)
            }
            for (protoName in listOf("jetbox_summaries_proto.pb", "agyhub_summaries_proto.pb")) {
                val f = File(dir, protoName)
                if (!f.isFile) continue
                val bytes = runCatching { f.readBytes() }.getOrNull() ?: continue
                for ((id, rec) in extractSummaryProtoEntries(bytes)) {
                    out[id] = mergeSummaryRecord(out[id], rec)
                }
            }
        }
        return out
    }

    private fun mergeSummaryRecord(a: SummaryRecord?, b: SummaryRecord): SummaryRecord {
        if (a == null) return b
        val bestTitle = when {
            !isUntitledTitle(a.title) -> a.title
            !isUntitledTitle(b.title) -> b.title
            !a.title.isNullOrBlank() -> a.title
            else -> b.title
        }
        val bestSteps = listOfNotNull(a.stepCount, b.stepCount).maxOrNull()
        val bestParent = a.parentConversationId?.takeIf { it.isNotBlank() }
            ?: b.parentConversationId?.takeIf { it.isNotBlank() }
        return SummaryRecord(
            title = bestTitle,
            stepCount = bestSteps,
            parentConversationId = bestParent,
            hasUserInput = a.hasUserInput || b.hasUserInput,
        )
    }

    internal fun readMetadataJsonEntries(file: File): Map<String, SummaryRecord> {
        if (!file.isFile) return emptyMap()
        return try {
            val json = JSONObject(file.readText(Charsets.UTF_8))
            val out = LinkedHashMap<String, SummaryRecord>()
            val keys = json.keys()
            while (keys.hasNext()) {
                val id = keys.next()
                if (!SAFE_ID_REGEX.matches(id)) continue
                val entry = json.optJSONObject(id)
                val title = entry?.let {
                    it.optString("title", "").takeIf { s -> s.isNotBlank() }
                        ?: it.optString("summary", "").takeIf { s -> s.isNotBlank() }
                        ?: it.optString("name", "").takeIf { s -> s.isNotBlank() }
                }
                val steps = entry?.let {
                    when {
                        it.has("stepCount") -> it.optInt("stepCount", 0)
                        it.has("step_count") -> it.optInt("step_count", 0)
                        it.has("messageCount") -> it.optInt("messageCount", 0)
                        it.has("turnCount") -> it.optInt("turnCount", 0)
                        else -> null
                    }
                }
                val parent = entry?.optString("parentConversationId", "")?.takeIf { it.isNotBlank() }
                    ?: entry?.optString("parent_conversation_id", "")?.takeIf { it.isNotBlank() }
                val hasInput = entry?.let {
                    it.optString("lastUserInputTime", "").isNotBlank() ||
                        it.optString("last_user_input_time", "").isNotBlank() ||
                        it.optInt("messageCount", 0) > 0 ||
                        it.optInt("turnCount", 0) > 0
                } ?: false
                out[id] = SummaryRecord(
                    title = title,
                    stepCount = steps,
                    parentConversationId = parent,
                    hasUserInput = hasInput,
                )
            }
            out
        } catch (_: Throwable) {
            emptyMap()
        }
    }

    /**
     * Reads all `(conversationId -> SummaryRecord)` entries from a protobuf summary map file
     * (`jetbox_summaries_proto.pb` / `agyhub_summaries_proto.pb`) where top-level field 1 is
     * `map<string, CascadeTrajectorySummary>` (inner field 1 = key, inner field 2 = summary proto
     * whose field 1 = `summary` title string, field 2 = `step_count` varint, and
     * field 10 = `last_user_input_time` Timestamp).
     */
    internal fun extractSummaryProtoEntries(raw: ByteArray): Map<String, SummaryRecord> {
        if (raw.isEmpty()) return emptyMap()
        val out = LinkedHashMap<String, SummaryRecord>()
        var pos = 0
        while (pos < raw.size) {
            val tagPair = readVarint(raw, pos) ?: return out
            val tag = tagPair.first
            pos = tagPair.second
            val fieldNumber = (tag ushr 3).toInt()
            val wireType = (tag and 0x07L).toInt()
            when (wireType) {
                0 -> pos = readVarint(raw, pos)?.second ?: return out
                1 -> {
                    if (pos + 8 > raw.size) return out
                    pos += 8
                }
                2 -> {
                    val lenPair = readVarint(raw, pos) ?: return out
                    val len = lenPair.first
                    if (len < 0L || len > Int.MAX_VALUE) return out
                    val bodyStart = lenPair.second
                    val bodyEnd = bodyStart + len.toInt()
                    if (bodyEnd < bodyStart || bodyEnd > raw.size) return out
                    if (fieldNumber == 1) {
                        val parsed = parseMapEntrySummary(raw, bodyStart, bodyEnd)
                        if (parsed != null && SAFE_ID_REGEX.matches(parsed.first)) {
                            out[parsed.first] = parsed.second
                        }
                    }
                    pos = bodyEnd
                }
                5 -> {
                    if (pos + 4 > raw.size) return out
                    pos += 4
                }
                else -> return out
            }
        }
        return out
    }

    private fun parseMapEntrySummary(buf: ByteArray, start: Int, end: Int): Pair<String, SummaryRecord>? {
        var key: String? = null
        var valueStart = -1
        var valueEnd = -1
        var pos = start
        while (pos < end) {
            val tagPair = readVarint(buf, pos, end) ?: return null
            val tag = tagPair.first
            pos = tagPair.second
            val fieldNumber = (tag ushr 3).toInt()
            val wireType = (tag and 0x07L).toInt()
            when (wireType) {
                0 -> pos = readVarint(buf, pos, end)?.second ?: return null
                1 -> {
                    if (pos + 8 > end) return null
                    pos += 8
                }
                2 -> {
                    val lenPair = readVarint(buf, pos, end) ?: return null
                    val len = lenPair.first
                    if (len < 0L || len > Int.MAX_VALUE) return null
                    val s = lenPair.second
                    val e = s + len.toInt()
                    if (e < s || e > end) return null
                    if (fieldNumber == 1) {
                        key = String(buf, s, len.toInt(), Charsets.UTF_8)
                    } else if (fieldNumber == 2) {
                        valueStart = s
                        valueEnd = e
                    }
                    pos = e
                }
                5 -> {
                    if (pos + 4 > end) return null
                    pos += 4
                }
                else -> return null
            }
        }
        val cleanKey = key ?: return null
        val rec = if (valueStart in 0..valueEnd) {
            parseTrajectorySummaryFields(buf, valueStart, valueEnd)
        } else {
            SummaryRecord()
        }
        return cleanKey to rec
    }

    private fun parseTrajectorySummaryFields(buf: ByteArray, start: Int, end: Int): SummaryRecord {
        var title: String? = null
        var stepCount: Int? = null
        var hasUserInput = false
        var pos = start
        while (pos < end) {
            val tagPair = readVarint(buf, pos, end) ?: break
            val tag = tagPair.first
            pos = tagPair.second
            val fieldNumber = (tag ushr 3).toInt()
            val wireType = (tag and 0x07L).toInt()
            when (wireType) {
                0 -> {
                    val v = readVarint(buf, pos, end) ?: break
                    if (fieldNumber == 2 && v.first in 0L..Int.MAX_VALUE.toLong()) {
                        stepCount = v.first.toInt()
                    }
                    pos = v.second
                }
                1 -> {
                    if (pos + 8 > end) break
                    pos += 8
                }
                2 -> {
                    val lenPair = readVarint(buf, pos, end) ?: break
                    val len = lenPair.first
                    if (len < 0L || len > Int.MAX_VALUE) break
                    val s = lenPair.second
                    val e = s + len.toInt()
                    if (e < s || e > end) break
                    if (fieldNumber == 1) {
                        title = String(buf, s, len.toInt(), Charsets.UTF_8)
                    } else if (fieldNumber == 10 && len > 0L) {
                        // CascadeTrajectorySummary.last_user_input_time (google.protobuf.Timestamp)
                        hasUserInput = true
                    }
                    pos = e
                }
                5 -> {
                    if (pos + 4 > end) break
                    pos += 4
                }
                else -> break
            }
        }
        return SummaryRecord(title = title, stepCount = stepCount, hasUserInput = hasUserInput)
    }

    private fun readSummariesSqliteDb(dbFile: File): Map<String, SummaryRecord> {
        if (!dbFile.isFile) return emptyMap()
        val db = try {
            SQLiteDatabase.openDatabase(
                dbFile.absolutePath,
                null,
                SQLiteDatabase.OPEN_READONLY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            )
        } catch (_: Throwable) {
            return emptyMap()
        } ?: return emptyMap()

        val out = LinkedHashMap<String, SummaryRecord>()
        try {
            val cols = HashSet<String>()
            db.rawQuery("PRAGMA table_info(conversation_summaries)", null).use { c ->
                val nameIdx = c.getColumnIndex("name")
                while (c.moveToNext()) {
                    if (nameIdx >= 0) {
                        val name = c.getString(nameIdx)?.lowercase()
                        if (!name.isNullOrBlank()) cols.add(name)
                    }
                }
            }
            if ("id" !in cols) return emptyMap()
            val titleCol = when {
                "title" in cols -> "title"
                "summary" in cols -> "summary"
                "name" in cols -> "name"
                else -> null
            }
            val parentCol = if ("parent_conversation_id" in cols) "parent_conversation_id" else null
            val stepCol = if ("step_count" in cols) "step_count" else null

            val selectCols = buildList {
                add("id")
                if (titleCol != null) add(titleCol)
                if (parentCol != null) add(parentCol)
                if (stepCol != null) add(stepCol)
            }
            db.rawQuery("SELECT ${selectCols.joinToString(", ")} FROM conversation_summaries", null).use { c ->
                while (c.moveToNext()) {
                    val id = c.getString(0)?.trim() ?: continue
                    if (!SAFE_ID_REGEX.matches(id)) continue
                    var idx = 1
                    val title = if (titleCol != null) c.getString(idx++) else null
                    val parent = if (parentCol != null) c.getString(idx++) else null
                    val steps = if (stepCol != null && !c.isNull(idx)) c.getInt(idx) else null
                    out[id] = SummaryRecord(
                        title = title,
                        stepCount = steps,
                        parentConversationId = parent,
                    )
                }
            }
        } catch (_: Throwable) {
            // Ignore schema or lock errors; other on-disk sources still apply.
        } finally {
            runCatching { db.close() }
        }
        return out
    }

    private fun pruneSummariesSqliteDb(dbFile: File, idsToRemove: Set<String>): Boolean {
        if (!dbFile.isFile || idsToRemove.isEmpty()) return false
        val db = try {
            SQLiteDatabase.openDatabase(
                dbFile.absolutePath,
                null,
                SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            )
        } catch (_: Throwable) {
            return false
        } ?: return false

        return try {
            var hasTable = false
            db.rawQuery("PRAGMA table_info(conversation_summaries)", null).use { c ->
                val nameIdx = c.getColumnIndex("name")
                while (c.moveToNext()) {
                    if (nameIdx >= 0 && c.getString(nameIdx)?.equals("id", ignoreCase = true) == true) {
                        hasTable = true
                        break
                    }
                }
            }
            if (!hasTable) return false

            var deleted = 0
            db.beginTransaction()
            try {
                for (batch in idsToRemove.toList().chunked(50)) {
                    val placeholders = batch.joinToString(",") { "?" }
                    deleted += db.delete(
                        "conversation_summaries",
                        "id IN ($placeholders)",
                        batch.toTypedArray(),
                    )
                }
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }
            if (deleted > 0) {
                runCatching { db.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).close() }
            }
            deleted > 0
        } catch (_: Throwable) {
            false
        } finally {
            runCatching { db.close() }
        }
    }

    /**
     * Opens a per-conversation `conversations/<id>.db` read-only and returns true if it is a
     * subagent (`parent_references`), has any executed turn (`executor_metadata`), has any
     * planner/token-bearing step (`steps` with `step_type = 15` or non-empty `metadata`), or
     * exceeds the small threshold of initial model/effort config steps (`MAX_EMPTY_CONFIG_STEPS`).
     */
    private fun hasSqliteConversationContent(dbFile: File): Boolean {
        if (!dbFile.isFile) return false
        val db = try {
            SQLiteDatabase.openDatabase(
                dbFile.absolutePath,
                null,
                SQLiteDatabase.OPEN_READONLY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            )
        } catch (_: Throwable) {
            // On a real Android device, if opening an existing conversation DB fails (e.g. locked),
            // conservatively protect it instead of deleting.
            return true
        } ?: return false // JVM unit test stub returns null.

        return try {
            val tables = HashSet<String>()
            db.rawQuery("SELECT name FROM sqlite_master WHERE type='table'", null).use { c ->
                while (c.moveToNext()) {
                    val name = c.getString(0)?.lowercase()
                    if (!name.isNullOrBlank()) tables.add(name)
                }
            }
            // Subagents (`parent_references`) and any conversation with at least one executed turn
            // (`executor_metadata`) or legacy `messages`/`turns` rows are always protected.
            for (table in listOf("parent_references", "executor_metadata", "messages", "turns")) {
                if (table !in tables) continue
                db.rawQuery("SELECT COUNT(*) FROM \"$table\"", null).use { c ->
                    if (c.moveToFirst() && c.getLong(0) > 0L) {
                        return true
                    }
                }
            }
            if ("steps" in tables) {
                val stepCols = HashSet<String>()
                db.rawQuery("PRAGMA table_info(steps)", null).use { c ->
                    val nameIdx = c.getColumnIndex("name")
                    while (c.moveToNext()) {
                        if (nameIdx >= 0) {
                            val name = c.getString(nameIdx)?.lowercase()
                            if (!name.isNullOrBlank()) stepCols.add(name)
                        }
                    }
                }
                if ("step_type" in stepCols) {
                    // step_type = 15 is PLANNER_RESPONSE (model reply / tool-call step).
                    db.rawQuery("SELECT COUNT(*) FROM steps WHERE step_type = 15", null).use { c ->
                        if (c.moveToFirst() && c.getLong(0) > 0L) return true
                    }
                }
                if ("metadata" in stepCols) {
                    db.rawQuery(
                        "SELECT COUNT(*) FROM steps WHERE metadata IS NOT NULL AND length(metadata) > 0",
                        null,
                    ).use { c ->
                        if (c.moveToFirst() && c.getLong(0) > 0L) return true
                    }
                }
                db.rawQuery("SELECT COUNT(*) FROM steps", null).use { c ->
                    if (c.moveToFirst() && c.getLong(0) > MAX_EMPTY_CONFIG_STEPS.toLong()) {
                        return true
                    }
                }
            }
            false
        } catch (_: Throwable) {
            true
        } finally {
            runCatching { db.close() }
        }
    }

    internal fun pruneMetadataJson(file: File, idsToRemove: Set<String>): Boolean {
        if (!file.isFile || idsToRemove.isEmpty()) return false
        return try {
            val json = JSONObject(file.readText(Charsets.UTF_8))
            var changed = false
            for (id in idsToRemove) {
                if (json.has(id)) {
                    json.remove(id)
                    changed = true
                }
            }
            if (changed) {
                writeBytesAtomic(file, json.toString(2).toByteArray(Charsets.UTF_8))
            }
            changed
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * Losslessly removes top-level protobuf field-1 length-delimited map entries whose
     * nested field-1 UTF-8 key matches one of [idsToRemove]. Returns null if the wire
     * stream is malformed so the caller leaves the original file untouched.
     */
    internal fun stripSummaryProtoBytes(raw: ByteArray, idsToRemove: Set<String>): ByteArray? {
        if (raw.isEmpty() || idsToRemove.isEmpty()) return null
        val out = ByteArrayOutputStream(raw.size)
        var pos = 0
        var removedAny = false

        while (pos < raw.size) {
            val recordStart = pos
            val tagPair = readVarint(raw, pos) ?: return null
            val tag = tagPair.first
            pos = tagPair.second
            val fieldNumber = (tag ushr 3).toInt()
            val wireType = (tag and 0x07L).toInt()

            val recordEnd: Int
            var matchedKey: String? = null
            when (wireType) {
                0 -> { // varint
                    val v = readVarint(raw, pos) ?: return null
                    recordEnd = v.second
                }
                1 -> { // 64-bit
                    if (pos + 8 > raw.size) return null
                    recordEnd = pos + 8
                }
                2 -> { // length-delimited
                    val lenPair = readVarint(raw, pos) ?: return null
                    val len = lenPair.first
                    if (len < 0L || len > Int.MAX_VALUE) return null
                    val bodyStart = lenPair.second
                    val bodyEnd = bodyStart + len.toInt()
                    if (bodyEnd < bodyStart || bodyEnd > raw.size) return null
                    recordEnd = bodyEnd
                    if (fieldNumber == 1) {
                        matchedKey = extractMapEntryStringKey(raw, bodyStart, bodyEnd)
                    }
                }
                5 -> { // 32-bit
                    if (pos + 4 > raw.size) return null
                    recordEnd = pos + 4
                }
                else -> return null
            }

            if (matchedKey != null && matchedKey in idsToRemove) {
                removedAny = true
            } else {
                out.write(raw, recordStart, recordEnd - recordStart)
            }
            pos = recordEnd
        }

        return if (removedAny) out.toByteArray() else null
    }

    private fun pruneSummaryProtoMap(file: File, idsToRemove: Set<String>): Boolean {
        if (!file.isFile || idsToRemove.isEmpty()) return false
        return try {
            val bytes = file.readBytes()
            val stripped = stripSummaryProtoBytes(bytes, idsToRemove) ?: return false
            writeBytesAtomic(file, stripped)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun extractMapEntryStringKey(buf: ByteArray, start: Int, end: Int): String? {
        var pos = start
        while (pos < end) {
            val tagPair = readVarint(buf, pos, end) ?: return null
            val tag = tagPair.first
            pos = tagPair.second
            val fieldNumber = (tag ushr 3).toInt()
            val wireType = (tag and 0x07L).toInt()
            when (wireType) {
                0 -> pos = readVarint(buf, pos, end)?.second ?: return null
                1 -> {
                    if (pos + 8 > end) return null
                    pos += 8
                }
                2 -> {
                    val lenPair = readVarint(buf, pos, end) ?: return null
                    val len = lenPair.first
                    if (len < 0L || len > Int.MAX_VALUE) return null
                    val s = lenPair.second
                    val e = s + len.toInt()
                    if (e < s || e > end) return null
                    if (fieldNumber == 1) {
                        return String(buf, s, len.toInt(), Charsets.UTF_8)
                    }
                    pos = e
                }
                5 -> {
                    if (pos + 4 > end) return null
                    pos += 4
                }
                else -> return null
            }
        }
        return null
    }

    private fun readVarint(buf: ByteArray, start: Int, limit: Int = buf.size): Pair<Long, Int>? {
        var result = 0L
        var shift = 0
        var pos = start
        while (pos < limit && shift < 64) {
            val b = buf[pos++].toInt() and 0xFF
            result = result or ((b and 0x7F).toLong() shl shift)
            if ((b and 0x80) == 0) {
                return result to pos
            }
            shift += 7
        }
        return null
    }

    private fun writeBytesAtomic(file: File, bytes: ByteArray) {
        val parent = file.parentFile ?: return
        parent.mkdirs()
        val tmp = File.createTempFile(".clean.", ".tmp", parent)
        try {
            tmp.writeBytes(bytes)
            if (!tmp.renameTo(file)) {
                tmp.copyTo(file, overwrite = true)
                tmp.delete()
            }
        } catch (t: Throwable) {
            tmp.delete()
            throw t
        }
    }

    private fun runCliList(
        context: Context,
        installer: AgyInstaller,
        authConfig: AgyAuthHelper.AuthConfig,
        useProot: Boolean,
        useDroidspaces: Boolean = false,
        droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(),
    ): List<CliListedConversation> {
        val (code, out) = runCliCommand(
            context = context,
            installer = installer,
            authConfig = authConfig,
            useProot = useProot,
            args = listOf("conversations", "list", "--limit", "0"),
            timeoutSec = 15L,
            useDroidspaces = useDroidspaces,
            droidspacesConfig = droidspacesConfig,
        )
        if (code != 0 || out.isBlank()) return emptyList()
        return parseCliConversationsList(out)
    }

    private fun runCliCleanBatch(
        context: Context,
        installer: AgyInstaller,
        authConfig: AgyAuthHelper.AuthConfig,
        useProot: Boolean,
        ids: List<String>,
        useDroidspaces: Boolean = false,
        droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(),
    ): Pair<Int, String> = runCliCommand(
        context = context,
        installer = installer,
        authConfig = authConfig,
        useProot = useProot,
        args = buildList {
            add("conversations")
            add("clean")
            add("-y")
            addAll(ids)
        },
        timeoutSec = 25L,
        useDroidspaces = useDroidspaces,
        droidspacesConfig = droidspacesConfig,
    )

    private fun runCliCommand(
        context: Context,
        installer: AgyInstaller,
        authConfig: AgyAuthHelper.AuthConfig,
        useProot: Boolean,
        args: List<String>,
        timeoutSec: Long,
        useDroidspaces: Boolean = false,
        droidspacesConfig: DroidspacesRuntime.Config = DroidspacesRuntime.Config(),
    ): Pair<Int, String> {
        val cmd = if (useDroidspaces) {
            val guestEnv = LinkedHashMap<String, String>()
            guestEnv["NO_BROWSER"] = "1"
            for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                guestEnv[k] = v
            }
            DroidspacesRuntime.buildRunCommand(
                config = droidspacesConfig,
                guestEnv = guestEnv,
                forwardStdin = false,
                guestArgs = buildList {
                    add(droidspacesConfig.effectiveAgyPath)
                    addAll(args)
                },
            )
        } else if (useProot) {
            AgyProcess.buildProotCommand(
                installer = installer,
                guestWorkDir = "/root/workspace",
                guestEnv = listOf("NO_BROWSER=1"),
                guestArgs = buildList {
                    add(installer.resolveProotAgyGuestPath())
                    addAll(args)
                },
            )
        } else {
            buildList {
                add(installer.agyBinary.absolutePath)
                addAll(args)
            }
        }

        return try {
            val pb = ProcessBuilder(cmd).apply {
                directory(installer.workspaceDir)
                redirectErrorStream(true)
                val devNull = File("/dev/null")
                if (devNull.exists()) redirectInput(ProcessBuilder.Redirect.from(devNull))
                val env = environment()
                env["HOME"] = installer.homeDir.absolutePath
                env["USER"] = "agy"
                env["SHELL"] = if (useProot) "/bin/sh" else "/system/bin/sh"
                env["TMPDIR"] = File(context.cacheDir, "tmp").apply { mkdirs() }.absolutePath
                env["XDG_CONFIG_HOME"] = File(installer.homeDir, ".config").absolutePath
                env["XDG_CACHE_HOME"] = File(installer.homeDir, ".cache").absolutePath
                env["XDG_DATA_HOME"] = File(installer.homeDir, ".local/share").absolutePath
                env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
                env["NO_BROWSER"] = "1"
                val currentPath = env["PATH"] ?: "/system/bin:/system/xbin"
                env["PATH"] = "${installer.binDir.absolutePath}:$currentPath"
                if (useProot) {
                    AgyProcess.applyProotHostEnvironment(context, installer, env)
                }
                for ((k, v) in AgyAuthHelper.environmentOverrides(authConfig)) {
                    env[k] = v
                }
            }
            val proc = pb.start()
            val out = proc.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val finished = proc.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                return -1 to "agy ${args.take(2).joinToString(" ")} 超时"
            }
            proc.exitValue() to AgyAuthHelper.redactLine(out, authConfig.apiKey)
        } catch (t: Throwable) {
            -1 to (t.message ?: t.javaClass.simpleName)
        }
    }
}

