const std = @import("std");

// Build Modes:
// - Debug:        zig build (default)
//                 Unoptimized, full debug symbols, safety checks
//                 Use for development, benchmarking (perf), and debugging
//
// - ReleaseFast:  zig build -Doptimize=ReleaseFast
//                 Optimized for speed, stripped binary
//                 Use for production deployment
//
// - ReleaseSafe:  zig build -Doptimize=ReleaseSafe
//                 Optimized with safety checks, stripped binary
//
// - ReleaseSmall: zig build -Doptimize=ReleaseSmall
//                 Optimized for binary size, stripped binary
//
// Note: Requires JavaScriptCore shared library (javascriptcoregtk-4.0)
//       Install via: apt install libjavascriptcoregtk-4.0-dev

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Create main executable module
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Keep debug symbols in Debug mode for perf/gdb, strip in release modes
    exe_mod.strip = (optimize != .Debug);

    const exe = b.addExecutable(.{
        .name = "zap",
        .root_module = exe_mod,
    });

    exe.linkLibC();

    // Setup JavaScriptCore dependency (dynamic linking)
    // TODO: Investigate static linking via custom JSC build (see: how Bun does it)
    setupJavaScriptCore(b, exe.root_module);

    // Setup libxev dependency
    const xev_dep = b.dependency("libxev", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("xev", xev_dep.module("xev"));

    b.installArtifact(exe);

    // Check step (compilation only)
    const check = b.step("check", "Check if zap compiles");
    check.dependOn(&exe.step);

    // Run step
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // Tests
    const exe_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe_tests.linkLibC();
    exe_tests.root_module.strip = (optimize != .Debug);

    // Setup dependencies for tests (reuse helpers)
    setupJavaScriptCore(b, exe_tests.root_module);
    exe_tests.root_module.addImport("xev", xev_dep.module("xev"));

    const run_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}

/// Configure a module with JavaScriptCore via pkg-config
fn setupJavaScriptCore(b: *std.Build, module: *std.Build.Module) void {
    const jsc_cflags = b.run(&.{ "pkg-config", "--cflags", "javascriptcoregtk-4.0" });
    const jsc_libs = b.run(&.{ "pkg-config", "--libs", "javascriptcoregtk-4.0" });

    // Parse and add include paths
    var cflags_it = std.mem.tokenizeScalar(u8, jsc_cflags, ' ');
    while (cflags_it.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-I")) {
            module.addIncludePath(.{ .cwd_relative = std.mem.trim(u8, flag[2..], "\n\r") });
        }
    }

    // Parse and add library paths and links
    var libs_it = std.mem.tokenizeScalar(u8, jsc_libs, ' ');
    while (libs_it.next()) |flag| {
        if (std.mem.eql(u8, flag, "-pthread")) {
            module.linkSystemLibrary("pthread", .{});
        } else if (std.mem.startsWith(u8, flag, "-l")) {
            module.linkSystemLibrary(std.mem.trim(u8, flag[2..], "\n\r"), .{});
        } else if (std.mem.startsWith(u8, flag, "-L")) {
            module.addLibraryPath(.{ .cwd_relative = std.mem.trim(u8, flag[2..], "\n\r") });
        }
    }
}
