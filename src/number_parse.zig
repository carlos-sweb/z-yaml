//! Zero-allocation YAML 1.2 Core Schema numeric parser (Eisel-Lemire fast path).
//!
//! Recognizes exact YAML 1.2 Core Schema numbers:
//! - Decimal integers: `[-+]?[0-9]+` (`i64`, promoting to `f64` on 64-bit overflow)
//! - Hex integers: `0x[0-9a-fA-F]+`
//! - Octal integers: `0o[0-7]+`
//! - Decimal floats: `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`
//! - Special floats: `[+-]?(\.inf|\.Inf|\.INF)` and `(\.nan|\.NaN|\.NAN)`
//!
//! Any non-matching plain scalar returns `null` so the caller classifies it as a string.

const std = @import("std");
const pow10 = @import("pow10_tables.zig");

pub const ParsedNumber = union(enum) {
    int: i64,
    float: f64,
};

const POW10_EXACT = [_]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
    1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

/// Parse a YAML 1.2 Core Schema numeric plain scalar, or return `null` if `raw`
/// is not a valid YAML 1.2 number.
pub fn parseYamlNumber(raw: []const u8) ?ParsedNumber {
    if (raw.len == 0) return null;

    // Special floats: `.inf`, `.Inf`, `.INF`, `+.inf`, `-.inf`, `.nan`, `.NaN`, `.NAN`
    if (raw[0] == '.') {
        if (raw.len == 4) {
            if (isInfTail(raw[1..4])) return .{ .float = std.math.inf(f64) };
            if (isNanTail(raw[1..4])) return .{ .float = std.math.nan(f64) };
        }
    } else if ((raw[0] == '+' or raw[0] == '-') and raw.len == 5 and raw[1] == '.') {
        if (isInfTail(raw[2..5])) {
            return .{ .float = if (raw[0] == '-') -std.math.inf(f64) else std.math.inf(f64) };
        }
    }

    // Hex (`0x...`) and Octal (`0o...`) — YAML 1.2 Core Schema (unsigned).
    if (raw.len >= 3 and raw[0] == '0' and (raw[1] == 'x' or raw[1] == 'o')) {
        if (raw[1] == 'x') return parseRadix(raw[2..], 16);
        return parseRadix(raw[2..], 8);
    }

    var i: usize = 0;
    var negative = false;
    if (raw[0] == '-') {
        negative = true;
        i = 1;
    } else if (raw[0] == '+') {
        i = 1;
    }
    if (i >= raw.len) return null;

    var mantissa: u64 = 0;
    var mant_digits: usize = 0;
    var saw_int_digit = false;
    var saw_dot = false;
    var saw_exp = false;
    var int_overflow = false;
    var frac_digits: i32 = 0;
    var truncated = false;

    // Integer digits
    while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {
        saw_int_digit = true;
        const d: u64 = raw[i] - '0';
        if (mant_digits < 19) {
            if (mantissa != 0 or d != 0) mant_digits += 1;
            const mul_res = @mulWithOverflow(mantissa, 10);
            if (mul_res[1] != 0) {
                int_overflow = true;
                truncated = true;
                frac_digits -= 1;
            } else {
                const add_res = @addWithOverflow(mul_res[0], d);
                if (add_res[1] != 0) {
                    int_overflow = true;
                    truncated = true;
                    frac_digits -= 1;
                } else {
                    mantissa = add_res[0];
                }
            }
        } else {
            int_overflow = true;
            if (d != 0) truncated = true;
            frac_digits -= 1;
        }
    }

    // Optional fractional part: `.` followed by digits (`.5` or `1.` or `1.5` are all valid in YAML 1.2)
    var saw_frac_digit = false;
    if (i < raw.len and raw[i] == '.') {
        saw_dot = true;
        i += 1;
        while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {
            saw_frac_digit = true;
            const d: u64 = raw[i] - '0';
            if (mant_digits < 19) {
                if (mantissa != 0 or d != 0) mant_digits += 1;
                const mul_res = @mulWithOverflow(mantissa, 10);
                if (mul_res[1] == 0) {
                    const add_res = @addWithOverflow(mul_res[0], d);
                    if (add_res[1] == 0) {
                        mantissa = add_res[0];
                        frac_digits += 1;
                    } else {
                        truncated = true;
                    }
                } else {
                    truncated = true;
                }
            } else if (d != 0) {
                truncated = true;
            }
        }
        if (!saw_int_digit and !saw_frac_digit) return null; // bare "."
    } else if (!saw_int_digit) {
        return null;
    }

    // Optional exponent: `[eE][+-]?[0-9]+`
    var exp_val: i32 = 0;
    if (i < raw.len and (raw[i] == 'e' or raw[i] == 'E')) {
        saw_exp = true;
        i += 1;
        var exp_neg = false;
        if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) {
            exp_neg = raw[i] == '-';
            i += 1;
        }
        const exp_start = i;
        while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {
            if (exp_val < 100_000) {
                exp_val = exp_val * 10 + @as(i32, raw[i] - '0');
            }
        }
        if (i == exp_start) return null;
        if (exp_neg) exp_val = -exp_val;
    }

    // Must consume the entire scalar.
    if (i != raw.len) return null;

    // Pure integer fast path.
    if (!saw_dot and !saw_exp) {
        if (!int_overflow) {
            if (negative) {
                if (mantissa <= 9223372036854775807) {
                    return .{ .int = -@as(i64, @intCast(mantissa)) };
                }
                if (mantissa == 9223372036854775808) {
                    return .{ .int = std.math.minInt(i64) };
                }
            } else if (mantissa <= 9223372036854775807) {
                return .{ .int = @intCast(mantissa) };
            }
        }
        // Integer overflow beyond i64: parse accurately as f64.
        const fv = std.fmt.parseFloat(f64, raw) catch return null;
        return .{ .float = fv };
    }

    // Floating-point conversion.
    if (mantissa == 0) {
        return .{ .float = if (negative) -0.0 else 0.0 };
    }

    const dec_exp: i32 = exp_val - frac_digits;

    // Exact IEEE-754 fast path (<= 2^53 mantissa, |exp| <= 22, no truncation).
    if (!truncated and mantissa <= (1 << 53) and dec_exp >= -22 and dec_exp <= 22) {
        var f: f64 = @floatFromInt(mantissa);
        if (dec_exp > 0) {
            f *= POW10_EXACT[@intCast(dec_exp)];
        } else if (dec_exp < 0) {
            f /= POW10_EXACT[@intCast(-dec_exp)];
        }
        return .{ .float = if (negative) -f else f };
    }

    // Eisel-Lemire 128-bit fast path.
    if (!truncated) {
        if (eiselLemire(mantissa, dec_exp, negative)) |f| {
            return .{ .float = f };
        }
    }

    // Exact fallback via std.fmt.parseFloat.
    const fv = std.fmt.parseFloat(f64, raw) catch return null;
    return .{ .float = fv };
}

