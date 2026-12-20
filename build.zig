const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_windows = target.result.os.tag == .windows;

    const zyaml_module = b.addModule("zyaml", .{
        .root_source_file = b.path("src/zyaml.zig"),
        .target = target,
        .optimize = optimize,
    });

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

    // Agnostic C-ABI v1 library (`zig build lib -Doptimize=ReleaseFast`):
    // -Dlinkage=static (default): builds `zig-out/lib/libzyaml.a` (zero libc)
    // -Dlinkage=dynamic|both:     also builds `zig-out/lib/libzyaml.so` / `zyaml.dll`
    const LibLinkage = enum { static, dynamic, both };
    const lib_linkage = b.option(LibLinkage, "linkage", "Library linkage for `zig build lib`: static (default), dynamic, or both") orelse .static;
    const strip_lib = optimize != .debug;

    const lib_step = b.step("lib", "Build libzyaml C-ABI v1 library (.a default, or -Dlinkage=dynamic|both)");
    var static_lib_for_test: ?*std.Build.Step.Compile = null;
    var header_installed = false;

    if (lib_linkage == .static or lib_linkage == .both) {
        const c_static_mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            .strip = strip_lib,
        });
        const static_lib = b.addLibrary(.{
            .name = if (is_windows and lib_linkage == .both) "zyaml_static" else "zyaml",
            .root_module = c_static_mod,
            .linkage = .static,
        });
        static_lib.installHeader(b.path("include/zyaml.h"), "zyaml.h");
        header_installed = true;
        const install_static = b.addInstallArtifact(static_lib, .{});
        lib_step.dependOn(&install_static.step);
        b.getInstallStep().dependOn(&install_static.step);
        static_lib_for_test = static_lib;
    }

    if (lib_linkage == .dynamic or lib_linkage == .both) {
        const c_dyn_mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
            .strip = strip_lib,
            .link_libc = true,
        });
        const shared_lib = b.addLibrary(.{
            .name = "zyaml",
            .root_module = c_dyn_mod,
            .linkage = .dynamic,
        });
        if (!header_installed) {
            shared_lib.installHeader(b.path("include/zyaml.h"), "zyaml.h");
        }
        const install_shared = b.addInstallArtifact(shared_lib, .{});
        lib_step.dependOn(&install_shared.step);
        b.getInstallStep().dependOn(&install_shared.step);
    }

    const test_step = b.step("test", "Run all Zig unit tests and C11 C-ABI tests");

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
                .imports = &.{.{ .name = "zyaml", .module = zyaml_module }},
            }),
        });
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
    const run_src_tests = b.addRunArtifact(src_tests);
    test_step.dependOn(&run_src_tests.step);

    // Strict C11 C-ABI integration test (-std=c11 -Wall -Wextra -Wpedantic -Werror)
    const c_test_step = b.step("test-c", "Run strict C11 C-ABI integration test");
    const c_static = static_lib_for_test orelse blk: {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        });
        break :blk b.addLibrary(.{
            .name = "zyaml",
            .linkage = .static,
            .root_module = mod,
        });
    };
    const c_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_mod.addCSourceFile(.{
        .file = b.path("tests/c_abi_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Wpedantic", "-Werror" },
    });
    c_mod.addIncludePath(b.path("include"));
    const c_exe = b.addExecutable(.{
        .name = "zyaml_c_abi_test",
        .root_module = c_mod,
    });
    c_exe.root_module.linkLibrary(c_static);
    const run_c = b.addRunArtifact(c_exe);
    c_test_step.dependOn(&run_c.step);
    test_step.dependOn(&run_c.step);

    // Cross-engine benchmark harness (bench/compare/zyaml_bench.zig).
    // Links libc ONLY on the benchmark binary so std.heap.c_allocator matches
    // glibc malloc used by libyaml, rapidyaml, and serde_yaml_ng; zyaml remains pure Zig.
    const xbench_mod = b.createModule(.{
        .root_source_file = b.path("bench/compare/zyaml_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zyaml", .module = zyaml_module }},
    });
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
        .imports = &.{.{ .name = "zyaml", .module = zyaml_module }},
    });
    const yamltest_exe = b.addExecutable(.{
        .name = "zyaml_yamltest",
        .root_module = yamltest_mod,
    });
    const install_yamltest = b.addInstallArtifact(yamltest_exe, .{});
    const yamltest_step = b.step("yamltest", "Build the yaml-test-suite conformance decoder binary");
    yamltest_step.dependOn(&install_yamltest.step);

    b.default_step = test_step;
}
