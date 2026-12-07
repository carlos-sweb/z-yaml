//! Zero-allocation integer and IEEE-754 f64 formatter (Giulietti Schubfach) for YAML 1.2.

const std = @import("std");
const tables = @import("pow10_tables.zig");

pub const MAX_NUMBER_BYTES: usize = 40;

const DIGIT_PAIRS: *const [200]u8 =
    "0001020304050607080910111213141516171819" ++
    "2021222324252627282930313233343536373839" ++
    "4041424344454647484950515253545556575859" ++
    "6061626364656667686970717273747576777879" ++
    "8081828384858687888990919293949596979899";

pub inline fn writeU64(dst_in: [*]u8, value: u64) [*]u8 {
    var v = value;
    var dst = dst_in;
    if (v < 10) {
        dst[0] = @intCast('0' + v);
        return dst + 1;
    }
    if (v < 100) {
        const idx: usize = @intCast(v * 2);
        dst[0] = DIGIT_PAIRS[idx];
        dst[1] = DIGIT_PAIRS[idx + 1];
        return dst + 2;
    }
    var tmp: [20]u8 = undefined;
    var pos: usize = 20;
    while (v >= 100) {
        const rem: usize = @intCast((v % 100) * 2);
        v /= 100;
        pos -= 2;
        tmp[pos] = DIGIT_PAIRS[rem];
        tmp[pos + 1] = DIGIT_PAIRS[rem + 1];
    }
    if (v >= 10) {
        const rem: usize = @intCast(v * 2);
        pos -= 2;
        tmp[pos] = DIGIT_PAIRS[rem];
        tmp[pos + 1] = DIGIT_PAIRS[rem + 1];
    } else {
        pos -= 1;
        tmp[pos] = @intCast('0' + v);
    }
    const n = 20 - pos;
    @memcpy(dst[0..n], tmp[pos..20]);
    return dst + n;
}

pub inline fn writeI64(dst_in: [*]u8, value: i64) [*]u8 {
    var dst = dst_in;
    if (value < 0) {
        dst[0] = '-';
        dst += 1;
        const mag: u64 = @intCast(-@as(i128, value));
        return writeU64(dst, mag);
    }
    return writeU64(dst, @intCast(value));
}

inline fn writeU32Max4(dst: [*]u8, v: u32) [*]u8 {
    if (v < 10) {
        dst[0] = @intCast('0' + v);
        return dst + 1;
    }
    if (v < 100) {
        const i: usize = @intCast(v * 2);
        dst[0] = DIGIT_PAIRS[i];
        dst[1] = DIGIT_PAIRS[i + 1];
        return dst + 2;
    }
    const hi = v / 100;
    const lo = (v % 100) * 2;
    dst[0] = @intCast('0' + hi);
    dst[1] = DIGIT_PAIRS[lo];
    dst[2] = DIGIT_PAIRS[lo + 1];
    return dst + 3;
}

/// Format an f64 as a YAML 1.2 float (`.inf`, `-.inf`, `.nan`, `-0.0`, or shortest
/// representation with `.0` for integral floats so type is preserved on round-trip).
pub inline fn writeYamlFloat(dst_in: [*]u8, val: f64) [*]u8 {
    return writeFloatImpl(dst_in, val, true);
}

/// Format a JS number (`f64`) for `JSValue` stringify (NaN/Inf -> `null`, exact
/// integer without `.0` for integral values, shortest Schubfach for fractional).
pub inline fn writeJsNumber(dst_in: [*]u8, val: f64) [*]u8 {
    return writeFloatImpl(dst_in, val, false);
}

