const std = @import("std");
const testing = std.testing;
const zyaml = @import("zyaml");

fn parseAndStringify(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var doc = try zyaml.parse(allocator, src);
    defer doc.deinit();
    return try doc.stringify(allocator);
}

test "stringify primitives" {
    const allocator = testing.allocator;

    const n = try parseAndStringify(allocator, "42");
    defer allocator.free(n);
    try testing.expectEqualStrings("42\n", n);

    const b = try parseAndStringify(allocator, "true");
    defer allocator.free(b);
    try testing.expectEqualStrings("true\n", b);

    const nul = try parseAndStringify(allocator, "~");
    defer allocator.free(nul);
    try testing.expectEqualStrings("null\n", nul);
}

test "stringify a string that needs quoting vs one that doesn't" {
    const allocator = testing.allocator;

    const plain_out = try parseAndStringify(allocator, "hello");
    defer allocator.free(plain_out);
    try testing.expectEqualStrings("hello\n", plain_out);

    // "42" as a STRING must stay quoted, or it would re-parse as a number.
    const numeric_out = try parseAndStringify(allocator, "\"42\"");
    defer allocator.free(numeric_out);
    try testing.expectEqualStrings("\"42\"\n", numeric_out);

    // "true" as a STRING must stay quoted too.
    const bool_out = try parseAndStringify(allocator, "'true'");
    defer allocator.free(bool_out);
    try testing.expectEqualStrings("\"true\"\n", bool_out);
}

test "stringify a flat mapping" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator, "{name: Ada, age: 36}");
    defer allocator.free(out);
    try testing.expectEqualStrings("name: Ada\nage: 36\n", out);
}

test "stringify a sequence of scalars" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator, "[1, 2]");
    defer allocator.free(out);
    try testing.expectEqualStrings("- 1\n- 2\n", out);
}

test "stringify a nested mapping" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator, "{server: {host: localhost}}");
    defer allocator.free(out);
    try testing.expectEqualStrings("server:\n  host: localhost\n", out);
}

test "stringify empty mapping/array" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator, "{}");
    defer allocator.free(out);
    try testing.expectEqualStrings("{}\n", out);

    const out2 = try parseAndStringify(allocator, "[]");
    defer allocator.free(out2);
    try testing.expectEqualStrings("[]\n", out2);
}
