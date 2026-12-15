# AGY Go 架构设计

## 1. 总体分层

```text
┌─────────────────── Android App (Flutter + Kotlin) ───────────────────┐
│ Flutter UI (app/lib/ui/)                                             │
│   ├─ theme/     雾面玻璃、0.75px 细线、6 套主题色、中英双语、边到边   │
│   ├─ shell/     三栏连续跟手手势外壳 + 悬浮极其喵伙伴（DraggableInAppPet）│
│   ├─ chat/      流式 Markdown、思考/工具折叠、Diff、审批卡、语音/朗读  │
│   ├─ engine/    本机引擎一键安装/启停/更新/OAuth/API Key/脱敏日志     │
│   ├─ workspace/ 本机文件系统 + SSH SFTP 文件浏览与在线编辑            │
│   ├─ remote/    SSH 主机管理 + xterm 交互终端                        │
│   ├─ phone/     MCP 手机操控管理、SafetyGate 三档确认与审计日志       │
│   ├─ pet/       「极其喵」App 内/系统桌面悬浮球设置            │
│   ├─ share/     高分辨率 PNG 分享卡、脱敏 Markdown/JSON 导出与回放器  │
│   └─ system/    国产 ROM 后台保活引导与 GitHub Releases APK 自更新    │
│        │ Riverpod 3 (app/lib/state/)                                 │
│        ▼                                                             │
│ packages/acp_client  (纯 Dart ACP JSON-RPC 2.0 + ChatTranscript)      │
│        │ Pluggable AcpTransport (NDJSON)                             │
│   ┌────┴─────────────────────────┐                                   │
│   ▼                              ▼                                   │
│ LoopbackAcpTransport       SshAcpConnection (packages/agy_remote)    │
│ (127.0.0.1 + 随机 Token)    (dartssh2 exec `agy acp` + 指纹钉死)      │
│   │                                                                  │
│   ▼ Android MethodChannel / EventChannel                             │
│ Kotlin 原生层 (app/android/.../agy_go/)                              │
│   ├─ runtime/  AgyInstaller(SHA-512) + AgyProcess + AgyService       │
│   ├─ phone/    PhoneMcpServer(MCP HTTP) + SafetyGate + 无障碍服务     │
│   ├─ voice/    SpeechRecognizer + TextToSpeech                       │
│   ├─ pet/      PetOverlayService (SYSTEM_ALERT_WINDOW 靠边吸附)      │
│   └─ system/   FileProvider 分享/APK 安装 + 厂商省电豁免与自启动跳转  │
└──────────────────────────────────────────────────────────────────────┘
```

## 2. 本机运行环境（Appine Debian 13 默认 + 原生 Bionic + PRoot Ubuntu 三态并存）

- **首次启动与三态平铺切换**：首次打开 App 弹出「选择本机运行方式」面板（也在首页空状态、设置与 `EngineScreen` 提供平铺三态切换：`Appine Debian` / `原生运行` / `PRoot Ubuntu`）；三者共享同一个宿主机 `HOME` 目录（Google 登录态、`settings.json`、`mcp_config.json`、会话 SQLite、Skills/Agents/Hooks/Plugins 均自动沿用，切换后端零重登）。
- **默认模式（Appine Debian 13 `trixie`，Android 11+ `arm64-v8a`）**：
  - 集成自固定版本 Git Submodule `third_party/appine`（`v1.4.0` / `ad9590ed`），通过极薄适配层 `runtime/appine/runner/`（`agy-appine-runner`）与最小增量补丁 `runtime/appine/patches/0001-host-fuse-and-import-file.patch` 构建无头可执行文件 `libappine_run.so`（仅依赖 `appine-kernel` + `appine-hal` + `appine-engine`，无 Zig/Ghostty/Vulkan 依赖）。
  - 进程内用户态 Linux 内核 + ARM64 动态二进制翻译（DBT），免 Root、零 `ptrace` 开销；`AgyInstaller.kt` 拉取固定提交并 SHA-256 校验的 Debian 13 (`trixie`) arm64 镜像导入 Appine inode store，同时完全沿用现有官方 `linux_arm64` `agy` 下载与 SHA-512 校验流程。
  - **宿主机 FUSE 直通挂载（策略 F2）**：`libappine_run.so` 在宿主机线程实现 Linux FUSE 7.x passthrough 守护，通过 `--bind` 将 `$homePath` 映射到 `/root` 与 `$homePath`（共享同一 FUSE 设备），并在开启手机存储挂载时映射 `/storage/emulated/0` 至 `/sdcard` 与 `/storage/emulated/0`，保证宿主机 Flutter / Kotlin 与容器内 `agy` 文件实时双向一致。
  - **可独立演进与长期维护**：零依赖任何 Appine 在线服务；`agy-go` 本体（Kotlin/Flutter）只面向 `libappine_run.so` 的稳定 CLI 契约，升级上游只需运行 `runtime/upgrade-appine.sh` 并跑通 Rust/Kotlin/Flutter 测试；若上游停更可直接将 `.gitmodules` 指向自有 Fork 独立维护。
