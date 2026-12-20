const std = @import("std");
const testing = std.testing;
const zyaml = @import("zyaml");

test "parse scalars: null/bool/number/string typing" {
    const allocator = testing.allocator;

    var n = try zyaml.parse(allocator, "~");
    defer n.deinit();
    try testing.expect(n.root().isNull());

    var n2 = try zyaml.parse(allocator, "null");
    defer n2.deinit();
    try testing.expect(n2.root().isNull());

    var t = try zyaml.parse(allocator, "true");
    defer t.deinit();
    try testing.expectEqual(@as(?bool, true), t.root().asBool());

    var f = try zyaml.parse(allocator, "False");
    defer f.deinit();
    try testing.expectEqual(@as(?bool, false), f.root().asBool());

    var i = try zyaml.parse(allocator, "42");
    defer i.deinit();
    try testing.expectEqual(@as(?i64, 42), i.root().asInt());

    var neg = try zyaml.parse(allocator, "-3.14");
    defer neg.deinit();
    try testing.expectEqual(@as(?f64, -3.14), neg.root().asFloat());

    var s = try zyaml.parse(allocator, "hello world");
    defer s.deinit();
    try testing.expectEqualStrings("hello world", s.root().asString().?);
}

test "parse quoted scalars are always strings, never re-typed" {
    const allocator = testing.allocator;
    var v = try zyaml.parse(allocator, "\"42\"");
    defer v.deinit();
    try testing.expectEqual(zyaml.ValueTag.string, v.root().tag());
    try testing.expectEqualStrings("42", v.root().asString().?);

    var v2 = try zyaml.parse(allocator, "'true'");
    defer v2.deinit();
    try testing.expectEqual(zyaml.ValueTag.string, v2.root().tag());
    try testing.expectEqualStrings("true", v2.root().asString().?);
}

test "parse double-quoted escapes" {
    const allocator = testing.allocator;
    var v = try zyaml.parse(allocator, "\"a\\nb\\t\\\"c\\\"\"");
    defer v.deinit();
    try testing.expectEqualStrings("a\nb\t\"c\"", v.root().asString().?);
}

test "parse single-quoted doubled-quote escape" {
    const allocator = testing.allocator;
    var v = try zyaml.parse(allocator, "'it''s'");
    defer v.deinit();
    try testing.expectEqualStrings("it's", v.root().asString().?);
}

test "parse a simple block mapping" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator,
        \\name: Ada
        \\age: 36
        \\active: true
    );
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(zyaml.ValueTag.map, r.tag());
    try testing.expectEqualStrings("Ada", r.get("name").?.asString().?);
    try testing.expectEqual(@as(i64, 36), r.get("age").?.asInt().?);
    try testing.expectEqual(true, r.get("active").?.asBool().?);
}

test "parse a nested block mapping" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator,
        \\server:
        \\  host: localhost
        \\  port: 8080
        \\name: app
    );
    defer doc.deinit();
    const server = doc.root().get("server").?;
    try testing.expectEqual(zyaml.ValueTag.map, server.tag());
    try testing.expectEqualStrings("localhost", server.get("host").?.asString().?);
    try testing.expectEqual(@as(i64, 8080), server.get("port").?.asInt().?);
    try testing.expectEqualStrings("app", doc.root().get("name").?.asString().?);
}

test "parse a block sequence of scalars" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator,
        \\- one
        \\- two
        \\- 3
    );
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(zyaml.ValueTag.seq, r.tag());
    try testing.expectEqual(@as(usize, 3), r.len());
    try testing.expectEqualStrings("one", r.at(0).?.asString().?);
    try testing.expectEqual(@as(i64, 3), r.at(2).?.asInt().?);
}

test "parse a sequence nested under a mapping key" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator,
        \\fruits:
        \\  - apple
        \\  - banana
    );
    defer doc.deinit();
    const fruits = doc.root().get("fruits").?;
    try testing.expectEqual(zyaml.ValueTag.seq, fruits.tag());
    try testing.expectEqual(@as(usize, 2), fruits.len());
    try testing.expectEqualStrings("apple", fruits.at(0).?.asString().?);
}

test "parse a sequence of mappings (the common real-world shape)" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator,
        \\- name: foo
        \\  age: 3
        \\- name: bar
        \\  age: 5
    );
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(zyaml.ValueTag.seq, r.tag());
    try testing.expectEqual(@as(usize, 2), r.len());
    const first = r.at(0).?;
    try testing.expectEqualStrings("foo", first.get("name").?.asString().?);
    try testing.expectEqual(@as(i64, 3), first.get("age").?.asInt().?);
    const second = r.at(1).?;
    try testing.expectEqualStrings("bar", second.get("name").?.asString().?);
}

