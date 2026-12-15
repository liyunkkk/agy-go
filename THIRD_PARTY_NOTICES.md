# Third-Party Notices

AGY Go is licensed under the GNU Affero General Public License v3.0 (see [LICENSE](LICENSE)).
This file lists third-party source code, fonts, and icons adapted or bundled in this repository.

> Brand & mascot separation: No proprietary brand marks, launcher icons, whale graphics, or mascot packs from DSH Go (`ASSETS.md`) are included in AGY Go. AGY Go uses its own original geometric brand mark. The desktop pet 「极其喵」 is a derivative work based on a widely circulated AI-generated character image with no identifiable copyright holder; its dual-form pixel-art atlases (AI-assisted), animations, state switching and interactions were made by the AGY Go author and are unrelated to DSH Go.

## 1. DSH Go (AGPL-3.0)

- **Project**: DSH Go — https://github.com/ccch1mneyyy/dsh-Go
- **License**: GNU Affero General Public License v3.0
- **Usage**: Flutter UI architecture and visual system (`app/lib/ui/theme/`, `app/lib/ui/common/`, `app/lib/ui/shell/`, `app/lib/ui/chat/`, `app/lib/ui/workspace/`, `app/lib/ui/features/`, `app/lib/ui/settings/`), and Android phone storage mounting design (`app/android/.../runtime/PhoneStorage.kt`).
- **Modifications (2026-11-25)**: Adapted for Google Antigravity CLI (`agy acp`), Android native Bionic + PRoot execution, multi-workspace ACP `cwd` mounting, SSH SFTP browsing, and Flutter 3.50 `material_ui`.

## 2. PiPilot (MIT)

- **Project**: PiPilot — https://github.com/CikeSeven/pi_pilot
- **Copyright**: Copyright (c) 2026 CikeSeven
- **License**: MIT
- **Usage**: Upstream chat UI primitives, drawer gesture recognizer, sheet helpers, and theme foundations inherited via DSH Go.

## 3. Phosphor Icons (MIT)

- **Project**: Phosphor Icons 2.1.1 — https://phosphoricons.com (`@phosphor-icons/core`)
- **Copyright**: Copyright (c) 2023 Phosphor Icons
- **License**: MIT
- **Files**: `app/assets/fonts/DshIcons.ttf`, `app/lib/ui/theme/dsh_glyphs.dart`, `app/lib/ui/theme/app_icons.dart`.

## 4. JetBrains Mono (SIL OFL 1.1)

- **Project**: JetBrains Mono — https://github.com/JetBrains/JetBrainsMono
- **Copyright**: Copyright 2020 The JetBrains Mono Project Authors
- **License**: SIL Open Font License 1.1 (full text in `app/assets/fonts/OFL.txt`)
- **Files**: `app/assets/fonts/JetBrainsMono-Regular.ttf`, `JetBrainsMono-Italic.ttf`, `JetBrainsMono-Medium.ttf`, `JetBrainsMono-Bold.ttf`.

## 5. AndroidLiquidGlass / Backdrop (Apache-2.0)

- **Project**: AndroidLiquidGlass (`io.github.kyant0:backdrop`) — https://github.com/Kyant0/AndroidLiquidGlass
- **Copyright**: Copyright 2025 Kyant
- **License**: Apache License 2.0
- **Usage**: Rounded-rect SDF meniscus refraction equations, `circleMap` curvature profile, 7-band prismatic chromatic dispersion weights, vibrancy color math, directional Fresnel highlight optics, and interactive damped-spring magnifying droplet controls (`LiquidToggle`, `LiquidSlider`, `DampedDragAnimation`, and `SegmentedPill` lens overlay) adapted to Flutter Impeller GLSL (`app/shaders/liquid_glass.frag`, `app/lib/ui/theme/liquid_glass.dart`, `app/lib/ui/theme/glass.dart`, `app/lib/ui/common/liquid_controls.dart`, `app/lib/ui/common/segmented_pill.dart`).

## 6. Ruto-GLM, Shizuku-API & AndroidHiddenApiBypass (Apache-2.0)