inline fn writeFloatImpl(dst_in: [*]u8, val: f64, comptime force_decimal: bool) [*]u8 {
    const raw: u64 = @bitCast(val);
    const exp_bits: u32 = @intCast((raw >> 52) & 0x7FF);
    const man_bits: u64 = raw & ((@as(u64, 1) << 52) - 1);
    if (exp_bits == 0x7FF) {
        if (!force_decimal) {
            dst_in[0..4].* = "null".*;
            return dst_in + 4;
        }
        if (man_bits != 0) {
            dst_in[0..4].* = ".nan".*;
            return dst_in + 4;
        }
        if ((raw >> 63) != 0) {
            dst_in[0..5].* = "-.inf".*;
            return dst_in + 5;
        }
        dst_in[0..4].* = ".inf".*;
        return dst_in + 4;
    }
    const abs_bits = raw & 0x7FFF_FFFF_FFFF_FFFF;
    if (abs_bits == 0) {
        if (force_decimal) {
            if ((raw >> 63) != 0) {
                dst_in[0..4].* = "-0.0".*;
                return dst_in + 4;
            }
            dst_in[0..3].* = "0.0".*;
            return dst_in + 3;
        }
        dst_in[0] = '0';
        return dst_in + 1;
    }

    if (exp_bits >= 1023 and exp_bits <= 1075) {
        const frac_bits: u6 = @intCast(1075 - exp_bits);
        const frac_mask: u64 = (@as(u64, 1) << frac_bits) - 1;
        if ((raw & frac_mask) == 0) {
            var dst = dst_in;
            if ((raw >> 63) != 0) {
                dst[0] = '-';
                dst += 1;
            }
            const mag: u64 = ((@as(u64, 1) << 52) | man_bits) >> frac_bits;
            dst = writeU64(dst, mag);
            if (force_decimal) {
                dst[0] = '.';
                dst[1] = '0';
                dst += 2;
            }
            return dst;
        }
    }

    return writeF64Slow(dst_in, raw, exp_bits, force_decimal);
}

const Decimal = struct {
    digits: u64,
    exp10: i32,
};

inline fn floorLog2Pow10(k: i32) i32 {
    return @intCast((@as(i64, k) * 1741647) >> 19);
}

inline fn mulRop(g1: u64, g0: u64, u_sh: u64) u64 {
    const p0: u128 = @as(u128, g0) * @as(u128, u_sh);
    const p1: u128 = @as(u128, g1) * @as(u128, u_sh) + (p0 >> 64);
    const hi: u64 = @truncate(p1 >> 63);
    const sticky: u64 = @intFromBool((p1 & ((@as(u128, 1) << 63) - 1)) != 0);
    return hi | sticky;
}

inline fn schubfachDecimal(exp_bits: u32, man_bits: u64) Decimal {
    var c: u64 = undefined;
    var q: i32 = undefined;
    var out_boundary = false;

    if (exp_bits != 0) {
        c = (@as(u64, 1) << 52) | man_bits;
        q = @as(i32, @intCast(exp_bits)) - 1075;
        out_boundary = (man_bits == 0 and exp_bits > 1);
    } else {
        c = man_bits;
        q = -1074;
    }

    const cb: u64 = c << 2;
    const cb_l: u64 = cb - (if (out_boundary) @as(u64, 1) else @as(u64, 2));
    const cb_r: u64 = cb + 2;
    const even: bool = (c & 1) == 0;

    const k: i32 = if (out_boundary)
        @intCast((@as(i64, q) * 1262611 - 524031) >> 22)
    else
        @intCast((@as(i64, q) * 1262611) >> 22);

    const neg_k: i32 = -k;
    const r_neg_k: i32 = floorLog2Pow10(neg_k);
    const sh: u6 = @intCast(q + r_neg_k);

    const g = tables.schubfach_g[@intCast(neg_k - tables.SCHUBFACH_MIN_K)];
    const vb = mulRop(g.hi, g.lo, cb << sh);
    const vbl = mulRop(g.hi, g.lo, cb_l << sh);
    const vbr = mulRop(g.hi, g.lo, cb_r << sh);

    const lower = vbl + @intFromBool(!even);
    const upper = vbr - @intFromBool(!even);

    const s = vb >> 2;
    if (s >= 100) {
        const s_div10 = s / 10;
        const sp10 = s_div10 * 10;
        const upin = lower <= (sp10 << 2);
        const wpin = ((sp10 + 10) << 2) <= upper;
        if (upin != wpin) {
            return .{ .digits = s_div10 + @intFromBool(!upin), .exp10 = k + 1 };
        }
    }

    const u = s;
    const w = s + 1;
    const upin = lower <= (u << 2);
    const wpin = (w << 2) <= upper;
    if (upin != wpin) {
        return .{ .digits = if (upin) u else w, .exp10 = k };
    }

    const cmp: i128 = @as(i128, vb) - @as(i128, (u + w) << 1);
    return .{ .digits = if (cmp < 0 or (cmp == 0 and (u & 1) == 0)) u else w, .exp10 = k };
}

