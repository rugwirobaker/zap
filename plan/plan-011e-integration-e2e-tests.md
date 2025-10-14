# Plan 011e: Integration + E2E Tests

## Overview
Integrate the timer event loop into main.zig, create comprehensive end-to-end tests, and validate the complete implementation with realistic scripts.

## Prerequisites
- Plan 011a completed (scheduler)
- Plan 011b completed (driver)
- Plan 011c completed (JS bindings)
- Plan 011d completed (semantics)

## Goals
- Wire Runtime into main.zig
- Expose runtime metadata constants
- Create test harness for E2E validation
- Run comprehensive example scripts
- Verify clean shutdown and no leaks
- Document usage and API

## Scope
**In Scope:**
- Updated main.zig with Runtime initialization
- Runtime metadata constants (Name, Version, Engine)
- E2E test scripts covering all features
- Test harness for output validation
- CI-friendly timing tolerances
- Documentation updates

**Out of Scope:**
- Additional timer features (clamping, nesting limits)
- Real microtask queue (future)

## Implementation Steps

### 1. Runtime Metadata

**Add to runtime.zig:**
```zig
pub const Name = "Zap";
pub const Version = "0.1.0";
pub const Engine = "JavaScriptCore";
```

**Optional: Expose to JavaScript**
```zig
// In installGlobals(), add:
pub fn installGlobals(self: *Runtime) !void {
    // ... timer APIs ...
    
    // Expose runtime info
    const ctx = self.engine.get_context();
    const global = c.JSContextGetGlobalObject(ctx);
    
    const runtime_obj = c.JSObjectMake(ctx, null, null);
    self.engine.set_property(runtime_obj, "name", 
        c.JSValueMakeString(ctx, c.JSStringCreateWithUTF8CString(Name)));
    self.engine.set_property(runtime_obj, "version", 
        c.JSValueMakeString(ctx, c.JSStringCreateWithUTF8CString(Version)));
    self.engine.set_property(runtime_obj, "engine", 
        c.JSValueMakeString(ctx, c.JSStringCreateWithUTF8CString(Engine)));
    
    self.engine.set_global_property(global, "Zap", runtime_obj);
}
```

### 2. Update main.zig

**Integration:**
```zig
const std = @import("std");
const xev = @import("xev");
const Engine = @import("engine.zig").Engine;
const Runtime = @import("runtime.zig").Runtime;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    
    // Parse CLI arguments
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    
    if (args.len < 2) {
        std.debug.print("Usage: {s} <script.js>\n", .{args[0]});
        return error.MissingArgument;
    }
    
    const script_path = args[1];
    
    // Read script file
    const script = try std.fs.cwd().readFileAlloc(
        allocator,
        script_path,
        10 * 1024 * 1024,  // 10MB max
    );
    defer allocator.free(script);
    
    // Initialize event loop
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    
    // Initialize JS engine
    var engine = Engine.init();
    defer engine.deinit();
    
    // Initialize runtime
    var runtime = try Runtime.init(allocator, &loop, &engine);
    defer runtime.deinit();
    
    // Install timer APIs
    try runtime.installGlobals();
    
    // Execute script
    const result = engine.eval_script(
        allocator,
        script,
        script_path,
        false,
    ) catch |err| {
        std.debug.print("Script error: {}\n", .{err});
        return err;
    };
    defer allocator.free(result);
    
    // Run event loop until no timers remain
    runtime.run();
    
    std.debug.print("Event loop finished\n", .{});
}
```

### 3. Example Test Scripts

**examples/timer_basic.js**
```js
console.log("Start");

setTimeout(() => {
    console.log("Timeout fired");
}, 100);

console.log("End");
```

**examples/timer_ordering.js**
```js
console.log("1: Start");

setTimeout(() => console.log("4: Timeout 1"), 100);
setTimeout(() => console.log("5: Timeout 2"), 100);
setTimeout(() => console.log("6: Timeout 3"), 100);

setTimeout(() => console.log("3: Timeout 0ms"), 0);

console.log("2: End");
```

**examples/timer_interval.js**
```js
let count = 0;
const id = setInterval(() => {
    count++;
    console.log(`Interval: ${count}`);
    if (count === 5) {
        clearInterval(id);
        console.log("Interval stopped");
    }
}, 50);
```

**examples/timer_cancel.js**
```js
const id1 = setTimeout(() => {
    console.log("This should not print");
}, 100);

const id2 = setTimeout(() => {
    console.log("This should print");
}, 100);

clearTimeout(id1);
```

**examples/timer_nested.js**
```js
setTimeout(() => {
    console.log("Outer");
    setTimeout(() => {
        console.log("Inner");
    }, 10);
}, 10);
```

**examples/timer_exception.js**
```js
setTimeout(() => {
    console.log("Before exception");
    throw new Error("Test error");
}, 10);

setTimeout(() => {
    console.log("After exception");
}, 20);
```

**examples/timer_complex.js** (from original plan)
```js
console.log("Start");

setTimeout(() => {
    console.log("Timeout 1");
}, 100);

setTimeout(() => {
    console.log("Timeout 2");
}, 100);

let count = 0;
const id = setInterval(() => {
    console.log("Interval", ++count);
    if (count === 3) clearInterval(id);
}, 50);

console.log("End");

// Expected: Start, End, Interval 1, Interval 2, Interval 3, Timeout 1, Timeout 2
```

**examples/timer_runtime_info.js**
```js
console.log("Runtime:", Zap.name);
console.log("Version:", Zap.version);
console.log("Engine:", Zap.engine);
```

