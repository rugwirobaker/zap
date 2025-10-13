# Plan 001: JavaScript Runtime Hello World

## Goal
Get `zap run hello.js` working with `console.log` support.

## Architecture
```
┌─────────────┐     ┌─────────────┐     ┌─────────────┐
│  JS Engine  │ ◄──►│ Event Loop  │ ◄──►│ System APIs │
└─────────────┘     └─────────────┘     └─────────────┘
       ▲                    ▲
       └────── Interop ─────┘
```

- **JS Engine**: JavaScriptCore (via pkg-config: javascriptcoregtk-4.0)
- **Event Loop**: libxev (included but not used yet)
- **System APIs**: Zig std library

## Implementation Steps

### 1. Project Scaffold
- Create `src/`, `examples/` directories
- Initialize with `zig init-exe` or manual build.zig + src/main.zig
- Create `examples/hello.js`: `console.log("Hello from zap!");`

### 2. System Dependencies (Ubuntu)
```bash
sudo apt-get update
sudo apt-get install -y pkg-config libjavascriptcoregtk-4.0-dev
pkg-config --modversion javascriptcoregtk-4.0  # Verify
```

### 3. Add libxev Dependency
```bash
zig fetch --save https://github.com/mitchellh/libxev/archive/refs/heads/main.tar.gz
```
This creates/updates `build.zig.zon`.

### 4. Configure build.zig
- Use `std.build.PkgConfig` for JavaScriptCore cflags/libs
- Add libxev as dependency module
- Create run step: `zig build run -- run examples/hello.js`

### 5. Minimal Runtime (src/main.zig)
Core functionality:
- Parse CLI args: require `zap run <file>`
- Read JS file into memory
- Initialize JSC: `JSGlobalContextCreate(null)`
- Inject `console.log`:
  - Create console object
  - Attach C callback that prints args to stdout
  - Set on global object
- Execute script with `JSEvaluateScript`
- Handle exceptions and print to stderr
- Clean up context with `JSGlobalContextRelease`

### 6. Validation
Run: `zig build run -- run examples/hello.js`  
Expected output: `Hello from zap!`

## Key Implementation Details

### console.log Callback
- Use `JSObjectMakeFunctionWithCallback`
- Callback converts each JSValueRef to string
- Extract UTF-8 and write to stdout
- Return `JSValueMakeUndefined(ctx)`

### Error Handling
- Check for null exception after JSEvaluateScript
- Print readable error messages to stderr
- Validate file exists and is readable

## Future Work (Not in this plan)
- Event loop integration with libxev
- Module system (import/export)
- Additional console methods (error, warn, etc.)
- Timer APIs (setTimeout, setInterval)
- File I/O APIs
- HTTP client/server primitives
