const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "zap",
        .root_module = exe_mod,
    });

    exe.linkLibC();

    const pkg_config = b.findProgram(&.{"pkg-config"}, &.{}) catch @panic("pkg-config not found");
    _ = pkg_config;

    const jsc_cflags_result = b.run(&.{ "pkg-config", "--cflags", "javascriptcoregtk-4.0" });
    const jsc_libs_result = b.run(&.{ "pkg-config", "--libs", "javascriptcoregtk-4.0" });

    var jsc_cflags_iter = std.mem.tokenizeScalar(u8, jsc_cflags_result, ' ');
    while (jsc_cflags_iter.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-I")) {
            const path = std.mem.trim(u8, flag[2..], "\n\r");
            exe.root_module.addIncludePath(.{ .cwd_relative = path });
        }
    }

    var jsc_libs_iter = std.mem.tokenizeScalar(u8, jsc_libs_result, ' ');
    while (jsc_libs_iter.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-l")) {
            exe.linkSystemLibrary(std.mem.trim(u8, flag[2..], "\n\r"));
        } else if (std.mem.startsWith(u8, flag, "-L")) {
            const path = std.mem.trim(u8, flag[2..], "\n\r");
            exe.addLibraryPath(.{ .cwd_relative = path });
        }
    }

    const xev_dep = b.dependency("libxev", .{
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("xev", xev_dep.module("xev"));

    b.installArtifact(exe);

    const check = b.step("check", "Check if zap compiles");
    check.dependOn(&exe.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const exe_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe_unit_tests.linkLibC();
    
    // Add JavaScriptCore dependencies for tests
    var jsc_cflags_iter_test = std.mem.tokenizeScalar(u8, jsc_cflags_result, ' ');
    while (jsc_cflags_iter_test.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-I")) {
            const path = std.mem.trim(u8, flag[2..], "\n\r");
            exe_unit_tests.root_module.addIncludePath(.{ .cwd_relative = path });
        }
    }
    
    var jsc_libs_iter_test = std.mem.tokenizeScalar(u8, jsc_libs_result, ' ');
    while (jsc_libs_iter_test.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-l")) {
            exe_unit_tests.linkSystemLibrary(std.mem.trim(u8, flag[2..], "\n\r"));
        } else if (std.mem.startsWith(u8, flag, "-L")) {
            const path = std.mem.trim(u8, flag[2..], "\n\r");
            exe_unit_tests.addLibraryPath(.{ .cwd_relative = path });
        }
    }
    
    exe_unit_tests.root_module.addImport("xev", xev_dep.module("xev"));

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);
}
