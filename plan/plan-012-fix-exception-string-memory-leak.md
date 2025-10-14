# Plan 012: Fix Exception String Memory Leak

## Problem

Memory leak detected in test `"exception in callback doesn't crash runtime"`. Four allocations leak per exception when `report_exception` is called:

1. Exception `name` property (e.g., "Error")
2. Exception `message` property (e.g., "Test error")
3. Exception `stack` property
4. Exception `sourceURL` property (e.g., "<test>")

## Root Cause

**Call chain:** `runtime.invokeCallback` → `engine.report_exception` → `engine.extract_exception`

In `src/engine.zig`:

- `extract_exception` (line 162-203) allocates strings via `get_string_prop` for exception properties
- Documentation states: "String fields are owned by caller's allocator" and "caller must free"
- `report_exception` (line 143-153) calls `extract_exception` but never frees the returned strings
- After writing formatted error to stderr, function returns without cleanup

**Stack traces confirm:**
```
engine.zig:174 → get_string_prop(alloc, self.ctx, obj, "name")
engine.zig:175 → get_string_prop(alloc, self.ctx, obj, "message")
engine.zig:176 → get_string_prop(alloc, self.ctx, obj, "stack")
engine.zig:177 → get_string_prop(alloc, self.ctx, obj, "sourceURL")
```

## Complication: Mixed Ownership

The `JSErrorInfo` struct has mixed ownership semantics:

```zig
name: []const u8       // May be literal "Error" OR allocated
message: []const u8    // May be literal "", "Unprintable exception", OR allocated
stack: ?[]const u8     // null OR allocated
source_url: ?[]const u8  // null OR allocated
```

Default literal values:
- `name = "Error"` (literal) → overwritten if property exists
- `message = ""` (literal) → overwritten if property exists or exception not an object
- `message = "Unprintable exception"` (literal) → used if conversion fails

Only when `get_string_prop` returns non-null are strings allocated.

## Solution Options

### Option 1: Arena Allocator (Recommended)

Use an arena allocator within `report_exception` for temporary exception formatting:

```zig
pub fn report_exception(self: *Engine, alloc: std.mem.Allocator, ex: c.JSValueRef) void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit(); // Frees all strings automatically

    const info = self.extract_exception(arena.allocator(), ex);
    var buf: [4096]u8 = undefined;
    var bw = std.fs.File.stderr().writer(&buf);
    _ = self.write_formatted_error(&bw.interface, arena.allocator(), info) catch {};
    _ = bw.interface.flush() catch {};
}
```

**Pros:**
- Simple, clean solution
- No need to track which strings are allocated vs literals
- Arena deinit frees everything at once
- Matches pattern used elsewhere in codebase (main.zig uses arena)

**Cons:**
- Small overhead of arena setup/teardown per exception
- Exception handling is not hot path, so overhead acceptable

### Option 2: Always Allocate All Strings

Modify `extract_exception` to always duplicate strings, even literals:

```zig
pub fn extract_exception(...) JSErrorInfo {
    var name: []const u8 = try alloc.dupe(u8, "Error");
    var message: []const u8 = try alloc.dupe(u8, "");
    // ... rest of logic
}
```

Add `JSErrorInfo.deinit()` method to free all strings.

**Pros:**
- Clear ownership: all strings always allocated
- Explicit cleanup with deinit()

**Cons:**
- Requires changing return type to error union
- More allocations (even for literals)
- Requires adding deinit method and tracking ownership

### Option 3: Track Allocation Flags

Add boolean flags to `JSErrorInfo` indicating which fields are allocated:

```zig
pub const JSErrorInfo = struct {
    code: JSErrorCode,
    name: []const u8,
    message: []const u8,
    stack: ?[]const u8,
    source_url: ?[]const u8,
    line: ?u32,
    column: ?u32,
    name_allocated: bool,
    message_allocated: bool,
};
```

**Pros:**
- Minimal allocations
- Clear ownership tracking

**Cons:**
- More complex API
- Manual cleanup logic needed
- Error-prone (easy to forget flag)

## Recommended Approach

**Option 1 (Arena Allocator)** is cleanest and aligns with existing patterns in the codebase.

## Implementation Steps

1. Modify `report_exception` in `src/engine.zig`:
   - Create `ArenaAllocator` wrapping passed allocator
   - Pass `arena.allocator()` to `extract_exception`
   - `defer arena.deinit()` to free all strings on exit

2. Verify fix:
   - Run `zig build test`
   - Confirm no leaks in `"exception in callback doesn't crash runtime"` test
   - All 18 tests should pass with 0 leaks

3. Optional: Add test coverage for non-object exceptions to ensure arena handles all code paths

## Files to Modify

- `src/engine.zig`: `report_exception` function (lines 143-153)

## Risk Assessment

**Low risk:**
- Isolated change to single function
- Arena allocator is well-tested Zig standard library feature
- No API changes; internal implementation detail only
- Exception reporting is not on hot path (only triggered on errors)