test "parse flow mapping and sequence" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator, "{a: 1, b: [2, 3], c: \"x\"}");
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(zyaml.ValueTag.map, r.tag());
    try testing.expectEqual(@as(i64, 1), r.get("a").?.asInt().?);
    const b = r.get("b").?;
    try testing.expectEqual(@as(usize, 2), b.len());
    try testing.expectEqualStrings("x", r.get("c").?.asString().?);
}

test "parse flow value as a block mapping's value" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator, "ports: [80, 443]");
    defer doc.deinit();
    const ports = doc.root().get("ports").?;
    try testing.expectEqual(@as(usize, 2), ports.len());
    try testing.expectEqual(@as(i64, 80), ports.at(0).?.asInt().?);
}

test "parse comments and blank lines are ignored" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator,
        \\# top comment
        \\name: Ada # trailing comment
        \\
        \\age: 36
    );
    defer doc.deinit();
    try testing.expectEqualStrings("Ada", doc.root().get("name").?.asString().?);
    try testing.expectEqual(@as(i64, 36), doc.root().get("age").?.asInt().?);
}

test "a '#' inside a quoted string is not a comment" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator, "url: \"http://x#y\"");
    defer doc.deinit();
    try testing.expectEqualStrings("http://x#y", doc.root().get("url").?.asString().?);
}

test "parse an empty value (key: with nothing) is null" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator, "a: ");
    defer doc.deinit();
    try testing.expect(doc.root().get("a").?.isNull());
}

test "parse skips a leading '---' document marker" {
    const allocator = testing.allocator;
    var doc = try zyaml.parse(allocator,
        \\---
        \\a: 1
    );
    defer doc.deinit();
    try testing.expectEqual(@as(i64, 1), doc.root().get("a").?.asInt().?);
}

test "parse rejects tab indentation" {
    const allocator = testing.allocator;
    try testing.expectError(zyaml.YamlError.TabIndentation, zyaml.parse(allocator, "a:\n\tb: 1"));
}

test "parse rejects a mismatched indentation level" {
    const allocator = testing.allocator;
    try testing.expectError(zyaml.YamlError.BadIndentation, zyaml.parse(allocator,
        \\a:
        \\  x: 1
        \\ b: 2
    ));
}

test "parse incomplete flow containers return UnexpectedEnd without leaking" {
    try testing.expectError(error.UnexpectedEnd, zyaml.parse(testing.allocator, "[\"x\""));
    try testing.expectError(error.UnexpectedEnd, zyaml.parse(testing.allocator, "{a: \"x\""));
    try testing.expectError(error.UnexpectedEnd, zyaml.parse(testing.allocator, "[[\"a\"], {\"b\""));
}

test "parse block collections release prior children on later error" {
    const inputs = [_][]const u8{
        "- hello\n- \"\\q\"",
        "-\n  - hello\n- \"\\q\"",
        "- name: hello\n- name: \"\\q\"",
        "a: hello\nb: \"\\q\"",
    };
    for (inputs) |input| {
        try testing.expectError(error.InvalidEscape, zyaml.parse(testing.allocator, input));
    }
}

fn exerciseParseOwnership(allocator: std.mem.Allocator, input: []const u8) !void {
    var doc = try zyaml.parse(allocator, input);
    defer doc.deinit();
}

test "parse flow and duplicate key replacement are safe under allocation failure" {
    const inputs = [_][]const u8{
        "[[1], {b: [2]}]",
        "{a: [1], a: [2]}",
        "a: hello\na: {b: [world]}",
        "{a: hello, a: {b: [world]}}",
    };
    for (inputs) |input| {
        try testing.checkAllAllocationFailures(testing.allocator, exerciseParseOwnership, .{input});
    }
}

test "parse duplicate keys overwrite cleanly (last wins)" {
    const inputs = [_][]const u8{
        "a: first\na: second",
        "{a: first, a: second}",
        "a:\n  items: [first, {nested: value}]\na: second",
        "{a: {items: [first, {nested: value}]}, a: second}",
    };
    for (inputs) |input| {
        var doc = try zyaml.parse(testing.allocator, input);
        defer doc.deinit();
        try testing.expectEqualStrings("second", doc.root().get("a").?.asString().?);
    }
}
