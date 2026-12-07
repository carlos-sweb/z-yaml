//! SIMD (`@Vector(32, u8)`) scanning and string emission primitives for YAML 1.2.
//!
//! All `*Padded` routines assume the input buffer has at least `PAD_BYTES` (32)
//! zero bytes appended past `input_len`, guaranteeing every 32-byte vector load
//! at `pos <= input_len` is strictly in-bounds.

const std = @import("std");

pub const PAD_BYTES: usize = 32;
pub const Vec32 = @Vector(32, u8);
pub const Vec16 = @Vector(16, u8);

pub const hex_val: [256]u8 = blk: {
    var t: [256]u8 = @splat(0xFF);
    for ('0'..'9' + 1) |c| t[c] = @intCast(c - '0');
    for ('a'..'f' + 1) |c| t[c] = @intCast(c - 'a' + 10);
    for ('A'..'F' + 1) |c| t[c] = @intCast(c - 'A' + 10);
    break :blk t;
};

pub const hex_lower: [16]u8 = "0123456789abcdef".*;

/// Escape kind for YAML 1.2 double-quoted string emission:
/// 0 = verbatim, 1 = 2-byte escape (`\"`, `\\`, `\n`, `\r`, `\t`, `\b`, `\f`, `\0`),
/// 2 = 4-byte `\xXX` escape for other control bytes (`0x00..0x1F`, `0x7F`).
pub const write_esc_kind: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..0x20) |c| t[c] = 2;
    t[0x7F] = 2;
    t[0x00] = 1;
    t[0x07] = 1;
    t[0x08] = 1;
    t[0x09] = 1;
    t[0x0A] = 1;
    t[0x0B] = 1;
    t[0x0C] = 1;
    t[0x0D] = 1;
    t[0x1B] = 1;
    t['"'] = 1;
    t['\\'] = 1;
    break :blk t;
};

pub const esc_two: [256][2]u8 = blk: {
    var t: [256][2]u8 = @splat(.{ 0, 0 });
    t[0x00] = .{ '\\', '0' };
    t[0x07] = .{ '\\', 'a' };
    t[0x08] = .{ '\\', 'b' };
    t[0x09] = .{ '\\', 't' };
    t[0x0A] = .{ '\\', 'n' };
    t[0x0B] = .{ '\\', 'v' };
    t[0x0C] = .{ '\\', 'f' };
    t[0x0D] = .{ '\\', 'r' };
    t[0x1B] = .{ '\\', 'e' };
    t['"'] = .{ '\\', '"' };
    t['\\'] = .{ '\\', '\\' };
    break :blk t;
};

/// Skip ASCII spaces (`0x20`) starting at `pos` using branchless 8-byte + 32-byte SIMD.
pub inline fn skipSpacesPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    // Branchless 8-byte check covers 99% of YAML indents (0..7 spaces) in ~3 cycles.
    const w: u64 = @bitCast(ptr[p..][0..8].*);
    const diff = w ^ 0x2020_2020_2020_2020;
    if (diff != 0) return p + (@ctz(diff) >> 3);
    p += 8;
    const v_sp: Vec32 = @splat(' ');
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const m: u32 = @bitCast(v != v_sp);
        if (m != 0) return p + @ctz(m);
        p += 32;
    }
}

/// Skip ASCII spaces and tabs (`' '` and `'\t'`) starting at `pos`.
pub inline fn skipInlineWsPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    while (ptr[p] == ' ' or ptr[p] == '\t') p += 1;
    return p;
}

/// Scan forward until `\n`, `\r`, or NUL sentinel (end of padded input).
pub inline fn findLineEndPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    const v_nl: Vec32 = @splat('\n');
    const v_cr: Vec32 = @splat('\r');
    const v_zero: Vec32 = @splat(0);
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sp = (v == v_nl) | (v == v_cr) | (v == v_zero);
        const m: u32 = @bitCast(sp);
        if (m != 0) return p + @ctz(m);
        p += 32;
    }
}

/// Scan forward inside a YAML double-quoted string until `"`, `\`, `\n`, `\r`, or NUL.
pub inline fn findDoubleQuoteSpecialPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    const v_q: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_nl: Vec32 = @splat('\n');
    const v_cr: Vec32 = @splat('\r');
    const v_zero: Vec32 = @splat(0);
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sp = (v == v_q) | (v == v_bs) | (v == v_nl) | (v == v_cr) | (v == v_zero);
        const m: u32 = @bitCast(sp);
        if (m != 0) return p + @ctz(m);
        p += 32;
    }
}

