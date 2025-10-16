# libxev Integration Analysis

## Executive Summary

**Current state**: Zap is underutilizing libxev by building custom abstractions that duplicate libxev's functionality. The file I/O implementation shows the correct pattern (Completion/Callback with Promises), but timers use a custom scheduler instead of leveraging libxev's built-in capabilities.

**Key findings**:
1. ✅ File I/O uses libxev correctly (Completion/Callback → Promise pattern)
2. ❌ Custom timer scheduler duplicates libxev Timer functionality
3. ❌ ThreadPool created unnecessarily (io_uring doesn't use it)
4. ❌ Manual pending operation tracking duplicates Loop's active count
5. ❌ Top-level await not supported due to architectural issues

---

## Problem Analysis: What Does a JS Runtime Need?

### Core Requirements

1. **Async I/O primitives**:
   - Timers (setTimeout, setInterval)
   - File I/O (read, write, stat, etc.)
   - Network I/O (TCP, UDP sockets)
   - Process spawning
   - Signal handling

2. **Event loop semantics**:
   - Run until all async operations complete
   - Process I/O events and fire callbacks
   - Support both blocking (`run()`) and non-blocking (`tick()`) modes
   - Proper shutdown/cleanup

3. **Promise integration**:
   - Async operations return Promises
   - Promise resolution integrates with event loop
   - Top-level await support (script suspends until promise resolves)

4. **Resource management**:
   - Prevent GC of in-flight JS callbacks
   - Proper cleanup on operation completion
   - Handle operation cancellation

---

## What libxev Provides

### Core Abstractions

libxev provides a **Completion/Callback model** for all async operations:

```zig
// Every async operation follows this pattern:
1. Create a Completion (stable pointer, reusable)
2. Configure operation via high-level watcher (Timer, File, TCP, etc.)
3. Add to loop (loop.add() or watcher.run())
4. Loop processes and invokes callback
5. Callback returns .disarm (done) or .rearm (repeat)
```

### Available Watchers

- **Timer**: One-shot and repeating timers with millisecond precision
- **File**: Async file I/O (may use threadpool on some backends)
- **TCP/UDP**: Network sockets
- **Process**: Spawn and monitor child processes
- **Async**: Cross-thread wakeup mechanism
- **Stream**: Generic stream abstraction

### Backend-Specific Behavior

| Backend | Timers | File I/O | ThreadPool |
|---------|--------|----------|------------|
| io_uring (Linux) | Kernel-level async | Kernel-level async | NOT USED |
| epoll (Linux fallback) | timerfd | Requires threadpool | REQUIRED |
| kqueue (macOS/BSD) | kevent timers | May use threadpool | OPTIONAL |

**Key insight**: On Linux with io_uring, creating a ThreadPool is wasteful since the kernel handles async I/O directly.

---

## Current Zap Implementation Issues

### Issue 1: Custom Scheduler Duplicates libxev Timer

**Current approach** (`src/scheduler.zig` + `src/runtime.zig`):
- Custom priority queue for timer management
- Single `xev.Timer` used as a "driver"
- Manual re-arming logic when new timers are scheduled
- Lazy cancellation with manual cleanup

**Why this is wrong**:
- libxev already provides a heap-based Timer implementation
- Each timer should have its own Completion
- libxev handles ordering, cancellation, and cleanup internally

**Evidence from libxev**:
```zig
// src/watcher/timer.zig
pub fn run(
    self: Self,
    loop: *xev.Loop,
    c: *xev.Completion,
    next_ms: u64,
    comptime Userdata: type,
    userdata: ?*Userdata,
    comptime cb: ...,
) void
```

Each timer gets its own Completion and callback. The loop manages the heap internally.

**Correct pattern** (like file I/O does):
```zig
const TimerContext = struct {
    runtime: *Runtime,
    promise_resolve: c.JSObjectRef,
    promise_reject: c.JSObjectRef,
    js_callback: c.JSObjectRef,
    js_args: []c.JSValueRef,
    interval_ms: ?u32, // null for one-shot, Some for interval
    timer: xev.Timer,
    completion: xev.Completion,
};

fn timer_callback(
    userdata: ?*TimerContext,
    loop: *xev.Loop,
    comp: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    // Invoke JS callback
    // For one-shot: resolve promise, cleanup, return .disarm
    // For interval: reschedule, return .rearm
}
```

### Issue 2: ThreadPool Misuse

**Current code** (`src/runtime.zig:65-70`):
```zig
const threadpool = xev.ThreadPool.init(.{});
const loop = try xev.Loop.init(.{ .thread_pool = &self.threadpool });
```

**Problem**: On Linux with io_uring, this creates an unused threadpool.

**Evidence** (`libxev/src/api.zig:24-28`):
```zig
/// A thread pool to use for blocking operations. If the backend doesn't
/// need to perform any blocking operations then no threads will ever
/// be spawned.
///
/// Backends: epoll, kqueue
thread_pool: ?*xev.ThreadPool = null,
```

**Fix**: Only create threadpool when backend requires it:
```zig
const threadpool = switch (xev.backend) {
    .epoll, .kqueue => try xev.ThreadPool.init(.{}),
    else => null,
};
defer if (threadpool) |tp| { tp.shutdown(); tp.deinit(); }

const loop = try xev.Loop.init(.{
    .thread_pool = if (threadpool) |*tp| tp else null
});
```

### Issue 3: Manual Pending Operation Tracking

**Current approach** (`src/runtime.zig:141-150`):
```zig
pub fn add_pending_operation(self: *Runtime) void {
    self.pending_operations += 1;
}

pub fn complete_pending_operation(self: *Runtime) void {
    self.pending_operations -= 1;
}
```

Then in `run()`:
```zig
if (self.scheduler.count() == 0 and self.pending_operations == 0) break;
```

**Problem**: libxev already tracks active completions internally.

**Evidence** (`libxev/src/backend/io_uring.zig:33-35`):
```zig
/// The number of active completions. This DOES NOT include completions that
/// are queued in the submissions queue.
active: usize = 0,
```

**Correct approach**:
```zig
// Just use libxev's run mode
loop.run(.until_done);  // Runs until active == 0
```

The loop stops automatically when no completions are active.

### Issue 4: No Top-Level Await Support

**Why it doesn't work now**:

Current architecture:
1. Script executes synchronously
2. Async operations (setTimeout, file I/O) are scheduled
3. Script finishes
4. Event loop runs until all operations complete

For top-level await:
1. Script executes until `await` keyword
2. Promise is pending → **need to suspend script execution**
3. Event loop runs until promise resolves
4. **Resume script execution** with promise result
5. Continue until next await or script end

**Missing pieces**:
- No mechanism to suspend/resume script execution
- No integration between Promise resolution and script continuation
- No way to "park" a script and resume it later

**What's needed**:
```zig
pub const ScriptContext = struct {
    runtime: *Runtime,
    engine: *Engine,
    script: []const u8,
    state: enum { running, suspended, completed },
    suspended_at: usize, // bytecode offset or similar
    pending_promise: ?*Promise,
};

// When top-level await is encountered:
fn suspend_for_promise(ctx: *ScriptContext, promise: *Promise) void {
    ctx.state = .suspended;
    ctx.pending_promise = promise;
    // Promise.then() schedules continuation when resolved
}

// Promise resolution callback:
fn resume_script(ctx: *ScriptContext, result: JSValue) void {
    ctx.state = .running;
    // Resume execution with result
    // This is complex - may need JSC-specific APIs
}
```

**JSC consideration**: JavaScriptCore may not expose bytecode-level suspend/resume.
Alternative: Use microtask queue and async generators.

---

## Recommended Architecture

### Design Principles

1. **One Completion per async operation**: Don't multiplex through a single driver
2. **Use libxev watchers directly**: Timer, File, TCP, etc.
3. **Completion → Promise pattern**: Every async op creates a promise
4. **Let libxev manage the loop**: Trust `loop.run(.until_done)`
5. **Backend-aware resource creation**: Only create threadpool if needed

### Proposed Structure

```zig
pub const Runtime = struct {
    allocator: Allocator,
    loop: xev.Loop,
    threadpool: ?xev.ThreadPool,  // null for io_uring
    engine: *Engine,
    protected_count: usize,  // GC tracking

    // Remove these:
    // - scheduler: *Scheduler  ❌
    // - bindings: HashMap      ❌
    // - driver: xev.Timer      ❌
    // - pending_operations     ❌
};

// One context per setTimeout/setInterval call
const TimerContext = struct {
    runtime: *Runtime,
    js_callback: c.JSObjectRef,
    js_args: []c.JSValueRef,
    interval_ms: ?u32,
    timer: xev.Timer,
    completion: xev.Completion,

    fn callback(
        self: ?*TimerContext,
        loop: *xev.Loop,
        comp: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        // Invoke JS callback
        // Cleanup or reschedule
        return if (self.interval_ms) |_| .rearm else .disarm;
    }
};

// One context per file read/write
const FileIOContext = struct {
    runtime: *Runtime,
    promise_resolve: c.JSObjectRef,
    promise_reject: c.JSObjectRef,
    file: xev.File,
    completion: xev.Completion,
    buffer: []u8,

    fn read_callback(...) xev.CallbackAction {
        // Resolve promise with data
        // Always .disarm (file ops are one-shot)
    }
};
```

### Timer Implementation (Correct Pattern)

```zig
fn setTimeout(
    ctx: c.JSContextRef,
    callback: c.JSObjectRef,
    delay_ms: u64,
    args: []c.JSValueRef,
) !c.JSValueRef {
    const runtime = get_runtime(ctx);

    // Create timer context
    const timer_ctx = try runtime.allocator.create(TimerContext);
    timer_ctx.* = .{
        .runtime = runtime,
        .js_callback = callback,
        .js_args = try runtime.allocator.dupe(c.JSValueRef, args),
        .interval_ms = null,  // one-shot
        .timer = try xev.Timer.init(),
        .completion = .{},
    };

    // Protect from GC
    c.JSValueProtect(ctx, callback);
    for (args) |arg| c.JSValueProtect(ctx, arg);
    runtime.protected_count += 1 + args.len;

    // Schedule with libxev
    timer_ctx.timer.run(
        &runtime.loop,
        &timer_ctx.completion,
        delay_ms,
        TimerContext,
        timer_ctx,
        timer_callback,
    );

    // Create and return a Promise
    const promise = create_promise(ctx, timer_ctx);
    return promise;
}

fn timer_callback(
    userdata: ?*TimerContext,
    loop: *xev.Loop,
    comp: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = loop;
    _ = comp;

    const ctx = userdata.?;
    const runtime = ctx.runtime;
    const jsc_ctx = runtime.engine.ctx;

    defer if (ctx.interval_ms == null) {
        // One-shot: cleanup
        c.JSValueUnprotect(jsc_ctx, ctx.js_callback);
        for (ctx.js_args) |arg| c.JSValueUnprotect(jsc_ctx, arg);
        runtime.protected_count -= 1 + ctx.js_args.len;
        runtime.allocator.free(ctx.js_args);
        ctx.timer.deinit();
        runtime.allocator.destroy(ctx);
    };

    // Invoke JS callback
    result catch |err| {
        // Handle error (canceled, etc.)
        return .disarm;
    };

    var exception: c.JSValueRef = null;
    const global = c.JSContextGetGlobalObject(jsc_ctx);
    const js_result = c.JSObjectCallAsFunction(
        jsc_ctx,
        ctx.js_callback,
        global,
        ctx.js_args.len,
        ctx.js_args.ptr,
        &exception,
    );
    _ = js_result;

    if (exception != null) {
        runtime.engine.report_exception(runtime.allocator, exception);
    }

    // Return .rearm for intervals, .disarm for one-shot
    return if (ctx.interval_ms != null) .rearm else .disarm;
}
```

### Event Loop Integration

```zig
pub fn run(self: *Runtime) void {
    // Simple! Just delegate to libxev
    self.loop.run(.until_done) catch |err| {
        std.log.err("Event loop error: {}", .{err});
    };
}

pub fn tick(self: *Runtime) void {
    self.loop.run(.no_wait) catch {};
}
```

No manual timer draining, no driver re-arming, no pending operation tracking. libxev handles it all.

---

## Top-Level Await Strategy

### Challenge

Top-level await requires suspending script execution until a promise resolves. This is fundamentally different from async functions (which are just syntactic sugar for promises).

### Research Needed

1. **JSC capabilities**:
   - Does JSC expose microtask queue?
   - Can we hook into promise resolution?
   - Is there a "run to completion" API that handles await?

2. **Alternative: Module loading**:
   ```javascript
   // main.mjs
   const data = await fetch('https://api.example.com/data');
   console.log(data);
   ```

   JSC might handle this if we use ES6 module loading instead of script evaluation.

3. **Async function wrapper**:
   ```zig
   // Wrap user script in async IIFE
   const wrapped =
       \\(async () => {
       \\  USER_SCRIPT_HERE
       \\})().catch(console.error);

   engine.eval_script(wrapped);
   runtime.run();  // Process promise resolution
   ```

### Proposed Investigation Path

1. Test JSC's ES6 module support (`JSEvaluateModule` vs `JSEvaluateScript`)
2. Examine JSC's promise microtask queue APIs
3. Look at how Bun/Deno handle this (they use JSC/V8)
4. Prototype async wrapper approach

---

## Migration Plan

### Phase 1: Remove Custom Scheduler (Timers)

**Goal**: Replace custom scheduler with libxev Timer watchers

**Steps**:
1. Create TimerContext struct (replaces JsTimerBinding)
2. Implement timer_callback using xev.Timer
3. Update setTimeout/setInterval to use individual Timer instances
4. Remove Scheduler, driver timer, bindings hashmap
5. Test timer functionality

**Risk**: Medium. Timers are well-tested, but architecture change is significant.

**Validation**: All existing timer tests pass.

### Phase 2: Optimize Resource Creation

**Goal**: Only create threadpool when backend needs it

**Steps**:
1. Check xev.backend at runtime init
2. Conditionally create threadpool
3. Update file I/O to handle optional threadpool
4. Test on io_uring (Linux) and epoll (fallback)

**Risk**: Low. Transparent optimization.

### Phase 3: Simplify Event Loop

**Goal**: Remove manual pending operation tracking

**Steps**:
1. Remove pending_operations counter
2. Remove add_pending_operation/complete_pending_operation
3. Update run() to just call loop.run(.until_done)
4. Verify loop exits correctly

**Risk**: Low. libxev handles this internally.

### Phase 4: Top-Level Await (Research)

**Goal**: Enable top-level await support

**Steps**:
1. Research JSC module loading APIs
2. Prototype async wrapper approach
3. Test promise microtask integration
4. Design ScriptContext suspend/resume if needed
5. Implement and test

**Risk**: High. May require significant JSC integration work.

---

## Conclusion

**Current state**: Zap is "holding libxev wrong" by building abstractions on top instead of using its primitives directly.

**Why this matters**:
- Performance: Unnecessary allocations, complexity
- Correctness: Duplicated logic increases bug surface
- Maintainability: Custom code when library provides solution
- Capabilities: Top-level await blocked by architectural issues

**The fix**: Embrace libxev's Completion/Callback model everywhere (not just file I/O). Each async operation gets its own Completion. Let libxev manage the event loop lifecycle.

**File I/O is the model**: The current file implementation (`src/sys/file.zig`) shows the RIGHT pattern:
- FileReadContext/FileWriteContext hold state
- xev.File + xev.Completion for the operation
- Callback resolves/rejects promise
- Proper GC protection

Apply this same pattern to timers, network I/O, and all future async operations.

---

## References

- libxev source: `~/.cache/zig/p/libxev-0.0.0-.../src/`
- Current implementation: `src/runtime.zig`, `src/scheduler.zig`
- Correct pattern example: `src/sys/file.zig`
- Timer watcher: `libxev/src/watcher/timer.zig`
- Backend selection: `libxev/src/backend.zig`
