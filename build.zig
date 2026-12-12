const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zvalue_dep = b.dependency("zvalue", .{ .target = target, .optimize = optimize });
    const zvalue_module = zvalue_dep.module("zvalue");

    const zyaml_module = b.addModule("zyaml", .{
        .root_source_file = b.path("src/zyaml.zig"),
        .target = target,
        .optimize = optimize,
    });
    zyaml_module.addImport("zvalue", zvalue_module);

    const docs_library = b.addLibrary(.{
        .name = "zyaml",
        .root_module = zyaml_module,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate Zig API documentation");
    docs_step.dependOn(&install_docs.step);

    const test_step = b.step("test", "Run all tests");

    const test_files = [_][]const u8{
        "tests/parse_test.zig",
        "tests/stringify_test.zig",
        "tests/roundtrip_test.zig",
        "tests/hardening_tests.zig",
    };

    inline for (test_files) |test_file| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_file),
                .target = target,
                .optimize = optimize,
            }),
        });

        unit_tests.root_module.addImport("zyaml", zyaml_module);
        unit_tests.root_module.addImport("zvalue", zvalue_module);

        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    const src_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zyaml.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    src_tests.root_module.addImport("zvalue", zvalue_module);
    const run_src_tests = b.addRunArtifact(src_tests);
    test_step.dependOn(&run_src_tests.step);

    // Cross-engine benchmark harness (bench/compare/zyaml_bench.zig).
    // Links libc ONLY on the benchmark binary so std.heap.c_allocator matches
    // glibc malloc used by libyaml, rapidyaml, and serde_yaml_ng; zyaml remains pure Zig.
    const xbench_mod = b.createModule(.{
        .root_source_file = b.path("bench/compare/zyaml_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    xbench_mod.addImport("zyaml", zyaml_module);
    xbench_mod.addImport("zvalue", zvalue_module);
    const xbench_exe = b.addExecutable(.{
        .name = "zyaml_xbench",
        .root_module = xbench_mod,
    });
    const install_xbench = b.addInstallArtifact(xbench_exe, .{});
    const xbench_step = b.step("xbench", "Build the cross-engine YAML benchmark binary");
    xbench_step.dependOn(&install_xbench.step);

    // Official yaml/yaml-test-suite conformance adapter (bench/compare/zyaml_yamltest.zig).
    const yamltest_mod = b.createModule(.{
        .root_source_file = b.path("bench/compare/zyaml_yamltest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    yamltest_mod.addImport("zyaml", zyaml_module);
    const yamltest_exe = b.addExecutable(.{
        .name = "zyaml_yamltest",
        .root_module = yamltest_mod,
    });
    const install_yamltest = b.addInstallArtifact(yamltest_exe, .{});
    const yamltest_step = b.step("yamltest", "Build the yaml-test-suite conformance decoder binary");
    yamltest_step.dependOn(&install_yamltest.step);

    // z-run Plugin C-ABI v1 library (`zig build lib -Doptimize=ReleaseFast`):
    // -Dlinkage=static (default): builds `zig-out/lib/libzyaml.a` (zero libc, 7 targets)
    // -Dlinkage=dynamic|both:     also builds `zig-out/lib/libzyaml.so` (Linux)
    const LibLinkage = enum { static, dynamic, both };
    const lib_linkage = b.option(LibLinkage, "linkage", "Library linkage for `zig build lib`: static (default), dynamic, or both") orelse .static;
    const strip_lib = optimize != .debug;

    const lib_step = b.step("lib", "Build precompiled z-run plugin libzyaml (.a default, or -Dlinkage=dynamic|both)");
    {
        if (lib_linkage == .static or lib_linkage == .both) {
            const plugin_static_mod = b.createModule(.{
                .root_source_file = b.path("src/zrun_plugin.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_lib,
            });
            const static_lib = b.addLibrary(.{
                .name = "zyaml",
                .root_module = plugin_static_mod,
                .linkage = .static,
            });
            const install_static = b.addInstallArtifact(static_lib, .{});
            lib_step.dependOn(&install_static.step);
        }

        if (lib_linkage == .dynamic or lib_linkage == .both) {
            const plugin_dyn_mod = b.createModule(.{
                .root_source_file = b.path("src/zrun_plugin.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_lib,
                .link_libc = true,
            });
            const shared_lib = b.addLibrary(.{
                .name = "zyaml",
                .root_module = plugin_dyn_mod,
                .linkage = .dynamic,
            });
            shared_lib.linker_allow_shlib_undefined = true;
            const install_shared = b.addInstallArtifact(shared_lib, .{});
            lib_step.dependOn(&install_shared.step);
        }
    }

    b.default_step = test_step;
}
