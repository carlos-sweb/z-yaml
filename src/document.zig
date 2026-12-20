//! Arena-backed YAML 1.2 Core Schema Document parser, validator, and serializer.
//!
//! Architecture:
//! - Single `std.heap.ArenaAllocator` owns the 32-byte zero-padded backing copy,
//!   unescaped string buffer, flat 16-byte `Node` pool, sequence/mapping pools,
//!   and lazy hash indices. `Document.deinit()` frees everything in O(1).
//! - Single-pass byte-cursor parser with `@Vector(32, u8)` SIMD indentation,
//!   plain-scalar, line-end, and quoted-string scanning.
//! - Hybrid mapping storage: linear scan with inline FxHash for `<= 16` entries,
//!   lazily upgrading to an open-addressing hash table (`<= 50%` load factor) for
//!   larger mappings; duplicate keys overwrite in place per YAML semantics.
//! - Full YAML 1.2 Core Schema: block mappings/sequences (including compact
//!   `- key: val` and same-indent sequences under mapping keys), single & multi-
//!   line flow collections, literal `|` and folded `>` block scalars (chomping
//!   `-`/`+`/clip + explicit indentation), single & double-quoted strings with
//!   full YAML 1.2 escapes and line folding, anchors `&`, aliases `*`, merge keys
//!   `<<` (with anti-Billion-Laughs `max_alias_expansions`), standard tags
//!   (`!!str`, `!!int`, `!!float`, `!!bool`, `!!null`), explicit `?` keys,
//!   `%YAML`/`%TAG` directives, and multi-document streams (`parseAll`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const simd = @import("simd.zig");
const number_parse = @import("number_parse.zig");
const number_fmt = @import("number_fmt.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const Diagnostic = diagnostic.Diagnostic;
pub const ErrorCode = diagnostic.ErrorCode;

/// Errors reported while parsing, validating, or serializing YAML documents.
pub const YamlError = error{
    TabIndentation,
    UnsupportedBlockScalar,
    UnsupportedFeature,
    UnexpectedToken,
    UnexpectedEnd,
    UnterminatedString,
    InvalidEscape,
    BadIndentation,
    DepthExceeded,
    CircularStructure,
    AliasLimitExceeded,
    UnknownAlias,
    InvalidUtf8,
    OutOfMemory,
};

pub const DEFAULT_MAX_DEPTH: u32 = 512;
pub const DEFAULT_MAX_ALIAS_EXPANSIONS: u32 = 10_000;

pub const ParseOptions = struct {
    max_depth: u32 = DEFAULT_MAX_DEPTH,
    max_alias_expansions: u32 = DEFAULT_MAX_ALIAS_EXPANSIONS,
    /// Optional out-parameter populated only when parsing/validation fails
    /// (zero overhead on the success hot path).
    diagnostic: ?*Diagnostic = null,
};

pub fn errorToCode(err: YamlError) ErrorCode {
    return switch (err) {
        YamlError.TabIndentation => .tab_indentation,
        YamlError.UnsupportedBlockScalar => .unsupported_block_scalar,
        YamlError.UnsupportedFeature => .unsupported_feature,
        YamlError.UnexpectedToken => .unexpected_token,
        YamlError.UnexpectedEnd => .unexpected_end,
        YamlError.UnterminatedString => .unterminated_string,
        YamlError.InvalidEscape => .invalid_escape,
        YamlError.BadIndentation => .bad_indentation,
        YamlError.DepthExceeded => .depth_exceeded,
        YamlError.CircularStructure => .circular_structure,
        YamlError.AliasLimitExceeded => .alias_limit_exceeded,
        YamlError.UnknownAlias => .unknown_alias,
        YamlError.InvalidUtf8 => .invalid_utf8,
        YamlError.OutOfMemory => .out_of_memory,
    };
}

pub const Tag = enum(u4) {
    null_val = 0,
    bool_false = 1,
    bool_true = 2,
    int = 3,
    float = 4,
    string = 5,
    seq = 6,
    map = 7,
};

pub const ValueTag = enum {
    null_val,
    bool,
    int,
    float,
    string,
    seq,
    map,
};

/// Compact 16-byte DOM node.
pub const Node = extern struct {
    meta: u64,
    payload: extern union {
        u: u64,
        i: i64,
        f: f64,
    },

    pub inline fn rawTag(self: Node) Tag {
        return @fromBackingInt(@intCast(@as(u4, @truncate(self.meta & 0xF))));
    }

    pub inline fn makeNull() Node {
        return .{ .meta = @backingInt(Tag.null_val), .payload = .{ .u = 0 } };
    }

    pub inline fn makeBool(b: bool) Node {
        return .{ .meta = @backingInt(if (b) Tag.bool_true else Tag.bool_false), .payload = .{ .u = 0 } };
    }

    pub inline fn makeInt(v: i64) Node {
        return .{ .meta = @backingInt(Tag.int), .payload = .{ .i = v } };
    }

    pub inline fn makeFloat(v: f64) Node {
        return .{ .meta = @backingInt(Tag.float), .payload = .{ .f = v } };
    }

    pub inline fn makeString(offset: u64, len: u32, in_str_buf: bool, plain_safe: bool) Node {
        const flags: u64 = @as(u64, @backingInt(Tag.string)) |
            (@as(u64, @intFromBool(in_str_buf)) << 4) |
            (@as(u64, @intFromBool(plain_safe)) << 5) |
            (@as(u64, len) << 32);
        return .{ .meta = flags, .payload = .{ .u = offset } };
    }

    pub inline fn stringLen(self: Node) usize {
        return @intCast(self.meta >> 32);
    }

    pub inline fn stringInStrBuf(self: Node) bool {
        return ((self.meta >> 4) & 1) != 0;
    }

    pub inline fn stringIsPlainSafe(self: Node) bool {
        return ((self.meta >> 5) & 1) != 0;
    }

    pub inline fn makeSeq(seq_id: u32) Node {
        return .{ .meta = @backingInt(Tag.seq), .payload = .{ .u = seq_id } };
    }

    pub inline fn makeMap(map_id: u32) Node {
        return .{ .meta = @backingInt(Tag.map), .payload = .{ .u = map_id } };
    }
};

comptime {
    std.debug.assert(@sizeOf(Node) == 16);
}

pub const KeyRef = struct {
    offset: u32,
    len: u32,
    in_str_buf: bool,
    plain_safe: bool,
};

pub const MapEntry = struct {
    key: KeyRef,
    hash: u32,
    node_idx: u32,
};

const HASH_THRESHOLD: usize = 16;

pub const MapData = struct {
    entries: std.ArrayList(MapEntry) = .empty,
    buckets: []u32 = &.{},
};

pub const SeqData = struct {
    items: std.ArrayList(u32) = .empty,
};

inline fn hashKey(bytes: []const u8) u32 {
    var h: u64 = 0x517cc1b727220a95 ^ bytes.len;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
        h = (std.math.rotl(u64, h, 5) ^ w) *% 0x517cc1b727220a95;
    }
    while (i < bytes.len) : (i += 1) {
        h = (std.math.rotl(u64, h, 5) ^ bytes[i]) *% 0x517cc1b727220a95;
    }
    return @truncate(h ^ (h >> 32));
}

/// Arena-backed parsed YAML 1.2 document (or multi-document stream via `parseAll`).
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    backing: []const u8,
    str_buf: []const u8,
    nodes: []const Node,
    maps: []const MapData,
    seqs: []const SeqData,
    roots: []const u32,

    /// Parse the first YAML 1.2 document with default options.
    pub fn parse(allocator: Allocator, input: []const u8) YamlError!Document {
        return parseWithOptions(allocator, input, .{});
    }

    /// Parse the first YAML 1.2 document with custom `ParseOptions`.
    pub fn parseWithOptions(allocator: Allocator, input: []const u8, options: ParseOptions) YamlError!Document {
        return parseInternal(allocator, input, options, false);
    }

    /// Parse all documents in a YAML 1.2 multi-document stream (`---` / `...`).
    pub fn parseAll(allocator: Allocator, input: []const u8) YamlError!Document {
        return parseAllWithOptions(allocator, input, .{});
    }

    /// Parse all documents in a YAML 1.2 stream with custom `ParseOptions`.
    pub fn parseAllWithOptions(allocator: Allocator, input: []const u8, options: ParseOptions) YamlError!Document {
        return parseInternal(allocator, input, options, true);
    }

    fn parseInternal(allocator: Allocator, input: []const u8, options: ParseOptions, parse_all: bool) YamlError!Document {
        if (options.diagnostic) |d| d.* = .{};

        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        // Strip UTF-8 BOM if present at stream start.
        var src = input;
        var bom_shift: usize = 0;
        if (src.len >= 3 and src[0] == 0xEF and src[1] == 0xBB and src[2] == 0xBF) {
            src = src[3..];
            bom_shift = 3;
        }
        if (!simd.isValidUtf8(src)) {
            if (options.diagnostic) |d| {
                const bad_off = bom_shift + diagnostic.findInvalidUtf8Offset(src);
                d.* = Diagnostic.fromErrorCode(.invalid_utf8, input, bad_off);
            }
            return YamlError.InvalidUtf8;
        }

        const padded_len = std.math.add(usize, src.len, simd.PAD_BYTES) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return YamlError.OutOfMemory;
        };
        const padded = aa.alloc(u8, padded_len) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return YamlError.OutOfMemory;
        };
        if (src.len > 0) @memcpy(padded[0..src.len], src);
        @memset(padded[src.len..padded_len], 0);

        var parser = Parser{
            .aa = aa,
            .backing = padded[0..src.len],
            .ptr = padded.ptr,
            .len = src.len,
            .pos = 0,
            .max_depth = options.max_depth,
            .max_alias_expansions = options.max_alias_expansions,
            .alias_expansions = 0,
            .str_buf = .empty,
            .nodes = .empty,
            .maps = .empty,
            .seqs = .empty,
            .roots = .empty,
            .anchors = .empty,
            .flow_seq_scratch = .empty,
        };

        const est_nodes = @max(@as(usize, 32), src.len / 10);
        parser.nodes.ensureTotalCapacity(aa, est_nodes) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return YamlError.OutOfMemory;
        };
        parser.maps.ensureTotalCapacity(aa, @max(@as(usize, 8), src.len / 64)) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return YamlError.OutOfMemory;
        };
        parser.seqs.ensureTotalCapacity(aa, @max(@as(usize, 8), src.len / 64)) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return YamlError.OutOfMemory;
        };

        if (parse_all) {
            parser.parseStream() catch |err| {
                if (options.diagnostic) |d| {
                    d.* = Diagnostic.fromErrorCode(errorToCode(err), input, bom_shift + parser.pos);
                }
                return err;
            };
            // Guarantee `doc.root()` always has an in-bounds sentinel null node even
            // when an empty stream yields `roots.len == 0`.
            if (parser.nodes.items.len == 0) {
                _ = parser.addNode(Node.makeNull()) catch {
                    if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
                    return YamlError.OutOfMemory;
                };
            }
        } else {
            const root_nid = parser.parseSingleDocument() catch |err| {
                if (options.diagnostic) |d| {
                    d.* = Diagnostic.fromErrorCode(errorToCode(err), input, bom_shift + parser.pos);
                }
                return err;
            };
            parser.roots.append(aa, root_nid) catch {
                if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
                return YamlError.OutOfMemory;
            };
        }

        return .{
            .arena = arena,
            .backing = parser.backing,
            .str_buf = parser.str_buf.items,
            .nodes = parser.nodes.items,
            .maps = parser.maps.items,
            .seqs = parser.seqs.items,
            .roots = parser.roots.items,
        };
    }

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Return the primary (first) document root `Value`.
    pub inline fn root(self: *const Document) Value {
        if (self.roots.len == 0) return .{ .doc = self, .idx = 0 };
        return .{ .doc = self, .idx = self.roots[0] };
    }

    /// Number of documents parsed (1 for `parse`, 0..N for `parseAll`).
    pub inline fn documentCount(self: *const Document) usize {
        return self.roots.len;
    }

    /// Return the `i`-th document root in a stream parsed with `parseAll`.
    pub inline fn documentAt(self: *const Document, i: usize) ?Value {
        if (i >= self.roots.len) return null;
        return .{ .doc = self, .idx = self.roots[i] };
    }

    pub inline fn resolveKey(self: *const Document, ref: KeyRef) []const u8 {
        const base = if (ref.in_str_buf) self.str_buf else self.backing;
        return base[ref.offset .. ref.offset + ref.len];
    }

    pub inline fn resolveString(self: *const Document, n: Node) []const u8 {
        const off: usize = @intCast(n.payload.u);
        const slen = n.stringLen();
        const base = if (n.stringInStrBuf()) self.str_buf else self.backing;
        return base[off .. off + slen];
    }

    pub fn countNodes(self: *const Document) usize {
        if (self.roots.len == 0) return 0;
        return self.root().countNodes();
    }

    /// Serialize the primary document to block-style YAML 1.2 (2-space indent).
    pub fn stringify(self: *const Document, allocator: Allocator) YamlError![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.stringifyInto(allocator, &out);
        return out.toOwnedSlice(allocator);
    }

    /// Append this document's YAML 1.2 representation to `out`.
    pub fn stringifyInto(self: *const Document, allocator: Allocator, out: *std.ArrayList(u8)) YamlError!void {
        const est = @max(@as(usize, 64), self.backing.len + self.backing.len / 4);
        try out.ensureUnusedCapacity(allocator, est);
        var w = Writer.init(self, allocator, out);
        defer w.deinit();
        if (self.roots.len > 0) {
            try w.writeRoot(self.roots[0]);
        } else {
            try w.writeSlice("null\n");
        }
        w.flush();
    }
};

/// Lightweight handle to a value inside a `Document`.
pub const Value = struct {
    doc: *const Document,
    idx: u32,

    pub inline fn node(self: Value) Node {
        return self.doc.nodes[self.idx];
    }

    pub inline fn rawTag(self: Value) Tag {
        return self.node().rawTag();
    }

    pub inline fn tag(self: Value) ValueTag {
        return switch (self.rawTag()) {
            .null_val => .null_val,
            .bool_false, .bool_true => .bool,
            .int => .int,
            .float => .float,
            .string => .string,
            .seq => .seq,
            .map => .map,
        };
    }

    pub inline fn isNull(self: Value) bool {
        return self.rawTag() == .null_val;
    }

    pub inline fn asBool(self: Value) ?bool {
        return switch (self.rawTag()) {
            .bool_false => false,
            .bool_true => true,
            else => null,
        };
    }

    pub inline fn asInt(self: Value) ?i64 {
        const n = self.node();
        return if (n.rawTag() == .int) n.payload.i else null;
    }

    pub inline fn asFloat(self: Value) ?f64 {
        const n = self.node();
        return if (n.rawTag() == .float) n.payload.f else null;
    }

    pub inline fn asString(self: Value) ?[]const u8 {
        const n = self.node();
        return if (n.rawTag() == .string) self.doc.resolveString(n) else null;
    }

    pub inline fn len(self: Value) usize {
        const n = self.node();
        return switch (n.rawTag()) {
            .seq => self.doc.seqs[@intCast(n.payload.u)].items.items.len,
            .map => self.doc.maps[@intCast(n.payload.u)].entries.items.len,
            .string => n.stringLen(),
            else => 0,
        };
    }

    pub fn get(self: Value, key: []const u8) ?Value {
        const n = self.node();
        if (n.rawTag() != .map) return null;
        const m = &self.doc.maps[@intCast(n.payload.u)];
        const entries = m.entries.items;
        const h = hashKey(key);
        if (m.buckets.len == 0) {
            for (entries) |e| {
                if (e.key.len == key.len and e.hash == h) {
                    if (std.mem.eql(u8, self.doc.resolveKey(e.key), key)) {
                        return .{ .doc = self.doc, .idx = e.node_idx };
                    }
                }
            }
            return null;
        }
        const mask = m.buckets.len - 1;
        var slot = @as(usize, h) & mask;
        while (true) {
            const b = m.buckets[slot];
            if (b == 0) return null;
            const e = entries[b - 1];
            if (e.key.len == key.len and e.hash == h) {
                if (std.mem.eql(u8, self.doc.resolveKey(e.key), key)) {
                    return .{ .doc = self.doc, .idx = e.node_idx };
                }
            }
            slot = (slot + 1) & mask;
        }
    }

    pub inline fn at(self: Value, index: usize) ?Value {
        const n = self.node();
        if (n.rawTag() != .seq) return null;
        const items = self.doc.seqs[@intCast(n.payload.u)].items.items;
        if (index >= items.len) return null;
        return .{ .doc = self.doc, .idx = items[index] };
    }

    pub const SeqIterator = struct {
        doc: *const Document,
        items: []const u32,
        pos: usize = 0,

        pub inline fn next(self: *SeqIterator) ?Value {
            if (self.pos >= self.items.len) return null;
            const id = self.items[self.pos];
            self.pos += 1;
            return .{ .doc = self.doc, .idx = id };
        }
    };

    pub const MapEntryView = struct {
        key: []const u8,
        value: Value,
    };

    pub const MapIterator = struct {
        doc: *const Document,
        entries: []const MapEntry,
        pos: usize = 0,

        pub inline fn next(self: *MapIterator) ?MapEntryView {
            if (self.pos >= self.entries.len) return null;
            const e = self.entries[self.pos];
            self.pos += 1;
            return .{
                .key = self.doc.resolveKey(e.key),
                .value = .{ .doc = self.doc, .idx = e.node_idx },
            };
        }
    };

    pub inline fn seqIterator(self: Value) SeqIterator {
        const n = self.node();
        if (n.rawTag() != .seq) return .{ .doc = self.doc, .items = &.{} };
        return .{ .doc = self.doc, .items = self.doc.seqs[@intCast(n.payload.u)].items.items };
    }

    pub inline fn mapIterator(self: Value) MapIterator {
        const n = self.node();
        if (n.rawTag() != .map) return .{ .doc = self.doc, .entries = &.{} };
        return .{ .doc = self.doc, .entries = self.doc.maps[@intCast(n.payload.u)].entries.items };
    }

    pub fn countNodes(self: Value) usize {
        if (self.doc.roots.len == 1 and self.idx == self.doc.roots[0]) {
            // Count reachable nodes (note: duplicate key overwrites can leave orphan nodes,
            // so walk the tree iteratively to return the exact reachable node count).
        }
        var total: usize = 0;
        var stack_buf: [512]u32 = undefined;
        var sp: usize = 1;
        stack_buf[0] = self.idx;
        while (sp > 0) {
            sp -= 1;
            const id = stack_buf[sp];
            total += 1;
            const n = self.doc.nodes[id];
            switch (n.rawTag()) {
                .seq => {
                    for (self.doc.seqs[@intCast(n.payload.u)].items.items) |ch| {
                        if (sp < stack_buf.len) {
                            stack_buf[sp] = ch;
                            sp += 1;
                        } else {
                            total += (Value{ .doc = self.doc, .idx = ch }).countNodes();
                        }
                    }
                },
                .map => {
                    for (self.doc.maps[@intCast(n.payload.u)].entries.items) |e| {
                        if (sp < stack_buf.len) {
                            stack_buf[sp] = e.node_idx;
                            sp += 1;
                        } else {
                            total += (Value{ .doc = self.doc, .idx = e.node_idx }).countNodes();
                        }
                    }
                },
                else => {},
            }
        }
        return total;
    }
};

