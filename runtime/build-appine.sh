#!/usr/bin/env bash
# Build script for the Appine Debian 13 runtime backend (agy-appine-runner).
#
# Prepares a clean patched working copy of third_party/appine inside runtime/.work/appine-src
# (never modifying the submodule in place), optionally runs host contract tests, cross-compiles
# libappine_run.so for Android arm64-v8a (API 30+), and optionally bundles the SHA-256 verified
# Debian 13 ("trixie") rootfs archive into runtime/out/arm64-v8a/assets/runtime/.
#
# Usage:
#   ./runtime/build-appine.sh                      # Prepare + build arm64-v8a libappine_run.so
#   ./runtime/build-appine.sh --with-rootfs        # Also download & verify Debian 13 rootfs asset
#   ./runtime/build-appine.sh --host-test          # Prepare + run host Rust unit & E2E FUSE tests
#   ./runtime/build-appine.sh --prepare-only       # Only prepare patched runtime/.work/appine-src

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PIN_FILE="${SCRIPT_DIR}/appine/UPSTREAM_PIN"
PATCH_FILE="${SCRIPT_DIR}/appine/patches/0001-host-fuse-and-import-file.patch"
RUNNER_DIR="${SCRIPT_DIR}/appine/runner"
WORK_SRC="${SCRIPT_DIR}/.work/appine-src"
CACHE_DIR="${SCRIPT_DIR}/.cache/appine"
OUT_ROOT="${SCRIPT_DIR}/out/arm64-v8a"

if [[ ! -f "${PIN_FILE}" ]]; then
  echo "error: missing ${PIN_FILE}" >&2
  exit 1
fi
# shellcheck source=appine/UPSTREAM_PIN
source "${PIN_FILE}"

MODE="android"
WITH_ROOTFS=0
ALLOW_UNPINNED=0
ROOTFS_URL="${AGY_APPINE_ROOTFS_URL:-${DEBIAN13_ROOTFS_URL}}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prepare-only)
      MODE="prepare"
      shift
      ;;
    --host-test)
      MODE="host-test"
      shift
      ;;
    --android)
      MODE="android"
      shift
      ;;
    --with-rootfs)
      WITH_ROOTFS=1
      shift
      ;;
    --allow-unpinned)
      ALLOW_UNPINNED=1
      shift
      ;;
    --rootfs-url)
      ROOTFS_URL="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

prepare_patched_source() {
  local submodule_dir="${REPO_ROOT}/${APPINE_SUBMODULE_PATH}"
  if [[ ! -f "${submodule_dir}/Cargo.toml" ]]; then
    echo "==> Initializing git submodule ${APPINE_SUBMODULE_PATH}..."
    git -C "${REPO_ROOT}" submodule update --init --depth 1 "${APPINE_SUBMODULE_PATH}"
  fi

  local actual_commit
  actual_commit="$(git -C "${submodule_dir}" rev-parse HEAD)"
  if [[ "${ALLOW_UNPINNED}" -eq 0 && "${actual_commit}" != "${APPINE_COMMIT}" ]]; then
    echo "error: ${APPINE_SUBMODULE_PATH} is at ${actual_commit}, expected pinned ${APPINE_COMMIT}" >&2
    echo "hint: run ./runtime/upgrade-appine.sh ${actual_commit} or pass --allow-unpinned" >&2
    exit 1
  fi

  echo "==> Preparing clean Appine work copy at ${WORK_SRC} (${actual_commit:0:12})..."
  rm -rf "${WORK_SRC}"
  mkdir -p "$(dirname "${WORK_SRC}")"
  git clone --quiet --no-hardlinks "${submodule_dir}" "${WORK_SRC}"
  git -C "${WORK_SRC}" checkout --quiet --detach "${actual_commit}"

  echo "==> Applying agy-go host-bridge patch..."
  git -C "${WORK_SRC}" apply --check "${PATCH_FILE}"
  git -C "${WORK_SRC}" apply "${PATCH_FILE}"
}

run_host_tests() {
  echo "==> Running agy-appine-runner host tests (including E2E AArch64 FUSE test)..."
  (cd "${RUNNER_DIR}" && cargo test)
}

