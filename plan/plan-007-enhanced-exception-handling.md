# Plan 007: Enhanced Exception Handling

## Overview
Improve Zap's exception handling to match Bun's quality: display error type, file location with line/column, and formatted stack traces. Currently, Zap only shows "JSC exception: <message>" which makes debugging difficult.

## Current State
```
JSC exception: ReferenceError: Can't find variable: checkBool
error: JSException
/home/rugwiro/zap/src/engine.zig:110:13: 0x113ee05 in eval_script (main.zig)
```

## Target State (Bun-like)
```
ReferenceError: Can't find variable: checkBool
      at /home/rugwiro/zap/examples/conformance_smoke.js:93:1
      at loadAndEvaluateModule (2:1)
```

## Design

### 1. Error Type Model

**JSErrorCode enum (u8)** - Standard ECMAScript error types:
- `error` (base Error)
- `reference_error` (undeclared variable)
- `type_error` (operation on wrong type)
- `range_error` (numeric out of range)
- `syntax_error` (parse error)
- `uri_error` (malformed URI)
- `eval_error` (legacy, rarely used)
- `aggregate_error` (groups multiple errors)

**JSErrorInfo struct** - Extracted error information:
```zig
pub const JSErrorInfo = struct {
    code: JSErrorCode,
    name: []const u8,        // "ReferenceError", owned by alloc
    message: []const u8,     // error message, owned by alloc
    stack: ?[]const u8,      // stack trace, owned by alloc
    source_url: ?[]const u8, // file path, owned by alloc
    line: ?u32,              // line number (1-indexed)
    column: ?u32,            // column number (0-indexed)
};
```

### 2. Helper Functions

**Private helpers in engine.zig:**

1. `value_to_utf8_opt()` - Safe string conversion that returns null on error
2. `get_prop_value()` - Safe property access from JSC object
3. `get_string_prop()` - Get string property by name
4. `get_number_prop()` - Get numeric property (line/column) with fallback names
5. `code_from_name()` - Map error name string to JSErrorCode enum

### 3. Exception Extraction

**New method: `Engine.extract_exception()`**

Reads properties from JSC exception object:
- `name` property → error type (default "Error")
- `message` property → error message
- `stack` property → raw stack trace (JSC-specific format)
- `sourceURL` or `fileName` → file path
- `line` or `lineNumber` → line number
- `column` or `columnNumber` → column number

Handles non-Error throws (strings, numbers) gracefully.

### 4. Formatting

**New method: `Engine.write_formatted_error()`**

Output format:
```
<ErrorName>: <message>
<file>:<line>:<column>
    at <function> (<location>)
    at <function> (<location>)
    ...
```

Stack normalization:
- Convert JSC format `fn@file:line:col` → `at fn (file:line:col)`
- Handle anonymous functions gracefully
- Fall back to raw indented lines for unknown formats
- If no stack but location available, synthesize single frame

### 5. Integration

**Modified: `Engine.eval_script()` exception handling**

Replace current exception block:
```zig
if (ex != null) {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    
    const info = self.extract_exception(arena.allocator(), ex);
    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
    _ = self.write_formatted_error(stderr_writer.interface, &info) catch {
        // Fallback
        _ = stderr_writer.interface.print("{s}: {s}\n", .{ info.name, info.message }) catch {};
    };
    _ = stderr_writer.interface.flush() catch {};
    return error.JSException;
}
```

## Implementation Steps

1. **Add error model** (JSErrorCode enum, JSErrorInfo struct) at top of engine.zig
2. **Add helper functions** (get_prop_value, get_string_prop, get_number_prop, code_from_name, value_to_utf8_opt)
3. **Implement extract_exception()** method to read error properties from JSC
4. **Implement write_formatted_error()** method to format output
5. **Update eval_script()** to use new exception handling
6. **Run `zig fmt`** to format code
7. **Test** with conformance_smoke.js (has typo: checkBool vs checkBoo)

## Testing

Test case: `examples/conformance_smoke.js` line 93 has `checkBool` undefined (typo on line 71).

Expected output:
```
ReferenceError: Can't find variable: checkBool
/home/rugwiro/zap/examples/conformance_smoke.js:93:1
    at global (/home/rugwiro/zap/examples/conformance_smoke.js:93:1)
```

## Future Enhancements (out of scope)

- ANSI color codes for error types and locations
- Code frames showing source excerpt with caret
- Source map support for transpiled code
- AggregateError nested error printing
- Truncation/collapsing for very large stacks

## Files Modified

- `src/engine.zig` - Add error types, extraction, formatting, and integration

## Dependencies

None - uses existing JSC C API bindings.