pub fn validate(allocator: Allocator, input: []const u8) YamlError!void {
    return validateWithOptions(allocator, input, .{});
}

pub fn validateWithOptions(allocator: Allocator, input: []const u8, options: ParseOptions) YamlError!void {
    var doc = try Document.parseWithOptions(allocator, input, options);
    doc.deinit();
}

// ============================================================================
// Single-pass YAML 1.2 Core Schema Parser
// ============================================================================

const ExplicitTag = enum {
    none,
    str,
    int,
    float,
    bool_tag,
    null_tag,
    seq,
    map,
    other,
};

const NodeProps = struct {
    anchor: ?[]const u8 = null,
    tag: ExplicitTag = .none,
};

const Parser = struct {
    aa: Allocator,
    backing: []const u8,
    ptr: [*]const u8,
    len: usize,
    pos: usize,
    max_depth: u32,
    max_alias_expansions: u32,
    alias_expansions: u32,
    str_buf: std.ArrayList(u8),
    nodes: std.ArrayList(Node),
    maps: std.ArrayList(MapData),
    seqs: std.ArrayList(SeqData),
    roots: std.ArrayList(u32),
    anchors: std.StringHashMapUnmanaged(u32),
    flow_seq_scratch: std.ArrayList(u32),
    custom_secondary_tag: bool = false,
    tag_handles: std.ArrayList([]const u8) = .empty,

    inline fn resolveKey(self: *const Parser, ref: KeyRef) []const u8 {
        const base = if (ref.in_str_buf) self.str_buf.items else self.backing;
        return base[ref.offset .. ref.offset + ref.len];
    }

    inline fn addNode(self: *Parser, node: Node) YamlError!u32 {
        const nid: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.aa, node);
        return nid;
    }

    inline fn newMap(self: *Parser) YamlError!struct { map_id: u32, node_idx: u32 } {
        const mid: u32 = @intCast(self.maps.items.len);
        try self.maps.append(self.aa, .{});
        const nid = try self.addNode(Node.makeMap(mid));
        return .{ .map_id = mid, .node_idx = nid };
    }

    inline fn newSeq(self: *Parser) YamlError!struct { seq_id: u32, node_idx: u32 } {
        const sid: u32 = @intCast(self.seqs.items.len);
        try self.seqs.append(self.aa, .{});
        const nid = try self.addNode(Node.makeSeq(sid));
        return .{ .seq_id = sid, .node_idx = nid };
    }

    fn rebuildMapBuckets(self: *Parser, map_id: u32, new_cap: usize) YamlError!void {
        const buckets = try self.aa.alloc(u32, new_cap);
        @memset(buckets, 0);
        const mask = new_cap - 1;
        const entries = self.maps.items[map_id].entries.items;
        for (entries, 0..) |e, idx| {
            var slot = @as(usize, e.hash) & mask;
            while (buckets[slot] != 0) slot = (slot + 1) & mask;
            buckets[slot] = @intCast(idx + 1);
        }
        self.maps.items[map_id].buckets = buckets;
    }

    fn findMapEntryIdx(self: *const Parser, map_id: u32, key_bytes: []const u8, h: u32) ?usize {
        const m = &self.maps.items[map_id];
        const entries = m.entries.items;
        if (m.buckets.len == 0) {
            for (entries, 0..) |e, i| {
                if (e.key.len == key_bytes.len and e.hash == h) {
                    if (std.mem.eql(u8, self.resolveKey(e.key), key_bytes)) return i;
                }
            }
            return null;
        }
        const mask = m.buckets.len - 1;
        var slot = @as(usize, h) & mask;
        while (true) {
            const b = m.buckets[slot];
            if (b == 0) return null;
            const i = b - 1;
            const e = entries[i];
            if (e.key.len == key_bytes.len and e.hash == h) {
                if (std.mem.eql(u8, self.resolveKey(e.key), key_bytes)) return i;
            }
            slot = (slot + 1) & mask;
        }
    }

    /// Set `(key_ref, node_idx)` in `map_id`, overwriting existing key in place (YAML semantics).
    fn setInMap(self: *Parser, map_id: u32, key_ref: KeyRef, node_idx: u32) YamlError!void {
        const key_bytes = self.resolveKey(key_ref);
        const h = hashKey(key_bytes);
        if (self.findMapEntryIdx(map_id, key_bytes, h)) |existing| {
            self.maps.items[map_id].entries.items[existing].node_idx = node_idx;
            return;
        }
        const new_idx: u32 = @intCast(self.maps.items[map_id].entries.items.len);
        try self.maps.items[map_id].entries.append(self.aa, .{
            .key = key_ref,
            .hash = h,
            .node_idx = node_idx,
        });
        const len_after = self.maps.items[map_id].entries.items.len;
        const b_len = self.maps.items[map_id].buckets.len;
        if (b_len == 0) {
            if (len_after > HASH_THRESHOLD) try self.rebuildMapBuckets(map_id, 64);
            return;
        }
        if (len_after * 2 >= b_len) {
            try self.rebuildMapBuckets(map_id, b_len * 2);
            return;
        }
        const mask = b_len - 1;
        var slot = @as(usize, h) & mask;
        const buckets = self.maps.items[map_id].buckets;
        while (buckets[slot] != 0) slot = (slot + 1) & mask;
        buckets[slot] = new_idx + 1;
    }

    /// Merge keys (`<<: *map` or `<<: [*m1, *m2]`): copy entries from `src_nid`
    /// whose keys are NOT already present in `dst_map_id`.
    fn mergeIntoMap(self: *Parser, dst_map_id: u32, src_nid: u32) YamlError!void {
        const sn = self.nodes.items[src_nid];
        switch (sn.rawTag()) {
            .map => {
                const src_mid: u32 = @intCast(sn.payload.u);
                const count = self.maps.items[src_mid].entries.items.len;
                for (0..count) |i| {
                    const e = self.maps.items[src_mid].entries.items[i];
                    const kb = self.resolveKey(e.key);
                    if (self.findMapEntryIdx(dst_map_id, kb, e.hash) == null) {
                        const cloned = try self.cloneNode(e.node_idx, 0);
                        try self.setInMap(dst_map_id, e.key, cloned);
                    }
                }
            },
            .seq => {
                const src_sid: u32 = @intCast(sn.payload.u);
                const count = self.seqs.items[src_sid].items.items.len;
                for (0..count) |i| {
                    const item_nid = self.seqs.items[src_sid].items.items[i];
                    const item_node = self.nodes.items[item_nid];
                    if (item_node.rawTag() != .map) return YamlError.UnexpectedToken;
                    const src_mid: u32 = @intCast(item_node.payload.u);
                    const ecount = self.maps.items[src_mid].entries.items.len;
                    for (0..ecount) |j| {
                        const e = self.maps.items[src_mid].entries.items[j];
                        const kb = self.resolveKey(e.key);
                        if (self.findMapEntryIdx(dst_map_id, kb, e.hash) == null) {
                            const cloned = try self.cloneNode(e.node_idx, 0);
                            try self.setInMap(dst_map_id, e.key, cloned);
                        }
                    }
                }
            },
            else => return YamlError.UnexpectedToken,
        }
    }

    /// Deep-clone a node for alias `*name` expansion, enforcing `max_alias_expansions`
    /// and `max_depth` to defeat Billion Laughs alias-bomb attacks.
    fn cloneNode(self: *Parser, src_nid: u32, depth: u32) YamlError!u32 {
        if (depth > self.max_depth) return YamlError.DepthExceeded;
        if (self.alias_expansions >= self.max_alias_expansions) return YamlError.AliasLimitExceeded;
        self.alias_expansions += 1;

        const n = self.nodes.items[src_nid];
        switch (n.rawTag()) {
            .seq => {
                const src_sid: u32 = @intCast(n.payload.u);
                const created = try self.newSeq();
                const count = self.seqs.items[src_sid].items.items.len;
                try self.seqs.items[created.seq_id].items.ensureTotalCapacity(self.aa, count);
                for (0..count) |i| {
                    const ch = self.seqs.items[src_sid].items.items[i];
                    const cloned_ch = try self.cloneNode(ch, depth + 1);
                    try self.seqs.items[created.seq_id].items.append(self.aa, cloned_ch);
                }
                return created.node_idx;
            },
            .map => {
                const src_mid: u32 = @intCast(n.payload.u);
                const created = try self.newMap();
                const count = self.maps.items[src_mid].entries.items.len;
                for (0..count) |i| {
                    const e = self.maps.items[src_mid].entries.items[i];
                    const cloned_v = try self.cloneNode(e.node_idx, depth + 1);
                    try self.setInMap(created.map_id, e.key, cloned_v);
                }
                return created.node_idx;
            },
            else => return self.addNode(n),
        }
    }

    // ------------------------------------------------------------------------
    // Line & Document-boundary helpers
    // ------------------------------------------------------------------------

    inline fn skipNewlineAt(self: *const Parser, p: usize) usize {
        if (p >= self.len) return self.len;
        if (self.ptr[p] == '\r' and p + 1 < self.len and self.ptr[p + 1] == '\n') return p + 2;
        if (self.ptr[p] == '\n' or self.ptr[p] == '\r') return p + 1;
        return p;
    }

    inline fn isLineBreak(c: u8) bool {
        return c == '\n' or c == '\r';
    }

    inline fn isWsOrBreakOrEnd(self: *const Parser, p: usize) bool {
        if (p >= self.len) return true;
        const c = self.ptr[p];
        return c == ' ' or c == '\t' or c == '\n' or c == '\r';
    }

    fn isDocStartAt(self: *const Parser, line_start: usize) bool {
        return line_start + 3 <= self.len and
            self.ptr[line_start] == '-' and self.ptr[line_start + 1] == '-' and self.ptr[line_start + 2] == '-' and
            self.isWsOrBreakOrEnd(line_start + 3);
    }

    fn isDocEndAt(self: *const Parser, line_start: usize) bool {
        return line_start + 3 <= self.len and
            self.ptr[line_start] == '.' and self.ptr[line_start + 1] == '.' and self.ptr[line_start + 2] == '.' and
            self.isWsOrBreakOrEnd(line_start + 3);
    }

    /// Skip blank lines and `#` comment lines. Does NOT skip `---` or `...`.
    /// Checks for tab indentation on block-structure lines; allows leading tabs
    /// as separation whitespace before flow collections or scalars when valid.
    fn skipBlankAndCommentLines(self: *Parser) YamlError!void {
        while (self.pos < self.len) {
            const line_start = self.pos;
            const after_sp = simd.skipSpacesPadded(self.ptr, line_start);
            if (after_sp >= self.len) {
                self.pos = self.len;
                return;
            }
            const c = self.ptr[after_sp];
            if (c == '\n' or c == '\r') {
                self.pos = self.skipNewlineAt(after_sp);
                continue;
            }
            if (c == '#') {
                const eol = simd.findLineEndPadded(self.ptr, after_sp + 1);
                self.pos = self.skipNewlineAt(eol);
                continue;
            }
            if (c == '\t') {
                // Tab on a blank/comment-only line is allowed in YAML 1.2!
                const after_ws = simd.skipInlineWsPadded(self.ptr, after_sp);
                if (after_ws >= self.len or isLineBreak(self.ptr[after_ws])) {
                    self.pos = self.skipNewlineAt(after_ws);
                    continue;
                }
                if (self.ptr[after_ws] == '#') {
                    const eol = simd.findLineEndPadded(self.ptr, after_ws + 1);
                    self.pos = self.skipNewlineAt(eol);
                    continue;
                }
                // Tabs are forbidden for block mapping/sequence indentation,
                // but allowed as separation before flow (`\t[`) or scalar (` \tbar`).
                const eol = simd.findLineEndPadded(self.ptr, after_ws);
                const fc = self.ptr[after_ws];
                const is_block_struct = (fc == '-' and (after_ws + 1 >= eol or self.ptr[after_ws + 1] == ' ' or self.ptr[after_ws + 1] == '\t')) or
                    (fc == '?' and (after_ws + 1 >= eol or self.ptr[after_ws + 1] == ' ' or self.ptr[after_ws + 1] == '\t')) or
                    (fc != '[' and fc != '{' and self.findMappingColonOnLine(after_ws, eol) != null);
                if (is_block_struct) return YamlError.TabIndentation;
                return;
            }
            return;
        }
    }

    const LineIndent = struct {
        indent: usize,
        content_pos: usize,
        had_tab: bool,
    };

    /// Measure indentation of current line (at `self.pos`).
    /// Rejects tab before block structures; returns `content_pos` past separation tabs otherwise.
    fn peekLineIndentEx(self: *const Parser) YamlError!LineIndent {
        const after_sp = simd.skipSpacesPadded(self.ptr, self.pos);
        if (after_sp < self.len and self.ptr[after_sp] == '\t') {
            const after_ws = simd.skipInlineWsPadded(self.ptr, after_sp);
            const eol = simd.findLineEndPadded(self.ptr, after_ws);
            const fc = if (after_ws < eol) self.ptr[after_ws] else 0;
            const is_block_struct = (fc == '-' and (after_ws + 1 >= eol or self.ptr[after_ws + 1] == ' ' or self.ptr[after_ws + 1] == '\t')) or
                (fc == '?' and (after_ws + 1 >= eol or self.ptr[after_ws + 1] == ' ' or self.ptr[after_ws + 1] == '\t')) or
                (fc != '[' and fc != '{' and self.findMappingColonOnLine(after_ws, eol) != null);
            if (is_block_struct) return YamlError.TabIndentation;
            return .{ .indent = after_sp - self.pos, .content_pos = after_ws, .had_tab = true };
        }
        return .{ .indent = after_sp - self.pos, .content_pos = after_sp, .had_tab = false };
    }

    /// Measure indentation of current line (at `self.pos`). Rejects tab before content.
    fn peekLineIndent(self: *const Parser) YamlError!usize {
        const after_sp = simd.skipSpacesPadded(self.ptr, self.pos);
        if (after_sp < self.len and self.ptr[after_sp] == '\t') {
            return YamlError.TabIndentation;
        }
        return after_sp - self.pos;
    }

    /// Consume trailing inline whitespace, optional `# comment` (must be preceded by ws), and line break.
    fn consumeRestOfLine(self: *Parser) YamlError!void {
        const start = self.pos;
        var p = simd.skipInlineWsPadded(self.ptr, start);
        if (p >= self.len) {
            self.pos = self.len;
            return;
        }
        if (self.ptr[p] == '#') {
            // YAML 1.2: `#` comment after a token requires preceding separation whitespace.
            if (p == start and start > 0 and self.ptr[start - 1] != ' ' and self.ptr[start - 1] != '\t' and !isLineBreak(self.ptr[start - 1])) {
                return YamlError.UnexpectedToken;
            }
            p = simd.findLineEndPadded(self.ptr, p + 1);
        }
        if (p >= self.len) {
            self.pos = self.len;
            return;
        }
        if (isLineBreak(self.ptr[p])) {
            self.pos = self.skipNewlineAt(p);
            return;
        }
        return YamlError.UnexpectedToken;
    }

    // ------------------------------------------------------------------------
    // Scalar typing & tag application
    // ------------------------------------------------------------------------

    fn classifyPlainScalar(self: *Parser, start: usize, end: usize, tag: ExplicitTag) YamlError!u32 {
        const raw = self.backing[start..end];
        return self.classifyScalarBytes(raw, @intCast(start), false, tag, false);
    }

    fn classifyScalarBytes(self: *Parser, raw: []const u8, offset: u32, in_str_buf: bool, tag: ExplicitTag, quoted: bool) YamlError!u32 {
        switch (tag) {
            .str => return self.addNode(Node.makeString(offset, @intCast(raw.len), in_str_buf, false)),
            .null_tag => return self.addNode(Node.makeNull()),
            .bool_tag => {
                if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "True") or std.mem.eql(u8, raw, "TRUE")) {
                    return self.addNode(Node.makeBool(true));
                }
                if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "False") or std.mem.eql(u8, raw, "FALSE")) {
                    return self.addNode(Node.makeBool(false));
                }
                return YamlError.UnexpectedToken;
            },
            .int => {
                const pn = number_parse.parseYamlNumber(raw) orelse return YamlError.UnexpectedToken;
                return switch (pn) {
                    .int => |iv| self.addNode(Node.makeInt(iv)),
                    .float => |fv| self.addNode(Node.makeFloat(fv)),
                };
            },
            .float => {
                const pn = number_parse.parseYamlNumber(raw) orelse return YamlError.UnexpectedToken;
                return switch (pn) {
                    .int => |iv| self.addNode(Node.makeFloat(@floatFromInt(iv))),
                    .float => |fv| self.addNode(Node.makeFloat(fv)),
                };
            },
            else => {},
        }

        if (quoted) {
            return self.addNode(Node.makeString(offset, @intCast(raw.len), in_str_buf, false));
        }

        // YAML 1.2 Core Schema implicit typing for plain scalars.
        if (raw.len == 0) return self.addNode(Node.makeNull());
        const c0 = raw[0];
        switch (c0) {
            '~' => if (raw.len == 1) return self.addNode(Node.makeNull()),
            'n', 'N' => if (raw.len == 4 and (std.mem.eql(u8, raw, "null") or std.mem.eql(u8, raw, "Null") or std.mem.eql(u8, raw, "NULL"))) {
                return self.addNode(Node.makeNull());
            },
            't', 'T' => if (raw.len == 4 and (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "True") or std.mem.eql(u8, raw, "TRUE"))) {
                return self.addNode(Node.makeBool(true));
            },
            'f', 'F' => if (raw.len == 5 and (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "False") or std.mem.eql(u8, raw, "FALSE"))) {
                return self.addNode(Node.makeBool(false));
            },
            '0'...'9', '+', '-', '.' => {
                if (number_parse.parseYamlNumber(raw)) |pn| {
                    return switch (pn) {
                        .int => |iv| self.addNode(Node.makeInt(iv)),
                        .float => |fv| self.addNode(Node.makeFloat(fv)),
                    };
                }
            },
            else => {},
        }

        return self.addNode(Node.makeString(offset, @intCast(raw.len), in_str_buf, false));
    }

    // ------------------------------------------------------------------------
    // Quoted scalars ("..." and '...') — single-line zero-copy & multi-line folding
    // ------------------------------------------------------------------------

    const StrSlice = struct {
        offset: u32,
        len: u32,
        in_str_buf: bool,
    };

    fn parseDoubleQuoted(self: *Parser, min_indent: i32) YamlError!StrSlice {
        std.debug.assert(self.pos < self.len and self.ptr[self.pos] == '"');
        const p = self.ptr;
        const n = self.len;
        var pos = self.pos + 1;
        const start = pos;

        // Zero-copy fast path: single-line string without escapes.
        const sp = simd.findDoubleQuoteSpecialPadded(p, pos);
        if (sp < n and p[sp] == '"') {
            self.pos = sp + 1;
            return .{ .offset = @intCast(start), .len = @intCast(sp - start), .in_str_buf = false };
        }
        if (sp >= n) return YamlError.UnterminatedString;

        // Slow path: escapes and/or multi-line folding into `str_buf`.
        const out_start = self.str_buf.items.len;
        if (sp > start) try self.str_buf.appendSlice(self.aa, self.backing[start..sp]);
        var protected_len = out_start;
        pos = sp;

        while (true) {
            if (pos >= n) return YamlError.UnterminatedString;
            const c = p[pos];
            if (c == '"') {
                self.pos = pos + 1;
                return .{
                    .offset = @intCast(out_start),
                    .len = @intCast(self.str_buf.items.len - out_start),
                    .in_str_buf = true,
                };
            }
            if (c == '\\') {
                pos = try self.decodeYamlEscape(pos, min_indent);
                protected_len = self.str_buf.items.len;
                continue;
            }
            if (c == '\n' or c == '\r') {
                // Trim trailing UNESCAPED spaces/tabs from previous line, fold line breaks.
                while (self.str_buf.items.len > protected_len) {
                    const last = self.str_buf.items[self.str_buf.items.len - 1];
                    if (last == ' ' or last == '\t') {
                        self.str_buf.items.len -= 1;
                    } else break;
                }
                var nl_count: usize = 0;
                while (pos < n) {
                    if (p[pos] == '\r' or p[pos] == '\n') {
                        pos = self.skipNewlineAt(pos);
                        // YAML 1.2: document start/end markers at col 0 are forbidden inside quoted scalars.
                        if (self.isDocStartAt(pos) or self.isDocEndAt(pos)) return YamlError.UnexpectedToken;
                        nl_count += 1;
                        const ls = pos;
                        const asp = simd.skipSpacesPadded(p, ls);
                        const after_ws = if (asp < n and p[asp] == '\t') simd.skipInlineWsPadded(p, asp) else asp;
                        if (after_ws < n and !isLineBreak(p[after_ws])) {
                            if (min_indent >= 0) {
                                const ind: i32 = @intCast(asp - ls);
                                if (ind <= min_indent) {
                                    if (asp < n and p[asp] == '\t') return YamlError.TabIndentation;
                                    return YamlError.BadIndentation;
                                }
                            }
                        }
                        pos = after_ws;
                    } else break;
                }
                if (nl_count == 1) {
                    try self.str_buf.append(self.aa, ' ');
                } else {
                    try self.str_buf.appendNTimes(self.aa, '\n', nl_count - 1);
                }
                continue;
            }
            const next_sp = simd.findDoubleQuoteSpecialPadded(p, pos);
            if (next_sp >= n) return YamlError.UnterminatedString;
            if (next_sp > pos) try self.str_buf.appendSlice(self.aa, self.backing[pos..next_sp]);
            pos = next_sp;
        }
    }

    fn decodeYamlEscape(self: *Parser, bs_pos: usize, min_indent: i32) YamlError!usize {
        const p = self.ptr;
        const n = self.len;
        const esc_pos = bs_pos + 1;
        if (esc_pos >= n) return YamlError.UnterminatedString;
        const ec = p[esc_pos];
        switch (ec) {
            '0' => {
                try self.str_buf.append(self.aa, 0x00);
                return esc_pos + 1;
            },
            'a' => {
                try self.str_buf.append(self.aa, 0x07);
                return esc_pos + 1;
            },
            'b' => {
                try self.str_buf.append(self.aa, 0x08);
                return esc_pos + 1;
            },
            't', '\t' => {
                try self.str_buf.append(self.aa, '\t');
                return esc_pos + 1;
            },
            'n' => {
                try self.str_buf.append(self.aa, '\n');
                return esc_pos + 1;
            },
            'v' => {
                try self.str_buf.append(self.aa, 0x0B);
                return esc_pos + 1;
            },
            'f' => {
                try self.str_buf.append(self.aa, 0x0C);
                return esc_pos + 1;
            },
            'r' => {
                try self.str_buf.append(self.aa, '\r');
                return esc_pos + 1;
            },
            'e' => {
                try self.str_buf.append(self.aa, 0x1B);
                return esc_pos + 1;
            },
            ' ' => {
                try self.str_buf.append(self.aa, ' ');
                return esc_pos + 1;
            },
            '"' => {
                try self.str_buf.append(self.aa, '"');
                return esc_pos + 1;
            },
            '/' => {
                try self.str_buf.append(self.aa, '/');
                return esc_pos + 1;
            },
            '\\' => {
                try self.str_buf.append(self.aa, '\\');
                return esc_pos + 1;
            },
            'N' => {
                try self.str_buf.appendSlice(self.aa, "\xC2\x85"); // U+0085 NEL
                return esc_pos + 1;
            },
            '_' => {
                try self.str_buf.appendSlice(self.aa, "\xC2\xA0"); // U+00A0 NBSP
                return esc_pos + 1;
            },
            'L' => {
                try self.str_buf.appendSlice(self.aa, "\xE2\x80\xA8"); // U+2028 LS
                return esc_pos + 1;
            },
            'P' => {
                try self.str_buf.appendSlice(self.aa, "\xE2\x80\xA9"); // U+2029 PS
                return esc_pos + 1;
            },
            '\n', '\r' => {
                // Escaped line break: discard break and leading indentation on next line.
                var next = self.skipNewlineAt(esc_pos);
                if (self.isDocStartAt(next) or self.isDocEndAt(next)) return YamlError.UnexpectedToken;
                const asp = simd.skipSpacesPadded(p, next);
                const after_ws = if (asp < n and p[asp] == '\t') simd.skipInlineWsPadded(p, asp) else asp;
                if (min_indent >= 0 and after_ws < n and !isLineBreak(p[after_ws])) {
                    const ind: i32 = @intCast(asp - next);
                    if (ind <= min_indent) {
                        if (asp < n and p[asp] == '\t') return YamlError.TabIndentation;
                        return YamlError.BadIndentation;
                    }
                }
                next = after_ws;
                return next;
            },
            'x' => {
                if (esc_pos + 3 > n) return YamlError.InvalidEscape;
                const b = simd.parseHex2(p[esc_pos + 1 ..][0..2]) orelse return YamlError.InvalidEscape;
                var enc: [4]u8 = undefined;
                const elen = std.unicode.utf8Encode(@as(u21, b), &enc) catch return YamlError.InvalidEscape;
                try self.str_buf.appendSlice(self.aa, enc[0..elen]);
                return esc_pos + 3;
            },
            'u' => {
                if (esc_pos + 5 > n) return YamlError.InvalidEscape;
                const first = simd.parseHex4(p[esc_pos + 1 ..][0..4]) orelse return YamlError.InvalidEscape;
                var next = esc_pos + 5;
                var cp: u21 = first;
                if (first >= 0xD800 and first <= 0xDBFF) {
                    if (next + 6 <= n and p[next] == '\\' and p[next + 1] == 'u') {
                        const second = simd.parseHex4(p[next + 2 ..][0..4]) orelse return YamlError.InvalidEscape;
                        if (second < 0xDC00 or second > 0xDFFF) return YamlError.InvalidEscape;
                        cp = 0x10000 + (@as(u21, first - 0xD800) << 10) + @as(u21, second - 0xDC00);
                        next += 6;
                    } else return YamlError.InvalidEscape;
                } else if (first >= 0xDC00 and first <= 0xDFFF) {
                    return YamlError.InvalidEscape;
                }
                var enc: [4]u8 = undefined;
                const elen = std.unicode.utf8Encode(cp, &enc) catch return YamlError.InvalidEscape;
                try self.str_buf.appendSlice(self.aa, enc[0..elen]);
                return next;
            },
            'U' => {
                if (esc_pos + 9 > n) return YamlError.InvalidEscape;
                const cp = simd.parseHex8Scalar(p[esc_pos + 1 ..][0..8]) orelse return YamlError.InvalidEscape;
                var enc: [4]u8 = undefined;
                const elen = std.unicode.utf8Encode(cp, &enc) catch return YamlError.InvalidEscape;
                try self.str_buf.appendSlice(self.aa, enc[0..elen]);
                return esc_pos + 9;
            },
            else => return YamlError.InvalidEscape,
        }
    }

    fn parseSingleQuoted(self: *Parser, min_indent: i32) YamlError!StrSlice {
        std.debug.assert(self.pos < self.len and self.ptr[self.pos] == '\'');
        const p = self.ptr;
        const n = self.len;
        var pos = self.pos + 1;
        const start = pos;

        // Zero-copy fast path: single-line without `''` escape.
        const sp = simd.findSingleQuoteSpecialPadded(p, pos);
        if (sp < n and p[sp] == '\'' and !(sp + 1 < n and p[sp + 1] == '\'')) {
            self.pos = sp + 1;
            return .{ .offset = @intCast(start), .len = @intCast(sp - start), .in_str_buf = false };
        }
        if (sp >= n) return YamlError.UnterminatedString;

        const out_start = self.str_buf.items.len;
        if (sp > start) try self.str_buf.appendSlice(self.aa, self.backing[start..sp]);
        pos = sp;

        while (true) {
            if (pos >= n) return YamlError.UnterminatedString;
            const c = p[pos];
            if (c == '\'') {
                if (pos + 1 < n and p[pos + 1] == '\'') {
                    try self.str_buf.append(self.aa, '\'');
                    pos += 2;
                    continue;
                }
                self.pos = pos + 1;
                return .{
                    .offset = @intCast(out_start),
                    .len = @intCast(self.str_buf.items.len - out_start),
                    .in_str_buf = true,
                };
            }
            if (c == '\n' or c == '\r') {
                while (self.str_buf.items.len > out_start) {
                    const last = self.str_buf.items[self.str_buf.items.len - 1];
                    if (last == ' ' or last == '\t') {
                        self.str_buf.items.len -= 1;
                    } else break;
                }
                var nl_count: usize = 0;
                while (pos < n) {
                    if (p[pos] == '\r' or p[pos] == '\n') {
                        pos = self.skipNewlineAt(pos);
                        if (self.isDocStartAt(pos) or self.isDocEndAt(pos)) return YamlError.UnexpectedToken;
                        nl_count += 1;
                        const ls = pos;
                        const asp = simd.skipSpacesPadded(p, ls);
                        const after_ws = if (asp < n and p[asp] == '\t') simd.skipInlineWsPadded(p, asp) else asp;
                        if (after_ws < n and !isLineBreak(p[after_ws]) and min_indent >= 0) {
                            const ind: i32 = @intCast(asp - ls);
                            if (ind <= min_indent) {
                                if (asp < n and p[asp] == '\t') return YamlError.TabIndentation;
                                return YamlError.BadIndentation;
                            }
                        }
                        pos = after_ws;
                    } else break;
                }
                if (nl_count == 1) {
                    try self.str_buf.append(self.aa, ' ');
                } else {
                    try self.str_buf.appendNTimes(self.aa, '\n', nl_count - 1);
                }
                continue;
            }
            const next_sp = simd.findSingleQuoteSpecialPadded(p, pos);
            if (next_sp >= n) return YamlError.UnterminatedString;
            if (next_sp > pos) try self.str_buf.appendSlice(self.aa, self.backing[pos..next_sp]);
            pos = next_sp;
        }
    }

    // ------------------------------------------------------------------------
    // Block Scalars (`|` literal and `>` folded, with chomping & explicit indent)
    // ------------------------------------------------------------------------

    fn parseBlockScalar(self: *Parser, parent_indent: i32, tag: ExplicitTag) YamlError!u32 {
        const p = self.ptr;
        const n = self.len;
        const is_folded = p[self.pos] == '>';
        var pos = self.pos + 1;

        const Chomp = enum { clip, strip, keep };
        var chomp: Chomp = .clip;
        var explicit_indent: ?usize = null;

        // Parse optional chomping (`-`/`+`) and explicit indentation (`1`..`9`) in any order.
        for (0..2) |_| {
            if (pos >= n) break;
            const c = p[pos];
            if (c == '-' and chomp == .clip) {
                chomp = .strip;
                pos += 1;
            } else if (c == '+' and chomp == .clip) {
                chomp = .keep;
                pos += 1;
            } else if (c >= '1' and c <= '9' and explicit_indent == null) {
                explicit_indent = @intCast(c - '0');
                pos += 1;
            } else break;
        }

        // Rest of header line: optional inline ws + optional `# comment` + newline/EOF.
        // Note: in YAML 1.2 a `#` comment after block header must be preceded by whitespace.
        const ws_start = pos;
        pos = simd.skipInlineWsPadded(p, pos);
        if (pos < n and p[pos] == '#') {
            if (pos == ws_start) return YamlError.UnexpectedToken;
            pos = simd.findLineEndPadded(p, pos + 1);
        }
        if (pos < n and !isLineBreak(p[pos])) return YamlError.UnexpectedToken;
        pos = self.skipNewlineAt(pos);

        const base_indent: usize = if (parent_indent < 0) 0 else @intCast(parent_indent);
        var content_indent: ?usize = if (explicit_indent) |ei| base_indent + ei else null;

        const out_start = self.str_buf.items.len;
        var trailing_empty: usize = 0;
        var prev_was_normal_line = false;
        var saw_any_content = false;
        var max_leading_empty_spaces: usize = 0;

        while (pos < n) {
            const line_start = pos;
            if (self.isDocStartAt(line_start) or self.isDocEndAt(line_start)) break;

            const after_sp = simd.skipSpacesPadded(p, line_start);
            const sp_count = after_sp - line_start;
            const eol = simd.findLineEndPadded(p, after_sp);
            const is_empty_line = (after_sp == eol);

            if (is_empty_line) {
                if (content_indent) |ci| {
                    if (sp_count > ci) {
                        // Spaces beyond content_indent are preserved as content!
                        // Flush pending empty newlines first.
                        if (saw_any_content) {
                            try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty + 1);
                        } else if (trailing_empty > 0) {
                            try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty);
                        }
                        trailing_empty = 0;
                        try self.str_buf.appendSlice(self.aa, self.backing[line_start + ci .. eol]);
                        saw_any_content = true;
                        prev_was_normal_line = false;
                    } else {
                        trailing_empty += 1;
                    }
                } else {
                    if (sp_count > max_leading_empty_spaces) max_leading_empty_spaces = sp_count;
                    trailing_empty += 1;
                }
                pos = self.skipNewlineAt(eol);
                continue;
            }

            // Non-empty line.
            if (content_indent == null) {
                if (parent_indent >= 0 and sp_count <= base_indent) {
                    // Tab at or below base_indent when block content indent isn't established is invalid (`Y79Y/000`).
                    if (p[after_sp] == '\t') return YamlError.TabIndentation;
                    break;
                }
                if (sp_count < max_leading_empty_spaces) {
                    return YamlError.BadIndentation;
                }
                content_indent = sp_count;
            }

            const ci = content_indent.?;
            if (sp_count < ci) break;

            const line_slice = self.backing[line_start + ci .. eol];
            const is_more_indented = (sp_count > ci) or (line_slice.len > 0 and line_slice[0] == '\t');

            if (!saw_any_content) {
                if (trailing_empty > 0) {
                    try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty);
                }
            } else if (!is_folded) {
                try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty + 1);
            } else {
                // Folded `>` rules:
                // - Both normal lines & 0 empty lines between -> single space `' '`
                // - Both normal lines & k >= 1 empty lines -> k newlines
                // - Either side is more-indented -> k + 1 newlines (no folding)
                if (!prev_was_normal_line or is_more_indented) {
                    try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty + 1);
                } else if (trailing_empty == 0) {
                    try self.str_buf.append(self.aa, ' ');
                } else {
                    try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty);
                }
            }

            trailing_empty = 0;
            try self.str_buf.appendSlice(self.aa, line_slice);
            saw_any_content = true;
            prev_was_normal_line = !is_more_indented;
            pos = self.skipNewlineAt(eol);
        }

        // Apply chomping to trailing newlines.
        switch (chomp) {
            .strip => {},
            .clip => {
                if (saw_any_content) try self.str_buf.append(self.aa, '\n');
            },
            .keep => {
                if (saw_any_content) {
                    try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty + 1);
                } else if (trailing_empty > 0) {
                    try self.str_buf.appendNTimes(self.aa, '\n', trailing_empty);
                }
            },
        }

        self.pos = pos;
        const out_len = self.str_buf.items.len - out_start;
        // Block scalars are always strings unless explicitly tagged (e.g. `!!int |`).
        const eff_tag: ExplicitTag = if (tag == .none) .str else tag;
        return self.classifyScalarBytes(self.str_buf.items[out_start .. out_start + out_len], @intCast(out_start), true, eff_tag, true);
    }

    // ------------------------------------------------------------------------
    // Node Properties (`&anchor` and `!tag` / `!!tag`)
    // ------------------------------------------------------------------------

    fn classifyTagSlice(self: *const Parser, raw: []const u8) YamlError!ExplicitTag {
        if (std.mem.eql(u8, raw, "!")) return .str; // Non-specific tag `!` forces non-plain (string) resolution (`S4JQ`).
        if (raw.len > 2 and raw[0] == '!' and raw[1] == '!') {
            if (self.custom_secondary_tag) return .other;
            if (std.mem.eql(u8, raw, "!!str")) return .str;
            if (std.mem.eql(u8, raw, "!!int")) return .int;
            if (std.mem.eql(u8, raw, "!!float")) return .float;
            if (std.mem.eql(u8, raw, "!!bool")) return .bool_tag;
            if (std.mem.eql(u8, raw, "!!null")) return .null_tag;
            if (std.mem.eql(u8, raw, "!!seq")) return .seq;
            if (std.mem.eql(u8, raw, "!!map")) return .map;
            return .other;
        }
        if (raw.len > 2 and raw[0] == '!' and raw[1] == '<') {
            if (std.mem.eql(u8, raw, "!<tag:yaml.org,2002:str>")) return .str;
            if (std.mem.eql(u8, raw, "!<tag:yaml.org,2002:int>")) return .int;
            if (std.mem.eql(u8, raw, "!<tag:yaml.org,2002:float>")) return .float;
            if (std.mem.eql(u8, raw, "!<tag:yaml.org,2002:bool>")) return .bool_tag;
            if (std.mem.eql(u8, raw, "!<tag:yaml.org,2002:null>")) return .null_tag;
            if (std.mem.eql(u8, raw, "!<tag:yaml.org,2002:seq>")) return .seq;
            if (std.mem.eql(u8, raw, "!<tag:yaml.org,2002:map>")) return .map;
            return .other;
        }
        // Named tag handle `!name!suffix`: verify `!name!` was declared via `%TAG` in this document (`QLJ7`).
        if (raw.len > 2 and raw[0] == '!') {
            if (std.mem.indexOfScalarPos(u8, raw, 1, '!')) |second_bang| {
                const handle = raw[0 .. second_bang + 1];
                var found = false;
                for (self.tag_handles.items) |h| {
                    if (std.mem.eql(u8, h, handle)) {
                        found = true;
                        break;
                    }
                }
                if (!found) return YamlError.UnexpectedToken;
            }
        }
        return .other;
    }

    inline fn isFlowIndicator(c: u8) bool {
        return c == ',' or c == '[' or c == ']' or c == '{' or c == '}';
    }

    /// Parse optional leading `&anchor` and/or `!tag` properties on the current token.
    fn parseNodeProps(self: *Parser, in_flow: bool, min_indent: i32) YamlError!NodeProps {
        var props = NodeProps{};
        const p = self.ptr;
        const n = self.len;
        while (self.pos < n) {
            const c = p[self.pos];
            if (c == '&') {
                if (props.anchor != null) return YamlError.UnexpectedToken;
                const start = self.pos + 1;
                var end = start;
                while (end < n and !self.isWsOrBreakOrEnd(end) and !isFlowIndicator(p[end])) end += 1;
                if (end == start) return YamlError.UnexpectedToken;
                props.anchor = self.backing[start..end];
                self.pos = end;
                if (in_flow) try self.skipFlowWsAndComments(min_indent) else self.pos = simd.skipInlineWsPadded(p, self.pos);
                continue;
            }
            if (c == '!') {
                if (props.tag != .none) return YamlError.UnexpectedToken;
                const start = self.pos;
                var end = start + 1;
                if (end < n and p[end] == '<') {
                    while (end < n and p[end] != '>' and !isLineBreak(p[end])) end += 1;
                    if (end >= n or p[end] != '>') return YamlError.UnexpectedToken;
                    end += 1;
                } else {
                    while (end < n and !self.isWsOrBreakOrEnd(end) and !isFlowIndicator(p[end])) end += 1;
                    // In block context, a flow indicator glued to a tag (e.g. `!!str, xxx` or `!invalid{}tag`) is invalid!
                    if (!in_flow and end < n and isFlowIndicator(p[end])) return YamlError.UnexpectedToken;
                }
                props.tag = try self.classifyTagSlice(self.backing[start..end]);
                self.pos = end;
                if (in_flow) try self.skipFlowWsAndComments(min_indent) else self.pos = simd.skipInlineWsPadded(p, self.pos);
                continue;
            }
            break;
        }
        return props;
    }

    inline fn registerAnchor(self: *Parser, props: NodeProps, nid: u32) YamlError!void {
        if (props.anchor) |name| {
            try self.anchors.put(self.aa, name, nid);
        }
    }

    // ------------------------------------------------------------------------
    // Flow Collections (`[...]` and `{...}`) — Iterative (single & multi-line)
    // ------------------------------------------------------------------------

    inline fn fastSkipFlowWs(self: *Parser, min_indent: i32) YamlError!void {
        const p = self.ptr;
        var pos = self.pos;
        if (p[pos] == ' ') pos += 1;
        const c = p[pos];
        if (c > ' ' and c != '#') {
            self.pos = pos;
            return;
        }
        self.pos = pos;
        return self.skipFlowWsAndComments(min_indent);
    }

    fn skipFlowWsAndComments(self: *Parser, min_indent: i32) YamlError!void {
        const p = self.ptr;
        const n = self.len;
        while (self.pos < n) {
            const c = p[self.pos];
            if (c == ' ' or c == '\t') {
                self.pos += 1;
            } else if (c == '\n' or c == '\r') {
                self.pos = self.skipNewlineAt(self.pos);
                if (self.pos < n and (self.isDocStartAt(self.pos) or self.isDocEndAt(self.pos))) {
                    return YamlError.UnexpectedToken;
                }
                if (min_indent >= 0 and self.pos < n) {
                    const ls = self.pos;
                    const asp = simd.skipSpacesPadded(p, ls);
                    if (asp < n and !isLineBreak(p[asp]) and p[asp] != '#') {
                        const after_ws = if (p[asp] == '\t') simd.skipInlineWsPadded(p, asp) else asp;
                        if (after_ws < n and !isLineBreak(p[after_ws]) and p[after_ws] != '#') {
                            const ind: i32 = @intCast(asp - ls);
                            const fc = p[after_ws];
                            if (ind < min_indent or (ind == min_indent and fc != ']' and fc != '}')) {
                                return YamlError.BadIndentation;
                            }
                        }
                    }
                }
            } else if (c == '#') {
                // YAML 1.2: `#` starts a comment ONLY if preceded by whitespace or line start.
                if (self.pos > 0 and p[self.pos - 1] != ' ' and p[self.pos - 1] != '\t' and p[self.pos - 1] != '\n' and p[self.pos - 1] != '\r') {
                    return YamlError.UnexpectedToken;
                }
                self.pos = simd.findLineEndPadded(p, self.pos + 1);
            } else break;
        }
    }

    /// Parse a plain scalar inside a flow collection (stops at `,`, `]`, `}`, `[`, `{`,
    /// `: ` / `:,` / `:]` / `:} `, ` #`, or newline; supports multi-line flow plain folding).
    fn parseFlowPlainScalar(self: *Parser, is_key: bool) YamlError!StrSlice {
        const p = self.ptr;
        const n = self.len;
        const start = self.pos;
        var pos = start;

        // Fast single-line scan.
        var last_non_ws = start;
        var multi_line = false;
        while (pos < n) {
            const sp = simd.findFlowPlainSpecialPadded(p, pos);
            pos = sp;
            if (pos >= n) break;
            const c = p[pos];
            if (c == ',' or c == ']' or c == '}' or c == '[' or c == '{') break;
            if (c == '#') {
                if (pos == start or p[pos - 1] == ' ' or p[pos - 1] == '\t') break;
                pos += 1;
                continue;
            }
            if (c == ':') {
                const next_is_sep = (pos + 1 >= n) or
                    p[pos + 1] == ' ' or p[pos + 1] == '\t' or
                    p[pos + 1] == '\n' or p[pos + 1] == '\r' or
                    p[pos + 1] == ',' or p[pos + 1] == ']' or p[pos + 1] == '}';
                if (next_is_sep) break;
                pos += 1;
                continue;
            }
            if (c == '\n' or c == '\r') {
                // Peek next non-blank line: if it starts with flow indicator or comment or doc marker, stop.
                var look = pos;
                while (look < n and (p[look] == '\n' or p[look] == '\r' or p[look] == ' ' or p[look] == '\t')) look += 1;
                if (look >= n or isFlowIndicator(p[look]) or p[look] == '#' or (is_key and p[look] == ':')) {
                    break;
                }
                multi_line = true;
                break;
            }
            pos += 1;
        }

        if (!multi_line) {
            last_non_ws = pos;
            while (last_non_ws > start and (p[last_non_ws - 1] == ' ' or p[last_non_ws - 1] == '\t')) {
                last_non_ws -= 1;
            }
            self.pos = pos;
            return .{ .offset = @intCast(start), .len = @intCast(last_non_ws - start), .in_str_buf = false };
        }

        // Multi-line flow plain scalar: fold line breaks into `str_buf`.
        const out_start = self.str_buf.items.len;
        var seg_start = start;
        pos = start;
        while (pos < n) {
            const sp = simd.findFlowPlainSpecialPadded(p, pos);
            pos = sp;
            if (pos >= n) {
                var e = pos;
                while (e > seg_start and (p[e - 1] == ' ' or p[e - 1] == '\t')) e -= 1;
                try self.str_buf.appendSlice(self.aa, self.backing[seg_start..e]);
                break;
            }
            const c = p[pos];
            if (c == ',' or c == ']' or c == '}' or c == '[' or c == '{' or
                (c == '#' and (pos == seg_start or p[pos - 1] == ' ' or p[pos - 1] == '\t')) or
                (c == ':' and (pos + 1 >= n or p[pos + 1] == ' ' or p[pos + 1] == '\t' or p[pos + 1] == '\n' or p[pos + 1] == '\r' or p[pos + 1] == ',' or p[pos + 1] == ']' or p[pos + 1] == '}')))
            {
                var e = pos;
                while (e > seg_start and (p[e - 1] == ' ' or p[e - 1] == '\t')) e -= 1;
                try self.str_buf.appendSlice(self.aa, self.backing[seg_start..e]);
                break;
            }
            if (c == '\n' or c == '\r') {
                var e = pos;
                while (e > seg_start and (p[e - 1] == ' ' or p[e - 1] == '\t')) e -= 1;
                try self.str_buf.appendSlice(self.aa, self.backing[seg_start..e]);

                var nl_count: usize = 0;
                var look = pos;
                while (look < n) {
                    if (p[look] == '\r' or p[look] == '\n') {
                        look = self.skipNewlineAt(look);
                        nl_count += 1;
                        look = simd.skipInlineWsPadded(p, look);
                    } else break;
                }
                if (look >= n or isFlowIndicator(p[look]) or p[look] == '#' or (is_key and p[look] == ':')) {
                    pos = look;
                    break;
                }
                if (nl_count == 1) {
                    try self.str_buf.append(self.aa, ' ');
                } else {
                    try self.str_buf.appendNTimes(self.aa, '\n', nl_count - 1);
                }
                pos = look;
                seg_start = look;
                continue;
            }
            pos += 1;
        }
        self.pos = pos;
        return .{
            .offset = @intCast(out_start),
            .len = @intCast(self.str_buf.items.len - out_start),
            .in_str_buf = true,
        };
    }

    const FlowFrame = struct {
        is_map: bool,
        container_id: u32,
        node_idx: u32,
        scratch_base: usize = 0,
        pending_key: KeyRef = .{ .offset = 0, .len = 0, .in_str_buf = false, .plain_safe = false },
        pending_is_merge: bool = false,
        pending_anchor: ?[]const u8 = null,
    };

    inline fn isFlowDelim(c: u8) bool {
        return c == ',' or c == ']' or c == '}' or c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0;
    }

    /// Ultra-fast inline flow number scanner for digits / signed numbers (`0`, `-42`, `0.125`, `1.0e-3`).
    /// Returns `null` if the scalar is not a simple number (caller falls back to `parseFlowPlainScalar`).
    inline fn tryParseFastFlowNumber(self: *Parser) YamlError!?u32 {
        const p = self.ptr;
        const start = self.pos;
        var pos = start;
        var neg = false;
        if (p[pos] == '-') {
            neg = true;
            pos += 1;
        }
        const d0 = p[pos];
        if (d0 < '0' or d0 > '9') return null;

        // Fast integer accumulation for common decimal integers (no leading 0 with more digits).
        if (d0 != '0' or isFlowDelim(p[pos + 1])) {
            var acc: u64 = d0 - '0';
            pos += 1;
            while (true) {
                const ch = p[pos];
                if (ch >= '0' and ch <= '9') {
                    if (acc <= 922337203685477580) {
                        acc = acc * 10 + (ch - '0');
                        pos += 1;
                        continue;
                    }
                    break;
                }
                if (isFlowDelim(ch)) {
                    // Reject `:` immediately after? `isFlowDelim` does NOT include `:`.
                    const iv: i64 = if (neg) blk: {
                        if (acc > 9223372036854775808) break :blk 0;
                        if (acc == 9223372036854775808) break :blk std.math.minInt(i64);
                        break :blk -@as(i64, @intCast(acc));
                    } else blk: {
                        if (acc > 9223372036854775807) break :blk 0;
                        break :blk @intCast(acc);
                    };
                    if ((!neg and acc <= 9223372036854775807) or (neg and acc <= 9223372036854775808)) {
                        self.pos = pos;
                        return try self.addNode(Node.makeInt(iv));
                    }
                }
                break;
            }
        }

        // Fast scalar scan for floats (`0.125`, `-25.50`, `1.0e-3`), hex (`0x..`), octal (`0o..`).
        while (!isFlowDelim(p[pos])) {
            const ch = p[pos];
            if (ch == ':' or ch == '[' or ch == '{' or ch == '#') return null;
            pos += 1;
        }
        const raw = self.backing[start..pos];
        if (number_parse.parseYamlNumber(raw)) |pn| {
            self.pos = pos;
            return switch (pn) {
                .int => |iv| try self.addNode(Node.makeInt(iv)),
                .float => |fv| try self.addNode(Node.makeFloat(fv)),
            };
        }
        return null;
    }

    /// Finalize a flow sequence frame by copying its accumulated scratch items once into `SeqData`.
    fn finalizeFlowSeq(self: *Parser, frame: FlowFrame) YamlError!void {
        const items = self.flow_seq_scratch.items[frame.scratch_base..];
        if (items.len > 0) {
            const owned = try self.aa.dupe(u32, items);
            self.seqs.items[frame.container_id].items = std.ArrayList(u32).fromOwnedSlice(owned);
        }
        self.flow_seq_scratch.items.len = frame.scratch_base;
    }

    /// Parse a flow value (`[...]`, `{...}`, or scalar) iteratively with `max_depth`.
    fn parseFlowValue(self: *Parser, base_depth: u32, min_indent: i32, root_props: NodeProps) YamlError!u32 {
        // Inline stack for depth <= 32 (zero heap allocation for normal YAML),
        // spilling to `heap_stack` only for deep nesting.
        var inline_stack: [32]FlowFrame = undefined;
        var sp: usize = 0;
        var heap_stack: std.ArrayList(FlowFrame) = .empty;
        defer heap_stack.deinit(self.aa);
        var use_heap = false;

        const scratch_entry_len = self.flow_seq_scratch.items.len;
        errdefer self.flow_seq_scratch.items.len = scratch_entry_len;

        const State = enum {
            parse_val,
            attach_val,
            seq_next,
            map_key,
            map_next,
        };

        var pending_node: u32 = 0;
        var cur_props = root_props;
        const p = self.ptr;

        state_loop: switch (State.parse_val) {
            .parse_val => {
                try self.fastSkipFlowWs(min_indent);
                if (self.pos >= self.len) return YamlError.UnexpectedEnd;

                const cur_depth = if (use_heap) heap_stack.items.len else sp;

                if (cur_props.anchor == null and cur_props.tag == .none) {
                    const fc = p[self.pos];
                    if (fc == '&' or fc == '!') {
                        cur_props = try self.parseNodeProps(true, min_indent);
                        try self.fastSkipFlowWs(min_indent);
                        if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                    }
                }

                const c = p[self.pos];

                // Ultra-fast path for unannotated flow scalars (numbers, bools, null).
                if (cur_props.anchor == null and cur_props.tag == .none) {
                    if ((c >= '0' and c <= '9') or c == '-') {
                        const saved_pos = self.pos;
                        if (try self.tryParseFastFlowNumber()) |nid| {
                            // Verify it isn't an implicit flow-sequence map key (`[1 : 2]`).
                            if (cur_depth == 0 or (if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map) or
                                (p[self.pos] != ':' and !(p[self.pos] == ' ' and p[self.pos + 1] == ':')))
                            {
                                pending_node = nid;
                                continue :state_loop .attach_val;
                            }
                            self.nodes.items.len -= 1;
                            self.pos = saved_pos;
                        }
                    } else if (c == 't' and self.pos + 4 <= self.len and
                        p[self.pos + 1] == 'r' and p[self.pos + 2] == 'u' and p[self.pos + 3] == 'e' and
                        isFlowDelim(p[self.pos + 4]))
                    {
                        if (cur_depth == 0 or (if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map) or
                            !(p[self.pos + 4] == ' ' and p[self.pos + 5] == ':'))
                        {
                            self.pos += 4;
                            pending_node = try self.addNode(Node.makeBool(true));
                            continue :state_loop .attach_val;
                        }
                    } else if (c == 'f' and self.pos + 5 <= self.len and
                        p[self.pos + 1] == 'a' and p[self.pos + 2] == 'l' and p[self.pos + 3] == 's' and p[self.pos + 4] == 'e' and
                        isFlowDelim(p[self.pos + 5]))
                    {
                        if (cur_depth == 0 or (if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map) or
                            !(p[self.pos + 5] == ' ' and p[self.pos + 6] == ':'))
                        {
                            self.pos += 5;
                            pending_node = try self.addNode(Node.makeBool(false));
                            continue :state_loop .attach_val;
                        }
                    } else if (c == 'n' and self.pos + 4 <= self.len and
                        p[self.pos + 1] == 'u' and p[self.pos + 2] == 'l' and p[self.pos + 3] == 'l' and
                        isFlowDelim(p[self.pos + 4]))
                    {
                        if (cur_depth == 0 or (if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map) or
                            !(p[self.pos + 4] == ' ' and p[self.pos + 5] == ':'))
                        {
                            self.pos += 4;
                            pending_node = try self.addNode(Node.makeNull());
                            continue :state_loop .attach_val;
                        }
                    }
                }

                if (c == '[') {
                    if (base_depth + cur_depth + 1 > self.max_depth) return YamlError.DepthExceeded;
                    self.pos += 1;
                    const created = try self.newSeq();
                    try self.registerAnchor(cur_props, created.node_idx);
                    cur_props = .{};

                    try self.fastSkipFlowWs(min_indent);
                    if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                    if (p[self.pos] == ']') {
                        self.pos += 1;
                        pending_node = created.node_idx;
                        continue :state_loop .attach_val;
                    }
                    const frame = FlowFrame{
                        .is_map = false,
                        .container_id = created.seq_id,
                        .node_idx = created.node_idx,
                        .scratch_base = self.flow_seq_scratch.items.len,
                    };
                    if (!use_heap and sp < inline_stack.len) {
                        inline_stack[sp] = frame;
                        sp += 1;
                    } else {
                        if (!use_heap) {
                            try heap_stack.ensureTotalCapacity(self.aa, 64);
                            heap_stack.appendSliceAssumeCapacity(inline_stack[0..sp]);
                            use_heap = true;
                        }
                        try heap_stack.append(self.aa, frame);
                    }
                    continue :state_loop .parse_val;
                }

                if (c == '{') {
                    if (base_depth + cur_depth + 1 > self.max_depth) return YamlError.DepthExceeded;
                    self.pos += 1;
                    const created = try self.newMap();
                    try self.registerAnchor(cur_props, created.node_idx);
                    cur_props = .{};

                    try self.fastSkipFlowWs(min_indent);
                    if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                    if (p[self.pos] == '}') {
                        self.pos += 1;
                        pending_node = created.node_idx;
                        continue :state_loop .attach_val;
                    }
                    const frame = FlowFrame{
                        .is_map = true,
                        .container_id = created.map_id,
                        .node_idx = created.node_idx,
                    };
                    if (!use_heap and sp < inline_stack.len) {
                        inline_stack[sp] = frame;
                        sp += 1;
                    } else {
                        if (!use_heap) {
                            try heap_stack.ensureTotalCapacity(self.aa, 64);
                            heap_stack.appendSliceAssumeCapacity(inline_stack[0..sp]);
                            use_heap = true;
                        }
                        try heap_stack.append(self.aa, frame);
                    }
                    continue :state_loop .map_key;
                }

                // Explicit `? key : value` single-pair mapping inside a flow sequence (`[ ? foo\n bar : baz ]`).
                if (c == '?' and cur_depth > 0 and !(if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map) and
                    (self.pos + 1 >= self.len or self.isWsOrBreakOrEnd(self.pos + 1)))
                {
                    if (base_depth + cur_depth + 1 > self.max_depth) return YamlError.DepthExceeded;
                    self.pos += 1;
                    try self.skipFlowWsAndComments(min_indent);
                    const imp_map = try self.newMap();
                    try self.registerAnchor(cur_props, imp_map.node_idx);
                    cur_props = .{};
                    const key_nid = try self.parseFlowValue(base_depth + @as(u32, @intCast(cur_depth)) + 1, min_indent, .{});
                    const kref = try self.nodeToKeyRef(key_nid);
                    try self.skipFlowWsAndComments(min_indent);
                    var val_nid: u32 = undefined;
                    if (self.pos < self.len and p[self.pos] == ':') {
                        self.pos += 1;
                        try self.skipFlowWsAndComments(min_indent);
                        if (self.pos < self.len and (p[self.pos] == ',' or p[self.pos] == ']')) {
                            val_nid = try self.addNode(Node.makeNull());
                        } else {
                            val_nid = try self.parseFlowValue(base_depth + @as(u32, @intCast(cur_depth)) + 1, min_indent, .{});
                        }
                    } else {
                        val_nid = try self.addNode(Node.makeNull());
                    }
                    try self.setInMap(imp_map.map_id, kref, val_nid);
                    pending_node = imp_map.node_idx;
                    continue :state_loop .attach_val;
                }

                if (c == '*') {
                    // YAML 1.2: aliases cannot have an anchor or tag attached (`SR86`).
                    if (cur_props.anchor != null or cur_props.tag != .none) return YamlError.UnexpectedToken;
                    const start = self.pos + 1;
                    var end = start;
                    while (end < self.len and !self.isWsOrBreakOrEnd(end) and !isFlowIndicator(p[end])) end += 1;
                    if (end == start) return YamlError.UnexpectedToken;
                    const name = self.backing[start..end];
                    const target = self.anchors.get(name) orelse return YamlError.UnknownAlias;
                    self.pos = end;
                    pending_node = try self.cloneNode(target, base_depth + @as(u32, @intCast(cur_depth)));
                    cur_props = .{};
                    continue :state_loop .attach_val;
                }

                if (c == '"' or c == '\'') {
                    const s = if (c == '"') try self.parseDoubleQuoted(min_indent) else try self.parseSingleQuoted(min_indent);
                    // Check for single-pair implicit mapping inside flow sequence (`['k' : val]`).
                    if (cur_depth > 0 and !(if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map)) {
                        const after = simd.skipInlineWsPadded(p, self.pos);
                        if (after < self.len and p[after] == ':') {
                            self.pos = after + 1;
                            const imp_map = try self.newMap();
                            const kref = KeyRef{ .offset = s.offset, .len = s.len, .in_str_buf = s.in_str_buf, .plain_safe = false };
                            try self.skipFlowWsAndComments(min_indent);
                            const val_nid = if (self.pos < self.len and (p[self.pos] == ',' or p[self.pos] == ']'))
                                try self.addNode(Node.makeNull())
                            else
                                try self.parseFlowValue(base_depth + @as(u32, @intCast(cur_depth)) + 1, min_indent, .{});
                            try self.setInMap(imp_map.map_id, kref, val_nid);
                            pending_node = imp_map.node_idx;
                            cur_props = .{};
                            continue :state_loop .attach_val;
                        }
                    }
                    const bytes = if (s.in_str_buf) self.str_buf.items[s.offset .. s.offset + s.len] else self.backing[s.offset .. s.offset + s.len];
                    pending_node = try self.classifyScalarBytes(bytes, s.offset, s.in_str_buf, cur_props.tag, true);
                    try self.registerAnchor(cur_props, pending_node);
                    cur_props = .{};
                    continue :state_loop .attach_val;
                }

                // Empty value before `,`, `]`, or `}`:
                // Valid as empty map value (`{a:}`, `{a:, b: 1}`, `{a: !!str,}`), INVALID as empty seq item (`[, a]`, `[a, ,]`).
                if (c == ',' or c == ']' or c == '}') {
                    if (cur_depth == 0 or !(if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map)) {
                        return YamlError.UnexpectedToken;
                    }
                    pending_node = if (cur_props.tag == .str)
                        try self.addNode(Node.makeString(0, 0, false, false))
                    else
                        try self.addNode(Node.makeNull());
                    try self.registerAnchor(cur_props, pending_node);
                    cur_props = .{};
                    continue :state_loop .attach_val;
                }

                // YAML 1.2: `-`, `?`, `:` immediately followed by a flow indicator (e.g. `[-, -]`) is invalid (`G5U8`).
                if ((c == '-' or c == '?' or c == ':') and (self.pos + 1 >= self.len or isFlowIndicator(p[self.pos + 1]))) {
                    return YamlError.UnexpectedToken;
                }

                // Plain scalar in flow context (or implicit single-pair mapping inside `[a: 1]`).
                const plain_start = self.pos;
                const s = try self.parseFlowPlainScalar(false);
                const plain_had_nl = std.mem.indexOfAny(u8, self.backing[plain_start..self.pos], "\n\r") != null;
                const bytes = if (s.in_str_buf) self.str_buf.items[s.offset .. s.offset + s.len] else self.backing[s.offset .. s.offset + s.len];
                // Check if inside a flow sequence we hit an implicit single-pair mapping `[a: 1]`:
                if (cur_depth > 0 and !(if (use_heap) heap_stack.items[cur_depth - 1].is_map else inline_stack[cur_depth - 1].is_map)) {
                    const after = simd.skipInlineWsPadded(p, self.pos);
                    if (after < self.len and p[after] == ':' and
                        (after + 1 >= self.len or self.isWsOrBreakOrEnd(after + 1) or isFlowIndicator(p[after + 1])))
                    {
                        if (plain_had_nl) return YamlError.UnexpectedToken;
                        self.pos = after + 1;
                        const imp_map = try self.newMap();
                        const kref = KeyRef{ .offset = s.offset, .len = s.len, .in_str_buf = s.in_str_buf, .plain_safe = false };
                        try self.skipFlowWsAndComments(min_indent);
                        const val_nid = if (self.pos < self.len and (p[self.pos] == ',' or p[self.pos] == ']'))
                            try self.addNode(Node.makeNull())
                        else
                            try self.parseFlowValue(base_depth + @as(u32, @intCast(cur_depth)) + 1, min_indent, .{});
                        try self.setInMap(imp_map.map_id, kref, val_nid);
                        pending_node = imp_map.node_idx;
                        cur_props = .{};
                        continue :state_loop .attach_val;
                    }
                }
                pending_node = try self.classifyScalarBytes(bytes, s.offset, s.in_str_buf, cur_props.tag, false);
                try self.registerAnchor(cur_props, pending_node);
                cur_props = .{};
                continue :state_loop .attach_val;
            },

            .attach_val => {
                const cur_depth = if (use_heap) heap_stack.items.len else sp;
                if (cur_depth == 0) return pending_node;
                const top = if (use_heap) &heap_stack.items[cur_depth - 1] else &inline_stack[cur_depth - 1];
                if (!top.is_map) {
                    try self.flow_seq_scratch.append(self.aa, pending_node);
                    continue :state_loop .seq_next;
                }
                if (top.pending_is_merge) {
                    try self.mergeIntoMap(top.container_id, pending_node);
                } else {
                    try self.setInMap(top.container_id, top.pending_key, pending_node);
                }
                continue :state_loop .map_next;
            },

            .seq_next => {
                try self.fastSkipFlowWs(min_indent);
                if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                const c = p[self.pos];
                if (c == ',') {
                    self.pos += 1;
                    try self.fastSkipFlowWs(min_indent);
                    if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                    if (p[self.pos] == ']') {
                        self.pos += 1;
                        const finished = if (use_heap) heap_stack.pop().? else blk: {
                            sp -= 1;
                            break :blk inline_stack[sp];
                        };
                        try self.finalizeFlowSeq(finished);
                        pending_node = finished.node_idx;
                        continue :state_loop .attach_val;
                    }
                    continue :state_loop .parse_val;
                }
                if (c == ']') {
                    self.pos += 1;
                    const finished = if (use_heap) heap_stack.pop().? else blk: {
                        sp -= 1;
                        break :blk inline_stack[sp];
                    };
                    try self.finalizeFlowSeq(finished);
                    pending_node = finished.node_idx;
                    continue :state_loop .attach_val;
                }
                return YamlError.UnexpectedToken;
            },

            .map_key => {
                try self.fastSkipFlowWs(min_indent);
                if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                const cur_depth = if (use_heap) heap_stack.items.len else sp;
                const top = if (use_heap) &heap_stack.items[cur_depth - 1] else &inline_stack[cur_depth - 1];

                // Fast path for common plain ASCII identifier keys (`id:`, `ok:`, `err:`, `vals:`).
                const kc0 = p[self.pos];
                if ((kc0 >= 'a' and kc0 <= 'z') or (kc0 >= 'A' and kc0 <= 'Z') or kc0 == '_') {
                    var kp = self.pos + 1;
                    while (true) {
                        const ch = p[kp];
                        if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-') {
                            kp += 1;
                            continue;
                        }
                        break;
                    }
                    if (p[kp] == ':' and (kp + 1 >= self.len or self.isWsOrBreakOrEnd(kp + 1) or isFlowIndicator(p[kp + 1]))) {
                        top.pending_key = .{
                            .offset = @intCast(self.pos),
                            .len = @intCast(kp - self.pos),
                            .in_str_buf = false,
                            .plain_safe = true,
                        };
                        top.pending_is_merge = false;
                        self.pos = kp + 1;
                        continue :state_loop .parse_val;
                    }
                }

                if (kc0 == ',') return YamlError.UnexpectedToken;

                // Optional `? ` explicit key indicator inside flow mapping.
                if (p[self.pos] == '?' and (self.pos + 1 >= self.len or self.isWsOrBreakOrEnd(self.pos + 1))) {
                    self.pos += 1;
                    try self.skipFlowWsAndComments(min_indent);
                }

                var key_props = NodeProps{};
                if (self.pos < self.len and (p[self.pos] == '&' or p[self.pos] == '!')) {
                    key_props = try self.parseNodeProps(true, min_indent);
                    try self.skipFlowWsAndComments(min_indent);
                }
                if (self.pos >= self.len) return YamlError.UnexpectedEnd;

                var kref: KeyRef = undefined;
                var is_quoted_key = false;
                const kc = p[self.pos];
                if (kc == '"') {
                    const s = try self.parseDoubleQuoted(min_indent);
                    kref = .{ .offset = s.offset, .len = s.len, .in_str_buf = s.in_str_buf, .plain_safe = false };
                    is_quoted_key = true;
                } else if (kc == '\'') {
                    const s = try self.parseSingleQuoted(min_indent);
                    kref = .{ .offset = s.offset, .len = s.len, .in_str_buf = s.in_str_buf, .plain_safe = false };
                    is_quoted_key = true;
                } else if (kc == ':') {
                    // Empty key `{: val}` or `{!!str : val}`
                    kref = .{ .offset = 0, .len = 0, .in_str_buf = false, .plain_safe = false };
                } else if (kc == '*') {
                    if (key_props.anchor != null or key_props.tag != .none) return YamlError.UnexpectedToken;
                    const astart = self.pos + 1;
                    var aend = astart;
                    while (aend < self.len and !self.isWsOrBreakOrEnd(aend) and !isFlowIndicator(p[aend])) aend += 1;
                    if (aend == astart) return YamlError.UnexpectedToken;
                    const target = self.anchors.get(self.backing[astart..aend]) orelse return YamlError.UnknownAlias;
                    self.pos = aend;
                    kref = try self.nodeToKeyRef(target);
                    is_quoted_key = true;
                } else if (kc == '[' or kc == '{') {
                    return YamlError.UnsupportedFeature;
                } else {
                    const s = try self.parseFlowPlainScalar(true);
                    kref = .{ .offset = s.offset, .len = s.len, .in_str_buf = s.in_str_buf, .plain_safe = false };
                }

                if (key_props.anchor != null) {
                    const knid = try self.addNode(Node.makeString(kref.offset, kref.len, kref.in_str_buf, false));
                    try self.registerAnchor(key_props, knid);
                }

                const key_bytes = self.resolveKey(kref);
                top.pending_key = kref;
                top.pending_is_merge = !is_quoted_key and std.mem.eql(u8, key_bytes, "<<");

                try self.fastSkipFlowWs(min_indent);
                if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                if (p[self.pos] == ':') {
                    self.pos += 1;
                    continue :state_loop .parse_val;
                }
                // Implicit null value in flow mapping (`{a, b: 1}` is valid YAML 1.2!).
                if (p[self.pos] == ',' or p[self.pos] == '}') {
                    pending_node = try self.addNode(Node.makeNull());
                    continue :state_loop .attach_val;
                }
                return YamlError.UnexpectedToken;
            },

            .map_next => {
                try self.fastSkipFlowWs(min_indent);
                if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                const c = p[self.pos];
                if (c == ',') {
                    self.pos += 1;
                    try self.fastSkipFlowWs(min_indent);
                    if (self.pos >= self.len) return YamlError.UnexpectedEnd;
                    if (p[self.pos] == '}') {
                        self.pos += 1;
                        const finished = if (use_heap) heap_stack.pop().? else blk: {
                            sp -= 1;
                            break :blk inline_stack[sp];
                        };
                        pending_node = finished.node_idx;
                        continue :state_loop .attach_val;
                    }
                    continue :state_loop .map_key;
                }
                if (c == '}') {
                    self.pos += 1;
                    const finished = if (use_heap) heap_stack.pop().? else blk: {
                        sp -= 1;
                        break :blk inline_stack[sp];
                    };
                    pending_node = finished.node_idx;
                    continue :state_loop .attach_val;
                }
                return YamlError.UnexpectedToken;
            },
        }
    }

    // ------------------------------------------------------------------------
    // Block Context: Lines, Plain Scalars, Mappings & Sequences
    // ------------------------------------------------------------------------

    /// Find unquoted `: ` (colon followed by space/tab/EOL/EOF) on the current line
    /// starting at `start`, skipping leading `&anchor`/`!tag`/`!<verbatim>` properties
    /// and respecting quotes. Returns colon byte offset or `null`.
    fn findMappingColonOnLine(self: *const Parser, start: usize, eol: usize) ?usize {
        const p = self.ptr;
        var i = start;
        if (i >= eol) return null;

        // Skip leading key properties (`&anchor`, `!tag`, `!<verbatim>`) so `&a: key: val`
        // and `!!str a: b` locate the real mapping colon!
        while (i < eol and (p[i] == '&' or p[i] == '!')) {
            if (p[i] == '&') {
                i += 1;
                while (i < eol and p[i] != ' ' and p[i] != '\t' and !isFlowIndicator(p[i])) i += 1;
            } else {
                i += 1;
                if (i < eol and p[i] == '<') {
                    while (i < eol and p[i] != '>') i += 1;
                    if (i < eol) i += 1;
                } else {
                    while (i < eol and p[i] != ' ' and p[i] != '\t') i += 1;
                }
            }
            i = simd.skipInlineWsPadded(p, i);
        }
        if (i >= eol) return null;

        const key_pos = i;
        const first = p[key_pos];
        // Alias key: `*alias : val` requires whitespace between alias name and `:`
        // because colons are valid characters inside anchor/alias names (`2SXE`: `*a:`).
        if (first == '*') {
            i += 1;
            while (i < eol and p[i] != ' ' and p[i] != '\t' and !isFlowIndicator(p[i])) i += 1;
            const after_alias = simd.skipInlineWsPadded(p, i);
            if (after_alias < eol and p[after_alias] == ':' and (after_alias + 1 >= eol or p[after_alias + 1] == ' ' or p[after_alias + 1] == '\t')) {
                return after_alias;
            }
            return null;
        }
        // Fast path for plain keys (95% of YAML mappings): SIMD scan for `:`, `#`, `\n`, `\r`!
        if (first != '"' and first != '\'' and first != '[' and first != '{') {
            while (i < eol) {
                const sp = simd.findBlockPlainSpecialPadded(p, i);
                if (sp >= eol) return null;
                const c = p[sp];
                if (c == '#') {
                    if (sp == key_pos or p[sp - 1] == ' ' or p[sp - 1] == '\t') return null;
                    i = sp + 1;
                    continue;
                }
                if (c == ':') {
                    if (sp + 1 >= eol or p[sp + 1] == ' ' or p[sp + 1] == '\t') return sp;
                    i = sp + 1;
                    continue;
                }
                return null;
            }
            return null;
        }

        // Quoted key: skip over the quoted string, then check for `:`.
        if (first == '"') {
            i += 1;
            while (i < eol) : (i += 1) {
                if (p[i] == '\\') {
                    i += 1;
                } else if (p[i] == '"') {
                    i += 1;
                    break;
                }
            }
        } else if (first == '\'') {
            i += 1;
            while (i < eol) : (i += 1) {
                if (p[i] == '\'') {
                    if (i + 1 < eol and p[i + 1] == '\'') {
                        i += 1;
                    } else {
                        i += 1;
                        break;
                    }
                }
            }
        } else {
            return null; // flow collection at start of line
        }
        i = simd.skipInlineWsPadded(p, i);
        if (i < eol and p[i] == ':' and (i + 1 >= eol or p[i + 1] == ' ' or p[i + 1] == '\t')) {
            return i;
        }
        return null;
    }

    const TrimmedLine = struct {
        end: usize,
        had_comment: bool,
    };

    /// Strip trailing `# comment` (preceded by ws) and trailing spaces/tabs on `[start..eol]`.
    inline fn trimBlockPlainLine(self: *const Parser, start: usize, eol: usize) TrimmedLine {
        const p = self.ptr;
        var end = eol;
        var had_comment = false;
        var i = start;
        while (i < eol) {
            const sp = simd.findBlockPlainSpecialPadded(p, i);
            if (sp >= eol) break;
            if (p[sp] == '#') {
                if (sp == start or p[sp - 1] == ' ' or p[sp - 1] == '\t') {
                    end = sp;
                    had_comment = true;
                    break;
                }
            }
            i = sp + 1;
        }
        while (end > start and (p[end - 1] == ' ' or p[end - 1] == '\t')) end -= 1;
        return .{ .end = end, .had_comment = had_comment };
    }

    /// Parse a plain scalar in block context (single-line fast path + multi-line folding
    /// when subsequent lines are indented deeper than `min_indent`).
    fn parseBlockPlainScalar(self: *Parser, min_indent: i32, tag: ExplicitTag) YamlError!u32 {
        const p = self.ptr;
        const n = self.len;
        const start = self.pos;
        const eol = simd.findLineEndPadded(p, start);
        const first_trim = self.trimBlockPlainLine(start, eol);
        const next_line = self.skipNewlineAt(eol);

        // If line 1 ended with a `# comment`, YAML 1.2 forbids continuing the plain scalar.
        if (first_trim.had_comment) {
            self.pos = next_line;
            return self.classifyPlainScalar(start, first_trim.end, tag);
        }

        // Fast check: does the next non-blank line continue this plain scalar?
        var look = next_line;
        var has_continuation = false;
        while (look < n) {
            if (self.isDocStartAt(look) or self.isDocEndAt(look)) break;
            const asp = simd.skipSpacesPadded(p, look);
            const leol = simd.findLineEndPadded(p, asp);
            if (asp == leol) {
                look = self.skipNewlineAt(leol);
                continue;
            }
            if (p[asp] == '#') break;
            const after_ws = if (p[asp] == '\t') simd.skipInlineWsPadded(p, asp) else asp;
            if (after_ws >= leol or p[after_ws] == '#') {
                look = self.skipNewlineAt(leol);
                continue;
            }
            const ind: i32 = @intCast(asp - look);
            if (ind > min_indent) {
                // Only a continuation if it's NOT a mapping `k: ` at that indent (`AB8U` allows `- ` continuation).
                if (self.findMappingColonOnLine(after_ws, leol) == null) {
                    has_continuation = true;
                }
            }
            break;
        }

        if (!has_continuation) {
            self.pos = next_line;
            return self.classifyPlainScalar(start, first_trim.end, tag);
        }

        // Multi-line folded block plain scalar into `str_buf`.
        const out_start = self.str_buf.items.len;
        try self.str_buf.appendSlice(self.aa, self.backing[start..first_trim.end]);
        var pos = next_line;
        while (pos < n) {
            var empty_lines: usize = 0;
            var scan = pos;
            while (scan < n) {
                if (self.isDocStartAt(scan) or self.isDocEndAt(scan)) break;
                const asp = simd.skipSpacesPadded(p, scan);
                const leol = simd.findLineEndPadded(p, asp);
                const after_ws_e = if (asp < leol and p[asp] == '\t') simd.skipInlineWsPadded(p, asp) else asp;
                if (after_ws_e == leol) {
                    empty_lines += 1;
                    scan = self.skipNewlineAt(leol);
                    continue;
                }
                break;
            }
            if (scan >= n or self.isDocStartAt(scan) or self.isDocEndAt(scan)) break;
            const asp = simd.skipSpacesPadded(p, scan);
            const leol = simd.findLineEndPadded(p, asp);
            if (p[asp] == '#') break;
            const after_ws = if (p[asp] == '\t') simd.skipInlineWsPadded(p, asp) else asp;
            if (after_ws >= leol or p[after_ws] == '#') break;
            const ind: i32 = @intCast(asp - scan);
            if (ind <= min_indent) break;
            if (self.findMappingColonOnLine(after_ws, leol) != null) break;

            if (empty_lines == 0) {
                try self.str_buf.append(self.aa, ' ');
            } else {
                try self.str_buf.appendNTimes(self.aa, '\n', empty_lines);
            }
            const trimmed = self.trimBlockPlainLine(after_ws, leol);
            try self.str_buf.appendSlice(self.aa, self.backing[after_ws..trimmed.end]);
            pos = self.skipNewlineAt(leol);
            if (trimmed.had_comment) break;
        }
        self.pos = pos;
        const out_len = self.str_buf.items.len - out_start;
        return self.classifyScalarBytes(self.str_buf.items[out_start .. out_start + out_len], @intCast(out_start), true, tag, false);
    }

    inline fn makeEmptyWithProps(self: *Parser, props: NodeProps) YamlError!u32 {
        const nid = if (props.tag == .str)
            try self.addNode(Node.makeString(0, 0, false, false))
        else
            try self.addNode(Node.makeNull());
        try self.registerAnchor(props, nid);
        return nid;
    }

    /// Parse a single block node at `min_indent` (`-1` for top-level document).
    fn parseBlockNode(self: *Parser, min_indent: i32, allow_same_indent_seq: bool, depth: u32, inherited_props: NodeProps) YamlError!u32 {
        if (depth > self.max_depth) return YamlError.DepthExceeded;

        try self.skipBlankAndCommentLines();
        if (self.pos >= self.len) {
            return self.makeEmptyWithProps(inherited_props);
        }
        if (self.isDocStartAt(self.pos) or self.isDocEndAt(self.pos)) {
            return self.makeEmptyWithProps(inherited_props);
        }

        const li = try self.peekLineIndentEx();
        const indent_u = li.indent;
        const indent: i32 = @intCast(indent_u);
        const content_pos = li.content_pos;
        const eol = simd.findLineEndPadded(self.ptr, content_pos);
        const c = self.ptr[content_pos];

        const is_seq_line = (c == '-' and (content_pos + 1 >= eol or self.ptr[content_pos + 1] == ' ' or self.ptr[content_pos + 1] == '\t'));

        if (min_indent >= 0) {
            if (is_seq_line and allow_same_indent_seq) {
                if (indent < min_indent) {
                    return self.makeEmptyWithProps(inherited_props);
                }
            } else if (indent <= min_indent) {
                return self.makeEmptyWithProps(inherited_props);
            }
        }

        // Block sequence: `- ...`
        if (is_seq_line) {
            if (li.had_tab) return YamlError.TabIndentation;
            return self.parseBlockSequence(indent_u, depth, inherited_props);
        }

        // Explicit mapping key: `? ...`
        if (c == '?' and (content_pos + 1 >= eol or self.ptr[content_pos + 1] == ' ' or self.ptr[content_pos + 1] == '\t')) {
            if (li.had_tab) return YamlError.TabIndentation;
            return self.parseBlockMapping(indent_u, depth, inherited_props, false, 0);
        }

        // Block mapping (`key: ...`, including `&k key: val` / `!!str key: val` / `*alias : val`):
        // `inherited_props` attaches to the mapping itself; key-level props are parsed by `parseBlockMapping`.
        if (self.findMappingColonOnLine(content_pos, eol) != null) {
            if (li.had_tab) return YamlError.TabIndentation;
            return self.parseBlockMapping(indent_u, depth, inherited_props, false, 0);
        }

        // Advance to content_pos and parse any node properties (`&anchor`, `!tag`).
        self.pos = content_pos;
        var props = inherited_props;
        if (c == '&' or c == '!') {
            const local_props = try self.parseNodeProps(false, min_indent);
            if (local_props.anchor != null) {
                if (props.anchor != null) return YamlError.UnexpectedToken;
                props.anchor = local_props.anchor;
            }
            if (local_props.tag != .none) {
                if (props.tag != .none) return YamlError.UnexpectedToken;
                props.tag = local_props.tag;
            }

            // If properties took the whole line, the value is on the next line!
            const after = simd.skipInlineWsPadded(self.ptr, self.pos);
            if (after >= self.len or isLineBreak(self.ptr[after]) or self.ptr[after] == '#') {
                self.pos = after;
                try self.consumeRestOfLine();
                return self.parseBlockNode(min_indent, allow_same_indent_seq, depth + 1, props);
            }
            // YAML 1.2: `&anchor - seq` (block seq starting on same line as anchor/tag) is invalid (`SY6V`).
            if (self.ptr[after] == '-' and (after + 1 >= eol or self.ptr[after + 1] == ' ' or self.ptr[after + 1] == '\t')) {
                return YamlError.UnexpectedToken;
            }
            self.pos = after;
        }

        return self.parseInlineBlockValue(min_indent, depth, props);
    }

    /// Parse a value starting at `self.pos` (either on a mapping value's same line or
    /// standalone block value): flow `[`/`{`, block scalar `|`/`>`, alias `*`, quoted, or plain.
    fn parseInlineBlockValue(self: *Parser, parent_indent: i32, depth: u32, props_in: NodeProps) YamlError!u32 {
        var props = props_in;
        const p = self.ptr;

        // Parse any properties right before the value (e.g. `key: &a !!str "val"`).
        if (self.pos < self.len and (p[self.pos] == '&' or p[self.pos] == '!')) {
            const lp = try self.parseNodeProps(false, parent_indent);
            if (lp.anchor != null) {
                if (props.anchor != null) return YamlError.UnexpectedToken;
                props.anchor = lp.anchor;
            }
            if (lp.tag != .none) {
                if (props.tag != .none) return YamlError.UnexpectedToken;
                props.tag = lp.tag;
            }
        }

        self.pos = simd.skipInlineWsPadded(p, self.pos);
        if (self.pos >= self.len or isLineBreak(p[self.pos]) or p[self.pos] == '#') {
            try self.consumeRestOfLine();
            // Value continues on next indented line(s), or is null (or "" for `!!str`) if next line isn't deeper.
            return self.parseBlockNode(parent_indent, true, depth + 1, props);
        }

        const c = p[self.pos];
        if (c == '[' or c == '{') {
            const nid = try self.parseFlowValue(depth, parent_indent, props);
            try self.consumeRestOfLine();
            return nid;
        }
        if (c == '|' or c == '>') {
            const nid = try self.parseBlockScalar(parent_indent, props.tag);
            try self.registerAnchor(props, nid);
            return nid;
        }
        if (c == '*') {
            if (props.anchor != null or props.tag != .none) return YamlError.UnexpectedToken;
            const start = self.pos + 1;
            var end = start;
            while (end < self.len and !self.isWsOrBreakOrEnd(end) and !isFlowIndicator(p[end])) end += 1;
            if (end == start) return YamlError.UnexpectedToken;
            const name = self.backing[start..end];
            const target = self.anchors.get(name) orelse return YamlError.UnknownAlias;
            self.pos = end;
            try self.consumeRestOfLine();
            return self.cloneNode(target, depth);
        }
        if (c == '"') {
            const s = try self.parseDoubleQuoted(parent_indent);
            try self.consumeRestOfLine();
            const bytes = if (s.in_str_buf) self.str_buf.items[s.offset .. s.offset + s.len] else self.backing[s.offset .. s.offset + s.len];
            const nid = try self.classifyScalarBytes(bytes, s.offset, s.in_str_buf, props.tag, true);
            try self.registerAnchor(props, nid);
            return nid;
        }
        if (c == '\'') {
            const s = try self.parseSingleQuoted(parent_indent);
            try self.consumeRestOfLine();
            const bytes = if (s.in_str_buf) self.str_buf.items[s.offset .. s.offset + s.len] else self.backing[s.offset .. s.offset + s.len];
            const nid = try self.classifyScalarBytes(bytes, s.offset, s.in_str_buf, props.tag, true);
            try self.registerAnchor(props, nid);
            return nid;
        }
        // Plain scalar (single-line fast path or multi-line folded).
        const nid = try self.parseBlockPlainScalar(parent_indent, props.tag);
        try self.registerAnchor(props, nid);
        return nid;
    }

    /// Parse a block sequence starting at column `seq_indent`.
    fn parseBlockSequence(self: *Parser, seq_indent: usize, depth: u32, props: NodeProps) YamlError!u32 {
        if (depth + 1 > self.max_depth) return YamlError.DepthExceeded;
        const created = try self.newSeq();
        try self.registerAnchor(props, created.node_idx);

        const p = self.ptr;
        while (true) {
            try self.skipBlankAndCommentLines();
            if (self.pos >= self.len) break;
            if (self.isDocStartAt(self.pos) or self.isDocEndAt(self.pos)) break;

            const line_start = self.pos;
            const ind = try self.peekLineIndent();
            if (ind < seq_indent) break;
            if (ind > seq_indent) return YamlError.BadIndentation;

            const dash_pos = line_start + ind;
            const eol = simd.findLineEndPadded(p, dash_pos);
            if (p[dash_pos] != '-' or (dash_pos + 1 < eol and p[dash_pos + 1] != ' ' and p[dash_pos + 1] != '\t')) {
                break;
            }

            const after_dash = simd.skipInlineWsPadded(p, dash_pos + 1);
            if (after_dash >= eol or p[after_dash] == '#') {
                // `-` alone on line: item is on next indented line (or null).
                self.pos = self.skipNewlineAt(eol);
                const item_nid = try self.parseBlockNode(@intCast(seq_indent), false, depth + 1, .{});
                try self.seqs.items[created.seq_id].items.append(self.aa, item_nid);
                continue;
            }

            const had_tab_sep = std.mem.indexOfScalar(u8, self.backing[dash_pos + 1 .. after_dash], '\t') != null;
            const item_col = after_dash - line_start;
            const ic = p[after_dash];

            // Compact nested sequence: `- - item` (tabs forbidden before nested `-` per YAML 1.2 `Y79Y/004..005`).
            if (ic == '-' and (after_dash + 1 >= eol or p[after_dash + 1] == ' ' or p[after_dash + 1] == '\t')) {
                if (had_tab_sep) return YamlError.TabIndentation;
                // Parse first nested seq item inline, then continue at `item_col`!
                const nested_nid = try self.parseCompactNestedSeq(after_dash, item_col, line_start, depth + 1);
                try self.seqs.items[created.seq_id].items.append(self.aa, nested_nid);
                continue;
            }

            // Compact nested mapping: `- name: foo\n  age: 3` (including `- &k name: foo`)
            if (self.findMappingColonOnLine(after_dash, eol) != null) {
                if (had_tab_sep) return YamlError.TabIndentation;
                self.pos = after_dash;
                const map_nid = try self.parseBlockMapping(item_col, depth + 1, .{}, true, line_start);
                try self.seqs.items[created.seq_id].items.append(self.aa, map_nid);
                continue;
            }

            // Inline value after `- ` (scalar, flow collection, block scalar, alias, or props).
            self.pos = after_dash;
            const item_nid = try self.parseInlineBlockValue(@intCast(seq_indent), depth + 1, .{});
            try self.seqs.items[created.seq_id].items.append(self.aa, item_nid);
        }

        return created.node_idx;
    }

    fn parseCompactNestedSeq(self: *Parser, first_dash: usize, item_col: usize, line_start: usize, depth: u32) YamlError!u32 {
        if (depth + 1 > self.max_depth) return YamlError.DepthExceeded;
        const created = try self.newSeq();
        const p = self.ptr;
        const eol = simd.findLineEndPadded(p, first_dash);
        const after = simd.skipInlineWsPadded(p, first_dash + 1);
        if (after >= eol or p[after] == '#') {
            self.pos = self.skipNewlineAt(eol);
            const first_item = try self.parseBlockNode(@intCast(item_col), false, depth + 1, .{});
            try self.seqs.items[created.seq_id].items.append(self.aa, first_item);
        } else if (p[after] == '-' and (after + 1 >= eol or p[after + 1] == ' ' or p[after + 1] == '\t')) {
            const first_item = try self.parseCompactNestedSeq(after, after - line_start, line_start, depth + 1);
            try self.seqs.items[created.seq_id].items.append(self.aa, first_item);
        } else if (self.findMappingColonOnLine(after, eol) != null) {
            self.pos = after;
            const first_item = try self.parseBlockMapping(after - line_start, depth + 1, .{}, true, line_start);
            try self.seqs.items[created.seq_id].items.append(self.aa, first_item);
        } else {
            self.pos = after;
            const first_item = try self.parseInlineBlockValue(@intCast(item_col), depth + 1, .{});
            try self.seqs.items[created.seq_id].items.append(self.aa, first_item);
        }

        // Continue remaining items at `item_col`.
        while (true) {
            try self.skipBlankAndCommentLines();
            if (self.pos >= self.len) break;
            if (self.isDocStartAt(self.pos) or self.isDocEndAt(self.pos)) break;
            const ls = self.pos;
            const ind = try self.peekLineIndent();
            if (ind != item_col) break;
            const dp = ls + ind;
            const leol = simd.findLineEndPadded(p, dp);
            if (p[dp] != '-' or (dp + 1 < leol and p[dp + 1] != ' ' and p[dp + 1] != '\t')) break;
            const af = simd.skipInlineWsPadded(p, dp + 1);
            if (af >= leol or p[af] == '#') {
                self.pos = self.skipNewlineAt(leol);
                const it = try self.parseBlockNode(@intCast(item_col), false, depth + 1, .{});
                try self.seqs.items[created.seq_id].items.append(self.aa, it);
            } else if (p[af] == '-' and (af + 1 >= leol or p[af + 1] == ' ' or p[af + 1] == '\t')) {
                const it = try self.parseCompactNestedSeq(af, af - ls, ls, depth + 1);
                try self.seqs.items[created.seq_id].items.append(self.aa, it);
            } else if (self.findMappingColonOnLine(af, leol) != null) {
                self.pos = af;
                const it = try self.parseBlockMapping(af - ls, depth + 1, .{}, true, ls);
                try self.seqs.items[created.seq_id].items.append(self.aa, it);
            } else {
                self.pos = af;
                const it = try self.parseInlineBlockValue(@intCast(item_col), depth + 1, .{});
                try self.seqs.items[created.seq_id].items.append(self.aa, it);
            }
        }
        return created.node_idx;
    }

    /// Parse a block mapping at column `map_indent`.
    /// When `first_inline == true`, `self.pos` is already positioned at the first key
    /// right after `- ` (compact sequence-of-mappings `- key: val\n  key2: val2`).
    fn parseBlockMapping(self: *Parser, map_indent: usize, depth: u32, props: NodeProps, first_inline: bool, first_line_start: usize) YamlError!u32 {
        if (depth + 1 > self.max_depth) return YamlError.DepthExceeded;
        const created = try self.newMap();
        try self.registerAnchor(props, created.node_idx);

        const p = self.ptr;
        var is_first_inline = first_inline;

        while (true) {
            var key_start: usize = undefined;
            var eol: usize = undefined;

            if (is_first_inline) {
                is_first_inline = false;
                key_start = self.pos;
                eol = simd.findLineEndPadded(p, key_start);
                _ = first_line_start;
            } else {
                try self.skipBlankAndCommentLines();
                if (self.pos >= self.len) break;
                if (self.isDocStartAt(self.pos) or self.isDocEndAt(self.pos)) break;

                const line_start = self.pos;
                const ind = try self.peekLineIndent();
                if (ind < map_indent) break;
                if (ind > map_indent) return YamlError.BadIndentation;

                key_start = line_start + ind;
                eol = simd.findLineEndPadded(p, key_start);

                // A sequence `- ` at the same indent ends this mapping.
                if (p[key_start] == '-' and (key_start + 1 >= eol or p[key_start + 1] == ' ' or p[key_start + 1] == '\t')) {
                    break;
                }
            }

            // Explicit complex key: `? key` followed by `: value`
            if (p[key_start] == '?' and (key_start + 1 >= eol or p[key_start + 1] == ' ' or p[key_start + 1] == '\t')) {
                const after_q = simd.skipInlineWsPadded(p, key_start + 1);
                const q_had_tab = std.mem.indexOfScalar(u8, self.backing[key_start + 1 .. after_q], '\t') != null;
                var kref: KeyRef = undefined;
                if (after_q >= eol or p[after_q] == '#') {
                    self.pos = self.skipNewlineAt(eol);
                    const knid = try self.parseBlockNode(@intCast(map_indent), false, depth + 1, .{});
                    kref = try self.nodeToKeyRef(knid);
                } else {
                    if (q_had_tab and ((p[after_q] == '-' and (after_q + 1 >= eol or p[after_q + 1] == ' ' or p[after_q + 1] == '\t')) or
                        self.findMappingColonOnLine(after_q, eol) != null))
                    {
                        return YamlError.TabIndentation;
                    }
                    self.pos = after_q;
                    const knid = try self.parseInlineBlockValue(@intCast(map_indent), depth + 1, .{});
                    kref = try self.nodeToKeyRef(knid);
                }
                // Look for matching `: ` at `map_indent`
                try self.skipBlankAndCommentLines();
                var val_nid: u32 = undefined;
                if (self.pos < self.len and !self.isDocStartAt(self.pos) and !self.isDocEndAt(self.pos)) {
                    const ind2 = try self.peekLineIndent();
                    const cpos = self.pos + ind2;
                    const eol2 = simd.findLineEndPadded(p, cpos);
                    if (ind2 == map_indent and p[cpos] == ':' and (cpos + 1 >= eol2 or p[cpos + 1] == ' ' or p[cpos + 1] == '\t')) {
                        const val_pos = simd.skipInlineWsPadded(p, cpos + 1);
                        if (val_pos < eol2 and p[val_pos] == '-' and (val_pos + 1 >= eol2 or p[val_pos + 1] == ' ' or p[val_pos + 1] == '\t')) {
                            // Explicit compact sequence right after `: - item` (`5WE3`, `A2M4`)!
                            val_nid = try self.parseCompactNestedSeq(val_pos, val_pos - self.pos, self.pos, depth + 1);
                        } else {
                            self.pos = val_pos;
                            val_nid = try self.parseInlineBlockValue(@intCast(map_indent), depth + 1, .{});
                        }
                    } else {
                        val_nid = try self.addNode(Node.makeNull());
                    }
                } else {
                    val_nid = try self.addNode(Node.makeNull());
                }
                try self.setInMap(created.map_id, kref, val_nid);
                continue;
            }

            const colon_pos = self.findMappingColonOnLine(key_start, eol) orelse return YamlError.UnexpectedToken;

            // Parse optional key properties (`&anchor`, `!tag`, `!<verbatim>`) before the key.
            var key_props = NodeProps{};
            var actual_key_start = key_start;
            if (p[actual_key_start] == '&' or p[actual_key_start] == '!') {
                self.pos = actual_key_start;
                key_props = try self.parseNodeProps(false, @intCast(map_indent));
                actual_key_start = self.pos;
            }

            // Parse key (`"..."`, `'...'`, `*alias`, or plain).
            var kref: KeyRef = undefined;
            var is_quoted_key = false;
            const kc = if (actual_key_start < colon_pos) p[actual_key_start] else 0;
            if (actual_key_start >= colon_pos) {
                kref = .{ .offset = 0, .len = 0, .in_str_buf = false, .plain_safe = false };
            } else if (kc == '"') {
                self.pos = actual_key_start;
                const s = try self.parseDoubleQuoted(@intCast(map_indent));
                kref = .{ .offset = s.offset, .len = s.len, .in_str_buf = s.in_str_buf, .plain_safe = false };
                is_quoted_key = true;
            } else if (kc == '\'') {
                self.pos = actual_key_start;
                const s = try self.parseSingleQuoted(@intCast(map_indent));
                kref = .{ .offset = s.offset, .len = s.len, .in_str_buf = s.in_str_buf, .plain_safe = false };
                is_quoted_key = true;
            } else if (kc == '*') {
                // YAML 1.2: alias cannot have an anchor or tag (`SU74`).
                if (key_props.anchor != null or key_props.tag != .none) return YamlError.UnexpectedToken;
                const astart = actual_key_start + 1;
                var aend = colon_pos;
                while (aend > astart and (p[aend - 1] == ' ' or p[aend - 1] == '\t')) aend -= 1;
                if (aend == astart) return YamlError.UnexpectedToken;
                const target = self.anchors.get(self.backing[astart..aend]) orelse return YamlError.UnknownAlias;
                kref = try self.nodeToKeyRef(target);
                is_quoted_key = true;
            } else {
                var kend = colon_pos;
                while (kend > actual_key_start and (p[kend - 1] == ' ' or p[kend - 1] == '\t')) kend -= 1;
                kref = .{
                    .offset = @intCast(actual_key_start),
                    .len = @intCast(kend - actual_key_start),
                    .in_str_buf = false,
                    .plain_safe = false,
                };
            }

            if (key_props.anchor != null) {
                const knid = try self.addNode(Node.makeString(kref.offset, kref.len, kref.in_str_buf, false));
                try self.registerAnchor(key_props, knid);
            }

            const after_colon = simd.skipInlineWsPadded(p, colon_pos + 1);
            var val_nid: u32 = undefined;

            if (after_colon >= eol or p[after_colon] == '#') {
                // Value is on subsequent indented line(s) (or null if next line isn't deeper).
                self.pos = self.skipNewlineAt(eol);
                val_nid = try self.parseBlockNode(@intCast(map_indent), true, depth + 1, .{});
            } else {
                // Value starts on the same line after `key: `.
                self.pos = after_colon;
                val_nid = try self.parseInlineBlockValue(@intCast(map_indent), depth + 1, .{});
            }

            const key_bytes = self.resolveKey(kref);
            if (!is_quoted_key and std.mem.eql(u8, key_bytes, "<<")) {
                try self.mergeIntoMap(created.map_id, val_nid);
            } else {
                try self.setInMap(created.map_id, kref, val_nid);
            }
        }

        return created.node_idx;
    }

    fn nodeToKeyRef(self: *Parser, nid: u32) YamlError!KeyRef {
        const n = self.nodes.items[nid];
        switch (n.rawTag()) {
            .string => return .{
                .offset = @intCast(n.payload.u),
                .len = @intCast(n.stringLen()),
                .in_str_buf = n.stringInStrBuf(),
                .plain_safe = false,
            },
            .int => {
                const start = self.str_buf.items.len;
                var buf: [40]u8 = undefined;
                const end = number_fmt.writeI64(&buf, n.payload.i);
                const sl = buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)];
                try self.str_buf.appendSlice(self.aa, sl);
                return .{ .offset = @intCast(start), .len = @intCast(sl.len), .in_str_buf = true, .plain_safe = false };
            },
            .bool_true => {
                const start = self.str_buf.items.len;
                try self.str_buf.appendSlice(self.aa, "true");
                return .{ .offset = @intCast(start), .len = 4, .in_str_buf = true, .plain_safe = false };
            },
            .bool_false => {
                const start = self.str_buf.items.len;
                try self.str_buf.appendSlice(self.aa, "false");
                return .{ .offset = @intCast(start), .len = 5, .in_str_buf = true, .plain_safe = false };
            },
            .null_val => return .{ .offset = 0, .len = 0, .in_str_buf = false, .plain_safe = false },
            else => return YamlError.UnsupportedFeature,
        }
    }

    // ------------------------------------------------------------------------
    // Document & Multi-Document Stream Top-Level
    // ------------------------------------------------------------------------

    fn parseDirectiveLine(self: *Parser, saw_yaml_dir: *bool) YamlError!void {
        const p = self.ptr;
        const eol = simd.findLineEndPadded(p, self.pos);
        const line = self.backing[self.pos..eol];

        if (std.mem.startsWith(u8, line, "%YAML") and (line.len == 5 or line[5] == ' ' or line[5] == '\t')) {
            if (saw_yaml_dir.*) return YamlError.UnexpectedToken; // Duplicate %YAML (`SF5V`)
            saw_yaml_dir.* = true;
            var i: usize = 5;
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            const vstart = i;
            while (i < line.len and line[i] >= '0' and line[i] <= '9') i += 1;
            if (i == vstart or i >= line.len or line[i] != '.') return YamlError.UnexpectedToken;
            i += 1;
            const mstart = i;
            while (i < line.len and line[i] >= '0' and line[i] <= '9') i += 1;
            if (i == mstart) return YamlError.UnexpectedToken;
            // After `<major>.<minor>`, only optional whitespace + `# comment` is allowed (`H7TQ`, `MUS6/00`).
            const after_ver = i;
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            if (i < line.len) {
                if (line[i] != '#' or i == after_ver) return YamlError.UnexpectedToken;
            }
            self.pos = self.skipNewlineAt(eol);
            return;
        }

        if (std.mem.startsWith(u8, line, "%TAG") and (line.len == 4 or line[4] == ' ' or line[4] == '\t')) {
            var i: usize = 4;
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            const hstart = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            if (i == hstart) return YamlError.UnexpectedToken;
            const handle = line[hstart..i];
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            const pstart = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            if (i == pstart) return YamlError.UnexpectedToken;
            const prefix = line[pstart..i];
            if (std.mem.eql(u8, handle, "!!")) {
                self.custom_secondary_tag = !std.mem.eql(u8, prefix, "tag:yaml.org,2002:");
            } else if (handle.len >= 2 and handle[0] == '!' and handle[handle.len - 1] == '!') {
                try self.tag_handles.append(self.aa, handle);
            }
            self.pos = self.skipNewlineAt(eol);
            return;
        }

        // Reserved unknown directive: skip to EOL per YAML 1.2.
        self.pos = self.skipNewlineAt(eol);
    }

    fn skipDirectivesAndDocStart(self: *Parser, allow_directives: bool) YamlError!bool {
        var saw_doc_start = false;
        var saw_directive = false;
        var saw_yaml_dir = false;
        self.custom_secondary_tag = false;
        self.tag_handles.clearRetainingCapacity();

        while (true) {
            try self.skipBlankAndCommentLines();
            if (self.pos >= self.len) break;
            if (self.ptr[self.pos] == '%') {
                if (!allow_directives) return YamlError.UnexpectedToken; // `MUS6/01`
                saw_directive = true;
                try self.parseDirectiveLine(&saw_yaml_dir);
                continue;
            }
            if (self.isDocStartAt(self.pos)) {
                saw_doc_start = true;
                self.pos += 3;
                const after = simd.skipInlineWsPadded(self.ptr, self.pos);
                const eol = simd.findLineEndPadded(self.ptr, after);
                if (after >= eol or self.ptr[after] == '#') {
                    self.pos = self.skipNewlineAt(eol);
                } else {
                    // Inline value on the same line as `--- value`!
                    self.pos = after;
                }
                break;
            }
            break;
        }
        if (saw_directive and !saw_doc_start) return YamlError.UnexpectedToken;
        return saw_doc_start;
    }

    fn parseDocStartInline(self: *Parser) YamlError!u32 {
        // YAML 1.2: `--- &anchor a: b` (implicit mapping starting on `---` line) is invalid.
        const eol = simd.findLineEndPadded(self.ptr, self.pos);
        if (self.findMappingColonOnLine(self.pos, eol) != null) {
            return YamlError.UnexpectedToken;
        }
        return self.parseInlineBlockValue(-1, 0, .{});
    }

    fn parseSingleDocument(self: *Parser) YamlError!u32 {
        self.anchors.clearRetainingCapacity();
        const saw_marker = try self.skipDirectivesAndDocStart(true);
        // Check for inline value right after `--- ` on the same line:
        if (saw_marker and self.pos < self.len and self.pos > 0 and !isLineBreak(self.ptr[self.pos - 1])) {
            const nid = try self.parseDocStartInline();
            try self.skipBlankAndCommentLines();
            if (self.pos < self.len and self.isDocEndAt(self.pos)) {
                self.pos += 3;
                try self.consumeRestOfLine();
            }
            return nid;
        }
        try self.skipBlankAndCommentLines();
        if (self.pos >= self.len or self.isDocStartAt(self.pos)) {
            return self.addNode(Node.makeNull());
        }
        if (self.isDocEndAt(self.pos)) {
            self.pos += 3;
            try self.consumeRestOfLine();
            return self.addNode(Node.makeNull());
        }
        const nid = try self.parseBlockNode(-1, true, 0, .{});
        // Check for trailing invalid indentation at document level if not at `...` / `---` / EOF.
        try self.skipBlankAndCommentLines();
        if (self.pos < self.len and self.isDocEndAt(self.pos)) {
            self.pos += 3;
            try self.consumeRestOfLine();
        } else if (self.pos < self.len and !self.isDocStartAt(self.pos)) {
            // Unexpected trailing top-level content (e.g. bad indentation).
            return YamlError.BadIndentation;
        }
        return nid;
    }

    fn parseStream(self: *Parser) YamlError!void {
        var allow_directives = true;
        while (true) {
            try self.skipBlankAndCommentLines();
            if (self.pos >= self.len) break;
            if (self.isDocEndAt(self.pos)) {
                self.pos += 3;
                try self.consumeRestOfLine();
                allow_directives = true;
                continue;
            }
            self.anchors.clearRetainingCapacity();
            const saw_marker = try self.skipDirectivesAndDocStart(allow_directives);
            allow_directives = false;
            if (self.pos >= self.len) {
                if (saw_marker) {
                    const nid = try self.addNode(Node.makeNull());
                    try self.roots.append(self.aa, nid);
                }
                break;
            }
            var nid: u32 = undefined;
            if (saw_marker and self.pos > 0 and !isLineBreak(self.ptr[self.pos - 1])) {
                nid = try self.parseDocStartInline();
            } else {
                try self.skipBlankAndCommentLines();
                if (self.pos >= self.len or self.isDocEndAt(self.pos) or self.isDocStartAt(self.pos)) {
                    nid = try self.addNode(Node.makeNull());
                } else {
                    nid = try self.parseBlockNode(-1, true, 0, .{});
                }
            }
            try self.roots.append(self.aa, nid);

            try self.skipBlankAndCommentLines();
            if (self.pos < self.len and self.isDocEndAt(self.pos)) {
                self.pos += 3;
                try self.consumeRestOfLine();
                allow_directives = true;
            } else if (self.pos < self.len and !self.isDocStartAt(self.pos)) {
                return YamlError.BadIndentation;
            }
        }
    }
};

