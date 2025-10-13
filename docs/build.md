# Zig Build System Primer

## Overview

Zig's build system is built around two core components:
- **`build.zig`**: A Zig program that defines how your project is built
- **`zig build`**: The command that executes your build script

Unlike traditional build systems (Make, CMake), Zig uses actual Zig code to define builds, providing type safety and the full power of the language.

## The `zig build` Command

### Basic Usage

```bash
# Run the default build step
zig build

# Run a specific step
zig build test
zig build run

# List all available steps
zig build --help

# Show verbose output
zig build --verbose
```

### Common Options

- `--summary [all|failures|none]`: Control build summary output
- `-Doptimize=<mode>`: Set optimization mode (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall)
- `-Dtarget=<triple>`: Cross-compile target (e.g., x86_64-linux-gnu)
- `--prefix <path>`: Installation prefix (default: zig-out)

### Build Modes

- **Debug**: No optimizations, safety checks enabled (default)
- **ReleaseSafe**: Optimizations on, safety checks enabled
- **ReleaseFast**: Maximum performance, safety checks disabled
- **ReleaseSmall**: Optimize for size, safety checks disabled

Example:
```bash
zig build -Doptimize=ReleaseFast
```

## The `build.zig` File

### Structure

Every `build.zig` file must have a `build` function with this signature:

```zig
pub fn build(b: *std.Build) void {
    // Your build logic here
}
```

### Key Components

#### 1. Build Target Options

```zig
const target = b.standardTargetOptions(.{});
const optimize = b.standardOptimizeOption(.{});
```

These allow users to pass `-Dtarget` and `-Doptimize` flags.

#### 2. Creating Executables

```zig
const exe = b.addExecutable(.{
    .name = "my-app",
    .root_source_file = b.path("src/main.zig"),
    .target = target,
    .optimize = optimize,
});

// Install the executable to zig-out/bin/
b.installArtifact(exe);
```

#### 3. Creating Libraries

```zig
const lib = b.addStaticLibrary(.{
    .name = "mylib",
    .root_source_file = b.path("src/lib.zig"),
    .target = target,
    .optimize = optimize,
});

b.installArtifact(lib);
```

#### 4. Adding Dependencies

```zig
// Link system libraries
exe.linkSystemLibrary("c");
exe.linkSystemLibrary("sqlite3");

// Add module dependencies (from build.zig.zon)
const dep = b.dependency("some_package", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("some_package", dep.module("some_package"));
```

#### 5. Creating Build Steps

```zig
// Run step
const run_cmd = b.addRunArtifact(exe);
run_cmd.step.dependOn(b.getInstallStep());

const run_step = b.step("run", "Run the application");
run_step.dependOn(&run_cmd.step);

// Test step
const unit_tests = b.addTest(.{
    .root_source_file = b.path("src/main.zig"),
    .target = target,
    .optimize = optimize,
});

const run_unit_tests = b.addRunArtifact(unit_tests);
const test_step = b.step("test", "Run unit tests");
test_step.dependOn(&run_unit_tests.step);
```

### Complete Example

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Build executable
    const exe = b.addExecutable(.{
        .name = "zap",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    
    b.installArtifact(exe);

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // Tests
    const unit_tests = b.addTest(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
```

## The `build.zig.zon` File

Defines project metadata and dependencies:

```zig
.{
    .name = "zap",
    .version = "0.1.0",
    .dependencies = .{
        .some_package = .{
            .url = "https://github.com/user/package/archive/tag.tar.gz",
            .hash = "1220...", // Zig will tell you the correct hash
        },
    },
    .paths = .{
        "build.zig",
        "build.zig.zon",
        "src",
    },
}
```

## Common Patterns

### Conditional Compilation

```zig
if (target.result.os.tag == .windows) {
    exe.linkSystemLibrary("winmm");
} else if (target.result.os.tag == .linux) {
    exe.linkSystemLibrary("pthread");
}
```

### Custom Build Options

```zig
const enable_feature = b.option(bool, "feature", "Enable experimental feature") orelse false;

const options = b.addOptions();
options.addOption(bool, "enable_feature", enable_feature);
exe.root_module.addOptions("config", options);
```

Then in code:
```zig
const config = @import("config");
if (config.enable_feature) {
    // ...
}
```

### Multiple Executables

```zig
const executables = [_]struct { name: []const u8, source: []const u8 }{
    .{ .name = "server", .source = "src/server.zig" },
    .{ .name = "client", .source = "src/client.zig" },
};

for (executables) |exe_config| {
    const exe = b.addExecutable(.{
        .name = exe_config.name,
        .root_source_file = b.path(exe_config.source),
        .target = target,
        .optimize = optimize,
    });
    b.installArtifact(exe);
}
```

## Best Practices

1. **Always use `b.standardTargetOptions()` and `b.standardOptimizeOption()`** to allow users to control builds
2. **Use `b.path()` for source file paths** instead of string literals
3. **Create meaningful step names** with clear descriptions
4. **Add helpful build options** for configuration
5. **Keep build logic simple** - complex logic should be in separate Zig files
6. **Use `b.installArtifact()`** instead of manual install steps

## Debugging Build Issues

```bash
# Verbose output
zig build --verbose

# Clean build cache
rm -rf zig-cache zig-out

# Check build file syntax
zig build --help

# See all available steps
zig build --list-steps  # (Zig 0.12+)
```

## Resources

- [Zig Build System Documentation](https://ziglang.org/learn/build-system/)
- [std.Build API Reference](https://ziglang.org/documentation/master/std/#std.Build)
- Example projects in the Zig standard library
