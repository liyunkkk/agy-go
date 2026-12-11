package io.github.kailian5922.agy_go.phone

/**
 * 宿主机 Root 终端权限三档（参照 dsh-go-build 三档模型）：
 * - [ORIGINAL]：关闭，不开放宿主机 `phone_shell`；AI 仅在 Droidspaces 容器内工作。
 * - [SAFE]：进阶安全模式，仅允许白名单内勾选的命令；禁止命令替换、系统分区、其他应用私有数据及相册写入。
 * - [FULL]：高危完全 Root 模式，允许执行任意宿主机 `su -c` 命令，所有执行留痕审计。
 */
enum class ShellMode(val key: String) {
    ORIGINAL("original"),
    SAFE("safe"),
    FULL("full"),
    ;

    companion object {
        fun of(key: String?): ShellMode = entries.firstOrNull { it.key == key?.trim()?.lowercase() } ?: ORIGINAL
    }
}

sealed class ShellVerdict {
    object Allow : ShellVerdict()
    class Deny(val reason: String) : ShellVerdict()
}

/**
 * 进阶模式（[ShellMode.SAFE]）静态命令与路径守卫。
 */
object ShellGuard {

    /** 进阶模式永久禁止：不可逆的分区/内核/重启类命令。 */
    val LOCKED = setOf(
        "dd", "mkfs", "mke2fs", "mkntfs", "mkdosfs", "fdisk", "parted", "sgdisk", "gdisk",
        "fastboot", "setenforce", "insmod", "rmmod", "modprobe", "wipe", "chroot",
        "pivot_root", "reboot", "shutdown", "halt",
    )

    private val FORBIDDEN = listOf(
        "/system/", "/vendor/", "/product/", "/apex/", "/odm/",
        "/data/adb/", "/data/data/", "/data/system/", "/data/misc/", "/data/app/", "/data/vendor/",
        "/sdcard/DCIM/", "/sdcard/Android/obb/", "/storage/emulated/0/DCIM/",
    )

    private val APP_PRIVATE = listOf(
        "/data/user/0/io.github.kailian5922.agy_go/",
        "/data/data/io.github.kailian5922.agy_go/",
    )

    private val BASE_ROOTS = listOf(
        "/sdcard/Download/", "/storage/emulated/0/Download/",
        "/data/local/tmp/",
    ) + APP_PRIVATE

    private val SDCARD_ROOTS = listOf("/sdcard/", "/storage/emulated/0/")

    private val SUBST = Regex("""\$\(|\$\{|`""")

    private val WRITE_CMDS = setOf(
        "rm", "mv", "cp", "mkdir", "rmdir", "touch", "chmod", "chown", "ln", "tee", "truncate",
        "sed", "awk",
    )

    val PHOTO_READ = setOf(
        "ls", "cat", "head", "tail", "grep", "find", "file", "stat",
        "du", "wc", "cut", "tr", "uniq",
    )

    private val PHOTO_DIRS = listOf(
        "/sdcard/DCIM/", "/storage/emulated/0/DCIM/",
        "/sdcard/Pictures/", "/storage/emulated/0/Pictures/",
        "/sdcard/Movies/", "/storage/emulated/0/Movies/",
        "/sdcard/Android/media/", "/storage/emulated/0/Android/media/",
    )

