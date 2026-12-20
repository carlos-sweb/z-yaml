//! Hardening, YAML 1.2 feature, OOM, depth-limit, anti-Billion-Laughs, and
//! Document <-> JSValue equivalence tests for `z-yaml`.

const std = @import("std");
const testing = std.testing;
const zyaml = @import("zyaml");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

test "block scalars: literal | with clip, strip -, keep +, and explicit indent" {
    const allocator = testing.allocator;

    const input =
        \\clip: |
        \\  line 1
        \\  line 2
        \\
        \\strip: |-
        \\  line 1
        \\  line 2
        \\
        \\keep: |+
        \\  line 1
        \\
        \\explicit: |2
        \\    indented
        \\  base
        \\
    ;

    var doc = try zyaml.Document.parse(allocator, input);
    defer doc.deinit();
    const r = doc.root();

    try testing.expectEqualStrings("line 1\nline 2\n", r.get("clip").?.asString().?);
    try testing.expectEqualStrings("line 1\nline 2", r.get("strip").?.asString().?);
    try testing.expectEqualStrings("line 1\n\n", r.get("keep").?.asString().?);
    try testing.expectEqualStrings("  indented\nbase\n", r.get("explicit").?.asString().?);
}

test "block scalars: folded > folds single newlines and preserves blank lines & indented lines" {
    const allocator = testing.allocator;

    const input =
        \\folded: >
        \\  hello
        \\  world
        \\
        \\  second paragraph
        \\    code block
        \\  end
        \\strip_folded: >-
        \\  alpha
        \\  beta
    ;

    var doc = try zyaml.Document.parse(allocator, input);
    defer doc.deinit();
    const r = doc.root();

    try testing.expectEqualStrings("hello world\nsecond paragraph\n  code block\nend\n", r.get("folded").?.asString().?);
    try testing.expectEqualStrings("alpha beta", r.get("strip_folded").?.asString().?);
}

test "anchors, aliases, and merge keys <<" {
    const allocator = testing.allocator;

    const input =
        \\defaults: &def
        \\  timeout: 30
        \\  retries: 3
        \\  host: localhost
        \\extra: &ext
        \\  retries: 5
        \\  tls: true
        \\service:
        \\  <<: [*def, *ext]
        \\  host: prod.example.com
        \\copy: *def
    ;

    var doc = try zyaml.Document.parse(allocator, input);
    defer doc.deinit();
    const r = doc.root();

    const svc = r.get("service").?;
    try testing.expectEqual(@as(i64, 30), svc.get("timeout").?.asInt().?);
    // Earlier merge source (*def) wins over later (*ext), explicit key wins over merge.
    try testing.expectEqual(@as(i64, 3), svc.get("retries").?.asInt().?);
    try testing.expectEqual(true, svc.get("tls").?.asBool().?);
    try testing.expectEqualStrings("prod.example.com", svc.get("host").?.asString().?);

    const copy = r.get("copy").?;
    try testing.expectEqual(@as(i64, 30), copy.get("timeout").?.asInt().?);
    try testing.expectEqualStrings("localhost", copy.get("host").?.asString().?);
}

test "anti-Billion-Laughs alias expansion limit" {
    const allocator = testing.allocator;

    const bomb =
        \\a: &a [1, 1, 1, 1, 1, 1, 1, 1, 1, 1]
        \\b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]
        \\c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]
        \\d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]
        \\e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]
    ;

    try testing.expectError(zyaml.YamlError.AliasLimitExceeded, zyaml.Document.parse(allocator, bomb));
    try testing.expectError(zyaml.YamlError.AliasLimitExceeded, zyaml.parse(allocator, bomb));
}

test "unknown alias fails cleanly" {
    try testing.expectError(zyaml.YamlError.UnknownAlias, zyaml.Document.parse(testing.allocator, "x: *nope\n"));
}

test "YAML 1.2 Core Schema numbers: hex, octal, floats, .inf, -.inf, .nan" {
    const allocator = testing.allocator;
    const input =
        \\dec: 123456
        \\neg: -42
        \\hex: 0xFF
        \\oct: 0o755
        \\flt: 3.14159
        \\sci: 1.5e-3
        \\pinf: .inf
        \\pinf2: +.Inf
        \\ninf: -.INF
        \\nanv: .NaN
    ;

    var doc = try zyaml.Document.parse(allocator, input);
    defer doc.deinit();
    const r = doc.root();

    try testing.expectEqual(@as(i64, 123456), r.get("dec").?.asInt().?);
    try testing.expectEqual(@as(i64, -42), r.get("neg").?.asInt().?);
    try testing.expectEqual(@as(i64, 255), r.get("hex").?.asInt().?);
    try testing.expectEqual(@as(i64, 0o755), r.get("oct").?.asInt().?);
    try testing.expectApproxEqAbs(@as(f64, 3.14159), r.get("flt").?.asFloat().?, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.0015), r.get("sci").?.asFloat().?, 1e-12);
    try testing.expect(std.math.isPositiveInf(r.get("pinf").?.asFloat().?));
    try testing.expect(std.math.isPositiveInf(r.get("pinf2").?.asFloat().?));
    try testing.expect(std.math.isNegativeInf(r.get("ninf").?.asFloat().?));
    try testing.expect(std.math.isNan(r.get("nanv").?.asFloat().?));
}

