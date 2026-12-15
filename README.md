<p align="center">
  <img src="docs/logo.png" width="96" height="96" alt="AGY Go Logo" />
</p>

<h1 align="center">AGY Go</h1>

<p align="center">
  <b>Google <a href="https://github.com/google-antigravity/antigravity-cli">Antigravity CLI (<code>agy</code>)</a> 的 Android 免 Root 本机客户端与全功能助手</b><br />
  <sub>Appine Debian 13 · Native Bionic · PRoot Ubuntu · Official 136-Plugin Marketplace · SAF Host-FUSE · Shizuku Virtual Display · Liquid Glass UI</sub>
</p>

<p align="center">
  <a href="https://github.com/Kailian5922/agy-go/releases/latest"><img src="https://img.shields.io/github/v/release/Kailian5922/agy-go?style=flat-square&color=5E81F4&logo=github" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/Android-8.0%2B%20%7C%20arm64-3DDC84?style=flat-square&logo=android&logoColor=white" alt="Android 8.0+ arm64" />
  <img src="https://img.shields.io/badge/Runtime-Appine%20%7C%20Bionic%20%7C%20PRoot-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Appine + Bionic + PRoot" />
  <a href="https://antigravity.google/terms/"><img src="https://img.shields.io/badge/ToS-Unmodified%20agy%20CLI-2BB673?style=flat-square" alt="ToS Compliant" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0-lightgrey?style=flat-square" alt="AGPL-3.0" /></a>
</p>

