//! Iterative, high-performance `z-value` `JSValue` bridge for `z-yaml`.
//!
//! - `parse` / `parseWithOptions` / `parseAll` / `parseAllWithOptions`:
//!   parses YAML 1.2 Core Schema via `Document` (inheriting SIMD speed, full
//!   block scalars, anchors/aliases/merge keys, tags, multi-line flow,
//!   `DepthExceeded`, and `AliasLimitExceeded`) and materializes an owned
//!   `JSValue` tree iteratively with pre-sized containers.
//! - `stringify`: iterative, direct-cursor block-style YAML serializer using
//!   zero-allocation `ZObject.properties` traversal, cycle detection
//!   (`CircularStructure`), SIMD scalar quoting, and zero-allocation Schubfach
//!   JS number formatting (no `z-number` dependency).

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const simd = @import("simd.zig");
const number_fmt = @import("number_fmt.zig");
const doc_mod = @import("document.zig");

pub const YamlError = doc_mod.YamlError;
pub const ParseOptions = doc_mod.ParseOptions;
pub const DEFAULT_MAX_DEPTH = doc_mod.DEFAULT_MAX_DEPTH;
pub const DEFAULT_MAX_ALIAS_EXPANSIONS = doc_mod.DEFAULT_MAX_ALIAS_EXPANSIONS;
const Document = doc_mod.Document;
const Node = doc_mod.Node;

// ============================================================================
// Document -> JSValue (iterative, pre-sized, shape_id-consistent)
// ============================================================================

/// Insert a `(key, val)` into a freshly constructed `ZObject` in a single hash
/// lookup, updating `shape_id` to match `ZObject.mixStructuralShape`.
fn insertProp(obj_box: anytype, key: []const u8, val: JSValue) YamlError!void {
    const o = &obj_box.value;
    const gop = o.properties.getOrPut(o.allocator, key) catch return error.OutOfMemory;
    if (gop.found_existing) {
        gop.value_ptr.value.deinit();
        gop.value_ptr.value = val;
        return;
    }
    const key_copy = o.allocator.dupe(u8, key) catch {
        o.properties.swapRemoveAt(gop.index);
        return error.OutOfMemory;
    };
    gop.key_ptr.* = key_copy;
    gop.value_ptr.* = .{ .value = val };
    if ((o.shape_id & 0x8000_0000) == 0) {
        const seed = @as(u64, o.shape_id) ^ ((@as(u64, gop.index) << 8) | 0b111);
        const h = std.hash.Wyhash.hash(seed, key);
        const folded: u32 = @truncate(h ^ (h >> 32));
        const clean = folded & 0x7FFF_FFFF;
        o.shape_id = if (clean <= 1) clean | 2 else clean;
    }
}

inline fn scalarNodeToJSValue(doc: *const Document, allocator: Allocator, n: Node) YamlError!JSValue {
    return switch (n.rawTag()) {
        .null_val => JSValue.NULL,
        .bool_false => JSValue.fromBool(false),
        .bool_true => JSValue.fromBool(true),
        .int => JSValue.fromNumber(@floatFromInt(n.payload.i)),
        .float => JSValue.fromNumber(n.payload.f),
        .string => JSValue.newString(allocator, doc.resolveString(n)) catch return error.OutOfMemory,
        else => unreachable,
    };
}

