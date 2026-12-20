//! Structured error diagnostics for z-yaml (zero hot-path overhead).
//!
//! Line and column numbers are computed lazily on the cold error path only,
//! leaving the SIMD parsing hot path completely untouched.
const std = @import("std");

/// Stable numeric error codes exposed across both Zig and C-ABI v1 (`ZYAML_ERR_*`).
pub const ErrorCode = enum(u32) {
    ok = 0,
    tab_indentation = 1,
    unsupported_block_scalar = 2,
    unsupported_feature = 3,
    unexpected_token = 4,
    unexpected_end = 5,
    unterminated_string = 6,
    invalid_escape = 7,
    bad_indentation = 8,
    depth_exceeded = 9,
    circular_structure = 10,
    alias_limit_exceeded = 11,
    unknown_alias = 12,
    invalid_utf8 = 13,
    out_of_memory = 14,
    invalid_argument = 15,

    pub fn fromUint(raw: u32) ?ErrorCode {
        if (raw > @backingInt(ErrorCode.invalid_argument)) return null;
        return @fromBackingInt(@intCast(raw));
    }

    /// Stable `SCREAMING_SNAKE_CASE` error identifier (matches JS `err.code`).
    pub fn name(self: ErrorCode) [:0]const u8 {
        return switch (self) {
            .ok => "OK",
            .tab_indentation => "TAB_INDENTATION",
            .unsupported_block_scalar => "UNSUPPORTED_BLOCK_SCALAR",
            .unsupported_feature => "UNSUPPORTED_FEATURE",
            .unexpected_token => "UNEXPECTED_TOKEN",
            .unexpected_end => "UNEXPECTED_END",
            .unterminated_string => "UNTERMINATED_STRING",
            .invalid_escape => "INVALID_ESCAPE",
            .bad_indentation => "BAD_INDENTATION",
            .depth_exceeded => "DEPTH_EXCEEDED",
            .circular_structure => "CIRCULAR_STRUCTURE",
            .alias_limit_exceeded => "ALIAS_LIMIT_EXCEEDED",
            .unknown_alias => "UNKNOWN_ALIAS",
            .invalid_utf8 => "INVALID_UTF8",
            .out_of_memory => "OUT_OF_MEMORY",
            .invalid_argument => "INVALID_ARGUMENT",
        };
    }

    /// Concise human-readable reason for the error code.
    pub fn description(self: ErrorCode) [:0]const u8 {
        return switch (self) {
            .ok => "",
            .tab_indentation => "tabs are not allowed for indentation",
            .unsupported_block_scalar => "invalid or unsupported block scalar header",
            .unsupported_feature => "unsupported YAML feature",
            .unexpected_token => "unexpected token in YAML",
            .unexpected_end => "unexpected end of YAML input",
            .unterminated_string => "unterminated quoted string",
            .invalid_escape => "invalid escape sequence in string",
            .bad_indentation => "invalid indentation",
            .depth_exceeded => "maximum YAML nesting depth exceeded",
            .circular_structure => "converting circular structure to YAML",
            .alias_limit_exceeded => "YAML alias expansion limit exceeded",
            .unknown_alias => "reference to undefined YAML alias",
            .invalid_utf8 => "invalid UTF-8 byte sequence",
            .out_of_memory => "out of memory",
            .invalid_argument => "invalid null pointer or document argument",
        };
    }
};

/// Detailed diagnostic populated only when parsing or validation fails.
pub const Diagnostic = struct {
    code: ErrorCode = .ok,
    /// 0-based byte offset in the original input buffer (0 if N/A).
    offset: usize = 0,
    /// 1-based line number (0 if N/A).
    line: u32 = 0,
    /// 1-based byte column within `line` (0 if N/A).
    column: u32 = 0,

    pub fn fromErrorCode(code: ErrorCode, input: ?[]const u8, raw_offset: usize) Diagnostic {
        if (input) |src| {
            const loc = computeLineCol(src, raw_offset);
            return .{
                .code = code,
                .offset = loc.offset,
                .line = loc.line,
                .column = loc.column,
            };
        }
        return .{ .code = code };
    }

    pub fn formatMessage(self: Diagnostic, buf: *[256]u8) [:0]const u8 {
        if (self.code == .ok) {
            buf[0] = 0;
            return buf[0..0 :0];
        }
        const s = (if (self.line > 0)
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "YAML [{s}] at {d}:{d}: {s}", .{
                self.code.name(),
                self.line,
                self.column,
                self.code.description(),
            })
        else
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "YAML [{s}]: {s}", .{
                self.code.name(),
                self.code.description(),
            })) catch {
            const desc = self.code.description();
            const n = @min(desc.len, buf.len - 1);
            @memcpy(buf[0..n], desc[0..n]);
            buf[n] = 0;
            return buf[0..n :0];
        };
        buf[s.len] = 0;
        return buf[0..s.len :0];
    }
};

pub fn errorNameFromCode(raw_code: u32) [:0]const u8 {
    if (ErrorCode.fromUint(raw_code)) |c| return c.name();
    return "UNKNOWN";
}

/// Cold-path line/column calculator from a 0-based byte offset.
pub fn computeLineCol(input: []const u8, raw_offset: usize) struct { offset: usize, line: u32, column: u32 } {
    const off = @min(raw_offset, input.len);
    var line: u32 = 1;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < off) {
        if (input[i] == '\r') {
            if (i + 1 < off and input[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
            line +|= 1;
            line_start = i;
        } else if (input[i] == '\n') {
            i += 1;
            line +|= 1;
            line_start = i;
        } else {
            i += 1;
        }
    }
    const col: u32 = @intCast(@min((off - line_start) + 1, std.math.maxInt(u32)));
    return .{ .offset = off, .line = line, .column = col };
}

/// Cold-path helper invoked only after `!simd.isValidUtf8(src)` to locate the
/// exact 0-based byte offset of the first invalid UTF-8 sequence.
pub fn findInvalidUtf8Offset(src: []const u8) usize {
    var i: usize = 0;
    while (i < src.len) {
        const b = src[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return i;
        if (i + seq_len > src.len) return i;
        _ = std.unicode.utf8Decode(src[i .. i + seq_len]) catch return i;
        i += seq_len;
    }
    return src.len;
}
