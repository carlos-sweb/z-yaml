#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CMP="$ROOT/bench/compare"
DEPS="$CMP/.deps"
BIN="$CMP/bin"
CORPUS="$CMP/corpus"

mkdir -p "$DEPS" "$BIN"

echo "== 1/7 Generate deterministic YAML 1.2 corpora"
node "$CMP/gen_corpus.mjs" "$CORPUS"

echo "== 2/7 Fetch & build libyaml (C, -O3 -march=native)"
if [ ! -d "$DEPS/libyaml" ]; then
  git clone --depth 1 --branch 0.2.5 https://github.com/yaml/libyaml.git "$DEPS/libyaml"
fi
gcc -O3 -march=native -DNDEBUG \
  -DYAML_VERSION_MAJOR=0 -DYAML_VERSION_MINOR=2 -DYAML_VERSION_PATCH=5 \
  -DYAML_VERSION_STRING='"0.2.5"' -DYAML_DECLARE_STATIC \
  -I"$DEPS/libyaml/include" -I"$DEPS/libyaml/src" \
  "$CMP/c_libyaml/libyaml_bench.c" \
  "$DEPS/libyaml/src/api.c" \
  "$DEPS/libyaml/src/reader.c" \
  "$DEPS/libyaml/src/scanner.c" \
  "$DEPS/libyaml/src/parser.c" \
  "$DEPS/libyaml/src/loader.c" \
  "$DEPS/libyaml/src/writer.c" \
  "$DEPS/libyaml/src/emitter.c" \
  "$DEPS/libyaml/src/dumper.c" \
  -o "$BIN/libyaml_bench"

echo "== 3/7 Fetch & build rapidyaml (C++17, -O3 -march=native)"
if [ ! -d "$DEPS/rapidyaml" ]; then
  git clone --depth 1 --recurse-submodules --shallow-submodules \
    https://github.com/biojppm/rapidyaml.git "$DEPS/rapidyaml"
fi
cmake -S "$DEPS/rapidyaml" -B "$DEPS/rapidyaml/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DRYML_BUILD_TOOLS=OFF \
  -DRYML_BUILD_TESTS=OFF \
  -DRYML_BUILD_BENCHMARKS=OFF \
  -DCMAKE_CXX_FLAGS="-O3 -march=native -DNDEBUG" >/dev/null
cmake --build "$DEPS/rapidyaml/build" --target ryml -j"$(nproc)" >/dev/null
RYML_LIB="$(find "$DEPS/rapidyaml/build" -name 'libryml.a' | head -n 1)"
C4_LIB="$(find "$DEPS/rapidyaml/build" -name 'libc4core.a' | head -n 1 || true)"
C4_INC="$DEPS/rapidyaml/ext/c4core.src"
[ -d "$C4_INC" ] || C4_INC="$DEPS/rapidyaml/ext/c4core/src"
g++ -O3 -std=c++17 -march=native -DNDEBUG \
  -I"$DEPS/rapidyaml/src" \
  -I"$C4_INC" \
  "$CMP/cpp_rapidyaml/rapidyaml_bench.cpp" \
  "$RYML_LIB" ${C4_LIB:+"$C4_LIB"} \
  -o "$BIN/rapidyaml_bench"

echo "== 4/7 Build serde_yaml_ng (Rust, release + LTO + target-cpu=native)"
( cd "$CMP/rust_yaml" && RUSTFLAGS="-C target-cpu=native" cargo build --release )
cp "$CMP/rust_yaml/target/release/yaml_rs_bench" "$BIN/yaml_rs_bench"

echo "== 5/7 Build goccy/go-yaml (Go)"
( cd "$CMP/go_yaml" && go mod tidy && go build -o "$BIN/go_yaml_bench" . )

echo "== 6/7 Fetch official yaml/yaml-test-suite (YAML 1.2.2 data branch)"
if [ ! -d "$DEPS/yaml-test-suite" ]; then
  git clone --depth 1 --branch data https://github.com/yaml/yaml-test-suite.git "$DEPS/yaml-test-suite"
fi

echo "== 7/7 Build z-yaml (Zig 0.17, ReleaseFast, x86_64_v3)"
( cd "$ROOT" && zig build xbench yamltest -Doptimize=ReleaseFast -Dcpu=x86_64_v3 )
cp "$ROOT/zig-out/bin/zyaml_xbench" "$BIN/zyaml_xbench"
cp "$ROOT/zig-out/bin/zyaml_yamltest" "$BIN/zyaml_yamltest"

echo "== All YAML benchmark & conformance assets ready in $BIN"
ls -lh "$BIN"