    fun judge(
        mode: ShellMode,
        command: String,
        allowed: Set<String>,
        sdcardOn: Boolean = false,
    ): ShellVerdict {
        val cmd = command.trim()
        if (cmd.isEmpty()) return ShellVerdict.Deny("命令不能为空。")

        if (mode == ShellMode.ORIGINAL) {
            return ShellVerdict.Deny("当前为「原版（关闭）」档位，未开启宿主机终端权限。请前往「设置 › 手机操控 › 终端权限」切换为进阶或高危模式。")
        }

        if (mode == ShellMode.FULL) return ShellVerdict.Allow

        if (SUBST.containsMatchIn(cmd)) {
            return ShellVerdict.Deny(
                "命令包含 \$(...)、\${...} 或反引号命令替换，进阶模式下不允许。如需执行复杂脚本，请切到高危模式。",
            )
        }

        for (seg in split(cmd)) {
            val word = firstWord(seg) ?: continue

            val group = ShellCommands.groupOf(word)
            if (group != null && group in ShellCommands.SAFE_LOCKED_GROUPS) {
                return ShellVerdict.Deny(
                    "「$word」属于「${ShellCommands.groupTitle(group)}」，进阶模式下整组锁定，需切到高危模式。",
                )
            }
            if (word in LOCKED) {
                return ShellVerdict.Deny(
                    "「$word」可能损坏分区或系统，进阶模式下禁止执行。如需运行请切到高危模式。",
                )
            }
            if (word !in allowed) {
                return ShellVerdict.Deny(
                    "「$word」未在当前档位白名单开启。请前往「设置 › 手机操控 › 终端权限」命令清单开启。",
                )
            }

            if (word == "cd") {
                val dest = pathArgs(seg).firstOrNull()
                if (dest != null) {
                    if (inPhoto(dest)) {
                        return ShellVerdict.Deny("「cd」不允许进入相册/视频目录（$dest）。")
                    }
                    if (!inSafeRoot(dest, sdcardOn)) {
                        return ShellVerdict.Deny(
                            "「cd」仅允许进入 Download、/data/local/tmp 或应用私有目录，$dest 不在允许范围内。",
                        )
                    }
                }
            }

            val paths = pathArgs(seg)
            val photoArg = paths.firstOrNull { inPhoto(it) }
            if (photoArg != null && word !in PHOTO_READ) {
                return ShellVerdict.Deny(
                    "「$word」涉及相册目录（$photoArg）。进阶模式下相册仅允许只读查看（${PHOTO_READ.joinToString("、")}）。",
                )
            }
            for (p in paths) {
                forbidden(p, sdcardOn)?.let { hit ->
                    return ShellVerdict.Deny("触及受保护路径：$hit，进阶模式下禁止访问（读写其他应用底层数据需切到高危模式）。")
                }
                if (!sdcardOn && (p.startsWith("/sdcard/") || p.startsWith("/storage/emulated/0/")) &&
                    !inSafeRoot(p, false)
                ) {
                    return ShellVerdict.Deny(
                        "「$word」访问了 $p。如需读写整个 /sdcard，请在「终端权限」中开启「允许读写整个 /sdcard」。",
                    )
                }
            }

            for (p in redirectTargets(seg)) {
                if (!p.startsWith("/")) continue
                if (!inSafeRoot(p, sdcardOn)) {
                    return ShellVerdict.Deny(outOfScope(word, p, sdcardOn))
                }
                if (inPhoto(p)) {
                    return ShellVerdict.Deny("相册目录（$p）在进阶模式下为只读，不允许写入或覆盖。")
                }
            }

            if (word in WRITE_CMDS) {
                if (seg.contains("..")) {
                    return ShellVerdict.Deny("「$word」参数包含 `..`，进阶模式不允许相对路径跳转写入。")
                }
                val hasTargetFlag = Regex("""(^|\s)-t(\s|$)""").containsMatchIn(seg)
                val isMove = !hasTargetFlag && (word == "cp" || word == "mv" || word == "ln")
                val targets = if (isMove) paths.takeLast(1) else paths
                if (isMove && paths.size > 1) {
                    for (src in paths.dropLast(1)) {
                        if (inPhoto(src)) {
                            return ShellVerdict.Deny("「$src」位于相册/视频目录，进阶模式不允许移出或复制，需切到高危模式。")
                        }
                    }
                }
                for (p in targets) {
                    if (!p.startsWith("/")) {
                        return ShellVerdict.Deny("「$word」目标路径需使用绝对路径：$p")
                    }
                    if (!inSafeRoot(p, sdcardOn)) {
                        return ShellVerdict.Deny(outOfScope(word, p, sdcardOn))
                    }
                    if (inPhoto(p)) {
                        return ShellVerdict.Deny("相册目录（$p）在进阶模式下为只读，不能写入或删除。")
                    }
                }
            }

            if (word == "find" && Regex("""\s-(delete|exec|execdir|ok|okdir)\b""").containsMatchIn(seg)) {
                return ShellVerdict.Deny("find 的 -delete/-exec 参数在进阶模式下不可用。")
            }
            if (word == "pm" && Regex("""\bpm\s+clear\b""").containsMatchIn(seg)) {
                return ShellVerdict.Deny("pm clear 会清空应用全部数据，进阶模式下不可用。")
            }
        }
        return ShellVerdict.Allow
    }

    private fun split(cmd: String): List<String> =
        cmd.split(Regex("""(?:\|\||&&|;|\|(?!\|)|\r?\n)"""))
            .map { it.trim() }
            .filter { it.isNotEmpty() }

    private fun firstWord(seg: String): String? {
        val m = Regex("""^[^\s;&|()<>`]+""").find(seg.trimStart()) ?: return null
        val w = m.value.substringAfterLast('/').trim('\'', '"').lowercase()
        return w.ifEmpty { null }
    }

