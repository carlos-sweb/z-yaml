//! Zero-libc, agnostic C-ABI v1 for libzyaml (YAML 1.2 Core Schema).
const std = @import("std");
const zyaml = @import("zyaml.zig");
const Document = zyaml.Document;
const Value = zyaml.Value;

const alloc = std.heap.smp_allocator;

pub const INVALID_INDEX: usize = std.math.maxInt(usize);
pub const INVALID_TAG: u32 = std.math.maxInt(u32);

pub const ZYamlStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const empty_str: ZYamlStr = .{ .ptr = "", .len = 0 };
const null_str: ZYamlStr = .{ .ptr = null, .len = 0 };

inline fn toStr(s: []const u8) ZYamlStr {
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

inline fn tagCode(t: zyaml.Tag) u32 {
    return switch (t) {
        .null_val => 0,
        .bool_false, .bool_true => 1,
        .int => 2,
        .float => 3,
        .string => 4,
        .seq => 5,
        .map => 6,
    };
}

pub export fn zyaml_abi_version() callconv(.c) u32 {
    return zyaml.abi_version;
}

pub export fn zyaml_version() callconv(.c) [*:0]const u8 {
    return zyaml.version;
}

pub export fn zyaml_validate(input: ?[*]const u8, input_len: usize) callconv(.c) bool {
    if (input == null and input_len > 0) return false;
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    zyaml.validate(alloc, slice) catch return false;
    return true;
}

fn parseInternal(
    input: ?[*]const u8,
    input_len: usize,
    max_depth: u32,
    max_alias_expansions: u32,
    parse_all: bool,
) ?*Document {
    if (input == null and input_len > 0) return null;
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    const opts: zyaml.ParseOptions = .{
        .max_depth = if (max_depth == 0) zyaml.DEFAULT_MAX_DEPTH else max_depth,
        .max_alias_expansions = if (max_alias_expansions == 0) zyaml.DEFAULT_MAX_ALIAS_EXPANSIONS else max_alias_expansions,
    };
    const doc_ptr = alloc.create(Document) catch return null;
    doc_ptr.* = (if (parse_all)
        Document.parseAllWithOptions(alloc, slice, opts)
    else
        Document.parseWithOptions(alloc, slice, opts)) catch {
        alloc.destroy(doc_ptr);
        return null;
    };
    return doc_ptr;
}

pub export fn zyaml_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*Document {
    return parseInternal(input, input_len, 0, 0, false);
}

pub export fn zyaml_parse_opts(
    input: ?[*]const u8,
    input_len: usize,
    max_depth: u32,
    max_alias_expansions: u32,
) callconv(.c) ?*Document {
    return parseInternal(input, input_len, max_depth, max_alias_expansions, false);
}

pub export fn zyaml_parse_all(input: ?[*]const u8, input_len: usize) callconv(.c) ?*Document {
    return parseInternal(input, input_len, 0, 0, true);
}

pub export fn zyaml_parse_all_opts(
    input: ?[*]const u8,
    input_len: usize,
    max_depth: u32,
    max_alias_expansions: u32,
) callconv(.c) ?*Document {
    return parseInternal(input, input_len, max_depth, max_alias_expansions, true);
}

pub export fn zyaml_free(doc: ?*Document) callconv(.c) void {
    const d = doc orelse return;
    d.deinit();
    alloc.destroy(d);
}

pub export fn zyaml_stringify(doc: ?*const Document) callconv(.c) ZYamlStr {
    const d = doc orelse return null_str;
    const s = d.stringify(alloc) catch return null_str;
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

pub export fn zyaml_string_free(s: ZYamlStr) callconv(.c) void {
    const p = s.ptr orelse return;
    if (s.len == 0) return;
    alloc.free(p[0..s.len]);
}

pub export fn zyaml_doc_count(doc: ?*const Document) callconv(.c) usize {
    const d = doc orelse return 0;
    return d.roots.len;
}

pub export fn zyaml_doc_root(doc: ?*const Document) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (d.roots.len == 0) return INVALID_INDEX;
    return d.roots[0];
}

pub export fn zyaml_doc_root_at(doc: ?*const Document, doc_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (doc_idx >= d.roots.len) return INVALID_INDEX;
    return d.roots[doc_idx];
}

pub export fn zyaml_node_tag(doc: ?*const Document, idx: usize) callconv(.c) u32 {
    const d = doc orelse return INVALID_TAG;
    if (idx >= d.nodes.len) return INVALID_TAG;
    return tagCode(d.nodes[idx].rawTag());
}

pub export fn zyaml_node_bool(doc: ?*const Document, idx: usize) callconv(.c) bool {
    const d = doc orelse return false;
    if (idx >= d.nodes.len) return false;
    return d.nodes[idx].rawTag() == .bool_true;
}

pub export fn zyaml_node_i64(doc: ?*const Document, idx: usize) callconv(.c) i64 {
    const d = doc orelse return 0;
    if (idx >= d.nodes.len) return 0;
    const n = d.nodes[idx];
    return if (n.rawTag() == .int) n.payload.i else 0;
}

pub export fn zyaml_node_f64(doc: ?*const Document, idx: usize) callconv(.c) f64 {
    const d = doc orelse return 0.0;
    if (idx >= d.nodes.len) return 0.0;
    const n = d.nodes[idx];
    return switch (n.rawTag()) {
        .float => n.payload.f,
        .int => @floatFromInt(n.payload.i),
        else => 0.0,
    };
}

pub export fn zyaml_node_str(doc: ?*const Document, idx: usize) callconv(.c) ZYamlStr {
    const d = doc orelse return null_str;
    if (idx >= d.nodes.len) return null_str;
    const n = d.nodes[idx];
    if (n.rawTag() != .string) return null_str;
    return toStr(d.resolveString(n));
}

pub export fn zyaml_node_len(doc: ?*const Document, idx: usize) callconv(.c) usize {
    const d = doc orelse return 0;
    if (idx >= d.nodes.len) return 0;
    const v: Value = .{ .doc = d, .idx = @intCast(idx) };
    return v.len();
}

pub export fn zyaml_seq_at(doc: ?*const Document, seq_idx: usize, elem_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (seq_idx >= d.nodes.len) return INVALID_INDEX;
    const n = d.nodes[seq_idx];
    if (n.rawTag() != .seq) return INVALID_INDEX;
    const items = d.seqs[@intCast(n.payload.u)].items.items;
    if (elem_idx >= items.len) return INVALID_INDEX;
    return items[elem_idx];
}

pub export fn zyaml_map_key_at(doc: ?*const Document, map_idx: usize, entry_idx: usize) callconv(.c) ZYamlStr {
    const d = doc orelse return null_str;
    if (map_idx >= d.nodes.len) return null_str;
    const n = d.nodes[map_idx];
    if (n.rawTag() != .map) return null_str;
    const entries = d.maps[@intCast(n.payload.u)].entries.items;
    if (entry_idx >= entries.len) return null_str;
    return toStr(d.resolveKey(entries[entry_idx].key));
}

pub export fn zyaml_map_val_at(doc: ?*const Document, map_idx: usize, entry_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (map_idx >= d.nodes.len) return INVALID_INDEX;
    const n = d.nodes[map_idx];
    if (n.rawTag() != .map) return INVALID_INDEX;
    const entries = d.maps[@intCast(n.payload.u)].entries.items;
    if (entry_idx >= entries.len) return INVALID_INDEX;
    return entries[entry_idx].node_idx;
}

pub export fn zyaml_map_get(
    doc: ?*const Document,
    map_idx: usize,
    key: ?[*]const u8,
    key_len: usize,
) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (map_idx >= d.nodes.len) return INVALID_INDEX;
    if (key == null and key_len > 0) return INVALID_INDEX;
    const key_slice: []const u8 = if (key) |p| p[0..key_len] else "";
    const v: Value = .{ .doc = d, .idx = @intCast(map_idx) };
    const found = v.get(key_slice) orelse return INVALID_INDEX;
    return found.idx;
}