- **Project**: Ruto-GLM — https://github.com/iamr0s/Ruto-GLM (Apache License 2.0)
- **Libraries**: Rikka Shizuku API (`dev.rikka.shizuku:api`, `provider` — Apache-2.0) & LSPosed AndroidHiddenApiBypass (`org.lsposed.hiddenapibypass:hiddenapibypass` — Apache-2.0)
- **Usage**: Shizuku privileged `UserService` multi-display architecture, `VirtualDisplay` lifecycle & `PixelCopy`/`screencap` capture, `IInputManager` multi-display gesture/key injection with cubic swipe easing, fuzzy app-label launcher, built-in auxiliary `InputMethodService` switching, and live virtual-display `SurfaceView` preview adapted into AGY Go's MCP phone-control backend (`app/android/.../phone/RutoShizukuUserService.kt`, `ShizukuPhoneBridge.kt`, `AgyPhoneInputMethodService.kt`, `RutoUiXmlParser.kt`, `VirtualDisplayPlatformView.kt`, `app/lib/ui/phone/virtual_display_preview_page.dart`).

## 7. Obsidian Prism (GPL-3.0) & agy-claude-style (MIT)

- **Projects**:
  - Obsidian Prism — https://github.com/RMvdesi/obsidian-prism (GNU General Public License v3.0)
  - agy-claude-style — https://github.com/0DNANCY/agy-claude-style (MIT License)
- **Usage**: Bottom-anchored volumetric fBm horizon aurora, curved perspective halftone dot-matrix wave, color loops, and IGN anti-banding dithering shader ported to Flutter Impeller GLSL (`app/shaders/prism_aurora.frag`, `app/lib/ui/theme/prism_aurora.dart`) for AGY Go's no-wallpaper homepage backdrop.

## 8. Appine (AGPL-3.0-or-later) & Debian 13 (`trixie`)

- **Project**: Appine — https://github.com/mthli/appine
- **Copyright**: Copyright (C) 2026 Matthew Lee
- **License**: GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`)
- **Pinned Revision**: Git submodule `third_party/appine` pinned at `ad9590ed437327bf082b6b485eaff6f1478a40b3` (`v1.4.0`, tracked in `runtime/appine/UPSTREAM_PIN`).
- **Usage**: Headless user-space ARM64 Linux kernel and dynamic binary translation engine (`appine-kernel`, `appine-hal`, `appine-engine`) embedded as standalone executable `libappine_run.so` (built from `runtime/appine/runner/`), providing AGY Go's default Debian 13 (`trixie`) Linux runtime backend on Android `arm64-v8a` (API 30+).
- **Modifications (2026-12-12)**:
  - Minimal additive kernel bridge patch `runtime/appine/patches/0001-host-fuse-and-import-file.patch` adding `core/kernel/src/host_bridge.rs` (host-side Linux FUSE 7.x passthrough mount attachment, single-file store import `import_host_file`, `ensure_store_dir`, and `init_user_ns` FUSE permission handling).
  - Standalone headless runner crate `runtime/appine/runner/` (`agy-appine-runner`) implementing Linux FUSE 7.x passthrough bind mounts and CLI orchestration.
- **Additional Upstream Notices**:
  - `third_party/appine/core/kernel/src/tty.rs` incorporates line-discipline code derived from Fuchsia Starnix (`BSD-3-Clause`).
  - Guest Linux userland uses the official Debian 13 (`trixie`) arm64 minimal rootfs from `debuerreotype/docker-debian-artifacts` (pinned commit `e36653f9967231373aeba7cff2102fd004ac4f4a`, SHA-256 `dfb68c024d5cdf4872bb7f0be8d63874aa6d0b7a0050f1b06169573e34ea543a`), distributed under the respective free software licenses of its constituent Debian packages.
- **Corresponding Source**: Full source code for AGY Go, `runtime/appine/runner/`, `runtime/appine/patches/`, and the pinned `third_party/appine` submodule is provided in this repository under GNU AGPL-3.0 (see [LICENSE](LICENSE)).

