#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles libzyaml.a (7 POSIX targets) and libzyaml.so (3 Linux GNU
# targets) locally for z-run Plugin C-ABI v1.
#
# Usage:
#   cd ~/z-yaml && bash scripts/build-release.sh

VERSION="$(grep '\.version' build.zig.zon | sed -E 's/.*"([^"]+)".*/\1/')"
TAG="v${VERSION}"
DIST_DIR="dist/${TAG}"

STATIC_TARGETS=(
  "x86_64-linux-musl"
  "aarch64-linux-musl"
  "riscv64-linux-musl"
  "aarch64-macos"
  "x86_64-macos"
  "x86_64-freebsd"
  "aarch64-freebsd"
)

DYNAMIC_TARGETS=(
  "x86_64-linux-gnu"
  "aarch64-linux-gnu"
  "riscv64-linux-gnu"
)

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

echo "=== Building libzyaml ${TAG} (7 static .a + 3 Linux dynamic .so, ReleaseFast) ==="

BUILT_STATIC=()
FAILED_STATIC=()
BUILT_DYN=()
FAILED_DYN=()

for target in "${STATIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzyaml.a..."
  PREFIX="${DIST_DIR}/stage-a-${target}"
  if zig build lib -Dlinkage=static -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"; then
    ARCHIVE="${DIST_DIR}/libzyaml-${target}.tar.gz"
    tar -czf "${ARCHIVE}" -C "${PREFIX}" "lib/libzyaml.a"
    echo "    OK: ${ARCHIVE} ($(du -h "${ARCHIVE}" | awk '{print $1}'))"
    BUILT_STATIC+=("${target}")
  else
    echo "    FAIL (.a): ${target}"
    FAILED_STATIC+=("${target}")
  fi
  rm -rf "${PREFIX}"
done

for target in "${DYNAMIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzyaml.so..."
  PREFIX="${DIST_DIR}/stage-so-${target}"
  if zig build lib -Dlinkage=dynamic -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"; then
    ARCHIVE="${DIST_DIR}/libzyaml-${target}-shared.tar.gz"
    ARCHIVE_ABS="$(pwd)/${ARCHIVE}"; (cd "${PREFIX}" && tar -czf "${ARCHIVE_ABS}" lib/libzyaml.so*)
    echo "    OK: ${ARCHIVE} ($(du -h "${ARCHIVE}" | awk '{print $1}'))"
    BUILT_DYN+=("${target}")
  else
    echo "    FAIL (.so): ${target}"
    FAILED_DYN+=("${target}")
  fi
  rm -rf "${PREFIX}"
done

echo ""
echo "=== Generating SHA256SUMS.txt ==="
(
  cd "$DIST_DIR"
  sha256sum libzyaml-*.tar.gz > SHA256SUMS.txt
)
cat "${DIST_DIR}/SHA256SUMS.txt"

echo ""
echo "Static  Built (${#BUILT_STATIC[@]}): ${BUILT_STATIC[*]}"
[ "${#FAILED_STATIC[@]}" -gt 0 ] && echo "Static  Failed (${#FAILED_STATIC[@]}): ${FAILED_STATIC[*]}"
echo "Dynamic Built (${#BUILT_DYN[@]}): ${BUILT_DYN[*]}"
[ "${#FAILED_DYN[@]}" -gt 0 ] && echo "Dynamic Failed (${#FAILED_DYN[@]}): ${FAILED_DYN[*]}"