### 4. Test Harness

**Create test runner script:**
```zig
// tests/e2e_timer_tests.zig

const std = @import("std");
const testing = std.testing;

fn runScript(allocator: std.mem.Allocator, script: []const u8) ![]const u8 {
    // Write script to temp file
    const tmp_path = "/tmp/zap_test_script.js";
    try std.fs.cwd().writeFile(tmp_path, script);
    defer std.fs.cwd().deleteFile(tmp_path) catch {};
    
    // Run zap binary
    const result = try std.ChildProcess.exec(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "zig-out/bin/zap", tmp_path },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    
    // Return stdout
    return try allocator.dupe(u8, result.stdout);
}

test "setTimeout basic" {
    const script =
        \\console.log("Start");
        \\setTimeout(() => console.log("Timeout"), 10);
        \\console.log("End");
    ;
    
    const output = try runScript(testing.allocator, script);
    defer testing.allocator.free(output);
    
    try testing.expect(std.mem.indexOf(u8, output, "Start") != null);
    try testing.expect(std.mem.indexOf(u8, output, "End") != null);
    try testing.expect(std.mem.indexOf(u8, output, "Timeout") != null);
    
    // Verify ordering: Start before End before Timeout
    const start_pos = std.mem.indexOf(u8, output, "Start").?;
    const end_pos = std.mem.indexOf(u8, output, "End").?;
    const timeout_pos = std.mem.indexOf(u8, output, "Timeout").?;
    
    try testing.expect(start_pos < end_pos);
    try testing.expect(end_pos < timeout_pos);
}

test "FIFO ordering for same-due timers" {
    const script =
        \\setTimeout(() => console.log("First"), 50);
        \\setTimeout(() => console.log("Second"), 50);
        \\setTimeout(() => console.log("Third"), 50);
    ;
    
    const output = try runScript(testing.allocator, script);
    defer testing.allocator.free(output);
    
    const first_pos = std.mem.indexOf(u8, output, "First").?;
    const second_pos = std.mem.indexOf(u8, output, "Second").?;
    const third_pos = std.mem.indexOf(u8, output, "Third").?;
    
    try testing.expect(first_pos < second_pos);
    try testing.expect(second_pos < third_pos);
}

// Add more tests for all examples...
```

### 5. Manual Testing

**Build and run:**
```bash
zig build
./zig-out/bin/zap examples/timer_basic.js
./zig-out/bin/zap examples/timer_complex.js
```

**Verify expected output:**
- Check ordering matches expectations
- Ensure clean shutdown (no hanging)
- No memory leaks (run with valgrind)

**Performance test:**
```js
// Schedule many timers
for (let i = 0; i < 10000; i++) {
    setTimeout(() => {}, 10);
}
console.log("Scheduled 10000 timers");
```

### 6. Documentation

**Update README.md:**
```markdown
## Timer APIs

Zap supports Node.js-compatible timer APIs:

- `setTimeout(callback, delay, ...args)` - Schedule one-shot timer
- `clearTimeout(id)` - Cancel scheduled timer
- `setInterval(callback, interval, ...args)` - Schedule repeating timer
- `clearInterval(id)` - Cancel repeating timer

### Example

\`\`\`javascript
setTimeout(() => {
    console.log("Hello after 100ms");
}, 100);

let count = 0;
const id = setInterval(() => {
    console.log("Tick", ++count);
    if (count === 5) clearInterval(id);
}, 50);
\`\`\`

### Event Loop

Zap uses a single-threaded event loop based on libxev. Timers are
implemented as macrotasks with proper FIFO ordering for same-due timers.

### Runtime Information

Access runtime metadata via the global `Zap` object:

\`\`\`javascript
console.log(Zap.name);     // "Zap"
console.log(Zap.version);  // "0.1.0"
console.log(Zap.engine);   // "JavaScriptCore"
\`\`\`
```

### 7. CI Integration

**Add to .github/workflows/test.yml (if exists):**
```yaml
- name: Build Zap
  run: zig build

- name: Run timer examples
  run: |
    ./zig-out/bin/zap examples/timer_basic.js
    ./zig-out/bin/zap examples/timer_interval.js
    ./zig-out/bin/zap examples/timer_complex.js

- name: Run E2E tests
  run: zig build test
```

## Success Criteria
- main.zig successfully initializes and runs runtime
- All example scripts produce expected output
- Clean shutdown with no timers remaining
- No memory leaks (valgrind clean)
- Test harness validates ordering and behavior
- Documentation updated
- All tests pass in CI

## Testing Checklist

- [ ] Basic setTimeout fires after delay
- [ ] 0ms setTimeout runs after current turn
- [ ] Multiple same-due timers fire in FIFO order
- [ ] clearTimeout prevents execution
- [ ] setInterval repeats correctly
- [ ] clearInterval stops repetition
- [ ] Nested setTimeout from callback works
- [ ] Exception in callback doesn't crash loop
- [ ] Runtime metadata accessible from JS
- [ ] Clean shutdown with no hanging process
- [ ] No memory leaks (valgrind/asan clean)
- [ ] 10K+ timers perform reasonably

## Dependencies
- Plans 011a-d (all previous sub-plans)
- build.zig (ensure libxev linked)

## Deliverables
- Updated main.zig
- Runtime metadata constants
- Example scripts in examples/
- Test harness in tests/
- Updated README.md
- CI configuration

## Effort Estimate
2-3 hours

## Completion
This completes Plan 011 (Event Loop with Timers). The runtime now has a functional event loop with timer support, ready for future extensions like Promises and async I/O.
