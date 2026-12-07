# Z-YAML

[![Zig Version](https://img.shields.io/badge/zig-0.17.0-orange.svg)](https://ziglang.org/)
[![YAML 1.2](https://img.shields.io/badge/YAML-1.2_Core_Schema-brightgreen.svg)](https://yaml.org/spec/1.2.2/)
[![API docs](https://img.shields.io/badge/API-Zig_docs-blue.svg)](https://carlos-sweb.github.io/z-yaml/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A **pure-Zig, SIMD-accelerated YAML 1.2 Core Schema** parser, validator, and serializer in Zig 0.17.0, part of the [z-*](https://github.com/carlos-sweb) micro-library ecosystem.

- **#1 in 12 / 12 cross-engine benchmarks** (10 interleaved rounds on x86_64 AVX2), outperforming `rapidyaml` (C++17), `libyaml` (C), `serde_yaml_ng` (Rust), and `goccy/go-yaml` (Go) in both parse (**154–555 MB/s**) and stringify (**393–820 MB/s**). See [docs/BENCHMARKS.md](docs/BENCHMARKS.md).
- **100.0% (279 / 279)** pass rate on JSON-representable valid cases in the official [yaml/yaml-test-suite](https://github.com/yaml/yaml-test-suite) (**385 / 402 = 95.8%** overall).
- **Two APIs sharing one SIMD engine:**
  - **Arena DOM (`Document` / `Value`)**: zero-copy plain scalars, compact 16-byte `Node` pool, hybrid FxHash mappings, O(1) `Document.deinit()`, multi-document streams (`Document.parseAll`), and `validate()`.
  - **`JSValue` bridge (`parse`, `parseAll`, `stringify`)**: drop-in interoperability with [z-value](https://github.com/carlos-sweb/z-value), [z-json](https://github.com/carlos-sweb/z-json), [z-toml](https://github.com/carlos-sweb/z-toml), [z-interpreter](https://github.com/carlos-sweb/z-interpreter), and [z-run](https://github.com/carlos-sweb/z-run).

## Features

- **Block & flow collections:** nested block mappings and sequences (including compact `- key: val`, `- - - item`, same-indent sequences under mapping keys), explicit `?` keys, and single/multi-line flow `{...}` / `[...]` with trailing commas and single-pair flow mappings.
- **All YAML 1.2 scalar forms:** plain (single- and multi-line folded), single-quoted (`'...'` with `''`), double-quoted (`"..."` with full YAML 1.2 escapes `\0 \a \b \t \n \v \f \r \e \" \/ \\ \N \_ \L \P \xXX \uXXXX \UXXXXXXXX` + line continuation), and literal `|` / folded `>` block scalars with strip `-`, keep `+`, clip, and explicit indentation indicators.
- **YAML 1.2 Core Schema typing:** `~`/`null`/`Null`/`NULL`/empty → `null`, `true`/`false` (case variants) → `bool`, decimal / `0x` hex / `0o` octal integers, IEEE-754 floats (Eisel-Lemire parser + Giulietti Schubfach formatter, zero `z-number` dependency) including `.inf`/`+.inf`/`-.inf`/`.nan`. Quoted and block scalars stay strings unless explicitly tagged.
- **Anchors, aliases, merge keys, tags & directives:** `&anchor`, `*alias`, merge keys `<<` (single map or list of maps), standard tags (`!!str`, `!!int`, `!!float`, `!!bool`, `!!null`, `!!seq`, `!!map`, non-specific `!`, verbatim `!<tag:...>`), `%YAML`/`%TAG` directives, and multi-document streams (`---` / `...`).
- **Hardened against hostile inputs:** iterative flow parser and iterative serializer, configurable `max_depth` (`DepthExceeded`), anti-Billion-Laughs `max_alias_expansions` (`AliasLimitExceeded`), circular `JSValue` detection (`CircularStructure`), strict tab-indentation enforcement (`TabIndentation`), and full OOM-injection testing (`std.testing.checkAllAllocationFailures`).

## Performance Snapshot (best of 10 interleaved rounds, MB/s)

| Corpus | `zyaml_doc` Parse | `rapidyaml` Parse | `libyaml` Parse | `zyaml_doc` Stringify | `rapidyaml` Stringify | `libyaml` Stringify |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `k8s_manifest` (80 KB) | **189.5** | 78.0 | 41.1 | **479.5** | 386.4 | 93.7 |
| `github_actions` (79 KB) | **555.1** | 213.5 | 72.9 | **819.8** | 585.3 | 146.9 |
| `docker_compose` (69 KB) | **327.0** | 200.5 | 50.9 | **637.8** | 441.1 | 114.8 |
| `openapi_spec` (87 KB) | **202.3** | 142.9 | 40.6 | **613.5** | 419.7 | 99.8 |
| `numbers_and_flow` (45 KB) | **200.5** | 119.8 | 28.4 | **585.9** | 236.8 | 70.7 |
| `small_config` (206 B) | **154.3** (`1,273 ns`) | 125.7 (`1,563 ns`) | 31.6 (`6,214 ns`) | **392.8** (`498 ns`) | 274.6 (`712 ns`) | 68.7 (`2,776 ns`) |

Full methodology, `zyaml_gpa`/`zyaml_arn`, `serde_yaml_ng` (Rust), `go-yaml` (Go), and baseline comparisons are in [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

## Usage

### High-performance `Document` DOM

```zig
const zyaml = @import("zyaml");

var doc = try zyaml.Document.parse(allocator,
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

### Multi-document streams & `JSValue` bridge

```zig
const zyaml = @import("zyaml");

var value = try zyaml.parse(allocator, "name: app\nports: [80, 443]\n");
defer value.deinit();

const yaml_out = try zyaml.stringify(allocator, value);
defer allocator.free(yaml_out);

var docs = try zyaml.parseAll(allocator, "---\na: 1\n---\nb: 2\n");
defer docs.deinit();
```

## Reproduce Locally

Run unit and hardening tests:

```sh
zig build test --summary all
```

Run the full cross-engine benchmark suite (vs `rapidyaml`, `libyaml`, `serde_yaml_ng`, `go-yaml`) and official `yaml-test-suite` conformance check:

```sh
bash bench/compare/prepare.sh && node bench/compare/run.mjs 10
node bench/compare/run_conformance.mjs bench/compare/bin/zyaml_yamltest
```

## API Documentation

[Browse the generated Zig API documentation](https://carlos-sweb.github.io/z-yaml/).

Generate locally with Zig 0.17.0:

```sh
zig build docs
python3 -m http.server 8000 --directory zig-out/docs
```

## License

MIT