/// Convert a specific node in `doc` into an owned `JSValue` tree iteratively.
pub fn nodeToJSValue(doc: *const Document, allocator: Allocator, root_nid: u32) YamlError!JSValue {
    const Frame = struct {
        is_map: bool,
        src_id: u32,
        cursor: usize,
        dst: JSValue,
    };

    const rn = doc.nodes[root_nid];
    var root_val: JSValue = undefined;
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);

    switch (rn.rawTag()) {
        .map => {
            const mid: u32 = @intCast(rn.payload.u);
            root_val = JSValue.newObject(allocator) catch return error.OutOfMemory;
            errdefer root_val.deinit();
            const len = doc.maps[mid].entries.items.len;
            if (len > 0) {
                root_val.asObject().value.properties.ensureTotalCapacity(allocator, len) catch return error.OutOfMemory;
            }
            try stack.append(allocator, .{ .is_map = true, .src_id = mid, .cursor = 0, .dst = root_val });
        },
        .seq => {
            const sid: u32 = @intCast(rn.payload.u);
            root_val = JSValue.newArray(allocator) catch return error.OutOfMemory;
            errdefer root_val.deinit();
            try stack.append(allocator, .{ .is_map = false, .src_id = sid, .cursor = 0, .dst = root_val });
        },
        else => return scalarNodeToJSValue(doc, allocator, rn),
    }

    errdefer root_val.deinit();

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
                    const child_mid: u32 = @intCast(cn.payload.u);
                    var child_obj = JSValue.newObject(allocator) catch return error.OutOfMemory;
                    const clen = doc.maps[child_mid].entries.items.len;
                    if (clen > 0) {
                        child_obj.asObject().value.properties.ensureTotalCapacity(allocator, clen) catch {
                            child_obj.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    insertProp(top.dst.asObject(), key, child_obj) catch |err| {
                        child_obj.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_map = true, .src_id = child_mid, .cursor = 0, .dst = child_obj });
                },
                .seq => {
                    const child_sid: u32 = @intCast(cn.payload.u);
                    var child_arr = JSValue.newArray(allocator) catch return error.OutOfMemory;
                    insertProp(top.dst.asObject(), key, child_arr) catch |err| {
                        child_arr.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_map = false, .src_id = child_sid, .cursor = 0, .dst = child_arr });
                },
                else => {
                    var val = try scalarNodeToJSValue(doc, allocator, cn);
                    insertProp(top.dst.asObject(), key, val) catch |err| {
                        val.deinit();
                        return err;
                    };
                },
            }
        } else {
            const items = doc.seqs[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const child_nid = items[top.cursor];
            top.cursor += 1;
            const cn = doc.nodes[child_nid];
            switch (cn.rawTag()) {
                .map => {
                    const child_mid: u32 = @intCast(cn.payload.u);
                    var child_obj = JSValue.newObject(allocator) catch return error.OutOfMemory;
                    const clen = doc.maps[child_mid].entries.items.len;
                    if (clen > 0) {
                        child_obj.asObject().value.properties.ensureTotalCapacity(allocator, clen) catch {
                            child_obj.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    _ = top.dst.asArray().value.push(child_obj) catch {
                        child_obj.deinit();
                        return error.OutOfMemory;
                    };
                    try stack.append(allocator, .{ .is_map = true, .src_id = child_mid, .cursor = 0, .dst = child_obj });
                },
                .seq => {
                    const child_sid: u32 = @intCast(cn.payload.u);
                    var child_arr = JSValue.newArray(allocator) catch return error.OutOfMemory;
                    _ = top.dst.asArray().value.push(child_arr) catch {
                        child_arr.deinit();
                        return error.OutOfMemory;
                    };
                    try stack.append(allocator, .{ .is_map = false, .src_id = child_sid, .cursor = 0, .dst = child_arr });
                },
                else => {
                    var val = try scalarNodeToJSValue(doc, allocator, cn);
                    _ = top.dst.asArray().value.push(val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        }
    }

    return root_val;
}

/// Convert the primary document in `doc` into an owned `JSValue` tree.
pub fn documentToJSValue(doc: *const Document, allocator: Allocator) YamlError!JSValue {
    if (doc.roots.len == 0) return JSValue.NULL;
    return nodeToJSValue(doc, allocator, doc.roots[0]);
}

/// Convert all documents in a `Document` stream into an owned `JSValue` array.
pub fn documentToJSValueAll(doc: *const Document, allocator: Allocator) YamlError!JSValue {
    var arr = JSValue.newArray(allocator) catch return error.OutOfMemory;
    errdefer arr.deinit();
    for (doc.roots) |root_nid| {
        var val = try nodeToJSValue(doc, allocator, root_nid);
        _ = arr.asArray().value.push(val) catch {
            val.deinit();
            return error.OutOfMemory;
        };
    }
    return arr;
}

/// Parse the first YAML 1.2 document in `text` into an owned `JSValue` tree.
pub fn parse(allocator: Allocator, text: []const u8) YamlError!JSValue {
    return parseWithOptions(allocator, text, .{});
}

/// Parse the first YAML 1.2 document with custom `ParseOptions`.
pub fn parseWithOptions(allocator: Allocator, text: []const u8, options: ParseOptions) YamlError!JSValue {
    var doc = try Document.parseWithOptions(allocator, text, options);
    defer doc.deinit();
    return documentToJSValue(&doc, allocator);
}

/// Parse all YAML 1.2 documents in `text` into an owned `JSValue` array.
pub fn parseAll(allocator: Allocator, text: []const u8) YamlError!JSValue {
    return parseAllWithOptions(allocator, text, .{});
}

/// Parse all YAML 1.2 documents in `text` with custom `ParseOptions`.
pub fn parseAllWithOptions(allocator: Allocator, text: []const u8, options: ParseOptions) YamlError!JSValue {
    var doc = try Document.parseAllWithOptions(allocator, text, options);
    defer doc.deinit();
    return documentToJSValueAll(&doc, allocator);
}

// ============================================================================
// JSValue -> YAML 1.2 Block Stringify (iterative, direct-cursor, cycle-safe)
// ============================================================================

inline fn isScalarJS(v: JSValue) bool {
    return switch (v.tag()) {
        .array, .object => false,
        else => true,
    };
}

inline fn objectVisibleCount(obj: JSValue) usize {
    const o = &obj.asObject().value;
    const ks = o.properties.keys();
    const vs = o.properties.values();
    var count: usize = 0;
    for (ks, vs) |k, prop| {
        if (!prop.descriptor.enumerable) continue;
        if (k.len > 0 and k[0] == 0) continue;
        count += 1;
    }
    return count;
}

const JSWriter = struct {
    allocator: Allocator,
    out: std.ArrayList(u8),
    dst: [*]u8,
    end: [*]u8,
    seen: std.ArrayList(usize),

    const Frame = struct {
        is_map: bool,
        val: JSValue,
        depth: usize,
        cursor: usize,
        inline_first: bool,
    };

    fn init(allocator: Allocator) JSWriter {
        return .{
            .allocator = allocator,
            .out = .empty,
            .dst = undefined,
            .end = undefined,
            .seen = .empty,
        };
    }

    fn deinit(self: *JSWriter) void {
        self.seen.deinit(self.allocator);
    }

    inline fn flush(self: *JSWriter) void {
        if (self.out.capacity > 0) {
            self.out.items.len = @intFromPtr(self.dst) - @intFromPtr(self.out.items.ptr);
        }
    }

    fn grow(self: *JSWriter, needed: usize) YamlError!void {
        self.flush();
        try self.out.ensureUnusedCapacity(self.allocator, @max(needed, self.out.items.len + 256));
        self.dst = self.out.items.ptr + self.out.items.len;
        self.end = self.out.items.ptr + self.out.capacity;
    }

    inline fn reserve(self: *JSWriter, n: usize) YamlError!void {
        if (@intFromPtr(self.end) - @intFromPtr(self.dst) < n) {
            try self.grow(n);
        }
    }

    inline fn writeByte(self: *JSWriter, b: u8) YamlError!void {
        try self.reserve(1);
        self.dst[0] = b;
        self.dst += 1;
    }

    inline fn writeSlice(self: *JSWriter, s: []const u8) YamlError!void {
        if (s.len == 0) return;
        try self.reserve(s.len);
        @memcpy(self.dst[0..s.len], s);
        self.dst += s.len;
    }

    inline fn checkedNeed(len: usize, mult: usize, add: usize) YamlError!usize {
        const scaled = std.math.mul(usize, len, mult) catch return YamlError.OutOfMemory;
        return std.math.add(usize, scaled, add) catch return YamlError.OutOfMemory;
    }

    inline fn writeIndent(self: *JSWriter, depth: usize) YamlError!void {
        const n = std.math.mul(usize, depth, 2) catch return YamlError.OutOfMemory;
        if (n == 0) return;
        try self.reserve(n);
        @memset(self.dst[0..n], ' ');
        self.dst += n;
    }

    inline fn writeStringScalar(self: *JSWriter, s: []const u8) YamlError!void {
        try self.reserve(try checkedNeed(s.len, 4, 2));
        self.dst = simd.writeYamlScalarRaw(self.dst, s);
    }

    fn writeScalar(self: *JSWriter, v: JSValue) YamlError!void {
        switch (v.unpack()) {
            .undefined, .null, .symbol, .function => try self.writeSlice("null"),
            .boolean => |b| try self.writeSlice(if (b) "true" else "false"),
            .number => |n| {
                try self.reserve(number_fmt.MAX_NUMBER_BYTES);
                self.dst = number_fmt.writeJsNumber(self.dst, n);
            },
            .string => |box| try self.writeStringScalar(box.value.data),
            .date => |box| {
                const iso = box.value.toISOString(self.allocator) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.writeSlice("null"),
                };
                defer self.allocator.free(iso);
                try self.writeStringScalar(iso);
            },
            else => try self.writeSlice("null"),
        }
    }

    inline fn seenContains(self: *const JSWriter, addr: usize) bool {
        for (self.seen.items) |p| {
            if (p == addr) return true;
        }
        return false;
    }

    fn writeRoot(self: *JSWriter, root_val: JSValue) YamlError!void {
        try self.out.ensureTotalCapacity(self.allocator, 256);
        self.dst = self.out.items.ptr;
        self.end = self.out.items.ptr + self.out.capacity;

        if (isScalarJS(root_val)) {
            try self.writeScalar(root_val);
            try self.writeByte('\n');
            return;
        }

        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);

        if (root_val.isObject()) {
            if (objectVisibleCount(root_val) == 0) {
                try self.writeSlice("{}\n");
                return;
            }
            try self.seen.append(self.allocator, @intFromPtr(root_val.asObject()));
            try stack.append(self.allocator, .{
                .is_map = true,
                .val = root_val,
                .depth = 0,
                .cursor = 0,
                .inline_first = false,
            });
        } else {
            if (root_val.asArray().value.toSlice().len == 0) {
                try self.writeSlice("[]\n");
                return;
            }
            try self.seen.append(self.allocator, @intFromPtr(root_val.asArray()));
            try stack.append(self.allocator, .{
                .is_map = false,
                .val = root_val,
                .depth = 0,
                .cursor = 0,
                .inline_first = false,
            });
        }

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.is_map) {
                const o = &top.val.asObject().value;
                const ks = o.properties.keys();
                const vs = o.properties.values();
                var pushed = false;
                while (top.cursor < ks.len) {
                    const i = top.cursor;
                    top.cursor += 1;
                    const prop = vs[i];
                    if (!prop.descriptor.enumerable) continue;
                    const key = ks[i];
                    if (key.len > 0 and key[0] == 0) continue;

                    if (top.inline_first) {
                        top.inline_first = false;
                    } else {
                        try self.writeIndent(top.depth);
                    }
                    try self.writeStringScalar(key);
                    const v = prop.value;
                    if (isScalarJS(v)) {
                        try self.writeSlice(": ");
                        try self.writeScalar(v);
                        try self.writeByte('\n');
                    } else if (v.isObject()) {
                        if (objectVisibleCount(v) == 0) {
                            try self.writeSlice(": {}\n");
                        } else {
                            const addr = @intFromPtr(v.asObject());
                            if (self.seenContains(addr)) return YamlError.CircularStructure;
                            try self.seen.append(self.allocator, addr);
                            try self.writeSlice(":\n");
                            const child_depth = top.depth + 1;
                            try stack.append(self.allocator, .{
                                .is_map = true,
                                .val = v,
                                .depth = child_depth,
                                .cursor = 0,
                                .inline_first = false,
                            });
                            pushed = true;
                            break;
                        }
                    } else {
                        if (v.asArray().value.toSlice().len == 0) {
                            try self.writeSlice(": []\n");
                        } else {
                            const addr = @intFromPtr(v.asArray());
                            if (self.seenContains(addr)) return YamlError.CircularStructure;
                            try self.seen.append(self.allocator, addr);
                            try self.writeSlice(":\n");
                            const child_depth = top.depth + 1;
                            try stack.append(self.allocator, .{
                                .is_map = false,
                                .val = v,
                                .depth = child_depth,
                                .cursor = 0,
                                .inline_first = false,
                            });
                            pushed = true;
                            break;
                        }
                    }
                }
                if (!pushed) {
                    _ = stack.pop();
                    _ = self.seen.pop();
                }
            } else {
                const items = top.val.asArray().value.toSlice();
                var pushed = false;
                while (top.cursor < items.len) {
                    const idx = top.cursor;
                    top.cursor += 1;
                    const item = items[idx];

                    if (top.inline_first) {
                        top.inline_first = false;
                    } else {
                        try self.writeIndent(top.depth);
                    }
                    try self.writeSlice("- ");

                    if (isScalarJS(item)) {
                        try self.writeScalar(item);
                        try self.writeByte('\n');
                    } else if (item.isObject()) {
                        if (objectVisibleCount(item) == 0) {
                            try self.writeSlice("{}\n");
                        } else {
                            const addr = @intFromPtr(item.asObject());
                            if (self.seenContains(addr)) return YamlError.CircularStructure;
                            try self.seen.append(self.allocator, addr);
                            const child_depth = top.depth + 1;
                            try stack.append(self.allocator, .{
                                .is_map = true,
                                .val = item,
                                .depth = child_depth,
                                .cursor = 0,
                                .inline_first = true,
                            });
                            pushed = true;
                            break;
                        }
                    } else {
                        if (item.asArray().value.toSlice().len == 0) {
                            try self.writeSlice("[]\n");
                        } else {
                            const addr = @intFromPtr(item.asArray());
                            if (self.seenContains(addr)) return YamlError.CircularStructure;
                            try self.seen.append(self.allocator, addr);
                            const child_depth = top.depth + 1;
                            try stack.append(self.allocator, .{
                                .is_map = false,
                                .val = item,
                                .depth = child_depth,
                                .cursor = 0,
                                .inline_first = true,
                            });
                            pushed = true;
                            break;
                        }
                    }
                }
                if (!pushed) {
                    _ = stack.pop();
                    _ = self.seen.pop();
                }
            }
        }
    }
};

/// Serialize a `JSValue` tree to block-style YAML 1.2 (2-space indent).
/// Rejects circular references with `YamlError.CircularStructure`.
pub fn stringify(allocator: Allocator, value: JSValue) YamlError![]u8 {
    var w = JSWriter.init(allocator);
    defer w.deinit();
    errdefer {
        w.flush();
        w.out.deinit(allocator);
    }
    try w.writeRoot(value);
    w.flush();
    return w.out.toOwnedSlice(allocator);
}