> **English:** Unofficial open-source Android client & on-device runtime for the unmodified Google Antigravity CLI (`agy`) — no root or Termux needed. Runs on **Appine Debian 13 (default)**, **Native Bionic**, or **PRoot Ubuntu**, with the **official 136-plugin Marketplace & OAuth 2.1**, **SAF Host-FUSE & DocumentsProvider**, **SSH remote control**, **Shizuku Virtual Display MCP phone control**, **Liquid Glass UI**, and pixel pet **极其喵**. Compliant with [Antigravity ToS §6](https://antigravity.google/terms/).

---

## 📸 实机预览

<table>
  <tr>
    <th align="center">极光主页</th>
    <th align="center">模型与额度</th>
    <th align="center">本机三态引擎</th>
    <th align="center">SAF 直挂工作区</th>
    <th align="center">Shizuku 虚拟屏</th>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/01_home_aurora.jpg" width="220" alt="极光主页" /></td>
    <td align="center"><img src="docs/screenshots/02_model_quota.jpg" width="220" alt="模型与额度" /></td>
    <td align="center"><img src="docs/screenshots/03_local_engine_appine.jpg" width="220" alt="本机三态引擎" /></td>
    <td align="center"><img src="docs/screenshots/04_saf_fuse_workspace.jpg" width="220" alt="SAF 直挂工作区" /></td>
    <td align="center"><img src="docs/screenshots/05_virtual_display.jpg" width="220" alt="Shizuku 虚拟屏" /></td>
  </tr>
</table>

---

## 🐱 双形态像素桌宠「极其喵」

内置正常蓝紫 / 炫彩星光两套 12 动作像素图集，实时联动 Agent 状态，支持对话胶囊吸附与桌面悬浮窗「问一句」快问：

<table>
  <tr>
    <td align="center"><img src="docs/pet/normal_walk.gif" width="96" alt="巡逻漫步" /><br /><sub>巡逻漫步</sub></td>
    <td align="center"><img src="docs/pet/normal_coding.gif" width="96" alt="认真敲代码" /><br /><sub>认真敲代码</sub></td>
    <td align="center"><img src="docs/pet/normal_happy.gif" width="96" alt="完成庆祝" /><br /><sub>完成庆祝</sub></td>
    <td align="center"><img src="docs/pet/normal_sleep.gif" width="96" alt="抱星枕打盹" /><br /><sub>抱星枕打盹</sub></td>
    <td align="center"><img src="docs/pet/prism_thinking.gif" width="96" alt="炫彩思考" /><br /><sub>炫彩思考</sub></td>
    <td align="center"><img src="docs/pet/prism_coding.gif" width="96" alt="炫彩敲代码" /><br /><sub>炫彩敲代码</sub></td>
  </tr>
</table>

---

## 📦 下载安装

前往 **[GitHub Releases](https://github.com/Kailian5922/agy-go/releases/latest)** 下载 Android `arm64-v8a` 安装包（Android 8.0+，免 Root，支持覆盖升级与应用内自动检查更新；完整更新日志见 [CHANGELOG.md](CHANGELOG.md)）：

- **`agy-go-arm64.apk`（标准版，推荐，~20 MB）**：内置 **Appine 无头引擎（`libappine_run.so`）** 与官方插件图标，Android 11+ 默认使用 **Appine Debian 13**（镜像按需拉取），支持随时切换 **原生 Bionic** 或按需下载 **PRoot Ubuntu 24.04**。
- **`agy-go-arm64-proot.apk`（PRoot 离线版，~38 MB）**：在标准版基础上额外内置离线 PRoot + Ubuntu 24.04 arm64 rootfs，开箱即用完整 Linux 工具链。

---

## ✨ 核心特性简述

- **三态本机引擎（免 Root / 免 Termux）**：默认 **Appine Debian 13**（用户态 Linux 内核、零 `ptrace`、真 PTY），支持与 **原生 Bionic**、**PRoot Ubuntu 24.04** 一键切换，共享 `$HOME` 登录态并自动同步 `GEMINI.md` 环境上下文；支持 Google OAuth 与 `GEMINI_API_KEY` 双认证。
- **官方插件商店与完整认证闭环**：同步全部 **136 款** Google & Partner 插件与官方图标，内置 **MCP OAuth 2.1**、**Google Workspace CLI OAuth**、**内置官方兼容 GitHub（远程 MCP + `gh`）**、系统级 MCP 自动桥接、一键插件运行库、实时预检与聊天内 `<plugin-card>` 卡片；同时可视化管理 MCP / Skills / Custom Agents / Hooks。
- **SAF 零拷贝直挂与系统文件互通**：通过 Android SAF + Host-FUSE 免全盘权限直挂外部文件夹到 `/mnt/saf/...`，并通过 `DocumentsProvider` 让系统「文件」App 与第三方编辑器直接读写容器工作区。
- **SSH 远程遥控与多标签终端**：支持 SSH 直连远端 `agy acp`（指纹钉死）、官方 Web Remote Control 跳转、工作区文件/Diff/CSV/ZIP 预览，以及最多 8 标签并发的 `xterm` 终端。
- **MCP 手机操控与后台防冻结保活**：内置 15 项手机操控 MCP 工具，支持纯 Shizuku 后台虚拟屏（实时预览、触控接管、脚本录制回放与分应用安全底线）及无障碍自动回退；内置 Android 12–16 防冻结保活 v2（三级前台服务、ACP 流量 WakeLock 心跳、Shizuku 保活 v2 与进程树自动回收）。
- **生产力套件与液态玻璃视觉**：支持文件交付卡片、7 种可视化图表卡片（可导出 PNG）、本地定时任务、52 周活跃热力图、子代理协作树、语音收发、脱敏分享卡、中英双语、平板分屏、壁纸动态取色、精简模式与 **6 套自适应桌面图标**。

---

## 🛠️ 快速构建

架构说明见 [docs/architecture.md](docs/architecture.md)：

```bash
git submodule update --init --recursive
bash runtime/build-appine.sh --host-test          # 校验 Appine 补丁与 FUSE 测试
(cd app && flutter pub get && flutter analyze && flutter test)
(cd app/android && ./gradlew :app:testDebugUnitTest)
bash runtime/build-appine.sh                      # 交叉编译 libappine_run.so（需 NDK）
bash tooling/build-apk.sh --release --abi arm64   # 构建标准版 arm64 APK
```

---

## 🛡️ 合规与开源许可

- **遵循 Antigravity 服务条款第 6 条**：仅运行**未修改**的 Google 官方 `agy` 二进制，全部交互经由官方公开接口（ACP / 无头 CLI / Remote Control / 标准扩展）；不提取复用 OAuth Token，不提供代理或账号池化。非官方社区客户端，与 Google 无隶属关系。
- **GNU AGPL-3.0 开源**：本项目以 [AGPL-3.0](LICENSE) 开源；通过 Submodule（`third_party/appine`，`v1.4.0`）集成 [Appine](https://github.com/mthli/appine)（`AGPL-3.0-or-later`），所有含 `libappine_run.so` 的发行包及衍生修改须继续遵守 AGPL-3.0 并提供完整对应源码。UI 与着色器参考适配自 [DSH Go](https://github.com/ccch1mneyyy/dsh-go)、[AndroidLiquidGlass](https://github.com/Kyant0/AndroidLiquidGlass)、[Ruto-GLM](https://github.com/iamr0s/Ruto-GLM)、[Obsidian Prism](https://github.com/RMvdesi/obsidian-prism) 与 [agy-claude-style](https://github.com/0DNANCY/agy-claude-style)，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
