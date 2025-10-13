# Plan 009: Fix ZLS Error Highlighting

## Problem
ZLS (Zig Language Server) is not highlighting errors in the editor, even though compilation errors exist. The ZLS build runner fails with: `error: failed to check cache: 'null' file_hash FileNotFound`

## Root Cause Analysis
1. **Duplicate check artifact**: The `exe_check` in build.zig creates a second executable without pkg-config configuration, confusing the build graph
2. **ZLS cache isolation**: ZLS uses its own cache directories where the libxev dependency hasn't been fetched, causing the build runner to fail when trying to hash missing files
3. **Build runner failure prevents diagnostics**: Because the build runner crashes, ZLS can't extract the build graph and therefore can't show errors
4. **Actual compilation errors exist** (but aren't being shown):
   - `engine.zig:128:33`: Passing `ctx` (JSContextRef) to `value_to_utf8()` which expects `*Engine` 
   - `sys/console.zig:25:23`: Calling `engine_mod.write_value()` incorrectly

## Solution Overview
Simplify the build.zig check step and prefetch dependencies into ZLS's cache to fix the build runner, then fix the compilation errors.

## Tasks

### 1. Simplify the check step in build.zig
Replace the duplicate `exe_check` artifact with a simple dependency on the real exe:
```zig
// Remove lines 52-58 and replace with:
const check = b.step("check", "Check if zap compiles");
check.dependOn(&exe.step);
```

### 2. Prefetch dependencies into ZLS cache
```bash
GLOBAL="$(zls env | jq -r '.global_cache_path // .global_cache_dir')"
ZIG_GLOBAL_CACHE_DIR="$GLOBAL" zig fetch
```

### 3. Verify ZLS build runner works
```bash
zig build --build-runner "$(zls env | jq -r .build_runner_path)"
```
Should now show compilation errors instead of cache error.

### 4. Fix engine.zig:128 - incorrect parameter
`write_value()` is a static function that takes `JSContextRef`, but line 128 calls `value_to_utf8()` (an instance method) with `ctx` instead of `self`:
```zig
// Current (wrong):
const s = value_to_utf8(ctx, alloc, v) catch "[unprintable]";

// Should be:
const s = value_to_utf8_alloc(alloc, ctx, v) catch "[unprintable]";
```

### 5. Fix sys/console.zig:25 - incorrect call
`write_value()` is a static function on Engine type, not a method to call via module:
```zig
// Current (wrong):
engine_mod.write_value(ctx, w, arena.allocator(), argv[i]);

// Should be:
Engine.write_value(ctx, w, arena.allocator(), argv[i]);
```

### 6. Verify the fix
- Run `zig build check` - should compile without errors
- Restart editor/ZLS
- Confirm error highlighting works

## Implementation Details

### build.zig simplification
Remove the duplicate exe_check artifact (lines 52-58) and simplify:
```zig
const check = b.step("check", "Check if zap compiles");
check.dependOn(&exe.step);
```
This makes the check step use the real executable with all its proper configuration.

### engine.zig fix (line 128)
The `write_value()` function should call `value_to_utf8_alloc()` (the static helper) not `value_to_utf8()` (the instance method):

```zig
pub fn write_value(ctx: c.JSContextRef, w: anytype, alloc: std.mem.Allocator, v: c.JSValueRef) void {
    const s = value_to_utf8_alloc(alloc, ctx, v) catch "[unprintable]";
    _ = w.writeAll(s) catch {};
}
```

### console.zig fix (line 25)
Call `Engine.write_value()` as a static function on the type, not through the module:

```zig
Engine.write_value(ctx, w, arena.allocator(), argv[i]);
```

## Expected Outcome
- Code compiles without errors
- ZLS successfully extracts build graph
- Error highlighting works in editor
- `zig build check` passes

## Time Estimate
5-10 minutes

## Dependencies
None - fixes are isolated to engine.zig and sys/console.zig