// ============================================================================
// Document Serializer (zero-alloc direct cursor, iterative, block-style YAML 1.2)
// ============================================================================

const Writer = struct {
    doc: *const Document,
    allocator: Allocator,
    out: *std.ArrayList(u8),
    dst: [*]u8,
    end: [*]u8,

    fn init(doc: *const Document, allocator: Allocator, out: *std.ArrayList(u8)) Writer {
        const base = out.items.ptr;
        return .{
            .doc = doc,
            .allocator = allocator,
            .out = out,
            .dst = base + out.items.len,
            .end = base + out.capacity,
        };
    }

    fn deinit(_: *Writer) void {}

    inline fn flush(self: *Writer) void {
        self.out.items.len = @intFromPtr(self.dst) - @intFromPtr(self.out.items.ptr);
    }

    noinline fn growSlow(self: *Writer, extra: usize) YamlError!void {
        self.flush();
        try self.out.ensureUnusedCapacity(self.allocator, extra);
        const base = self.out.items.ptr;
        self.dst = base + self.out.items.len;
        self.end = base + self.out.capacity;
    }

    inline fn ensure(self: *Writer, extra: usize) YamlError!void {
        if (@intFromPtr(self.end) - @intFromPtr(self.dst) < extra) {
            try self.growSlow(extra);
        }
    }

    inline fn writeByte(self: *Writer, b: u8) YamlError!void {
        try self.ensure(1);
        self.dst[0] = b;
        self.dst += 1;
    }

    inline fn writeSlice(self: *Writer, s: []const u8) YamlError!void {
        try self.ensure(s.len);
        if (s.len > 0) @memcpy(self.dst[0..s.len], s);
        self.dst += s.len;
    }

    inline fn checkedNeed(len: usize, mult: usize, add: usize) YamlError!usize {
        const scaled = std.math.mul(usize, len, mult) catch return YamlError.OutOfMemory;
        return std.math.add(usize, scaled, add) catch return YamlError.OutOfMemory;
    }

    inline fn writeIndent(self: *Writer, depth: usize) YamlError!void {
        const spaces = std.math.mul(usize, depth, 2) catch return YamlError.OutOfMemory;
        if (spaces == 0) return;
        try self.ensure(spaces);
        @memset(self.dst[0..spaces], ' ');
        self.dst += spaces;
    }

    inline fn writeScalar(self: *Writer, n: Node) YamlError!void {
        switch (n.rawTag()) {
            .null_val => {
                try self.ensure(4);
                self.dst[0..4].* = "null".*;
                self.dst += 4;
            },
            .bool_false => {
                try self.ensure(5);
                self.dst[0..5].* = "false".*;
                self.dst += 5;
            },
            .bool_true => {
                try self.ensure(4);
                self.dst[0..4].* = "true".*;
                self.dst += 4;
            },
            .int => {
                try self.ensure(number_fmt.MAX_NUMBER_BYTES);
                self.dst = number_fmt.writeI64(self.dst, n.payload.i);
            },
            .float => {
                try self.ensure(number_fmt.MAX_NUMBER_BYTES);
                self.dst = number_fmt.writeYamlFloat(self.dst, n.payload.f);
            },
            .string => {
                const s = self.doc.resolveString(n);
                try self.ensure(try checkedNeed(s.len, 4, 2));
                self.dst = simd.writeYamlScalarRaw(self.dst, s);
            },
            else => unreachable,
        }
    }

    const Frame = struct {
        is_map: bool,
        id: u32,
        idx: usize,
        depth: usize,
        skip_first_indent: bool,
    };

    fn writeRoot(self: *Writer, root_nid: u32) YamlError!void {
        const rn = self.doc.nodes[root_nid];
        switch (rn.rawTag()) {
            .seq, .map => {},
            else => {
                try self.writeScalar(rn);
                try self.writeByte('\n');
                return;
            },
        }

        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);

        if (rn.rawTag() == .seq) {
            const sid: u32 = @intCast(rn.payload.u);
            if (self.doc.seqs[sid].items.items.len == 0) {
                try self.writeSlice("[]\n");
                return;
            }
            try stack.append(self.allocator, .{ .is_map = false, .id = sid, .idx = 0, .depth = 0, .skip_first_indent = false });
        } else {
            const mid: u32 = @intCast(rn.payload.u);
            if (self.doc.maps[mid].entries.items.len == 0) {
                try self.writeSlice("{}\n");
                return;
            }
            try stack.append(self.allocator, .{ .is_map = true, .id = mid, .idx = 0, .depth = 0, .skip_first_indent = false });
        }

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (!top.is_map) {
                const items = self.doc.seqs[top.id].items.items;
                if (top.idx >= items.len) {
                    _ = stack.pop();
                    continue;
                }
                const item_nid = items[top.idx];
                const is_first = top.idx == 0;
                top.idx += 1;
                const d = top.depth;

                if (!(is_first and top.skip_first_indent)) {
                    try self.writeIndent(d);
                }
                try self.writeSlice("- ");
                const cn = self.doc.nodes[item_nid];
                switch (cn.rawTag()) {
                    .map => {
                        const cmid: u32 = @intCast(cn.payload.u);
                        if (self.doc.maps[cmid].entries.items.len == 0) {
                            try self.writeSlice("{}\n");
                        } else {
                            try stack.append(self.allocator, .{
                                .is_map = true,
                                .id = cmid,
                                .idx = 0,
                                .depth = d + 1,
                                .skip_first_indent = true,
                            });
                        }
                    },
                    .seq => {
                        const csid: u32 = @intCast(cn.payload.u);
                        if (self.doc.seqs[csid].items.items.len == 0) {
                            try self.writeSlice("[]\n");
                        } else {
                            try stack.append(self.allocator, .{
                                .is_map = false,
                                .id = csid,
                                .idx = 0,
                                .depth = d + 1,
                                .skip_first_indent = true,
                            });
                        }
                    },
                    else => {
                        try self.writeScalar(cn);
                        try self.writeByte('\n');
                    },
                }
            } else {
                const entries = self.doc.maps[top.id].entries.items;
                if (top.idx >= entries.len) {
                    _ = stack.pop();
                    continue;
                }
                const e = entries[top.idx];
                const is_first = top.idx == 0;
                top.idx += 1;
                const d = top.depth;

                if (!(is_first and top.skip_first_indent)) {
                    try self.writeIndent(d);
                }
                const k = self.doc.resolveKey(e.key);
                try self.ensure(try checkedNeed(k.len, 4, 4));
                self.dst = simd.writeYamlScalarRaw(self.dst, k);
                self.dst[0] = ':';
                self.dst += 1;

                const cn = self.doc.nodes[e.node_idx];
                switch (cn.rawTag()) {
                    .map => {
                        const cmid: u32 = @intCast(cn.payload.u);
                        if (self.doc.maps[cmid].entries.items.len == 0) {
                            try self.writeSlice(" {}\n");
                        } else {
                            try self.writeByte('\n');
                            try stack.append(self.allocator, .{
                                .is_map = true,
                                .id = cmid,
                                .idx = 0,
                                .depth = d + 1,
                                .skip_first_indent = false,
                            });
                        }
                    },
                    .seq => {
                        const csid: u32 = @intCast(cn.payload.u);
                        if (self.doc.seqs[csid].items.items.len == 0) {
                            try self.writeSlice(" []\n");
                        } else {
                            try self.writeByte('\n');
                            try stack.append(self.allocator, .{
                                .is_map = false,
                                .id = csid,
                                .idx = 0,
                                .depth = d + 1,
                                .skip_first_indent = false,
                            });
                        }
                    },
                    else => {
                        try self.writeByte(' ');
                        try self.writeScalar(cn);
                        try self.writeByte('\n');
                    },
                }
            }
        }
    }
};