    private fun forbidden(p: String, sdcardOn: Boolean = false): String? {
        val real = normalizeUnixPath(p)
        val withSlash = if (real.endsWith("/")) real else "$real/"
        if (APP_PRIVATE.any { withSlash.startsWith(it) }) return null
        if (withSlash.startsWith("/data/local/tmp/")) return null
        if (withSlash.startsWith("/data/")) return p
        for (f in FORBIDDEN) {
            if (withSlash != f && !withSlash.startsWith(f)) continue
            if (sdcardOn && (f.startsWith("/sdcard/") || f.startsWith("/storage/emulated/0/"))) continue
            return p
        }
        return null
    }

    private fun redirectTargets(seg: String): List<String> =
        Regex("""(?:^|[^>])>>?\s*([^\s;&|]+)""").findAll(seg)
            .map { it.groupValues[1].trim('\'', '"') }
            .toList()

    private fun pathArgs(seg: String): List<String> =
        Regex("""(?:^|[\s>])(/[^\s'"`()|;&<>]+)""").findAll(seg)
            .map { it.groupValues[1] }
            .toList()

    private fun inSafeRoot(p: String, sdcardOn: Boolean): Boolean {
        val norm = normalizeUnixPath(p)
        if (norm == "/dev/null") return true
        val withSlash = if (norm.endsWith("/")) norm else "$norm/"
        if (sdcardOn && SDCARD_ROOTS.any { withSlash.startsWith(it) }) return true
        return BASE_ROOTS.any { withSlash.startsWith(it) }
    }

    private fun inPhoto(p: String): Boolean {
        val norm = normalizeUnixPath(p)
        val withSlash = if (norm.endsWith("/")) norm else "$norm/"
        return PHOTO_DIRS.any { withSlash.startsWith(it) }
    }

    /** Pure-Kotlin path normalizer (Android API 24+ safe without java.nio.file.Paths). */
    private fun normalizeUnixPath(raw: String): String {
        val parts = ArrayDeque<String>()
        for (seg in raw.split('/')) {
            when (seg) {
                "", "." -> Unit
                ".." -> if (parts.isNotEmpty()) parts.removeLast()
                else -> parts.addLast(seg)
            }
        }
        return if (raw.startsWith("/")) "/" + parts.joinToString("/") else parts.joinToString("/")
    }

    private fun outOfScope(word: String, p: String, sdcardOn: Boolean): String {
        if (inPhoto(p)) {
            return "「$word」触及相册/视频目录（$p），进阶模式下相册只读，如需修改请切到高危模式。"
        }
        if (!sdcardOn && (p.startsWith("/sdcard") || p.startsWith("/storage/emulated/0"))) {
            return "「$word」仅允许操作 Download 与 /data/local/tmp（触及 $p）。如需读写整个 /sdcard，请在「终端权限」开启「允许读写整个 /sdcard」。"
        }
        return "「$word」目标路径不在进阶模式允许范围内：$p"
    }
}

object ShellCommands {
    val GROUPS: List<Map<String, String>> = listOf(
        linkedMapOf("id" to "read", "title" to "只读命令", "desc" to "只看不改：读文件、看进程、设备属性与系统状态"),
        linkedMapOf("id" to "file", "title" to "文件操作", "desc" to "复制、移动、删除；默认限 Download、tmp、本应用目录"),
        linkedMapOf("id" to "system", "title" to "系统操作", "desc" to "安卓层面开关：am、settings、input、svc、日志等"),
        linkedMapOf("id" to "network", "title" to "网络", "desc" to "联网请求、测速、查 DNS 与连接"),
        linkedMapOf("id" to "packages", "title" to "包管理", "desc" to "pm 装卸应用、git/apt/pip/npm（高危模式解锁）"),
        linkedMapOf("id" to "script", "title" to "脚本执行", "desc" to "调用解释器执行整段脚本（高危模式解锁）"),
    )

