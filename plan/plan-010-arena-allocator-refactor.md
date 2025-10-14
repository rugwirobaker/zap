# Plan 010: Arena Allocator Refactor

## Overview
Refactor the codebase to eliminate inefficient throwaway arena allocators in `engine.zig` by threading a single arena allocator from `main` down through the call chain. Currently, three functions create their own ArenaAllocators unnecessarily, causing repeated virtual memory churn.

## Problem
Currently creating throwaway ArenaAllocators in:
- `report_exception` (line 136)
- `write_code_frame` (line 203)
- `eval_script` (line 323)

Each function creates its own arena, uses it briefly, then destroys it. This is inefficient and goes against the Zig arena pattern.

## Solution
Create a single ArenaAllocator in `main` and pass its allocator through the call chain. This follows the idiomatic Zig approach of explicit allocator threading.

## Detailed Steps

### Step 1: Update `main.zig`
Create a single ArenaAllocator wrapping the GPA and use it for all allocations.

**Change:**
```zig
var gpa = std.heap.GeneralPurposeAllocator(.{}){};
defer _ = gpa.deinit();

var arena = std.heap.ArenaAllocator.init(gpa.allocator());
defer arena.deinit();

const alloc = arena.allocator();
```

**Impact:** All subsequent allocations in main will use the arena. The existing `argsAlloc`/`argsFree` and `readFileAlloc` continue to work (arena free is a no-op).

### Step 2: Update `report_exception` signature
Add allocator parameter and remove local arena creation.

**Before:**
```zig
pub fn report_exception(self: *Engine, ex: c.JSValueRef) void
```

**After:**
```zig
pub fn report_exception(self: *Engine, alloc: std.mem.Allocator, ex: c.JSValueRef) void
```

**Implementation changes:**
- Remove lines 136-137 (arena creation/defer)
- Use `alloc` directly for `extract_exception(alloc, ex)`
- Pass `alloc` to `write_formatted_error(&bw.interface, alloc, info)`

### Step 3: Update `write_code_frame` signature
Add allocator parameter and remove local arena creation.

**Before:**
```zig
fn write_code_frame(_: *Engine, w: anytype, file_path: []const u8, line: u32, column: u32) !void
```

**After:**
```zig
fn write_code_frame(_: *Engine, w: anytype, alloc: std.mem.Allocator, file_path: []const u8, line: u32, column: u32) !void
```

**Implementation changes:**
- Remove lines 203-205 (arena creation/defer/alloc assignment)
- Use passed `alloc` directly in `readFileAlloc(alloc, file_path, 1 << 20)`

### Step 4: Update `write_formatted_error` signature
Add allocator parameter to pass through to `write_code_frame`.

**Before:**
```zig
pub fn write_formatted_error(self: *Engine, w: anytype, err: JSErrorInfo) !void
```

**After:**
```zig
pub fn write_formatted_error(self: *Engine, w: anytype, alloc: std.mem.Allocator, err: JSErrorInfo) !void
```

**Implementation changes:**
- Pass `alloc` to `write_code_frame` call: `self.write_code_frame(w, alloc, url, line_num, err.column orelse 0)`

### Step 5: Update `eval_script`
Remove local arena and use passed allocator.

**Implementation changes:**
- Update exception handling: `self.report_exception(alloc, ex)`
- Remove lines 323-324 (arena creation/defer for print_last_value path)
- Use `alloc` directly in `write_value(self.ctx, w, alloc, result)`

### Step 6: Update `write_value` (optional improvement)
Make memory handling safer for non-arena allocators by properly freeing the temporary string.

**Before:**
```zig
pub fn write_value(ctx: c.JSContextRef, w: anytype, alloc: std.mem.Allocator, v: c.JSValueRef) void {
    const s = value_to_utf8_alloc(alloc, ctx, v) catch "[unprintable]";
    _ = w.writeAll(s) catch {};
}
```

**After:**
```zig
pub fn write_value(ctx: c.JSContextRef, w: anytype, alloc: std.mem.Allocator, v: c.JSValueRef) void {
    if (value_to_utf8_alloc(alloc, ctx, v)) |s| {
        defer alloc.free(s);
        _ = w.writeAll(s) catch {};
    } else |_| {
        _ = w.writeAll("[unprintable]") catch {};
    }
}
```

This ensures correct behavior with both arena and non-arena allocators (arena free is a no-op).

## Call Chain After Refactor
```
main (creates arena)
  ↓
eval_script(alloc, ...)
  ↓
  ├─→ report_exception(alloc, ex)
  │     ↓
  │     ├─→ extract_exception(alloc, ex)
  │     └─→ write_formatted_error(w, alloc, info)
  │           ↓
  │           └─→ write_code_frame(w, alloc, ...)
  │
  └─→ write_value(ctx, w, alloc, result)
```

## Benefits
1. **Performance**: Eliminates repeated arena creation/destruction overhead
2. **Idiomatic**: Follows Zig's explicit allocator threading pattern
3. **Memory efficiency**: Single arena with bulk deallocation at program end
4. **Maintainability**: Clear allocator ownership and lifecycle

## Trade-offs
- **Memory lifetime**: Allocations live until program exit. For a short-lived CLI, this is acceptable.
- **Future consideration**: If adding a REPL or long-lived process with many evaluations, consider creating scoped arenas per evaluation or using arena.reset() between operations.

## Testing
After implementation:
1. Run `zig build test` to ensure all tests pass
2. Test normal execution: `zig build run -- run examples/hello.js`
3. Test exception handling: create a test file that throws an error and verify error formatting works correctly
4. Run `zig fmt` on modified files

## Affected Files
- `src/main.zig`
- `src/engine.zig`

## Estimated Effort
Medium (1-3 hours): 4 function signature changes + call site updates + testing
