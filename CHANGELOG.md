# Changelog

All notable changes to **AGY Go** are documented in this file.

## [v2.0.0] - 2026-12-14

> **25 commits · 299 files changed (+47,105 / -1,261)** since `v1.0.0`.
> Same package ID (`io.github.kailian5922.agy_go`) and release signing key — upgrades cleanly in-place from `v1.0.0` and CI test APKs.

### Highlights & New Features

#### 1. Appine Linux (Debian 13) Default On-Device Engine & 3-Mode Runtime Switcher
- Integrated [Appine](https://github.com/mthli/appine) (`v1.4.0` submodule) as headless `libappine_run.so` with in-process user-space Linux kernel, ARM64 binary translation, real PTY support, isolated `TMPDIR`, and zero `ptrace` overhead.
- Added 3-mode on-device engine switcher (**Appine Debian 13 (default on Android 11+)** / **Native Android Bionic** / **PRoot Ubuntu 24.04 (fallback)**) sharing a unified host `$HOME` with zero re-login across backends.
- Auto-syncs global `GEMINI.md` runtime environment context whenever switching between Appine, PRoot, and Native Bionic.

#### 2. Official Antigravity Plugin Marketplace (136 Plugins), Native OAuth 2.1 & Built-in GitHub Support
- Integrated the official Google Antigravity Plugin Marketplace (`antigravity.google/api/marketplace` live sync + full 136-plugin offline baseline with bundled 96×96 official WebP brand icons).
- Added Desktop-parity `PluginDetailPage` with screenshot gallery, full Markdown README, crisp native `Shields.io` badges, GitHub image URL normalization, starter prompt chips, and Skills / MCP / Agents / Rules / Hooks tabs; added 「More Plugins」 discovery and GitHub URL / Marketplace ID / local folder installation.
- **Native MCP OAuth 2.1** (RFC 9728/8414 discovery, DCR, PKCE, loopback callback + manual callback paste fallback) for Cloudflare, Linear, Figma, Notion, and other OAuth remote MCP servers.
- **Native Google Workspace CLI OAuth 2.0** (`gdrive`, `gmail`, `gdocs`, `gsheets`, `gslides`, `gcalendar`) with pure-Dart binary pre-download (zero `curl` requirement), unified `.gemini/antigravity-cli` data dir, Map `auth.json` support, safe `--client-id` / `--scopes` forwarding, and `agy /plugin` managed-auth reset shortcut.
- **Built-in Official-Compatible GitHub Plugin**: automatically falls back to a bundled GitHub plugin connecting **GitHub Official Remote MCP (`https://api.githubcopilot.com/mcp/`)** + `gh` CLI launcher when `github@antigravity-plugins-official` is unavailable in `agy` CLI; saving a GitHub PAT syncs both remote MCP and `plugin_data/github/token.json` (`gh` / `git` HTTPS).
- **Systemic Plugin MCP Bridging, Runtime Deps & Live Preflight**: automatically bridges ready plugin MCP servers (keyless, variable-configured, hybrid OAuth, and available stdio) into chat sessions; added one-tap Appine/PRoot runtime toolchain installer (`curl`, `git`, `jq`, `python3`, `node`, `gh`), live preflight health check card, and native Mist Glass rendering for inline `<plugin-card catalog-id="..."></plugin-card>` tags in chat.

#### 3. SAF Host-FUSE Direct Mount & Android DocumentsProvider
- Added `saf_fuse.rs` + `SafBridgeServer` / `SafMountStore` to mount Android SAF-granted folders directly into Appine containers at `/mnt/saf/...` without requiring `MANAGE_EXTERNAL_STORAGE`.
- Added `AgyDocumentsProvider` so Android's system Files app and third-party editors can directly browse and edit AGY Go workspaces and container files.

#### 4. Productivity & DSH Go Tier 1 + Tier 2 Parity Pack
- **File Delivery & Rich Previews**: `phone_deliver_file` MCP delivery cards (APK install, preview, save to `Downloads/AGY-Go`, share) plus pure-Dart RFC-4180 CSV table and ZIP tree viewers.
- **Interactive Visual Cards (`agy-card`)**: 7 zero-dependency `CustomPainter` chart types (with fullscreen zoom & 3x PNG export), calculator, checklist, timer, quiz, and draft-filling form cards with auto-provisioned `agy-visual-cards` skill.
- **Multi-Tab Terminal & IME Fixes**: up to 8 concurrent `xterm` tabs (SSH PTY + Appine PTY / PRoot / Native), sticky `Ctrl`/`Alt` toolbar, font zoom, and fixes for Android IME Enter/Backspace keys and re-summoning keyboard on subsequent taps.
- **Local Schedules, Activity Heatmap & Subagents**: `AlarmManager` + headless `agy -p` scheduled automations, 52-week 「来过的日子」 activity heatmap with jump-to-session, live `invoke_subagent`/`swarm` lineage panel, trajectory jump-to-turn, timestamps, and auto Chinese session titles.
- **Adaptive Layout & Personalization**: bilingual zh/en switching, wide-screen split sidebar (`>= 840dp`), wallpaper dynamic accent color, Slim Mode, and **6 Metrolist-style paired adaptive launcher icons** (preserving legacy manifest aliases for smooth upgrades).

#### 5. Android 12–16 Keep-Alive v2 & Pure-Shizuku Virtual Display Fixes
- Hardened `AgyService` against Android 12–16 and OEM freezers with 3-step FGS fallback, native ACP traffic rolling WakeLock heartbeat, opt-in continuous engine WakeLock, opt-in zero-focus silent `AudioTrack` anti-freeze anchor, live FGS/WakeLock telemetry, headless Riverpod keep-alive bridge, and non-root `/proc` `ProcessReaper`.
- Upgraded Shizuku Keep-Alive v2 (`WAKE_LOCK`, `START_FOREGROUND`, `SYSTEM_EXEMPT_FROM_POWER_RESTRICTIONS`, `HIBERNATION`, `BG_START_RESTRICTION`, `standby-bucket exempted`, phantom-process disable) with automatic renewal on reconnect.
- Fixed pure-Shizuku virtual display UI tree capture by replacing unsupported `uiautomator dump --display-id` with in-process `UiAutomation.getWindowsOnAllDisplays()`, Chromium/WebView lazy AXTree wake retry, multi-display accessibility fallback, per-app `SafetyGate` rules, and automation script recording/replay.
- Unified inline chat `ActivityStrip` and `PermissionStatusPill` to matching 32dp stadium capsules with embedded plan progress.

---

## [v1.0.0] - 2026-12-03

- Initial public release of **AGY Go** for Android 8.0+ (`arm64-v8a`), featuring Native Bionic & PRoot Ubuntu 24.04 dual runtime modes, SSH `agy acp` remote control, MCP/Skills/Agents/Hooks/Plugins management, Shizuku Virtual Display + Accessibility MCP phone control, dual-form animated pixel pet **极其喵**, Liquid Glass + Prism Aurora UI, voice I/O, redacted share cards, and GitHub Releases in-app updater.