// ============================================================================
// Unit tests
// ============================================================================

test "Document: YAML 1.2 block scalars, anchors, aliases, merge keys, tags, multi-doc" {
    const allocator = std.testing.allocator;
    const src =
        \\defaults: &def
        \\  timeout: 30
        \\  retries: 3
        \\service:
        \\  <<: *def
        \\  timeout: 60
        \\  script: |
        \\    echo hi
        \\    echo bye
        \\  summary: >
        \\    hello
        \\    world
        \\  forced_str: !!str 123
        \\  hex: 0xFF
        \\  oct: 0o17
        \\  inf_val: .inf
    ;
    var doc = try Document.parse(allocator, src);
    defer doc.deinit();

    const r = doc.root();
    const svc = r.get("service").?;
    try std.testing.expectEqual(@as(i64, 60), svc.get("timeout").?.asInt().?);
    try std.testing.expectEqual(@as(i64, 3), svc.get("retries").?.asInt().?);
    try std.testing.expectEqualStrings("echo hi\necho bye\n", svc.get("script").?.asString().?);
    try std.testing.expectEqualStrings("hello world\n", svc.get("summary").?.asString().?);
    try std.testing.expectEqualStrings("123", svc.get("forced_str").?.asString().?);
    try std.testing.expectEqual(@as(i64, 255), svc.get("hex").?.asInt().?);
    try std.testing.expectEqual(@as(i64, 15), svc.get("oct").?.asInt().?);
    try std.testing.expect(std.math.isPositiveInf(svc.get("inf_val").?.asFloat().?));

    // Multi-document stream
    var stream = try Document.parseAll(allocator, "---\na: 1\n---\nb: 2\n...\n");
    defer stream.deinit();
    try std.testing.expectEqual(@as(usize, 2), stream.documentCount());
    try std.testing.expectEqual(@as(i64, 1), stream.documentAt(0).?.get("a").?.asInt().?);
    try std.testing.expectEqual(@as(i64, 2), stream.documentAt(1).?.get("b").?.asInt().?);
}