/// Scan forward inside a YAML single-quoted string until `'`, `\n`, `\r`, or NUL.
pub inline fn findSingleQuoteSpecialPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    const v_sq: Vec32 = @splat('\'');
    const v_nl: Vec32 = @splat('\n');
    const v_cr: Vec32 = @splat('\r');
    const v_zero: Vec32 = @splat(0);
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sp = (v == v_sq) | (v == v_nl) | (v == v_cr) | (v == v_zero);
        const m: u32 = @bitCast(sp);
        if (m != 0) return p + @ctz(m);
        p += 32;
    }
}

/// Scan forward inside a block-context plain scalar/key until `:`, `#`, `\n`, `\r`, or NUL.
pub inline fn findBlockPlainSpecialPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    const v_col: Vec32 = @splat(':');
    const v_hash: Vec32 = @splat('#');
    const v_nl: Vec32 = @splat('\n');
    const v_cr: Vec32 = @splat('\r');
    const v_zero: Vec32 = @splat(0);
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sp = (v == v_col) | (v == v_hash) | (v == v_nl) | (v == v_cr) | (v == v_zero);
        const m: u32 = @bitCast(sp);
        if (m != 0) return p + @ctz(m);
        p += 32;
    }
}

/// Scan forward inside a flow-context plain scalar until `,`, `]`, `}`, `[`, `{`,
/// `:`, `#`, `\n`, `\r`, or NUL.
pub inline fn findFlowPlainSpecialPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    const v_comma: Vec32 = @splat(',');
    const v_rb: Vec32 = @splat(']');
    const v_rc: Vec32 = @splat('}');
    const v_lb: Vec32 = @splat('[');
    const v_lc: Vec32 = @splat('{');
    const v_col: Vec32 = @splat(':');
    const v_hash: Vec32 = @splat('#');
    const v_nl: Vec32 = @splat('\n');
    const v_cr: Vec32 = @splat('\r');
    const v_zero: Vec32 = @splat(0);
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sp = (v == v_comma) | (v == v_rb) | (v == v_rc) | (v == v_lb) | (v == v_lc) |
            (v == v_col) | (v == v_hash) | (v == v_nl) | (v == v_cr) | (v == v_zero);
        const m: u32 = @bitCast(sp);
        if (m != 0) return p + @ctz(m);
        p += 32;
    }
}

pub inline fn parseHex2(src: *const [2]u8) ?u8 {
    const h0 = hex_val[src[0]];
    const h1 = hex_val[src[1]];
    if ((h0 | h1) == 0xFF) return null;
    return (h0 << 4) | h1;
}

pub inline fn parseHex4(src: *const [4]u8) ?u16 {
    const h0 = hex_val[src[0]];
    const h1 = hex_val[src[1]];
    const h2 = hex_val[src[2]];
    const h3 = hex_val[src[3]];
    if ((h0 | h1 | h2 | h3) == 0xFF) return null;
    return (@as(u16, h0) << 12) | (@as(u16, h1) << 8) | (@as(u16, h2) << 4) | h3;
}

pub inline fn parseHex8Scalar(src: *const [8]u8) ?u21 {
    const hi = parseHex4(src[0..4]) orelse return null;
    const lo = parseHex4(src[4..8]) orelse return null;
    const cp: u32 = (@as(u32, hi) << 16) | lo;
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return null;
    return @intCast(cp);
}

pub inline fn isValidUtf8(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes);
}

inline fn writeSpecialByte(dst: [*]u8, c: u8) [*]u8 {
    if (write_esc_kind[c] == 1) {
        const pair = esc_two[c];
        dst[0] = pair[0];
        dst[1] = pair[1];
        return dst + 2;
    }
    dst[0] = '\\';
    dst[1] = 'x';
    dst[2] = hex_lower[c >> 4];
    dst[3] = hex_lower[c & 0x0F];
    return dst + 4;
}

