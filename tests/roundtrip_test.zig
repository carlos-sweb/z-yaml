//! doc.stringify() -> parse() reproduces the exact same DOM tree for a
//! representative mix of shapes.
const std = @import("std");
const testing = std.testing;
const zyaml = @import("zyaml");

fn expectValuesEqual(a: zyaml.Value, b: zyaml.Value) !void {
    try testing.expectEqual(a.tag(), b.tag());
    switch (a.tag()) {
        .null_val => {},
        .bool => try testing.expectEqual(a.asBool().?, b.asBool().?),
        .int => try testing.expectEqual(a.asInt().?, b.asInt().?),
        .float => try testing.expectEqual(a.asFloat().?, b.asFloat().?),
        .string => try testing.expectEqualStrings(a.asString().?, b.asString().?),
        .seq => {
            try testing.expectEqual(a.len(), b.len());
            for (0..a.len()) |i| {
                try expectValuesEqual(a.at(i).?, b.at(i).?);
            }
        },
        .map => {
            try testing.expectEqual(a.len(), b.len());
            var it = a.mapIterator();
            while (it.next()) |e| {
                const bv = b.get(e.key) orelse return error.MissingKey;
                try expectValuesEqual(e.value, bv);
            }
        },
    }
}

fn expectRoundtrip(allocator: std.mem.Allocator, src: []const u8) !void {
    var d1 = try zyaml.parse(allocator, src);
    defer d1.deinit();
    const dumped = try d1.stringify(allocator);
    defer allocator.free(dumped);
    var d2 = try zyaml.parse(allocator, dumped);
    defer d2.deinit();

    try expectValuesEqual(d1.root(), d2.root());
}

test "roundtrip: flat mapping" {
    try expectRoundtrip(testing.allocator, "name: Ada\nage: 36\nactive: true\nnote: ~\n");
}

test "roundtrip: nested mapping + sequence" {
    try expectRoundtrip(testing.allocator,
        \\server:
        \\  host: localhost
        \\  port: 8080
        \\fruits:
        \\  - apple
        \\  - banana
        \\  - "42"
    );
}

test "roundtrip: sequence of mappings" {
    try expectRoundtrip(testing.allocator,
        \\- name: foo
        \\  age: 3
        \\- name: bar
        \\  age: 5
    );
}

test "roundtrip: flow collections" {
    try expectRoundtrip(testing.allocator, "a: {b: 1, c: [2, 3]}");
}

test "roundtrip: strings needing quotes stay strings" {
    try expectRoundtrip(testing.allocator, "a: \"42\"\nb: \"true\"\nc: \"null\"\n");
}
