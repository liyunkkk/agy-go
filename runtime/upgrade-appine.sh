#!/usr/bin/env bash
# One-command Appine upstream upgrade & contract-verification helper.
#
# Usage:
#   ./runtime/upgrade-appine.sh <new-commit-or-tag>
#
# Steps performed:
#   1. Fetches and checks out <new-commit-or-tag> in third_party/appine.
#   2. Updates APPINE_COMMIT (and APPINE_VERSION) in runtime/appine/UPSTREAM_PIN.
#   3. Copies to runtime/.work/appine-src and checks runtime/appine/patches/0001-*.patch.
#   4. Runs full agy-appine-runner host tests (including E2E AArch64 Host-FUSE test).

set -euo pipefail

if [[ $# -ne 1 || "$1" == "-h" || "$1" == "--help" ]]; then
  echo "Usage: $0 <new-commit-or-tag>" >&2
  exit 2
fi

TARGET_REF="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PIN_FILE="${SCRIPT_DIR}/appine/UPSTREAM_PIN"
PATCH_FILE="${SCRIPT_DIR}/appine/patches/0001-host-fuse-and-import-file.patch"
SUBMODULE_DIR="${REPO_ROOT}/third_party/appine"

if [[ ! -f "${SUBMODULE_DIR}/Cargo.toml" ]]; then
  git -C "${REPO_ROOT}" submodule update --init "${SUBMODULE_DIR}"
fi

echo "==> Fetching ${TARGET_REF} in third_party/appine..."
git -C "${SUBMODULE_DIR}" fetch --tags origin "${TARGET_REF}" || git -C "${SUBMODULE_DIR}" fetch --tags origin
git -C "${SUBMODULE_DIR}" checkout --detach "${TARGET_REF}"

NEW_COMMIT="$(git -C "${SUBMODULE_DIR}" rev-parse HEAD)"
NEW_VERSION="$(sed -n 's/^version = "\([^"]*\)"/\1/p' "${SUBMODULE_DIR}/Cargo.toml" | head -n1)"
NEW_VERSION="${NEW_VERSION:-unknown}"

echo "==> Updating ${PIN_FILE}: version=${NEW_VERSION}, commit=${NEW_COMMIT}"
sed -i.bak \
  -e "s/^APPINE_VERSION=.*/APPINE_VERSION=${NEW_VERSION}/" \
  -e "s/^APPINE_COMMIT=.*/APPINE_COMMIT=${NEW_COMMIT}/" \
  "${PIN_FILE}"
rm -f "${PIN_FILE}.bak"

echo "==> Checking patch compatibility and running contract tests..."
if "${SCRIPT_DIR}/build-appine.sh" --host-test; then
  echo ""
  echo "SUCCESS: Appine upgraded to ${NEW_VERSION} (${NEW_COMMIT:0:12}) and all Host-FUSE tests passed!"
  echo "Next steps:"
  echo "  1. ./runtime/build-appine.sh            # rebuild Android arm64-v8a libappine_run.so"
  echo "  2. Update THIRD_PARTY_NOTICES.md if upstream commit/version changed"
  echo "  3. Run flutter analyze && flutter test && ./gradlew :app:testDebugUnitTest"
else
  echo ""
  echo "PATCH/TEST FAILED for ${NEW_COMMIT}." >&2
  echo "Only the thin bridge in ${PATCH_FILE} (core/kernel/src/host_bridge.rs + fuse.rs tail)" >&2
  echo "needs adjustment — agy-go Kotlin/Flutter and host_fuse.rs stay untouched." >&2
  exit 1
fi