inline fn isInfTail(s: *const [3]u8) bool {
    return (s[0] == 'i' and s[1] == 'n' and s[2] == 'f') or
        (s[0] == 'I' and s[1] == 'n' and s[2] == 'f') or
        (s[0] == 'I' and s[1] == 'N' and s[2] == 'F');
}

inline fn isNanTail(s: *const [3]u8) bool {
    return (s[0] == 'n' and s[1] == 'a' and s[2] == 'n') or
        (s[0] == 'N' and s[1] == 'a' and s[2] == 'N') or
        (s[0] == 'N' and s[1] == 'A' and s[2] == 'N');
}

fn parseRadix(digits: []const u8, comptime radix: u64) ?ParsedNumber {
    if (digits.len == 0) return null;
    var acc: u64 = 0;
    var overflow = false;
    for (digits) |c| {
        const d: u64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => if (radix == 16) c - 'a' + 10 else return null,
            'A'...'F' => if (radix == 16) c - 'A' + 10 else return null,
            else => return null,
        };
        if (d >= radix) return null;
        if (!overflow) {
            const m = @mulWithOverflow(acc, radix);
            if (m[1] != 0) {
                overflow = true;
            } else {
                const a = @addWithOverflow(m[0], d);
                if (a[1] != 0) overflow = true else acc = a[0];
            }
        }
    }
    if (!overflow and acc <= 9223372036854775807) {
        return .{ .int = @intCast(acc) };
    }
    // Large unsigned hex/octal: compute exact f64.
    var f: f64 = 0.0;
    const base_f: f64 = @floatFromInt(radix);
    for (digits) |c| {
        const d: u64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => unreachable,
        };
        f = f * base_f + @as(f64, @floatFromInt(d));
    }
    return .{ .float = f };
}