build_android_runner() {
  echo "==> Cross-compiling agy-appine-runner for aarch64-linux-android (API 30)..."
  mkdir -p "${OUT_ROOT}/jniLibs/arm64-v8a"
  local bin_path=""

  # Bionic headers in NDK <= 27 define a legacy PAGE_MASK macro that collides with
  # appine-engine's internal PAGE_MASK under -Werror. Opt into the NDK 28+ behavior
  # consistently across all NDK versions, and align PT_LOAD segments for 16KB devices.
  local cflags="${CFLAGS_aarch64_linux_android:+${CFLAGS_aarch64_linux_android} }-D__BIONIC_NO_PAGE_SIZE_MACRO"
  local rustflags="${CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS:+${CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS} }-C link-arg=-Wl,-z,max-page-size=16384"

  if command -v cargo-ndk >/dev/null 2>&1; then
    (
      cd "${RUNNER_DIR}"
      CFLAGS_aarch64_linux_android="${cflags}" \
      CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="${rustflags}" \
      cargo ndk -t arm64-v8a -p 30 -- build --profile android-release --bin appine-run
    )
    bin_path="${RUNNER_DIR}/target/aarch64-linux-android/android-release/appine-run"
  else
    # Fallback without cargo-ndk: locate NDK toolchain directly.
    local ndk_home="${ANDROID_NDK_HOME:-${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_ROOT:-}}}"
    local sdk_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
    if [[ -z "${ndk_home}" && -n "${sdk_root}" && -d "${sdk_root}/ndk" ]]; then
      ndk_home="$(find "${sdk_root}/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n1)"
    fi
    if [[ -z "${ndk_home}" || ! -d "${ndk_home}" ]]; then
      echo "error: neither cargo-ndk nor Android NDK (ANDROID_NDK_HOME / ANDROID_NDK_LATEST_HOME / ANDROID_HOME/ndk) is available" >&2
      exit 1
    fi
    local prebuilt="${ndk_home}/toolchains/llvm/prebuilt/linux-x86_64/bin"
    local cc="${prebuilt}/aarch64-linux-android30-clang"
    local ar="${prebuilt}/llvm-ar"
    if [[ ! -x "${cc}" ]]; then
      echo "error: Android NDK clang not found at ${cc}" >&2
      exit 1
    fi
    (
      cd "${RUNNER_DIR}"
      CC_aarch64_linux_android="${cc}" \
      AR_aarch64_linux_android="${ar}" \
      CFLAGS_aarch64_linux_android="${cflags}" \
      CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="${cc}" \
      CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="${rustflags}" \
      cargo build --target aarch64-linux-android --profile android-release --bin appine-run
    )
    bin_path="${RUNNER_DIR}/target/aarch64-linux-android/android-release/appine-run"
  fi

  install -m 0755 "${bin_path}" "${OUT_ROOT}/jniLibs/arm64-v8a/libappine_run.so"
  echo "==> Wrote ${OUT_ROOT}/jniLibs/arm64-v8a/libappine_run.so ($(du -h "${OUT_ROOT}/jniLibs/arm64-v8a/libappine_run.so" | cut -f1))"
}

fetch_debian13_rootfs() {
  mkdir -p "${CACHE_DIR}" "${OUT_ROOT}/assets/runtime"
  local cached="${CACHE_DIR}/debian13-${DEBIAN13_COMMIT:0:12}.tar.gz"
  if [[ ! -f "${cached}" ]]; then
    echo "==> Downloading Debian 13 (${DEBIAN13_CODENAME}) arm64 rootfs..."
    curl -fL --retry 3 --retry-delay 2 -o "${cached}.part" "${ROOTFS_URL}"
    mv "${cached}.part" "${cached}"
  fi
  echo "==> Verifying SHA-256 checksum..."
  local actual_sha
  actual_sha="$(sha256sum "${cached}" | awk '{print $1}')"
  if [[ "${actual_sha}" != "${DEBIAN13_ROOTFS_SHA256}" ]]; then
    echo "error: Debian 13 rootfs SHA-256 mismatch!" >&2
    echo "  expected: ${DEBIAN13_ROOTFS_SHA256}" >&2
    echo "  actual:   ${actual_sha}" >&2
    rm -f "${cached}"
    exit 1
  fi
  cp -f "${cached}" "${OUT_ROOT}/assets/runtime/appine-debian13.tar.gz"
  cat > "${OUT_ROOT}/assets/runtime/appine-manifest.json" <<EOF
{
  "backend": "appine",
  "distro": "debian-13-${DEBIAN13_CODENAME}",
  "appineVersion": "${APPINE_VERSION}",
  "appineCommit": "${APPINE_COMMIT}",
  "rootfsCommit": "${DEBIAN13_COMMIT}",
  "rootfsSha256": "${DEBIAN13_ROOTFS_SHA256}",
  "rootfsBytes": ${DEBIAN13_ROOTFS_BYTES},
  "license": "${APPINE_LICENSE}"
}
EOF
  echo "==> Bundled Debian 13 rootfs at ${OUT_ROOT}/assets/runtime/appine-debian13.tar.gz"
}

prepare_patched_source

case "${MODE}" in
  prepare)
    echo "==> Patched source ready at ${WORK_SRC}"
    ;;
  host-test)
    run_host_tests
    ;;
  android)
    build_android_runner
    if [[ "${WITH_ROOTFS}" -eq 1 ]]; then
      fetch_debian13_rootfs
    fi
    ;;
esac
