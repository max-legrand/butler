const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zlog = b.dependency("zlog", .{});

    const yaml = b.addTranslateC(.{
        .root_source_file = b.path("vendor/libyaml/include/yaml.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    yaml.defineCMacro("YAML_DECLARE_STATIC", "1");

    const mod = b.addModule("mesero", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "libyaml", .module = yaml.createModule() },
            .{ .name = "zlog", .module = zlog.module("zlog") },
        },
    });
    mod.addIncludePath(b.path("vendor/libyaml/include"));
    // Regex shim: compiled as C rather than translated into Zig, because
    // glibc's regex_t (struct re_pattern_buffer) has bitfields that aro
    // demotes to an opaque type Zig cannot allocate. See src/cregex.h.
    mod.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{"cregex.c"},
        .flags = &.{},
    });
    mod.addCSourceFiles(.{
        .root = b.path("vendor/libyaml/src"),
        .files = &.{
            "api.c",    "dumper.c", "emitter.c", "loader.c",
            "parser.c", "reader.c", "scanner.c", "writer.c",
        },
        .flags = &.{
            "-DYAML_DECLARE_STATIC=1",
            "-DYAML_VERSION_MAJOR=0",
            "-DYAML_VERSION_MINOR=2",
            "-DYAML_VERSION_PATCH=5",
            "-DYAML_VERSION_STRING=\"0.2.5\"",
        },
    });

    const exe = b.addExecutable(.{
        .name = "mesero",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "mesero", .module = mod },
                .{ .name = "zlog", .module = zlog.module("zlog") },
                // .{ .name = "zig_yaml", .module = zig_yaml.module("yaml") },
            },
        }),
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Type-check only (no install). Used by the editor's build-on-save hook.
    const check_exe = b.addExecutable(.{
        .name = "check",
        .root_module = exe.root_module,
    });
    const check_step = b.step("check", "Check for compile errors");
    check_step.dependOn(&check_exe.step);
}