noinline fn writeF64Slow(dst_in: [*]u8, raw: u64, exp_bits: u32, comptime force_decimal: bool) [*]u8 {
    var dst = dst_in;
    if ((raw >> 63) != 0) {
        dst[0] = '-';
        dst += 1;
    }
    const dec = schubfachDecimal(exp_bits, raw & ((@as(u64, 1) << 52) - 1));

    var d_buf: [32]u8 = undefined;
    const d_end = writeU64(&d_buf, dec.digits);
    const orig_n: usize = @intFromPtr(d_end) - @intFromPtr(&d_buf);
    const dec_exp: i32 = dec.exp10 + @as(i32, @intCast(orig_n));

    var n = orig_n;
    while (n > 1 and d_buf[n - 1] == '0') : (n -= 1) {}

    if (dec_exp >= 1 and dec_exp <= 21) {
        const de: usize = @intCast(dec_exp);
        if (n <= de) {
            dst[0..16].* = d_buf[0..16].*;
            if (n > 16) dst[16] = d_buf[16];
            dst += n;
            const zeros = de - n;
            if (zeros > 0) {
                @memset(dst[0..zeros], '0');
                dst += zeros;
            }
            if (force_decimal) {
                dst[0] = '.';
                dst[1] = '0';
                dst += 2;
            }
            return dst;
        }
        dst[0..16].* = d_buf[0..16].*;
        dst[de] = '.';
        dst[de + 1 ..][0..16].* = d_buf[de..][0..16].*;
        return dst + n + 1;
    }

    if (dec_exp <= 0 and dec_exp > -6) {
        dst[0] = '0';
        dst[1] = '.';
        dst += 2;
        const zeros: usize = @intCast(-dec_exp);
        if (zeros > 0) {
            @memset(dst[0..zeros], '0');
            dst += zeros;
        }
        dst[0..16].* = d_buf[0..16].*;
        if (n > 16) dst[16] = d_buf[16];
        return dst + n;
    }

    dst[0] = d_buf[0];
    dst += 1;
    if (n > 1) {
        dst[0] = '.';
        dst += 1;
        dst[0..16].* = d_buf[1..17].*;
        dst += n - 1;
    }
    dst[0] = 'e';
    const sci_exp = dec_exp - 1;
    if (sci_exp >= 0) {
        dst[1] = '+';
        return writeU32Max4(dst + 2, @intCast(sci_exp));
    } else {
        dst[1] = '-';
        return writeU32Max4(dst + 2, @intCast(-sci_exp));
    }
}

test "number_fmt: i64, YAML floats, and JS numbers" {
    var b: [MAX_NUMBER_BYTES]u8 = undefined;
    var e = writeI64(&b, -9223372036854775808);
    try std.testing.expectEqualStrings("-9223372036854775808", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
    e = writeYamlFloat(&b, 3.14);
    try std.testing.expectEqualStrings("3.14", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
    e = writeYamlFloat(&b, 42.0);
    try std.testing.expectEqualStrings("42.0", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
    e = writeYamlFloat(&b, std.math.inf(f64));
    try std.testing.expectEqualStrings(".inf", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
    e = writeYamlFloat(&b, -std.math.inf(f64));
    try std.testing.expectEqualStrings("-.inf", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
    e = writeYamlFloat(&b, std.math.nan(f64));
    try std.testing.expectEqualStrings(".nan", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
    e = writeJsNumber(&b, 42.0);
    try std.testing.expectEqualStrings("42", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
    e = writeJsNumber(&b, std.math.nan(f64));
    try std.testing.expectEqualStrings("null", b[0 .. @intFromPtr(e) - @intFromPtr(&b)]);
}
