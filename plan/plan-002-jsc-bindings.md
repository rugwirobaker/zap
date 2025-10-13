# Plan 002: JavaScriptCore Bindings in Zig

## Goal
Create and verify JavaScriptCore bindings using `@cImport` and pkg-config.

## Approach
Use `@cImport` to pull in JSC's C API (simpler than Bun's codegen for a learning project).

## Architecture
```
┌──────────────┐     ┌──────────────┐
│  src/jsc.zig │────►│ JavaScriptCore│
│  (@cImport)  │     │   (C API)     │
└──────────────┘     └──────────────┘
       ▲
       │
  ┌────┴────┐
  │main.zig │
  └─────────┘
```

## Implementation Steps

### 1. Configure build.zig
- Link libc (required for C interop)
- Use `std.build.PkgConfig` to find `javascriptcoregtk-4.0`
- Apply cflags and libs to executable
- Add libxev module import (for future use)

### 2. Create src/jsc.zig
Minimal binding module with:
- `@cImport` for `JavaScriptCore/JavaScript.h`
- Helper: `jsStringToUtf8Alloc()` - convert JSStringRef to UTF-8
- Helper: `valueToUtf8Alloc()` - convert JSValueRef to UTF-8
- Callback: `consoleLogCallback()` - C callback for console.log

### 3. Update src/main.zig
Proof-of-concept runtime:
- Create JSGlobalContext
- Inject `console.log` via `JSObjectMakeFunctionWithCallback`
- Smoke test: eval "1 + 2"
- CLI: `zap run <file.js>` reads and evaluates file
- Cleanup: release context and strings

### 4. Create examples/hello.js
```javascript
console.log("Hello from zap!");
```

### 5. Verification
Run: `zig build run -- run examples/hello.js`

Expected output:
```
3
Hello from zap!
```

## Key Implementation Details

### Linking (Dynamic)
- pkg-config provides shared library paths
- Runtime requires `libjavascriptcoregtk-4.0.so` installed
- No static linking (would require .a files + transitive deps)

### C String Handling
- JSC expects null-terminated strings
- Use `"literal\x00"` or `std.cstr.addNullByte()`
- Always release JSStringRef with `JSStringRelease()`

### Error Handling
- Check for exceptions after `JSEvaluateScript` and property setters
- Print readable errors to stderr
- Return `error.JSException` for proper error propagation

### Memory Management
- Use ArenaAllocator for temporary JS-to-UTF8 conversions
- Release JSGlobalContext with `JSGlobalContextRelease()`

## Future Work (Not in this plan)
- Event loop integration (libxev)
- Additional console methods (warn, error)
- Module system
- Timer APIs
