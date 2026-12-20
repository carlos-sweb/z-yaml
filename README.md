# Z-YAML

[![Zig Version](https://img.shields.io/badge/zig-0.17.0-orange.svg)](https://ziglang.org/)
[![YAML 1.2](https://img.shields.io/badge/YAML-1.2_Core_Schema-brightgreen.svg)](https://yaml.org/spec/1.2.2/)
[![API docs](https://img.shields.io/badge/API-Zig_docs-blue.svg)](https://carlos-sweb.github.io/z-yaml/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A **zero-dependency, pure-Zig, SIMD-accelerated YAML 1.2 Core Schema** parser, validator, serializer, and standalone C-ABI v1 library in Zig 0.17.0.

- **#1 in 12 / 12 cross-engine benchmarks** (10 interleaved rounds on x86_64 AVX2), outperforming `rapidyaml` (C++17), `libyaml` (C), `serde_yaml_ng` (Rust), and `goccy/go-yaml` (Go) in both parse (**154–542 MB/s**) and stringify (**394–861 MB/s**). See [docs/BENCHMARKS.md](docs/BENCHMARKS.md).
- **100.0% (279 / 279)** pass rate on JSON-representable valid cases in the official [yaml/yaml-test-suite](https://github.com/yaml/yaml-test-suite) (**385 / 402 = 95.8%** overall).
- **Zero external dependencies:**
  - **Zig-native Arena DOM (`Document` / `Value`)**: zero-copy plain scalars, compact 16-byte `Node` pool, hybrid FxHash mappings, O(1) `Document.deinit()`, multi-document streams (`parseAll`), and `validate()`.
  - **Standalone C-ABI v1 (`libzyaml.a` / `libzyaml.so` / `zyaml.dll` + `include/zyaml.h`)**: zero-libc static builds, strict C11 header (`-std=c11 -Wall -Wextra -Wpedantic -Werror`), explicit sentinels (`ZYAML_INVALID_INDEX`, `ZYAML_TAG_INVALID`), and O(1) map lookup (`zyaml_map_get`).

## Features

- **Block & flow collections:** nested block mappings and sequences (including compact `- key: val`, `- - - item`, same-indent sequences under mapping keys), explicit `?` keys, and single/multi-line flow `{...}` / `[...]` with trailing commas and single-pair flow mappings.
- **All YAML 1.2 scalar forms:** plain (single- and multi-line folded), single-quoted (`'...'` with `''`), double-quoted (`"..."` with full YAML 1.2 escapes + line continuation), and literal `|` / folded `>` block scalars with strip `-`, keep `+`, clip, and explicit indentation indicators.
- **YAML 1.2 Core Schema typing:** `~`/`null`/`Null`/`NULL`/empty → `null`, `true`/`false` (case variants) → `bool`, decimal / `0x` hex / `0o` octal integers, IEEE-754 floats (Eisel-Lemire parser + Giulietti Schubfach formatter) including `.inf`/`+.inf`/`-.inf`/`.nan`.
- **Anchors, aliases, merge keys, tags & directives:** `&anchor`, `*alias`, merge keys `<<` (single map or list of maps), standard tags (`!!str`, `!!int`, `!!float`, `!!bool`, `!!null`, `!!seq`, `!!map`, non-specific `!`, verbatim `!<tag:...>`), `%YAML`/`%TAG` directives, and multi-document streams (`---` / `...`).
- **Hardened against hostile inputs:** strict UTF-8 validation, iterative flow parser and iterative serializer, configurable `max_depth` (`DepthExceeded`), anti-Billion-Laughs `max_alias_expansions` (`AliasLimitExceeded`), strict tab-indentation enforcement (`TabIndentation`), overflow-checked buffer reservations, and OOM-injection testing (`std.testing.checkAllAllocationFailures`).

## Performance Snapshot (best of 10 interleaved rounds, MB/s)

| Corpus | `zyaml_doc` Parse | `rapidyaml` Parse | `libyaml` Parse | `zyaml_doc` Stringify | `rapidyaml` Stringify | `libyaml` Stringify |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `k8s_manifest` (80 KB) | **192.9** | 79.6 | 41.4 | **488.4** | 385.3 | 92.8 |
| `github_actions` (79 KB) | **542.0** | 212.5 | 73.0 | **861.0** | 582.3 | 148.4 |
| `docker_compose` (69 KB) | **328.6** | 198.1 | 50.8 | **648.2** | 444.2 | 114.8 |
| `openapi_spec` (87 KB) | **203.6** | 142.9 | 40.2 | **628.1** | 413.7 | 99.3 |
| `numbers_and_flow` (45 KB) | **200.7** | 119.7 | 28.2 | **600.5** | 242.1 | 70.4 |
| `small_config` (206 B) | **153.6** (`1,279 ns`) | 126.5 (`1,553 ns`) | 31.7 (`6,201 ns`) | **394.2** (`496 ns`) | 280.0 (`698 ns`) | 69.2 (`2,756 ns`) |

## Usage

### Zig-Native `Document` DOM

```zig
const zyaml = @import("zyaml");

var doc = try zyaml.parse(allocator,
    \\defaults: &def
    \\  port: 8080
    \\server:
    \\  <<: *def
    \\  host: localhost
    \\script: |
    \\  echo "ready"
);
defer doc.deinit();

const host = doc.root().get("server").?.get("host").?.asString().?;
const port = doc.root().get("server").?.get("port").?.asInt().?;

const out = try doc.stringify(allocator);
defer allocator.free(out);
```

### Multi-Document Streams

```zig
var stream = try zyaml.parseAll(allocator, "---\na: 1\n---\nb: 2\n");
defer stream.deinit();
// stream.documentCount() == 2
// stream.documentAt(0).?.get("a").?.asInt().? == 1
```

### Standalone C11 C-ABI v1 (`include/zyaml.h`)

```c
#include "zyaml.h"

ZYamlDocument *doc = zyaml_parse(yaml, len);
size_t root = zyaml_doc_root(doc);
size_t srv  = zyaml_map_get(doc, root, "server", 6);
size_t port = zyaml_map_get(doc, srv, "port", 4);
int64_t p   = zyaml_node_i64(doc, port);

zyaml_str_t out = zyaml_stringify(doc);
zyaml_string_free(out);
zyaml_free(doc);
```

## Build & Test

Requires Zig 0.17.0 or newer.

```sh
zig build test
zig build test -Doptimize=ReleaseFast
zig build lib -Dlinkage=both -Doptimize=ReleaseFast
zig build docs
```

[Browse the generated Zig API documentation](https://carlos-sweb.github.io/z-yaml/).

## License

MIT
