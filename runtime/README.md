# On-Device Linux Runtimes (Appine Debian 13 & PRoot Ubuntu 24.04)

AGY Go supports three flat, switchable on-device runtime backends that all share the same host `$HOME` (`~/.gemini` OAuth tokens, `settings.json`, `mcp_config.json`, conversations, workspaces, and Skills/Agents/Hooks/Plugins):

1. **Appine Linux (Debian 13 `trixie`, default on Android 11+ `arm64-v8a`)** — in-process user-space ARM64 Linux kernel & dynamic binary translator (`libappine_run.so`) with zero `ptrace` overhead and Host-FUSE passthrough bind mounts.
2. **Native Android Bionic (`arm64-v8a`)** — runs Google's official `android_arm64` binary directly with smallest footprint (auto-fallback on Android 8–10).
3. **PRoot Linux (Ubuntu 24.04, preserved fallback)** — classic `proot` container retained intact as a one-tap fallback and for `x86_64` emulators.

---

## 1. Appine Debian 13 Backend & Maintainability Architecture

Appine is pinned as a clean Git submodule (`third_party/appine`, recorded in `runtime/appine/UPSTREAM_PIN`) rather than copied into `agy-go`. Builds copy the submodule to the gitignored scratch directory `runtime/.work/appine-src` and apply one minimal additive patch so `third_party/appine` always remains clean.

### Thin 3-Layer Adapter Boundary

| Layer | Location | Responsibility | Changes on Appine upgrade? |
| :--- | :--- | :--- | :--- |
| **Upstream Engine (pinned)** | `third_party/appine` (`v1.4.0` / `ad9590ed`) | `appine-kernel`, `appine-hal`, `appine-engine` (no Zig/Ghostty/Vulkan) | Submodule pointer only |
| **Thin Kernel Bridge Patch** | `runtime/appine/patches/0001-host-fuse-and-import-file.patch` | Standalone `core/kernel/src/host_bridge.rs` + 4 minimal glue hunks | Only if internal kernel API changes |
| **Headless Runner & Host-FUSE** | `runtime/appine/runner/` (`agy-appine-runner` -> `libappine_run.so`) | Standard Linux FUSE 7.x passthrough (`host_fuse.rs`) + stable CLI contract (`main.rs`) | Rarely (only bridge glue) |
| **AGY Go Core** | `app/android/.../AppineRuntime.kt`, `app/lib/...` | Calls `libappine_run.so` CLI (`--import`, `--import-file`, `--bind`, `--rootfs`, `--`) | **Never** |

### Build & Test Commands

```bash
# Run host-side validation: clean patch apply, Rust build, Host-FUSE unit tests,
# and end-to-end AArch64 ELF execution inside Appine kernel
bash runtime/build-appine.sh --host-test

# Cross-compile libappine_run.so for Android arm64-v8a (requires Android NDK)
# Output: runtime/out/arm64-v8a/jniLibs/arm64-v8a/libappine_run.so
bash runtime/build-appine.sh

# Optionally also fetch and bundle Debian 13 (trixie) arm64 rootfs (~48 MB)
# into runtime/out/arm64-v8a/assets/runtime/appine-debian13.tar.gz
bash runtime/build-appine.sh --with-rootfs
```

### Upgrading Appine or Forking for Independent Maintenance

- **Upgrading to a newer upstream release**:
  ```bash
  bash runtime/upgrade-appine.sh v1.5.0   # or any commit SHA
  ```
  This updates `third_party/appine`, updates `runtime/appine/UPSTREAM_PIN`, checks patch application, and runs `./runtime/build-appine.sh --host-test`.
- **If upstream stops maintaining Appine**:
  AGY Go has zero runtime dependency on any Appine online service (the Debian 13 rootfs is fetched from pinned `debuerreotype/docker-debian-artifacts` with SHA-256 verification, and `agy` is fetched from Google's official updater with SHA-512 verification). You can point `.gitmodules` to your own fork of `appine` at any time and continue maintaining the engine independently.

### Output Layout (auto-picked up by `app/android/app/build.gradle.kts`)

```text
runtime/out/arm64-v8a/
├── assets/runtime/
│   ├── appine-debian13.tar.gz   # optional bundled Debian 13 rootfs for Appine
│   ├── appine-manifest.json     # generated metadata for bundled Debian 13 rootfs
│   └── rootfs.tar.xz            # optional bundled Ubuntu 24.04 rootfs for PRoot
└── jniLibs/arm64-v8a/
    ├── libappine_run.so         # headless Appine runner (AGPL-3.0-or-later)
    ├── libproot.so              # optional bundled PRoot binaries
    ├── libproot-loader.so
    ├── libtalloc.so
    └── libandroid-shmem.so
```

---

## 2. Optional PRoot Ubuntu 24.04 Fallback Bundle

PRoot Ubuntu 24.04 remains completely preserved both as an on-demand download inside the app and via offline pre-bundling:

```bash
bash runtime/build-rootfs.sh arm64-v8a
```

When `libproot.so` and `filesDir/runtime/rootfs` are present on device (or downloaded on demand from `EngineScreen`), users can switch back to **PRoot Ubuntu** in one tap without re-logging in.
