//! z-run Plugin C-ABI v1 adapter for `z-yaml`.
//!
//! Exports `zrun_plugin_yaml_init(engine)` so any host linked against
//! `libzrun-core.a` can link `libzyaml.a` (zero `z-value`/`z-interpreter`
//! dependency) and expose the full native SIMD `YAML` global:
//!   - `YAML.parse(text)`
//!   - `YAML.parseAll(text)`
//!   - `YAML.stringify(value)`
//!   - `YAML.validate(text)`
const std = @import("std");
const Allocator = std.mem.Allocator;
const doc_mod = @import("document.zig");
const simd = @import("simd.zig");
const number_fmt = @import("number_fmt.zig");
const Document = doc_mod.Document;
const Node = doc_mod.Node;

inline fn checkedNeed(len: usize, mult: usize, add: usize) error{OutOfMemory}!usize {
    const scaled = std.math.mul(usize, len, mult) catch return error.OutOfMemory;
    return std.math.add(usize, scaled, add) catch return error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// Minimal z-run Plugin C-ABI v1 extern declarations (matches include/zrun.h)
// ---------------------------------------------------------------------------

pub const ZRunEngine = opaque {};
pub const ZRunValue = u64;
pub const ZRunNativeFn = *const fn (
    engine: *ZRunEngine,
    user_ctx: ?*anyopaque,
    this_val: ZRunValue,
    args: [*]const ZRunValue,
    argc: usize,
) callconv(.c) ZRunValue;

extern fn zrun_abi_version() callconv(.c) u32;
extern fn zrun_new_function(engine: *ZRunEngine, name_ptr: [*]const u8, name_len: usize, arity: u16, fn_ptr: ZRunNativeFn, user_ctx: ?*anyopaque) callconv(.c) ZRunValue;
extern fn zrun_define_global(engine: *ZRunEngine, name_ptr: [*]const u8, name_len: usize, val: ZRunValue) callconv(.c) c_int;

extern fn zrun_val_undefined() callconv(.c) ZRunValue;
extern fn zrun_val_null() callconv(.c) ZRunValue;
extern fn zrun_val_bool(b: bool) callconv(.c) ZRunValue;
extern fn zrun_val_number(n: f64) callconv(.c) ZRunValue;
extern fn zrun_val_is_number(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_as_number(v: ZRunValue) callconv(.c) f64;
extern fn zrun_val_is_bool(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_as_bool(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_string(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_undefined(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_null(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_object(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_array(v: ZRunValue) callconv(.c) bool;

extern fn zrun_string_slice(v: ZRunValue, out_len: *usize) callconv(.c) ?[*]const u8;
extern fn zrun_new_string(engine: *ZRunEngine, ptr: [*]const u8, len: usize) callconv(.c) ZRunValue;

extern fn zrun_new_object(engine: *ZRunEngine) callconv(.c) ZRunValue;
extern fn zrun_set_prop(engine: *ZRunEngine, obj: ZRunValue, key_ptr: [*]const u8, key_len: usize, val: ZRunValue) callconv(.c) c_int;
extern fn zrun_get_prop(engine: *ZRunEngine, obj: ZRunValue, key_ptr: [*]const u8, key_len: usize) callconv(.c) ZRunValue;
extern fn zrun_object_keys(engine: *ZRunEngine, obj: ZRunValue) callconv(.c) ZRunValue;
extern fn zrun_new_array(engine: *ZRunEngine) callconv(.c) ZRunValue;
extern fn zrun_array_len(arr: ZRunValue) callconv(.c) usize;
extern fn zrun_array_get(arr: ZRunValue, index: usize) callconv(.c) ZRunValue;
extern fn zrun_array_push(engine: *ZRunEngine, arr: ZRunValue, val: ZRunValue) callconv(.c) c_int;

extern fn zrun_throw_type_error(engine: *ZRunEngine, msg_ptr: [*]const u8, msg_len: usize) callconv(.c) ZRunValue;
extern fn zrun_throw_error(engine: *ZRunEngine, msg_ptr: [*]const u8, msg_len: usize) callconv(.c) ZRunValue;

inline fn asString(v: ZRunValue) ?[]const u8 {
    var len: usize = 0;
    const ptr = zrun_string_slice(v, &len) orelse return null;
    return ptr[0..len];
}

inline fn throwType(engine: *ZRunEngine, msg: []const u8) ZRunValue {
    return zrun_throw_type_error(engine, msg.ptr, msg.len);
}

inline fn throwErr(engine: *ZRunEngine, msg: []const u8) ZRunValue {
    return zrun_throw_error(engine, msg.ptr, msg.len);
}

// ---------------------------------------------------------------------------
// Document -> ZRunValue (iterative, zero z-value dependency)
// ---------------------------------------------------------------------------

inline fn scalarToZRun(engine: *ZRunEngine, doc: *const Document, n: Node) ZRunValue {
    return switch (n.rawTag()) {
        .null_val => zrun_val_null(),
        .bool_false => zrun_val_bool(false),
        .bool_true => zrun_val_bool(true),
        .int => zrun_val_number(@floatFromInt(n.payload.i)),
        .float => zrun_val_number(n.payload.f),
        .string => blk: {
            const s = doc.resolveString(n);
            break :blk zrun_new_string(engine, s.ptr, s.len);
        },
        else => zrun_val_undefined(),
    };
}

fn nodeToZRun(engine: *ZRunEngine, doc: *const Document, allocator: Allocator, root_nid: u32) error{ OutOfMemory, HostError }!ZRunValue {
    const Frame = struct {
        is_map: bool,
        src_id: u32,
        cursor: usize,
        dst: ZRunValue,
    };

    const rn = doc.nodes[root_nid];
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);

    const root_val: ZRunValue = switch (rn.rawTag()) {
        .map => blk: {
            const obj = zrun_new_object(engine);
            try stack.append(allocator, .{ .is_map = true, .src_id = @intCast(rn.payload.u), .cursor = 0, .dst = obj });
            break :blk obj;
        },
        .seq => blk: {
            const arr = zrun_new_array(engine);
            try stack.append(allocator, .{ .is_map = false, .src_id = @intCast(rn.payload.u), .cursor = 0, .dst = arr });
            break :blk arr;
        },
        else => return scalarToZRun(engine, doc, rn),
    };

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.is_map) {
            const entries = doc.maps[top.src_id].entries.items;
            if (top.cursor >= entries.len) {
                _ = stack.pop();
                continue;
            }
            const e = entries[top.cursor];
            top.cursor += 1;
            const key = doc.resolveKey(e.key);
            const cn = doc.nodes[e.node_idx];
            switch (cn.rawTag()) {
                .map => {
                    const child = zrun_new_object(engine);
                    if (zrun_set_prop(engine, top.dst, key.ptr, key.len, child) != 0) return error.HostError;
                    try stack.append(allocator, .{ .is_map = true, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                .seq => {
                    const child = zrun_new_array(engine);
                    if (zrun_set_prop(engine, top.dst, key.ptr, key.len, child) != 0) return error.HostError;
                    try stack.append(allocator, .{ .is_map = false, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                else => {
                    const val = scalarToZRun(engine, doc, cn);
                    if (zrun_set_prop(engine, top.dst, key.ptr, key.len, val) != 0) return error.HostError;
                },
            }
        } else {
            const items = doc.seqs[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const cn = doc.nodes[items[top.cursor]];
            top.cursor += 1;
            switch (cn.rawTag()) {
                .map => {
                    const child = zrun_new_object(engine);
                    if (zrun_array_push(engine, top.dst, child) != 0) return error.HostError;
                    try stack.append(allocator, .{ .is_map = true, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                .seq => {
                    const child = zrun_new_array(engine);
                    if (zrun_array_push(engine, top.dst, child) != 0) return error.HostError;
                    try stack.append(allocator, .{ .is_map = false, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                else => {
                    const val = scalarToZRun(engine, doc, cn);
                    if (zrun_array_push(engine, top.dst, val) != 0) return error.HostError;
                },
            }
        }
    }

    return root_val;
}

// ---------------------------------------------------------------------------
// ZRunValue -> YAML block string serializer
// ---------------------------------------------------------------------------

fn appendYamlScalar(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const need = try checkedNeed(s.len, 4, 2);
    try out.ensureUnusedCapacity(allocator, need);
    const start = out.items.ptr + out.items.len;
    const end = simd.writeYamlScalarRaw(start, s);
    out.items.len += @intFromPtr(end) - @intFromPtr(start);
}

fn appendIndent(allocator: Allocator, out: *std.ArrayList(u8), indent: usize) !void {
    if (indent == 0) return;
    try out.appendNTimes(allocator, ' ', indent);
}

inline fn seenContains(seen: *const std.ArrayList(ZRunValue), val: ZRunValue) bool {
    for (seen.items) |v| {
        if (v == val) return true;
    }
    return false;
}

fn stringifyZRun(
    engine: *ZRunEngine,
    allocator: Allocator,
    out: *std.ArrayList(u8),
    seen: *std.ArrayList(ZRunValue),
    val: ZRunValue,
    indent: usize,
    depth: usize,
) doc_mod.YamlError!void {
    if (depth > doc_mod.DEFAULT_MAX_DEPTH) return error.DepthExceeded;

    if (zrun_val_is_null(val) or zrun_val_is_undefined(val)) {
        try out.appendSlice(allocator, "null");
        return;
    }
    if (zrun_val_is_bool(val)) {
        try out.appendSlice(allocator, if (zrun_val_as_bool(val)) "true" else "false");
        return;
    }
    if (zrun_val_is_number(val)) {
        const n = zrun_val_as_number(val);
        if (std.math.isNan(n)) {
            try out.appendSlice(allocator, ".nan");
        } else if (std.math.isPositiveInf(n)) {
            try out.appendSlice(allocator, ".inf");
        } else if (std.math.isNegativeInf(n)) {
            try out.appendSlice(allocator, "-.inf");
        } else {
            var num_buf: [number_fmt.MAX_NUMBER_BYTES]u8 = undefined;
            const end_ptr = number_fmt.writeJsNumber(&num_buf, n);
            const slice_len = @intFromPtr(end_ptr) - @intFromPtr(&num_buf);
            try out.appendSlice(allocator, num_buf[0..slice_len]);
        }
        return;
    }
    if (asString(val)) |s| {
        try appendYamlScalar(allocator, out, s);
        return;
    }
    if (zrun_val_is_array(val)) {
        if (seenContains(seen, val)) return error.CircularStructure;
        const len = zrun_array_len(val);
        if (len == 0) {
            try out.appendSlice(allocator, "[]");
            return;
        }
        try seen.append(allocator, val);
        defer _ = seen.pop();
        for (0..len) |i| {
            if (i > 0) {
                try out.append(allocator, '\n');
                try appendIndent(allocator, out, indent);
            }
            const elem = zrun_array_get(val, i);
            if ((zrun_val_is_object(elem) or zrun_val_is_array(elem)) and
                !(zrun_val_is_array(elem) and zrun_array_len(elem) == 0))
            {
                try out.appendSlice(allocator, "-\n");
                try appendIndent(allocator, out, indent + 2);
                try stringifyZRun(engine, allocator, out, seen, elem, indent + 2, depth + 1);
            } else {
                try out.appendSlice(allocator, "- ");
                try stringifyZRun(engine, allocator, out, seen, elem, indent + 2, depth + 1);
            }
        }
        return;
    }
    if (zrun_val_is_object(val)) {
        if (seenContains(seen, val)) return error.CircularStructure;
        const keys = zrun_object_keys(engine, val);
        const klen = zrun_array_len(keys);
        if (klen == 0) {
            try out.appendSlice(allocator, "{}");
            return;
        }
        try seen.append(allocator, val);
        defer _ = seen.pop();
        var written: usize = 0;
        for (0..klen) |i| {
            const k_val = zrun_array_get(keys, i);
            const k_str = asString(k_val) orelse continue;
            const prop = zrun_get_prop(engine, val, k_str.ptr, k_str.len);
            if (zrun_val_is_undefined(prop)) continue;
            if (written > 0) {
                try out.append(allocator, '\n');
                try appendIndent(allocator, out, indent);
            }
            written += 1;
            try appendYamlScalar(allocator, out, k_str);
            if (zrun_val_is_object(prop) or zrun_val_is_array(prop)) {
                const is_empty_arr = zrun_val_is_array(prop) and zrun_array_len(prop) == 0;
                const is_empty_obj = zrun_val_is_object(prop) and zrun_array_len(zrun_object_keys(engine, prop)) == 0;
                if (is_empty_arr or is_empty_obj) {
                    try out.appendSlice(allocator, ": ");
                    try stringifyZRun(engine, allocator, out, seen, prop, indent + 2, depth + 1);
                } else {
                    try out.appendSlice(allocator, ":\n");
                    try appendIndent(allocator, out, indent + 2);
                    try stringifyZRun(engine, allocator, out, seen, prop, indent + 2, depth + 1);
                }
            } else {
                try out.appendSlice(allocator, ": ");
                try stringifyZRun(engine, allocator, out, seen, prop, indent + 2, depth + 1);
            }
        }
        if (written == 0) try out.appendSlice(allocator, "{}");
        return;
    }
    try out.appendSlice(allocator, "null");
}

// ---------------------------------------------------------------------------
// Exported JS callbacks: YAML.parse, YAML.parseAll, YAML.stringify, YAML.validate
// ---------------------------------------------------------------------------

fn yamlParseFn(engine: *ZRunEngine, _: ?*anyopaque, _: ZRunValue, args: [*]const ZRunValue, argc: usize) callconv(.c) ZRunValue {
    if (argc == 0) return throwType(engine, "YAML.parse: expected string");
    const input = asString(args[0]) orelse return throwType(engine, "YAML.parse: expected string");
    const gpa = std.heap.smp_allocator;
    var doc = Document.parse(gpa, input) catch |err| {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "YAML.parse: {t}", .{err}) catch "YAML.parse: syntax error";
        return throwErr(engine, msg);
    };
    defer doc.deinit();
    if (doc.roots.len == 0) return zrun_val_null();
    return nodeToZRun(engine, &doc, gpa, doc.roots[0]) catch return throwErr(engine, "YAML.parse: host allocation error");
}

fn yamlParseAllFn(engine: *ZRunEngine, _: ?*anyopaque, _: ZRunValue, args: [*]const ZRunValue, argc: usize) callconv(.c) ZRunValue {
    if (argc == 0) return throwType(engine, "YAML.parseAll: expected string");
    const input = asString(args[0]) orelse return throwType(engine, "YAML.parseAll: expected string");
    const gpa = std.heap.smp_allocator;
    var doc = Document.parseAll(gpa, input) catch |err| {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "YAML.parseAll: {t}", .{err}) catch "YAML.parseAll: syntax error";
        return throwErr(engine, msg);
    };
    defer doc.deinit();
    const arr = zrun_new_array(engine);
    for (doc.roots) |root_nid| {
        const val = nodeToZRun(engine, &doc, gpa, root_nid) catch return throwErr(engine, "YAML.parseAll: host allocation error");
        if (zrun_array_push(engine, arr, val) != 0) return throwErr(engine, "YAML.parseAll: host array push failed");
    }
    return arr;
}

fn yamlStringifyFn(engine: *ZRunEngine, _: ?*anyopaque, _: ZRunValue, args: [*]const ZRunValue, argc: usize) callconv(.c) ZRunValue {
    const val = if (argc > 0) args[0] else zrun_val_undefined();
    const gpa = std.heap.smp_allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var seen: std.ArrayList(ZRunValue) = .empty;
    defer seen.deinit(gpa);
    stringifyZRun(engine, gpa, &out, &seen, val, 0, 0) catch |err| {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "YAML.stringify: {t}", .{err}) catch "YAML.stringify: error";
        return throwErr(engine, msg);
    };
    out.append(gpa, '\n') catch return throwErr(engine, "YAML.stringify: out of memory");
    return zrun_new_string(engine, out.items.ptr, out.items.len);
}

fn yamlValidateFn(engine: *ZRunEngine, _: ?*anyopaque, _: ZRunValue, args: [*]const ZRunValue, argc: usize) callconv(.c) ZRunValue {
    if (argc == 0) return throwType(engine, "YAML.validate: expected string");
    const input = asString(args[0]) orelse return throwType(engine, "YAML.validate: expected string");
    const gpa = std.heap.smp_allocator;
    const ok = if (doc_mod.validate(gpa, input)) |_| true else |_| false;
    return zrun_val_bool(ok);
}

/// Plugin entry point: registers `globalThis.YAML` on `engine`.
/// Returns 0 on success, non-zero on ABI mismatch or registration error.
pub export fn zrun_plugin_yaml_init(engine: *ZRunEngine) callconv(.c) c_int {
    if (zrun_abi_version() != 1) return -1;

    const yaml_obj = zrun_new_object(engine);
    if (!zrun_val_is_object(yaml_obj)) return 1;

    const parse_fn = zrun_new_function(engine, "parse", 5, 1, yamlParseFn, null);
    const parse_all_fn = zrun_new_function(engine, "parseAll", 8, 1, yamlParseAllFn, null);
    const stringify_fn = zrun_new_function(engine, "stringify", 9, 1, yamlStringifyFn, null);
    const validate_fn = zrun_new_function(engine, "validate", 8, 1, yamlValidateFn, null);

    if (zrun_set_prop(engine, yaml_obj, "parse", 5, parse_fn) != 0) return 1;
    if (zrun_set_prop(engine, yaml_obj, "parseAll", 8, parse_all_fn) != 0) return 1;
    if (zrun_set_prop(engine, yaml_obj, "stringify", 9, stringify_fn) != 0) return 1;
    if (zrun_set_prop(engine, yaml_obj, "validate", 8, validate_fn) != 0) return 1;

    return zrun_define_global(engine, "YAML", 4, yaml_obj);
}
