//! Zero-dependency, pure-Zig, SIMD-accelerated YAML 1.2 Core Schema parser,
//! validator, and serializer.
//!
//! ## Zig-Native API (`Document` / `Value`)
//! - `parse(allocator, text)` / `parseWithOptions(allocator, text, options)`
//! - `parseAll(allocator, text)` / `parseAllWithOptions(allocator, text, options)`
//! - `doc.root()` / `doc.documentCount()` / `doc.documentAt(i)`
//! - `val.tag()`, `val.get(key)`, `val.at(i)`, `val.asBool()`, `val.asInt()`,
//!   `val.asFloat()`, `val.asString()`, `val.seqIterator()`, `val.mapIterator()`
//! - `doc.stringify(allocator)` / `doc.stringifyInto(allocator, &buf)`
//! - `validate(allocator, text)` / `validateWithOptions(allocator, text, options)`
//!
//! ## Supported YAML 1.2 Core Schema Features
//! - Block mappings and sequences (including compact `- key: val` and same-indent
//!   sequences under mapping keys), explicit `?` keys.
//! - Single-line and multi-line flow collections (`{...}`, `[...]`) with trailing commas.
//! - Literal `|` and folded `>` block scalars with strip `-`, keep `+`, clip, and
//!   explicit indentation indicators.
//! - Plain, single-quoted (`'...'`), and double-quoted (`"..."`) scalars with full
//!   YAML 1.2 escapes and multi-line folding.
//! - Anchors `&`, aliases `*`, and merge keys `<<` with anti-Billion-Laughs
//!   expansion limits (`max_alias_expansions`).
//! - Standard tags (`!!str`, `!!int`, `!!float`, `!!bool`, `!!null`, `!!seq`, `!!map`),
//!   `%YAML`/`%TAG` directives, and multi-document streams (`---` / `...`).
//! - Strict UTF-8 validation and YAML 1.2 Core Schema typing.

pub const simd = @import("simd.zig");
pub const number_parse = @import("number_parse.zig");
pub const number_fmt = @import("number_fmt.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const document = @import("document.zig");

pub const version = "1.0.1";
pub const abi_version: u32 = 1;

pub const YamlError = document.YamlError;
pub const Diagnostic = diagnostic.Diagnostic;
pub const ErrorCode = diagnostic.ErrorCode;
pub const errorToCode = document.errorToCode;
pub const DEFAULT_MAX_DEPTH = document.DEFAULT_MAX_DEPTH;
pub const DEFAULT_MAX_ALIAS_EXPANSIONS = document.DEFAULT_MAX_ALIAS_EXPANSIONS;
pub const ParseOptions = document.ParseOptions;
pub const Document = document.Document;
pub const Value = document.Value;
pub const ValueTag = document.ValueTag;
pub const Tag = document.Tag;
pub const Node = document.Node;

pub const parse = Document.parse;
pub const parseWithOptions = Document.parseWithOptions;
pub const parseAll = Document.parseAll;
pub const parseAllWithOptions = Document.parseAllWithOptions;
pub const validate = document.validate;
pub const validateWithOptions = document.validateWithOptions;

test {
    @import("std").testing.refAllDecls(@This());
}