/// Write a double-quoted YAML 1.2 string into `dst_in` using 32-byte & 16-byte SIMD
/// fast chunks. Caller guarantees at least `src.len * 4 + 2` writable bytes.
pub inline fn writeQuotedStringRaw(dst_in: [*]u8, src: []const u8) [*]u8 {
    var dst = dst_in;
    dst[0] = '"';
    dst += 1;

    var i: usize = 0;
    const v_quote: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_ctrl: Vec32 = @splat(0x20);
    const v_del: Vec32 = @splat(0x7F);

    while (i + 32 <= src.len) {
        const v: Vec32 = src[i..][0..32].*;
        dst[0..32].* = v;
        const special = (v == v_quote) | (v == v_bs) | (v < v_ctrl) | (v == v_del);
        const mask: u32 = @bitCast(special);
        if (mask == 0) {
            i += 32;
            dst += 32;
            continue;
        }
        const off = @ctz(mask);
        i += off;
        dst += off;
        dst = writeSpecialByte(dst, src[i]);
        i += 1;
        while (i < src.len and write_esc_kind[src[i]] != 0) : (i += 1) {
            dst = writeSpecialByte(dst, src[i]);
        }
    }

    const v16_quote: Vec16 = @splat('"');
    const v16_bs: Vec16 = @splat('\\');
    const v16_ctrl: Vec16 = @splat(0x20);
    const v16_del: Vec16 = @splat(0x7F);

    while (i + 16 <= src.len) {
        const v: Vec16 = src[i..][0..16].*;
        dst[0..16].* = v;
        const special = (v == v16_quote) | (v == v16_bs) | (v < v16_ctrl) | (v == v16_del);
        const mask: u16 = @bitCast(special);
        if (mask == 0) {
            i += 16;
            dst += 16;
            continue;
        }
        const off = @ctz(mask);
        i += off;
        dst += off;
        dst = writeSpecialByte(dst, src[i]);
        i += 1;
        while (i < src.len and write_esc_kind[src[i]] != 0) : (i += 1) {
            dst = writeSpecialByte(dst, src[i]);
        }
    }

    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (write_esc_kind[c] == 0) {
            dst[0] = c;
            dst += 1;
        } else {
            dst = writeSpecialByte(dst, c);
        }
    }

    dst[0] = '"';
    return dst + 1;
}

/// Fast check: can `s` be emitted as an unquoted plain YAML 1.2 scalar/key
/// without ambiguity on round-trip?
pub fn canBeUnquoted(s: []const u8) bool {
    if (s.len == 0) return false;
    const first = s[0];
    const last = s[s.len - 1];
    if (first == ' ' or first == '\t' or last == ' ' or last == '\t') return false;

    // Leading YAML indicator characters or numeric/special prefixes.
    switch (first) {
        '-', '?', ':', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`', '~', '.', '+' => return false,
        '0'...'9' => {
            // Check if it looks like a YAML 1.2 number (decimal, hex, octal, float).
            if (@import("number_parse.zig").parseYamlNumber(s) != null) return false;
        },
        't', 'T', 'f', 'F', 'n', 'N' => {
            if (isYamlKeyword(s)) return false;
        },
        else => {},
    }

    // Document markers `---` / `...` handled by leading '-' / '.' above.
    // Scan body for forbidden control chars, flow indicators, `: `, trailing `:`, or ` #`.
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < 0x20 or c == 0x7F) return false;
        switch (c) {
            ',', '[', ']', '{', '}' => return false,
            ':' => {
                if (i + 1 == s.len or s[i + 1] == ' ' or s[i + 1] == '\t') return false;
            },
            '#' => {
                if (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t') return false;
            },
            else => {},
        }
    }
    return true;
}

inline fn isYamlKeyword(s: []const u8) bool {
    return switch (s.len) {
        4 => std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "Null") or std.mem.eql(u8, s, "NULL") or
            std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "True") or std.mem.eql(u8, s, "TRUE"),
        5 => std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "False") or std.mem.eql(u8, s, "FALSE"),
        else => false,
    };
}

/// Emit `s` unquoted if safe, or double-quoted via SIMD otherwise.
/// Caller guarantees at least `s.len * 4 + 2` writable bytes at `dst`.
pub inline fn writeYamlScalarRaw(dst: [*]u8, s: []const u8) [*]u8 {
    if (canBeUnquoted(s)) {
        @memcpy(dst[0..s.len], s);
        return dst + s.len;
    }
    return writeQuotedStringRaw(dst, s);
}

test "simd: space/line/quote scans and quoting" {
    var buf: [64]u8 = @splat(0);
    const sample = "      hello: world # c\n";
    @memcpy(buf[0..sample.len], sample);
    try std.testing.expectEqual(@as(usize, 6), skipSpacesPadded(&buf, 0));
    try std.testing.expectEqual(@as(usize, 11), findBlockPlainSpecialPadded(&buf, 6));
    try std.testing.expectEqual(@as(usize, sample.len - 1), findLineEndPadded(&buf, 0));

    try std.testing.expect(canBeUnquoted("hello"));
    try std.testing.expect(canBeUnquoted("http://example.com/a#b"));
    try std.testing.expect(!canBeUnquoted("42"));
    try std.testing.expect(!canBeUnquoted("true"));
    try std.testing.expect(!canBeUnquoted("a: b"));
    try std.testing.expect(!canBeUnquoted("a # b"));
    try std.testing.expect(!canBeUnquoted(""));
}