test "standard YAML 1.2 tags: !!str, !!int, !!float, !!bool, !!null" {
    const allocator = testing.allocator;
    const input =
        \\s1: !!str 42
        \\s2: !!str true
        \\i1: !!int "99"
        \\f1: !!float "12"
        \\b1: !!bool "false"
        \\n1: !!null "ignored"
    ;

    var doc = try zyaml.Document.parse(allocator, input);
    defer doc.deinit();
    const r = doc.root();

    try testing.expectEqualStrings("42", r.get("s1").?.asString().?);
    try testing.expectEqualStrings("true", r.get("s2").?.asString().?);
    try testing.expectEqual(@as(i64, 99), r.get("i1").?.asInt().?);
    try testing.expectEqual(@as(f64, 12.0), r.get("f1").?.asFloat().?);
    try testing.expectEqual(false, r.get("b1").?.asBool().?);
    try testing.expect(r.get("n1").?.isNull());
}

test "multi-document stream via parseAll" {
    const allocator = testing.allocator;
    const input =
        \\%YAML 1.2
        \\---
        \\doc: 1
        \\...
        \\---
        \\- a
        \\- b
        \\---
        \\hello
    ;

    var doc = try zyaml.Document.parseAll(allocator, input);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 3), doc.documentCount());
    try testing.expectEqual(@as(i64, 1), doc.documentAt(0).?.get("doc").?.asInt().?);
    try testing.expectEqualStrings("b", doc.documentAt(1).?.at(1).?.asString().?);
    try testing.expectEqualStrings("hello", doc.documentAt(2).?.asString().?);

    var js_all = try zyaml.parseAll(allocator, input);
    defer js_all.deinit();
    try testing.expect(js_all.isArray());
    try testing.expectEqual(@as(usize, 3), js_all.asArray().value.length());
    try testing.expectEqual(@as(f64, 1), js_all.asArray().value.get(0).asObject().value.get("doc").?.asNumber());
}

test "multi-line flow collections and trailing commas" {
    const allocator = testing.allocator;
    const input =
        \\items: [
        \\  1,
        \\  {
        \\    a: "hello\nworld",
        \\    b: [true, false,],
        \\  },
        \\]
    ;

    var doc = try zyaml.Document.parse(allocator, input);
    defer doc.deinit();
    const items = doc.root().get("items").?;
    try testing.expectEqual(@as(usize, 2), items.len());
    try testing.expectEqual(@as(i64, 1), items.at(0).?.asInt().?);
    try testing.expectEqualStrings("hello\nworld", items.at(1).?.get("a").?.asString().?);
    try testing.expectEqual(false, items.at(1).?.get("b").?.at(1).?.asBool().?);
}

test "same-indent sequence under mapping key" {
    const allocator = testing.allocator;
    const input =
        \\colors:
        \\- red
        \\- green
        \\next: ok
    ;

    var doc = try zyaml.Document.parse(allocator, input);
    defer doc.deinit();
    const colors = doc.root().get("colors").?;
    try testing.expectEqual(@as(usize, 2), colors.len());
    try testing.expectEqualStrings("red", colors.at(0).?.asString().?);
    try testing.expectEqualStrings("green", colors.at(1).?.asString().?);
    try testing.expectEqualStrings("ok", doc.root().get("next").?.asString().?);
}

test "depth limit: deep flow arrays & objects return DepthExceeded without stack overflow" {
    const allocator = testing.allocator;

    const depth = 2000;
    const nested_arr = try allocator.alloc(u8, depth * 2);
    defer allocator.free(nested_arr);
    @memset(nested_arr[0..depth], '[');
    @memset(nested_arr[depth..], ']');
    try testing.expectError(zyaml.YamlError.DepthExceeded, zyaml.Document.parse(allocator, nested_arr));

    var nested_obj: std.ArrayList(u8) = .empty;
    defer nested_obj.deinit(allocator);
    for (0..600) |_| try nested_obj.appendSlice(allocator, "{a: ");
    try nested_obj.append(allocator, '1');
    for (0..600) |_| try nested_obj.append(allocator, '}');
    try testing.expectError(zyaml.YamlError.DepthExceeded, zyaml.Document.parse(allocator, nested_obj.items));
}

test "depth limit: deep block nesting returns DepthExceeded" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (0..600) |d| {
        try buf.appendNTimes(allocator, ' ', d * 2);
        try buf.appendSlice(allocator, "a:\n");
    }
    try testing.expectError(zyaml.YamlError.DepthExceeded, zyaml.Document.parse(allocator, buf.items));
}

