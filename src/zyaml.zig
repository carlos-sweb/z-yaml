//! Pure-Zig, SIMD-accelerated YAML 1.2 Core Schema parser, validator, and serializer.
//!
//! Two APIs share one single-pass SIMD engine:
//! 1. **High-performance Arena DOM (`Document` / `Value`)**: zero-copy plain scalars,
//!    compact 16-byte `Node` pool, hybrid FxHash mappings, O(1) `Document.deinit()`,
//!    multi-document streams (`Document.parseAll`), and zero-allocation validation
//!    (`validate`).
//! 2. **Drop-in `z-value` `JSValue` bridge (`parse`, `parseAll`, `stringify`)**:
//!    interoperates seamlessly with `z-json`, `z-toml`, `z-interpreter`, and `z-run`.
//!
//! Supported YAML 1.2 Core Schema features:
//! - Block mappings and sequences (including compact `- key: val` and same-indent
//!   sequences under mapping keys), explicit `?` keys.
//! - Single-line and multi-line flow collections (`{...}`, `[...]`) with trailing commas.
//! - Literal `|` and folded `>` block scalars with strip `-`, keep `+`, clip, and
//!   explicit indentation indicators.
//! - Plain, single-quoted (`'...'`), and double-quoted (`"..."`) scalars with full
//!   YAML 1.2 escapes (`\0`, `\a`, `\b`, `\t`, `\n`, `\v`, `\f`, `\r`, `\e`, `\"`,
//!   `\/`, `\\`, `\N`, `\_`, `\L`, `\P`, `\xXX`, `\uXXXX`, `\UXXXXXXXX`, line
//!   continuation `\<LF>`) and multi-line folding.
//! - Anchors `&`, aliases `*`, and merge keys `<<` with anti-Billion-Laughs
//!   expansion limits (`max_alias_expansions`).
//! - Standard tags (`!!str`, `!!int`, `!!float`, `!!bool`, `!!null`, `!!seq`, `!!map`),
//!   `%YAML` / `%TAG` directives, and multi-document streams (`---` / `...`).
//! - YAML 1.2 Core Schema scalars: `~`/`null`/`Null`/`NULL`, `true`/`false` (case
//!   variants), decimal / `0x` hex / `0o` octal integers, IEEE-754 floats including
//!   `.inf`/`+.inf`/`-.inf`/`.nan`.

pub const simd = @import("simd.zig");
pub const number_parse = @import("number_parse.zig");
pub const number_fmt = @import("number_fmt.zig");
pub const document = @import("document.zig");
pub const jsvalue_bridge = @import("jsvalue_bridge.zig");

pub const YamlError = document.YamlError;
pub const DEFAULT_MAX_DEPTH = document.DEFAULT_MAX_DEPTH;
pub const DEFAULT_MAX_ALIAS_EXPANSIONS = document.DEFAULT_MAX_ALIAS_EXPANSIONS;
pub const ParseOptions = document.ParseOptions;
pub const Document = document.Document;
pub const Value = document.Value;
pub const ValueTag = document.ValueTag;
pub const Tag = document.Tag;
pub const Node = document.Node;

pub const validate = document.validate;
pub const validateWithOptions = document.validateWithOptions;

pub const parse = jsvalue_bridge.parse;
pub const parseWithOptions = jsvalue_bridge.parseWithOptions;
pub const parseAll = jsvalue_bridge.parseAll;
pub const parseAllWithOptions = jsvalue_bridge.parseAllWithOptions;
pub const stringify = jsvalue_bridge.stringify;

test {
    @import("std").testing.refAllDecls(@This());
}