- **原生模式（Android 原生 Bionic `arm64`）**：直接拉取并 SHA-512 校验 Google 官方 `android_arm64` 原生 Bionic `agy` 至 `filesDir/runtime/bin/agy`，体积最轻、路径直通，同时作为 Android 8–10（API < 30）设备的自动默认回退。
- **PRoot Ubuntu 24.04 容器模式（完整保留兜底）**：支持内置镜像（`runtime/build-rootfs.sh`）或手机端按需下载；Appine 运行异常时可在 `EngineScreen` 一键切回 PRoot Ubuntu 兜底，且同样兼容 `x86_64` 模拟器。
- **后台不断任务**：`AgyService` 前台服务持有 `agy acp`（或托管它的 `libappine_run.so` / `libproot.so`）子进程并通过随机 24 字节令牌鉴权的 `127.0.0.1` 回环桥接给 Flutter，Activity 重建或切后台不断流。

## 2B. 工作区与手机共享存储挂载（参考 DSH Go）

- **存储权限策略（`PhoneStorage.kt`）**：配合 `targetSdk = 28` 与 `android:requestLegacyExternalStorage="true"`，优先通过标准运行时存储权限（`READ/WRITE_EXTERNAL_STORAGE`）授权，并在 Android 11+ 受限时提供「所有文件访问（`MANAGE_EXTERNAL_STORAGE`）」设置直达。
- **三模式挂载与快捷入口**：
  - **Appine Debian 13 模式**：通过 `libappine_run.so --bind` 建立宿主机 FUSE 直通挂载（`$homePath -> /root` & `$homePath`，`/storage/emulated/0 -> /sdcard` & `/storage/emulated/0` 及额外工作区目录），容器内创建 `/root/手机存储 -> /sdcard`。
  - **原生 Bionic 模式**：进程直通访问 `/storage/emulated/0`，自动同步创建 `HOME/手机存储 -> /storage/emulated/0` 软链。
  - **PRoot 容器模式**：启动 `proot` 时注入 `-b /storage/emulated/0:/sdcard -b /storage` 及额外已注册工作区目录绑定，并在容器内创建 `/root/手机存储 -> /sdcard`。
- **托管工作区提示（`GuestWorkspaceSetup.kt`）**：在受控标记（`<!-- agy-go:managed`）保护下写入 `.gemini/GEMINI.md` 与 `AGENTS.md`，明确告知 `agy` 当前后端环境、已挂载的手机存储路径与推荐输出目录 `/storage/emulated/0/Download/AGY-Go/`。
- **多工作区注册与 ACP `cwd` 绑定（`WorkspacesController` + `DirectoryBrowserPage`）**：按主机独立持久化多个工作区（置顶、分组、最近路径），抽屉和空状态随时切换；新建会话时将选中工作区的真实路径作为 `cwd` 传给 `agy acp` 的 `session/new`。

## 3. MCP 手机操控与官方自定义扩展

- `PhoneMcpServer.kt` 在 `127.0.0.1:<随机端口>/mcp` 提供标准 MCP Streamable HTTP（JSON-RPC 2.0，Bearer Token 鉴权，15 个内置工具含 `phone_deliver_file`），由 `PhoneController` 自动写入官方 `~/.gemini/config/mcp_config.json`（使用 `serverUrl` schema）并在 `ChatController` 的 `session/new` 中通过 `HttpMcpServerConfig` 注入，完全无需改动 `agy` 二进制。
- `AgyConfigController` 原生读写官方扩展目录与配置：`~/.gemini/config/agents` & `.agents/agents`（Custom Agents）、`~/.gemini/config/hooks.json` & `.agents/hooks.json`（Lifecycle Hooks）、`~/.gemini/config/plugins` & `plugins.json` & `config.json`（Plugins 发现与启停）、`SKILL.md` 及 `GEMINI.md`。
- `SafetyGate.kt` 强制执行三档确认策略与按应用规则（`DEFAULT` / `ALWAYS_ASK` / `ALWAYS_DENY` / `ALLOW_NON_SENSITIVE`），对银行/支付/密码管理器包名及敏感关键词（支付、转账、验证码、密码、卸载、删除等）的修改操作**始终优先拦截并等待人工确认**，按应用规则绝无法绕过该底线；超时、断连或点击「紧急停止」均 **fail-closed 拒绝**。
- `PhoneScriptsController`（`phone_scripts_state.dart`）支持将成功执行的 `phone_*` 操作一键录制为可复用的自然语言自动化脚本，支持一键回放（预填并运行）及 JSON 导入/导出。

