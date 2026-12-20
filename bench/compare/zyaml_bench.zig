//! z-yaml benchmark harness for cross-engine comparison (zero-dependency Document DOM).
//!
//! Usage:
//!   zyaml_xbench <corpus_dir> [--mode doc]

const std = @import("std");
const zyaml = @import("zyaml");

const CASE_IDS = [_][]const u8{
    "k8s_manifest",
    "github_actions",
    "docker_compose",
    "openapi_spec",
    "numbers_and_flow",
    "small_config",
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn medianF64(samples: []f64) f64 {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    return samples[samples.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.c_allocator;

    var args = init.minimal.args.iterate();
    _ = args.next();
    const corpus_dir = args.next() orelse "bench/compare/corpus";
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mode")) {
            _ = args.next();
        }
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    try w.print("{{\"engine\":\"zyaml_doc\",\"version\":\"{s}\",\"cases\":{{", .{zyaml.version});

    for (CASE_IDS, 0..) |cid, idx| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}.yaml", .{ corpus_dir, cid });
        defer gpa.free(path);
        const input = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
        defer gpa.free(input);

        if (idx != 0) try w.writeAll(",");

        const is_small = input.len < 4096;
        const parse_iters: usize = if (is_small) 4_000 else 16;
        const str_iters: usize = if (is_small) 4_000 else 16;

        var warm_doc = try zyaml.Document.parse(gpa, input);
        defer warm_doc.deinit();

        const checksum: u64 = @intCast(warm_doc.countNodes());
        const warm_out = try warm_doc.stringify(gpa);
        const stringify_bytes = warm_out.len;
        gpa.free(warm_out);

        var parse_samples: [5]f64 = undefined;
        for (&parse_samples) |*slot| {
            const t0 = nowNs(io);
            for (0..parse_iters) |_| {
                var d = try zyaml.Document.parse(gpa, input);
                std.mem.doNotOptimizeAway(d.nodes.ptr);
                d.deinit();
            }
            const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
            slot.* = elapsed / @as(f64, @floatFromInt(parse_iters));
        }

        var reuse_buf: std.ArrayList(u8) = .empty;
        defer reuse_buf.deinit(gpa);
        var str_samples: [5]f64 = undefined;
        for (&str_samples) |*slot| {
            const t0 = nowNs(io);
            for (0..str_iters) |_| {
                reuse_buf.clearRetainingCapacity();
                try warm_doc.stringifyInto(gpa, &reuse_buf);
                std.mem.doNotOptimizeAway(reuse_buf.items.ptr);
            }
            const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
            slot.* = elapsed / @as(f64, @floatFromInt(str_iters));
        }

        const parse_ns = medianF64(&parse_samples);
        const parse_mbps = (@as(f64, @floatFromInt(input.len)) / (1024.0 * 1024.0)) / (parse_ns / 1e9);
        const str_ns = medianF64(&str_samples);
        const str_mbps = (@as(f64, @floatFromInt(stringify_bytes)) / (1024.0 * 1024.0)) / (str_ns / 1e9);

        try w.print(
            "\"{s}\":{{\"bytes\":{d},\"parse_mbps\":{d:.2},\"parse_ns\":{d:.1},\"stringify_mbps\":{d:.2},\"stringify_ns\":{d:.1},\"stringify_bytes\":{d},\"checksum\":{d}}}",
            .{ cid, input.len, parse_mbps, parse_ns, str_mbps, str_ns, stringify_bytes, checksum },
        );
    }

    try w.writeAll("}}\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
}
