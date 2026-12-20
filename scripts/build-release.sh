#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles libzyaml (9 static zero-libc + 5 dynamic targets, ReleaseFast)
# and packs header + ALL targets into ONE unified archive:
#   dist/v<VERSION>/libzyaml-v<VERSION>.tar.gz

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

WINDOWS_TARGETS=(
  "x86_64-windows-gnu"
  "aarch64-windows-gnu"
)

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
STAGE="${DIST_DIR}/stage"
mkdir -p "${STAGE}/include" "${STAGE}/lib"
cp include/zyaml.h "${STAGE}/include/"

echo "=== Building libzyaml ${TAG} (9 static zero-libc + 5 dynamic targets, ReleaseFast) ==="

for target in "${STATIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzyaml.a..."
  PREFIX="${DIST_DIR}/p-${target}"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=static -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}"
  cp -a "${PREFIX}/lib/libzyaml.a" "${STAGE}/lib/${target}/"
  rm -rf "${PREFIX}"
done

for target in "${DYNAMIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzyaml.so..."
  PREFIX="${DIST_DIR}/p-${target}"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=dynamic -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}"
  cp -a "${PREFIX}/lib"/libzyaml.so* "${STAGE}/lib/${target}/"
  rm -rf "${PREFIX}"
done

for target in "${WINDOWS_TARGETS[@]}"; do
  echo "--> [${target}] Building static zyaml.lib..."
  PREFIX="${DIST_DIR}/p-${target}-static"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=static -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}"
  cp -a "${PREFIX}/lib"/*zyaml* "${STAGE}/lib/${target}/"
  rm -rf "${PREFIX}"

  echo "--> [${target}] Building dynamic zyaml.dll..."
  PREFIX="${DIST_DIR}/p-${target}-shared"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=dynamic -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}-shared"
  cp -a "${PREFIX}/bin"/*zyaml* "${STAGE}/lib/${target}-shared/" 2>/dev/null || true
  cp -a "${PREFIX}/lib"/*zyaml* "${STAGE}/lib/${target}-shared/" 2>/dev/null || true
  rm -rf "${PREFIX}"
done

ARCHIVE="libzyaml-${TAG}.tar.gz"
tar -czf "${DIST_DIR}/${ARCHIVE}" -C "${STAGE}" include lib
rm -rf "${STAGE}"

(cd "${DIST_DIR}" && sha256sum "${ARCHIVE}" > SHA256SUMS.txt && cat SHA256SUMS.txt)
echo "OK: ${DIST_DIR}/${ARCHIVE} ($(du -h "${DIST_DIR}/${ARCHIVE}" | awk '{print $1}'))"
