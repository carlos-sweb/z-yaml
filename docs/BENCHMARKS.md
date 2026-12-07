# z-yaml v0.3.0 Benchmarks & Conformance Report

## Environment & Methodology

- **CPU:** Intel(R) Core(TM) i3-10100F @ 3.60 GHz (x86_64 AVX2 / `x86_64_v3`)
- **Compiler / Runtimes:**
  - **z-yaml `v0.3.0`** — Zig `0.17.0` (`-Doptimize=ReleaseFast -Dcpu=x86_64_v3`)
  - **rapidyaml** (`biojppm/rapidyaml v0.16.0`) — G++ C++17 (`-O3 -march=native -DNDEBUG`)
  - **libyaml** (`yaml/libyaml v0.2.5`) — GCC C (`-O3 -march=native -DNDEBUG`)
  - **serde_yaml_ng** (`v0.10`) — Rust (`--release`, LTO, `RUSTFLAGS="-C target-cpu=native"`)
  - **goccy/go-yaml** (`v1.17.1`) — Go
- **Protocol:** 10 interleaved rounds via `bench/compare/run.mjs` with rotated engine order per round to cancel thermal/turbo drift. Every run verifies the exact DOM node count checksum against `manifest.json` (`k8s_manifest` 4,627 nodes; `github_actions` 1,811; `docker_compose` 3,243; `openapi_spec` 4,966; `numbers_and_flow` 6,753; `small_config` 17). Reported figures are best of 10 interleaved rounds.
- **Modes:**
  - `zyaml_doc`: Zig-native arena-backed `Document.parse` / `Document.stringifyInto` (including `deinit()` inside the timed parse loop).
  - `zyaml_gpa` / `zyaml_arn`: `JSValue` bridge (`zyaml.parse` / `zyaml.stringify`) over `c_allocator` vs `ArenaAllocator`.

---

## Official YAML 1.2.2 Conformance (`yaml/yaml-test-suite`)

`z-yaml v0.3.0` passes **100.0% (279 / 279)** of all JSON-representable valid YAML 1.2.2 test cases and **95.8% (385 / 402)** overall across the official `yaml/yaml-test-suite` (`data` branch):

| Category | Passed | Total | Rate |
| --- | ---: | ---: | ---: |
| `valid (with in.json)` | **279** | 279 | **100.0%** |
| `valid (no in.json)` *(12 non-string complex keys intentionally rejected)* | 17 | 29 | 58.6% |
| `invalid (error)` (strict rejection) | **89** | 94 | **94.7%** |
| **Overall** | **385** | **402** | **95.8%** |

---

## Parse Throughput (MB/s, best of 10 interleaved rounds — higher is better)

| Corpus | Size | `zyaml_doc` | `zyaml_gpa` | `zyaml_arn` | `rapidyaml` (C++) | `libyaml` (C) | `serde_yaml_ng` (Rust) | `go-yaml` (Go) | `zyaml_doc` vs #2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `k8s_manifest` | 80 KB | **189.5** | 91.4 | 125.3 | 78.0 | 41.1 | 23.1 | 6.2 | **2.43×** vs `rapidyaml` |
| `github_actions` | 79 KB | **555.1** | 215.9 | 294.0 | 213.5 | 72.9 | 39.5 | 9.6 | **2.60×** vs `rapidyaml` |
| `docker_compose` | 69 KB | **327.0** | 123.7 | 168.1 | 200.5 | 50.9 | 28.9 | 8.1 | **1.63×** vs `rapidyaml` |
| `openapi_spec` | 87 KB | **202.3** | 95.5 | 132.1 | 142.9 | 40.6 | 22.9 | 5.9 | **1.42×** vs `rapidyaml` |
| `numbers_and_flow` | 45 KB | **200.5** | 94.8 | 114.2 | 119.8 | 28.4 | 15.9 | 3.7 | **1.67×** vs `rapidyaml` |
| `small_config` | 206 B | **154.3** | 89.5 | 91.5 | 125.7 | 31.6 | 17.6 | 5.6 | **1.23×** vs `rapidyaml` |

---

## Stringify Throughput (MB/s, best of 10 interleaved rounds — higher is better)

| Corpus | `zyaml_doc` | `zyaml_gpa` | `zyaml_arn` | `rapidyaml` (C++) | `libyaml` (C) | `serde_yaml_ng` (Rust) | `go-yaml` (Go) | `zyaml_doc` vs #2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `k8s_manifest` | **479.5** | 390.5 | 397.9 | 386.4 | 93.7 | 39.8 | 5.2 | **1.24×** vs `rapidyaml` |
| `github_actions` | **819.8** | 696.0 | 723.5 | 585.3 | 146.9 | 69.4 | 13.0 | **1.40×** vs `rapidyaml` |
| `docker_compose` | **637.8** | 492.0 | 503.6 | 441.1 | 114.8 | 52.2 | 8.7 | **1.45×** vs `rapidyaml` |
| `openapi_spec` | **613.5** | 493.1 | 502.9 | 419.7 | 99.8 | 49.1 | 6.5 | **1.46×** vs `rapidyaml` |
| `numbers_and_flow` | **585.9** | 523.3 | 533.5 | 236.8 | 70.7 | 45.4 | 6.0 | **2.47×** vs `rapidyaml` |
| `small_config` | **392.8** | 319.2 | 316.4 | 274.6 | 68.7 | 32.9 | 5.9 | **1.43×** vs `rapidyaml` |

---

## Small-Document Latency (`small_config`, 206 B — lower is better)

| Metric | `zyaml_doc` | `zyaml_gpa` | `zyaml_arn` | `rapidyaml` | `libyaml` | `serde_yaml_ng` | `go-yaml` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `parse_ns` | **1,273 ns** | 2,195 ns | 2,147 ns | 1,563 ns | 6,214 ns | 11,152 ns | 35,100 ns |
| `stringify_ns` | **498 ns** | 613 ns | 618 ns | 712 ns | 2,776 ns | 5,763 ns | 32,372 ns |

---

## Improvement Over Baseline (`z-yaml v0.2.12` -> `v0.3.0`)

| Corpus | v0.2.12 Parse (`gpa`) | v0.3.0 Parse (`doc`) | Gain | v0.2.12 Stringify (`gpa`) | v0.3.0 Stringify (`doc`) | Gain |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `k8s_manifest` | 83.5 MB/s | **189.5 MB/s** | **2.27×** | 94.1 MB/s | **479.5 MB/s** | **5.10×** |
| `github_actions` | unsupported | **555.1 MB/s** | **new** | unsupported | **819.8 MB/s** | **new** |
| `docker_compose` | 103.7 MB/s | **327.0 MB/s** | **3.15×** | 156.2 MB/s | **637.8 MB/s** | **4.08×** |
| `openapi_spec` | 85.2 MB/s | **202.3 MB/s** | **2.37×** | 120.6 MB/s | **613.5 MB/s** | **5.09×** |
| `numbers_and_flow` | 56.5 MB/s | **200.5 MB/s** | **3.55×** | 17.2 MB/s | **585.9 MB/s** | **34.06×** |
| `small_config` | 4,928 ns | **1,273 ns** | **3.87×** | 4,528 ns | **498 ns** | **9.09×** |

---

## Reproduce Locally

Requirements: Zig 0.17+, GCC/G++, CMake, Rust/Cargo, Go 1.19+, and Node.js.

```sh
bash bench/compare/prepare.sh && node bench/compare/run.mjs 10
```

Run the official `yaml/yaml-test-suite` conformance check:

```sh
node bench/compare/run_conformance.mjs bench/compare/bin/zyaml_yamltest
```
