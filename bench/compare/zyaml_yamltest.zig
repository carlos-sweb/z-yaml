//! Official `yaml/yaml-test-suite` conformance decoder adapter for `z-yaml`.
//!
//! Reads a YAML 1.2 stream from stdin, parses all documents via
//! `zyaml.Document.parseAll`, and emits a JSON array of the parsed documents on
//! stdout (one element per YAML document in the stream). Exits with status 1 on
//! any parse error.

const std = @import("std");
const zyaml = @import("zyaml");
const Allocator = std.mem.Allocator;

fn readAllStdin(io: std.Io, allocator: Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    const stdin = std.Io.File.stdin();
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = stdin.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try buf.appendSlice(allocator, chunk[0..n]);
    }
    return buf.toOwnedSlice(allocator);
}

fn writeJsonString(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    const hex = "0123456789abcdef";
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                try out.appendSlice(allocator, "\\u00");
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0xF]);
            },
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn writeValueAsJson(allocator: Allocator, out: *std.ArrayList(u8), val: zyaml.Value) !void {
    switch (val.tag()) {
        .null_val => try out.appendSlice(allocator, "null"),
        .bool => try out.appendSlice(allocator, if (val.asBool().?) "true" else "false"),
        .int => {
            var buf: [40]u8 = undefined;
            const end = zyaml.number_fmt.writeI64(&buf, val.asInt().?);
            try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
        },
        .float => {
            var buf: [40]u8 = undefined;
            const end = zyaml.number_fmt.writeJsNumber(&buf, val.asFloat().?);
            try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
        },
        .string => try writeJsonString(allocator, out, val.asString().?),
        .seq => {
            try out.append(allocator, '[');
            var it = val.seqIterator();
            var first = true;
            while (it.next()) |elem| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try writeValueAsJson(allocator, out, elem);
            }
            try out.append(allocator, ']');
        },
        .map => {
            try out.append(allocator, '{');
            var it = val.mapIterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try writeJsonString(allocator, out, entry.key);
                try out.append(allocator, ':');
                try writeValueAsJson(allocator, out, entry.value);
            }
            try out.append(allocator, '}');
        },
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.c_allocator;

    const input = try readAllStdin(io, allocator);
    defer allocator.free(input);

    var doc = zyaml.Document.parseAll(allocator, input) catch |err| {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "parse error: {s}\n", .{@errorName(err)}) catch "parse error\n";
        std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
        std.process.exit(1);
    };
    defer doc.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try out.append(allocator, '[');
    for (0..doc.documentCount()) |i| {
        if (i != 0) try out.append(allocator, ',');
        try writeValueAsJson(allocator, &out, doc.documentAt(i).?);
    }
    try out.appendSlice(allocator, "]\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}