    private val DEF: List<Triple<String, String, String>> = listOf(
        Triple("cd", "read", "切换工作目录（仅当前命令有效）"),
        Triple("pwd", "read", "打印当前目录"),
        Triple("echo", "read", "输出文本"),
        Triple("printf", "read", "格式化输出文本"),
        Triple("ls", "read", "列出目录内容"),
        Triple("cat", "read", "输出文件内容"),
        Triple("head", "read", "查看文件开头"),
        Triple("tail", "read", "查看文件末尾"),
        Triple("grep", "read", "文本搜索"),
        Triple("wc", "read", "统计行数与字节数"),
        Triple("uniq", "read", "去重"),
        Triple("cut", "read", "按列截取"),
        Triple("tr", "read", "字符替换与删除"),
        Triple("find", "read", "按名称/时间查找文件"),
        Triple("stat", "read", "查看文件大小、权限与时间"),
        Triple("file", "read", "识别文件类型"),
        Triple("du", "read", "查看目录磁盘占用"),
        Triple("df", "read", "查看分区剩余空间"),
        Triple("free", "read", "查看内存占用"),
        Triple("ps", "read", "查看运行中的进程"),
        Triple("top", "read", "查看 CPU 占用"),
        Triple("uptime", "read", "查看运行时间与负载"),
        Triple("id", "read", "查看当前 UID 与权限"),
        Triple("whoami", "read", "查看当前用户名"),
        Triple("getprop", "read", "读取 Android 系统属性"),
        Triple("dumpsys", "read", "读取系统服务状态（电池/显示/WiFi 等）"),
        Triple("screencap", "read", "截屏"),
        Triple("env", "read", "查看环境变量"),
        Triple("uname", "read", "查看内核版本"),
        Triple("nproc", "read", "查看 CPU 核心数"),
        Triple("which", "read", "查找命令路径"),
        Triple("basename", "read", "提取文件名"),
        Triple("dirname", "read", "提取目录路径"),
        Triple("realpath", "read", "解析真实绝对路径"),
        Triple("cp", "file", "复制文件"),
        Triple("mv", "file", "移动或重命名"),
        Triple("rm", "file", "删除文件"),
        Triple("mkdir", "file", "创建目录"),
        Triple("rmdir", "file", "删除空目录"),
        Triple("touch", "file", "创建空文件或更新时间"),
        Triple("chmod", "file", "修改文件权限"),
        Triple("chown", "file", "修改文件属主"),
        Triple("ln", "file", "创建软链接"),
        Triple("tee", "file", "同时输出到终端和文件"),
        Triple("truncate", "file", "截断文件"),
        Triple("sed", "file", "流式文本替换"),
        Triple("awk", "file", "按列处理文本"),
        Triple("sort", "system", "排序（带 -o 会写文件）"),
        Triple("logcat", "system", "查看系统日志（带 -f 会写文件）"),
        Triple("date", "system", "查看时间（带 -s 会改系统时间）"),
        Triple("am", "system", "启动组件、发送广播"),
        Triple("input", "system", "模拟触摸与按键输入"),
        Triple("cmd", "system", "调用 Android 系统服务命令"),
        Triple("settings", "system", "读写系统设置项"),
        Triple("svc", "system", "开关 WiFi、移动数据、NFC 等"),
        Triple("wm", "system", "修改分辨率与 DPI"),
        Triple("curl", "network", "发起 HTTP 请求"),
        Triple("ping", "network", "测试网络连通性"),
        Triple("nslookup", "network", "查询 DNS 解析"),
        Triple("netstat", "network", "查看网络连接"),
        Triple("pm", "packages", "安装/卸载/冻结应用、查询包名"),
        Triple("sqlite3", "packages", "读写本地应用 SQLite 数据库"),
        Triple("git", "packages", "Git 版本控制"),
        Triple("sh", "script", "执行 sh 脚本"),
        Triple("bash", "script", "执行 bash 脚本"),
        Triple("python3", "script", "执行 Python 3 代码"),
        Triple("eval", "script", "动态求值执行"),
        Triple("exec", "script", "替换进程执行"),
        Triple("xargs", "script", "批量拼接参数执行"),
        Triple("source", "script", "加载脚本文件"),
    )

    val CATALOG: List<Map<String, Any?>> = DEF.map {
        linkedMapOf<String, Any?>("name" to it.first, "group" to it.second, "desc" to it.third)
    }

    val SAFE_LOCKED_GROUPS: Set<String> = setOf("packages", "script")

    private val SAFE_OFF: Set<String> = setOf(
        "rm", "rmdir", "chmod", "chown", "truncate", "ln", "mv",
        "am", "pm", "input", "settings", "svc", "wm", "curl",
        "sort", "logcat", "date",
    )

    val SAFE_DEFAULT: Set<String> = CATALOG
        .filter { it["group"] !in SAFE_LOCKED_GROUPS }
        .map { it["name"] as String }
        .filter { it !in SAFE_OFF }
        .toSet()

    val DEFAULT_ALLOWED: Set<String> = CATALOG
        .map { it["name"] as String }
        .toSet()

    fun groupOf(name: String): String? = CATALOG.firstOrNull { it["name"] == name }?.get("group") as String?

    fun groupTitle(id: String): String = GROUPS.firstOrNull { it["id"] == id }?.get("title") ?: id
}
