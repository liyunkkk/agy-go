package io.github.kailian5922.agy_go.runtime

import java.io.File

/**
 * Maintains managed workspace context instructions (`GEMINI.md` / `AGENTS.md`) inside the
 * on-device runtime home directory so `agy` immediately knows about mounted Android storage
 * paths, workspaces, and optional MCP phone control.
 *
 * If the user removes the `<!-- agy-go:managed` header line, the file is left untouched.
 */
object GuestWorkspaceSetup {
    private const val MARKER = "<!-- agy-go:managed"

    fun writeInstructions(
        homeDir: File,
        workspaceDir: File,
        useProot: Boolean,
        phoneStorageMounted: Boolean,
        phoneControlEnabled: Boolean,
        useDroidspaces: Boolean = false,
        droidspacesContainer: String? = null,
    ) {
        val envDesc = when {
            useDroidspaces -> {
                val cname = droidspacesContainer?.trim()?.takeIf { it.isNotEmpty() } ?: DroidspacesRuntime.DEFAULT_CONTAINER_NAME
                "Droidspaces 原生 Linux 容器（$cname，Root 内核命名空间，无 PRoot 损耗）"
            }
            useProot -> "Ubuntu 24.04 Linux 环境（PRoot，免 Root）"
            else -> "Android 原生 Bionic 运行环境（免 Root、免 PRoot）"
        }
        val storageRoot = if (useProot && !useDroidspaces) PhoneStorage.GUEST_PATH else PhoneStorage.hostRoot()

        val storageBlock = if (phoneStorageMounted) {
            """
            |- 手机共享存储访问权限已开启（根目录 `$storageRoot`）：仅当用户将其子目录设为当前会话工作区或明确点名路径时才读写，修改/删除已有用户文件前请先说明并等待确认。
            """.trimMargin()
        } else {
            """
            |- 手机共享存储（相册、下载、文档）当前未挂载；如果任务需要读写手机文件，请提示用户前往「设置 › 手机存储挂载」开启「允许 agy 访问手机文件」。
            """.trimMargin()
        }

        val toolEnvBlock = if (useDroidspaces) {
            """
            |- 当前运行在 Droidspaces 原生 Linux 容器中，具备完整原生内核性能、GNU `bash`、`apt` 与完整 Linux 工具链（`git`、`python3`、`curl` 等，可按需 `apt` 安装扩展）。
            """.trimMargin()
        } else if (useProot) {
            """
            |- 当前处于 Ubuntu 24.04 PRoot Linux 容器中，具备完整 GNU `bash` 与 `apt` 包管理（已预置 `APT::Sandbox::User "root"` 与系统 CA 证书），可按需安装 `git`、`python3`、`nodejs`/`npm`、`curl`、`ripgrep` 等工具。
            """.trimMargin()
        } else {
            """
            |- 本机原生 Bionic 环境的终端命令通过 `PATH` 中的 `bash` 兼容垫片转交给 `/system/bin/sh`（Android mksh + toybox，支持 `ls`/`cat`/`cp`/`mv`/`rm`/`mkdir`/`find`/`grep`/`sed`/`head`/`tail`/`wc`/`tar`/`gzip`/`chmod`/`stat`/`sha256sum` 等标准 POSIX 命令），未预装 `git`/`python3`/`node`/`jq`/`rg`/`curl`；请使用标准 POSIX sh 语法。
            """.trimMargin()
        }

        val phoneControlBlock = if (phoneControlEnabled) {
            """
            |
            |## 手机操控（MCP `phone`）
            |- 当前会话已挂载本机 `phone` MCP 服务（三后端：Root 特权引擎优先，Shizuku 次之，无障碍服务自动兜底），支持读屏、截图、点击/双击/长按/平滑滑动、中文输入/清空、按键与按应用名模糊启动；所有敏感动作受本机 SafetyGate 审批保护。
            |- 宿主机三档 Root 终端（`phone_shell`）：受「设置 › 手机操控 › 终端权限」三档控制（原版关闭 / 进阶白名单安全模式 / 高危完全 Root），高危模式下可直接执行宿主机 `su -c` 命令（含系统设置、应用数据与 `sqlite3` 等）并留痕审计。
            |- 交付产物卡片：当你生成、编译或下载了需要交给用户的成品文件（如 APK 安装包、PDF、报告、图片、压缩包等）时，请调用 `phone_deliver_file`（传入 `path` 与简短中文 `description`），前端会自动在回复下方渲染「交付了 N 个文件」交互卡片，方便用户一键安装、预览、分享或保存到下载目录。
            |- 后台虚拟屏能力（Root 或 Shizuku 就绪即用）：需要不打扰用户当前前台操作时，可先调用 `phone_create_display` 创建独立虚拟屏，后续在 `phone_launch_app` / `phone_screenshot` / `phone_tap` / `phone_swipe` / `phone_input_text` 中传入 `displayId`（支持 `normalized: true` 使用 0..1000 归一化坐标），任务完成后调用 `phone_release_display` 释放。
            """.trimMargin()
        } else {
            ""
        }

        val content = """
            |<!-- agy-go:managed — 删除此行后，AGY Go 将不再自动更新本文件 -->
            |# 运行环境（AGY Go Android）
            |
            |- 当前运行在 $envDesc 中，由 AGY Go 通过官方 `agy acp` 协议驱动。
            |- 工作区隔离规则：只将当前 ACP 会话指定的 `cwd`（以及本会话显式附加的目录）视为唯一工作区，不要主动读取或列出应用私有目录（如 `files/home/workspace`）或其他无关目录。
            |$storageBlock${if (toolEnvBlock.isNotEmpty()) "\n$toolEnvBlock" else ""}
            |- 手机屏幕较窄：回复尽量清晰精炼，代码块避免过宽行；使用与用户相同的语言回复。$phoneControlBlock
            |
        """.trimMargin()

        for (target in listOf(
            File(homeDir, ".gemini/GEMINI.md"),
            File(homeDir, "AGENTS.md"),
        )) {
            writeManagedIfAllowed(target, content)
        }
    }

    private fun writeManagedIfAllowed(file: File, content: String) {
        try {
            if (file.exists()) {
                val existing = file.readText()
                if (!existing.startsWith(MARKER)) return
                if (existing == content) return
            }
            file.parentFile?.mkdirs()
            val tmp = File(file.parentFile, ".${file.name}.tmp")
            tmp.writeText(content)
            if (!tmp.renameTo(file)) {
                file.writeText(content)
                tmp.delete()
            }
        } catch (_: Exception) {
            // Non-fatal: never block engine launch.
        }
    }
}
