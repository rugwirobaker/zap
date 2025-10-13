# Plan 003: Architecture Restructuring

## Overview
Restructure Zap into 4 clean components to make the codebase easier to reason about and extend with new APIs. Current code works but has everything mixed together in main.zig and jsc.zig.

## Target Architecture

### 1. JavaScript Engine (`src/engine.zig`)
Wraps JSGlobalContextRef in an Engine type with clean API:
- `init()` / `deinit()` - lifecycle
- `eval_script()` - execute code
- `format_exception()` - error handling
- Helper methods for registering native functions/objects

### 2. Event Loop (`src/event_loop.zig`)
Empty stub for now, structured for future async support:
- `init()` / `deinit()` / `run()` methods
- Ready for timers, fetch, I/O later

### 3. Systems API Bridge (`src/sys/`)
Native bindings organized by domain:
- `console.zig` - console.log and future console methods
- Pattern: each module exports `register_*(engine: *Engine) !void`
- Future: `fs.zig`, `timers.zig`, etc.

### 4. Main/CLI (`src/main.zig`)
Orchestration only:
- Parse args
- Initialize allocators
- Create engine and event loop
- Register sys APIs
- Load and execute scripts

## File Structure
```
src/
├── main.zig           (CLI orchestration)
├── engine.zig         (JavaScript Engine wrapper)
├── event_loop.zig     (Event Loop stub)
├── jsc.zig            (Low-level JSC C bindings - unchanged)
└── sys/
    └── console.zig    (Systems API: console.log)
```

## Code Migration Map

### From `main.zig` → Multiple files:
- `setupConsole()` → `sys/console.zig::register_console()`
- `evalScript()` → `engine.zig::Engine.eval_script()`
- `printException()` → `engine.zig::Engine.format_exception()`
- Keep: args parsing, allocator setup, orchestration

### From `jsc.zig`:
- `consoleLogCallback()` → `sys/console.zig::console_log_callback()`
- Keep: `c` import, `jsStringToUtf8Alloc()`, `valueToUtf8Alloc()`

## Engine API (Public Interface)

```zig
pub const Engine = struct {
    ctx: jsc.c.JSGlobalContextRef,
    
    pub fn init() Engine
    pub fn deinit(self: *Engine) void
    pub fn eval_script(self: *Engine, alloc: std.mem.Allocator, code: []const u8, label: []const u8) !void
    pub fn format_exception(self: *Engine, alloc: std.mem.Allocator, ex: jsc.c.JSValueRef) ![]u8
    pub fn value_to_utf8(self: *Engine, alloc: std.mem.Allocator, v: jsc.c.JSValueRef) ![]u8
    pub fn create_object(self: *Engine) jsc.c.JSObjectRef
    pub fn create_function(self: *Engine, name: [:0]const u8, cb: jsc.c.JSObjectCallAsFunctionCallback) jsc.c.JSObjectRef
    pub fn set_property(self: *Engine, obj: jsc.c.JSObjectRef, name: [:0]const u8, value: jsc.c.JSValueRef, attrs: jsc.c.JSPropertyAttributes) !void
    pub fn set_global_object(self: *Engine, name: [:0]const u8, obj: jsc.c.JSObjectRef) !void
};
```

## Systems Bridge Pattern

Each sys module follows this pattern:
```zig
const Engine = @import("../engine.zig").Engine;

fn native_callback(...) callconv(.C) jsc.c.JSValueRef {
    // Implementation
}

pub fn register_<api>(engine: *Engine) !void {
    // Use engine.create_object/create_function/set_property
    // to attach native functions to global object
}
```

## Benefits

1. **Clear separation of concerns** - each module has one job
2. **Easy to extend** - add new sys APIs without touching engine
3. **Engine-agnostic design** - could swap JSC for another engine by only changing engine.zig
4. **Explicit interfaces** - engine API makes dependencies clear
5. **Better testing** - can test components independently

## Implementation Steps

1. Create `src/engine.zig` with Engine type and methods
2. Create `src/event_loop.zig` with EventLoop stub
3. Create `src/sys/` directory
4. Create `src/sys/console.zig` with console.log
5. Update `src/main.zig` to use new structure
6. Test with existing examples
7. Clean up old code

## Future Extensions

- **Timers**: `sys/timers.zig` + event loop integration
- **File System**: `sys/fs.zig` for readFile, writeFile
- **HTTP**: `sys/fetch.zig` or `sys/http.zig`
- **Centralized registry**: `sys/mod.zig` with `register_all()`
- **Module loader**: Import/require support

## Code Style Guidelines

- Types: `PascalCase` (Engine, EventLoop)
- Functions: `snake_case` (eval_script, register_console)
- Explicit allocators: pass `alloc` parameter where needed
- Error handling: Zig error unions
- No global state: pass engine instance explicitly
