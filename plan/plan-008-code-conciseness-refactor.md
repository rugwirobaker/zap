# Plan 008: Code Conciseness Refactor & Documentation

## Overview
Refactor engine.zig to remove redundant code patterns introduced during development, consolidate duplicate logic, and ensure comprehensive documentation. This plan focuses on making the codebase more maintainable while preserving all existing functionality.

## Analysis
The Oracle identified several areas of duplication and opportunities for consolidation:
- Duplicate property-setting logic between `set_property` and `set_global_object`
- Linear if-chain in `code_from_name` that should use a lookup table
- Repeated value-to-string conversion and writer patterns across multiple functions
- Manual buffer formatting for numbers where `writer.print` would be cleaner
- Missing or incomplete documentation on top-level helper functions
- Unused `format_exception` method that duplicates `value_to_utf8`

## Tasks

### 1. Collapse `set_global_object` into `set_property`
**Current Issue**: `set_global_object` re-implements JSString creation and exception handling that `set_property` already provides.

**Change**: Replace the function body to call `set_property`:
```zig
pub fn set_global_object(self: *Engine, name: [:0]const u8, obj: c.JSObjectRef) !void {
    const global = c.JSContextGetGlobalObject(self.ctx);
    try self.set_property(global, name, obj, c.kJSPropertyAttributeNone);
}
```

**Impact**: Removes ~8 lines of duplicate code, centralizes error handling.

### 2. Replace `code_from_name` if-chain with lookup table
**Current Issue**: Seven sequential if-statements checking error names.

**Change**: Use a static lookup array:
```zig
const error_name_map = [_]struct { name: []const u8, code: JSErrorCode }{
    .{ .name = "ReferenceError", .code = .reference_error },
    .{ .name = "TypeError", .code = .type_error },
    .{ .name = "RangeError", .code = .range_error },
    .{ .name = "SyntaxError", .code = .syntax_error },
    .{ .name = "URIError", .code = .uri_error },
    .{ .name = "EvalError", .code = .eval_error },
    .{ .name = "AggregateError", .code = .aggregate_error },
};

fn code_from_name(name: []const u8) JSErrorCode {
    for (error_name_map) |e| {
        if (std.mem.eql(u8, name, e.name)) return e.code;
    }
    return .@"error";
}
```

**Impact**: Easier to maintain and extend, more idiomatic Zig.

### 3. Add `write_value` and `report_exception` helpers
**Current Issue**: Value conversion + writing pattern repeated in eval_script and console.log.

**Change**: Add two new helper methods:
```zig
/// Write a JavaScript value's string representation to the given writer.
/// Writes "[unprintable]" if conversion fails.
pub fn write_value(self: *Engine, w: anytype, alloc: std.mem.Allocator, v: c.JSValueRef) void {
    const s = self.value_to_utf8(alloc, v) catch "[unprintable]";
    _ = w.writeAll(s) catch {};
}

/// Report an exception to stderr with formatted error information.
pub fn report_exception(self: *Engine, ex: c.JSValueRef) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const info = self.extract_exception(arena.allocator(), ex);
    var buf: [4096]u8 = undefined;
    var bw = std.fs.File.stderr().writer(&buf);
    _ = self.write_formatted_error(&bw.interface, info) catch {};
    _ = bw.interface.flush() catch {};
}
```

**Update locations**:
- `eval_script`: Replace exception handling block with `self.report_exception(ex);`
- `eval_script`: Replace print_last_value block with call to `write_value`
- `src/sys/console.zig`: Update `console_log` to use `write_value`

**Impact**: ~30-40 lines reduced, centralized I/O logic.

### 4. Use `writer.print` for number formatting
**Current Issue**: Manual `bufPrint` calls with temporary buffers in `write_code_frame` and `write_formatted_error`.

**Change**:
- In `write_code_frame`: Replace line number formatting with `w.print("{d}", .{current_line})`
- In `write_formatted_error`: Replace location formatting with `w.print("{s}:{d}:{d}\n", .{ url, l, col })`

**Impact**: Cleaner code, fewer local buffers.

### 5. Remove or consolidate `format_exception`
**Current Issue**: `format_exception` is a thin wrapper around `value_to_utf8_alloc` and appears unused.

**Change**: Remove the method or verify usage and consolidate if needed.

**Impact**: Removes 4 lines of redundant API surface.

### 6. Add documentation to top-level helper functions
**Current Issue**: Helper functions lack doc comments explaining ownership, parameters, and behavior.

**Change**: Add `///` doc comments to:
- `js_string_to_utf8_alloc`: ownership, returned slice excludes NUL
- `value_to_utf8_alloc`: error handling, ownership
- `value_to_utf8_opt`: null return semantics
- `get_prop_value`: null return cases (undefined/null/exception)
- `get_string_prop`: convenience wrapper behavior
- `get_number_prop`: multi-name fallback behavior
- `code_from_name`: mapping behavior and default

**Impact**: Better API clarity and maintainability.

### 7. Enhance Engine documentation
**Current Issue**: Some Engine methods need clarification.

**Change**: Update/add details:
- `create_function`: Note callback must use `callconv(.c)`
- `extract_exception`: Clarify slice ownership (caller's allocator)
- `write_code_frame`: Document best-effort file reading and silent failure

**Impact**: Complete, consistent API documentation.

## Validation
After refactoring:
1. Run `zig build` to ensure compilation
2. Run `zig build test` to verify no behavior changes
3. Run `zig fmt` to ensure consistent formatting
4. Test with existing example scripts to confirm runtime behavior

## Estimated Effort
- Simple refactoring tasks (1-5): ~1-2 hours
- Documentation tasks (6-7): ~30-45 minutes
- Testing and validation: ~15-30 minutes
- **Total**: ~2-3 hours

## Dependencies
None - all changes are internal refactoring.

## Risks
- **Low risk**: Changes are primarily structural with no behavior modifications
- Guardrail: Keep all existing `catch {}` patterns to preserve best-effort output
- Guardrail: Maintain arena lifetimes scoped to individual calls