test "circular JSValue returns CircularStructure without hanging or leaking" {
    const allocator = testing.allocator;
    var obj = try JSValue.newObject(allocator);
    try obj.asObject().value.set("self", obj);
    defer {
        // Break cycle and free the removed key copy so allocator leak check passes.
        if (obj.asObject().value.properties.fetchSwapRemove("self")) |kv| {
            allocator.free(kv.key);
        }
        obj.deinit();
    }
    try testing.expectError(zyaml.YamlError.CircularStructure, zyaml.stringify(allocator, obj));
}

fn exerciseDocumentAndBridge(allocator: std.mem.Allocator) !void {
    const sample =
        \\meta: &m
        \\  name: service
        \\  ports: [80, 443]
        \\script: |
        \\  echo "hi"
        \\  exit 0
        \\copy:
        \\  <<: *m
        \\  extra: true
    ;
    var doc = try zyaml.Document.parse(allocator, sample);
    defer doc.deinit();

    const s1 = try doc.stringify(allocator);
    defer allocator.free(s1);

    var jsv = try doc.toJSValue(allocator);
    defer jsv.deinit();

    const s2 = try zyaml.stringify(allocator, jsv);
    defer allocator.free(s2);

    try testing.expectEqualStrings(s1, s2);
}

test "OOM injection: Document.parse, Document.stringify, toJSValue, and JSValue stringify" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseDocumentAndBridge, .{});
}

test "validate accepts valid YAML and rejects invalid YAML" {
    try zyaml.validate(testing.allocator, "a: [1, 2, 3]\nb: |\n  hi\n");
    try testing.expectError(zyaml.YamlError.TabIndentation, zyaml.validate(testing.allocator, "a:\n\tb: 1"));
    try testing.expectError(zyaml.YamlError.UnexpectedEnd, zyaml.validate(testing.allocator, "[1, 2"));
}

test "UTF-8 validation rejects invalid byte sequences (with or without BOM)" {
    const alloc = testing.allocator;
    const bad1 = "key: \xFF\xFE\n";
    const bad2 = "\xEF\xBB\xBFkey: \xC3\x28\n";
    try testing.expectError(zyaml.YamlError.InvalidUtf8, zyaml.Document.parse(alloc, bad1));
    try testing.expectError(zyaml.YamlError.InvalidUtf8, zyaml.Document.parseAll(alloc, bad2));
    try testing.expectError(zyaml.YamlError.InvalidUtf8, zyaml.validate(alloc, bad1));
}

test "parseAll on empty or comment-only stream keeps root() and countNodes() safe" {
    const alloc = testing.allocator;
    for ([_][]const u8{ "", "   \n# comment only\n" }) |src| {
        var doc = try zyaml.Document.parseAll(alloc, src);
        defer doc.deinit();

        try testing.expectEqual(@as(usize, 0), doc.documentCount());
        try testing.expect(doc.documentAt(0) == null);
        try testing.expectEqual(@as(usize, 0), doc.countNodes());
        try testing.expectEqual(zyaml.ValueTag.null_val, doc.root().tag());
        try testing.expect(doc.root().isNull());

        const s = try doc.stringify(alloc);
        defer alloc.free(s);
        try testing.expectEqualStrings("null\n", s);
    }
}

test "more than 8 %TAG directives are all tracked without silent truncation" {
    const alloc = testing.allocator;
    const src =
        \\%TAG !t0! tag:example.com,2026:t0/
        \\%TAG !t1! tag:example.com,2026:t1/
        \\%TAG !t2! tag:example.com,2026:t2/
        \\%TAG !t3! tag:example.com,2026:t3/
        \\%TAG !t4! tag:example.com,2026:t4/
        \\%TAG !t5! tag:example.com,2026:t5/
        \\%TAG !t6! tag:example.com,2026:t6/
        \\%TAG !t7! tag:example.com,2026:t7/
        \\%TAG !t8! tag:example.com,2026:t8/
        \\%TAG !t9! tag:example.com,2026:t9/
        \\---
        \\a: !t8!foo hello
        \\b: !t9!bar world
    ;
    var doc = try zyaml.Document.parse(alloc, src);
    defer doc.deinit();
    try testing.expectEqualStrings("hello", doc.root().get("a").?.asString().?);
    try testing.expectEqualStrings("world", doc.root().get("b").?.asString().?);
}

test "SIMD scalar quoting preserves numeric strings, booleans, indicators, and control bytes on roundtrip" {
    const alloc = testing.allocator;
    const cases = [_][]const u8{
        "42",
        "-1",
        "3.14",
        "0xFF",
        ".inf",
        "-.inf",
        ".nan",
        "TRUE",
        "FALSE",
        "-leading",
        "?explicit",
        "ctrl\x00\x01\x1B\x7Fend",
    };
    var buf: [256]u8 = undefined;
    for (cases) |s| {
        const end = zyaml.simd.writeYamlScalarRaw(&buf, s);
        const emitted = buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)];
        var doc = try zyaml.Document.parse(alloc, emitted);
        defer doc.deinit();
        try testing.expectEqual(zyaml.ValueTag.string, doc.root().tag());
        try testing.expectEqualStrings(s, doc.root().asString().?);
    }
}
