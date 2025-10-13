# Configuring ZLS for C Header Recognition

## Problem
When using `@cInclude()` to import C headers, zls may report "file not found" errors even though `zig build` works correctly. This happens because zls needs to know the include paths for LSP diagnostics.

## Solution

### 1. Attach include paths to the root module
Change from:
```zig
exe.addIncludePath(.{ .cwd_relative = path });
```

To:
```zig
exe.root_module.addIncludePath(.{ .cwd_relative = path });
```

This makes the include paths visible to zls' analysis.

### 2. Add a "check" step

**Why?** ZLS needs a fast way to analyze your code without actually building/installing the binary. A "check" step compiles but doesn't link or install, which is perfect for LSP.

**How it works:**
- Create the module configuration **once** and reuse it (so both `exe` and `exe_check` see the same include paths)
- `exe_check` is for zls to use (fast checking only, no installation)
- `exe` is your actual executable that gets installed

```zig
// Step 1: Create the module configuration separately
// This contains your source file, target, and optimization settings
const exe_mod = b.createModule(.{
    .root_source_file = b.path("src/main.zig"),
    .target = target,
    .optimize = optimize,
});

// Step 2: Create your main executable using that module
const exe = b.addExecutable(.{
    .name = "myapp",
    .root_module = exe_mod,  // Reusing the module we created above
});

// Step 3: Create a check-only executable (same module, so same include paths)
const exe_check = b.addExecutable(.{
    .name = "myapp",
    .root_module = exe_mod,  // Same module = same configuration
});

// Step 4: Make it runnable via `zig build check`
const check = b.step("check", "Check if myapp compiles");
check.dependOn(&exe_check.step);
// IMPORTANT: Do NOT call b.installArtifact(exe_check)
// We only want to compile for checking, not install
```

**Where to put this?** In your `build.zig`, after setting up your main executable but before the run step.

### 3. Enable build-on-save (optional)
Create `~/.config/zls.json`:
```json
{
  "enable_build_on_save": true
}
```

Or rely on zls auto-enabling it when it detects the "check" step.

### 4. Restart your editor
After making changes to build.zig, restart zls or your editor.

## Verification
```bash
zig build --build-runner "$(zls env | jq -r .build_runner_path)"
```

Check that `include_dirs` in the JSON output contains your C library's include paths.

## Requirements
- pkg-config (or your include path source) must be available where zls runs
- C development headers must be installed in your dev environment

## Troubleshooting
- **Stale cache**: Clear `~/.cache/zls` and restart
- **Cross-compilation**: Use `zls.build.json` to pass target flags if needed
- **Missing pkg-config in container**: Ensure it's installed in your dev environment

## Alternative: Pre-generated Bindings
For environments where pkg-config isn't available or headers vary:
```bash
cflags=$(pkg-config --cflags your-library)
zig translate-c $cflags -E "your/header.h" > src/bindings.zig
```

Then replace `@cImport` with:
```zig
usingnamespace @import("bindings.zig");
```

Pros: Zero editor config, deterministic  
Cons: Heavier repo, manual re-gen when headers change