## 4. 语音、桌宠、分享与系统集成

- **语音（`VoicePlugin.kt`）**：调用 Android 原生 `SpeechRecognizer` 流式识别并回填至 `ComposerBar`，同时提供 `TextToSpeech` 回复朗读。
- **桌宠极其喵（`StarlingAvatar` + `PetOverlayService.kt`）**：基于网络流传的 AI 生成形象二次创作的双形态像素图集动画；状态由 `petMoodProvider` 实时联动（思考、工具执行、等待确认、完成、休眠），并可在精简模式中独立开关显示。
- **分享与回放（`ConversationExport` + `ShareScreen`）**：导出前自动正则脱敏 API Key / OAuth Token / 私钥 PEM，支持 `RepaintBoundary` 3x PNG 分享卡（经 `FileProvider` 调用系统分享）与 `agy-go-replay/v1` JSON 步进回放。
- **后台保活与自更新（`SystemPlugin.kt` + `KeepAliveAndUpdateScreen`）**：识别小米/华为/荣耀/OPPO/vivo/三星 ROM 并提供省电豁免及厂商自启动直达，支持检查 GitHub Releases 最新 APK 并验证下载安装，并提供 4 套 `<activity-alias>` 桌面图标无感切换（先启用目标别名再禁用旧别名）。

## 5. 文件交付、交互卡片、自动化与体验增强

- **文件交付卡片与多格式富预览**：`phone_deliver_file` MCP 工具将代理生成的文件校验并拷贝到安全暂存目录（可选同时复制到 `Download/AGY-Go/`），返回带 SHA-256、MIME、体积的结构化载荷；`DeliveredFilesCard` 在对话气泡中直接渲染可操作交付卡（站内富预览、存到下载、系统分享、本地 APK 安装）；`RichFilePreviewSheet` 内置 CSV 表格、ZIP 目录树、HTML/SVG、Markdown、代码与图片预览。
- **内置可交互可视化卡片（`agy-visual-cards` Skill）**：`GuestWorkspaceSetup.kt` 自动同步 `~/.gemini/skills/agy-visual-cards/SKILL.md` 引导 `agy` 输出 ` ```agy-card ` JSON 块；客户端 `visual_card_parser.dart` / `visual_charts.dart` / `visual_card_view.dart` 原生渲染折线图、柱状图、环形图、KPI 指标卡、对比表与交互式参数计算器（实时滑块联动），失败时优雅降级为原始代码块。
- **后台防孤儿回收与本地定时任务**：`ProcessReaper.kt` 遍历 `/proc/<pid>/stat` 在免 Root 条件下按叶子优先顺序回收 `agy`/`proot`/`appine` 子进程树，接入 `AgyService.onTaskRemoved()` 与 `onDestroy()`；`ScheduledTaskRunner.kt` + `ScheduledTaskReceiver.kt` 结合 `AlarmManager.setAndAllowWhileIdle` 支持每小时/每日/每周定时触发无头 `agy -p <prompt> --output-format text`，按任务独立配置权限模式并推送完成通知与执行日志。
- **多标签终端、自适应分栏与会话追踪**：`TerminalScreen` 支持最多 8 个独立标签页、粘滞 `Ctrl`/`Alt` 快捷键、复制/粘贴与字号缩放；`HomeShell` 在宽屏（`>= 840dp`）启用可折叠左侧常驻会话栏；对话支持点击时间戳、首问自动生成中文会话标题（不覆盖用户自定义标题）、会话详情页工具轨迹一键跳转对应回合，以及 `SubagentLineageCard` 子代理血缘树与 `ActivityHeatmapPage` 52 周活跃度热力图。
- **双语主题与精简模式**：`AppStrings` 响应中/英实时切换；`wallpaper_palette.dart` 从壁纸提取色度加权主色配合 `AppAccent.fromSeedColor` 驱动整套主题与自选种子色；`SlimModeConfig` 允许按需隐藏桌宠、动态流体玻璃、快捷栏与侧栏模块。