fn eiselLemire(mantissa: u64, dec_exp: i32, negative: bool) ?f64 {
    if (dec_exp < pow10.POW5_MIN_EXP or dec_exp > pow10.POW5_MAX_EXP) return null;
    const idx: usize = @intCast(dec_exp - pow10.POW5_MIN_EXP);
    const entry = pow10.pow5_parse[idx];

    const lz: u6 = @intCast(@clz(mantissa));
    const sig = mantissa << lz;

    const hi_prod: u128 = @as(u128, sig) * @as(u128, entry.hi);
    var upper: u64 = @truncate(hi_prod >> 64);
    var lower: u64 = @truncate(hi_prod);

    if ((upper & 0x1FF) == 0x1FF) {
        const lo_prod: u128 = @as(u128, sig) * @as(u128, entry.lo);
        const lo_hi: u64 = @truncate(lo_prod >> 64);
        const sum = @addWithOverflow(lower, lo_hi);
        lower = sum[0];
        upper += sum[1];
        if ((upper & 0x1FF) == 0x1FF and lower + 1 == 0) return null;
    }

    const shift_bit: u1 = @intCast(upper >> 63);
    const shift_amount: u6 = 9 + @as(u6, shift_bit);
    var mant_bits: u64 = upper >> shift_amount;

    const halfway_mask: u64 = (@as(u64, 1) << shift_amount) - 1;
    const halfway: u64 = @as(u64, 1) << (shift_amount - 1);
    if ((upper & halfway_mask) == halfway and lower == 0) return null;

    if ((upper & halfway_mask) >= halfway) {
        mant_bits += 1;
    }

    var bin_exp: i32 = @as(i32, @intCast((@as(i64, dec_exp) * 217706) >> 16)) + 64 + 1022 - @as(i32, lz) + @as(i32, shift_bit);
    if (mant_bits == (@as(u64, 1) << 53)) {
        mant_bits >>= 1;
        bin_exp += 1;
    }

    if (bin_exp <= 0 or bin_exp >= 2047) return null;

    const sign_bit: u64 = if (negative) (@as(u64, 1) << 63) else 0;
    const bits: u64 = sign_bit | (@as(u64, @intCast(bin_exp)) << 52) | (mant_bits & ((@as(u64, 1) << 52) - 1));
    return @bitCast(bits);
}

test "number_parse: YAML 1.2 Core Schema numbers" {
    try std.testing.expectEqual(@as(i64, 0), parseYamlNumber("0").?.int);
    try std.testing.expectEqual(@as(i64, -42), parseYamlNumber("-42").?.int);
    try std.testing.expectEqual(@as(i64, 255), parseYamlNumber("0xFF").?.int);
    try std.testing.expectEqual(@as(i64, 0o755), parseYamlNumber("0o755").?.int);
    try std.testing.expectEqual(@as(f64, 3.14), parseYamlNumber("3.14").?.float);
    try std.testing.expectEqual(@as(f64, 1.5e10), parseYamlNumber("1.5e10").?.float);
    try std.testing.expectEqual(@as(f64, 0.5), parseYamlNumber(".5").?.float);
    try std.testing.expect(std.math.isPositiveInf(parseYamlNumber(".inf").?.float));
    try std.testing.expect(std.math.isNegativeInf(parseYamlNumber("-.Inf").?.float));
    try std.testing.expect(std.math.isNan(parseYamlNumber(".NaN").?.float));
    try std.testing.expect(parseYamlNumber("hello") == null);
    try std.testing.expect(parseYamlNumber("1.2.3") == null);
    try std.testing.expect(parseYamlNumber(".") == null);
    try std.testing.expect(parseYamlNumber("0xGG") == null);
}
