# Plan 011c: JS Bindings + GC Safety

## Overview
Expose setTimeout/clearTimeout/setInterval/clearInterval to JavaScript and implement proper GC protection for callbacks and arguments.

## Prerequisites
- Plan 011a completed (scheduler)
- Plan 011b completed (libxev driver)

## Goals
- Install timer APIs on globalThis
- Validate JS function arguments
- Protect callbacks and args from GC
- Unprotect on cancel and one-shot completion
- Handle exceptions in callbacks gracefully
- Track protection count for leak detection

## Scope
**In Scope:**
- setTimeout(callback, delay, ...args) → id
- clearTimeout(id)
- setInterval(callback, interval, ...args) → id
- clearInterval(id)
- JSValueProtect/JSValueUnprotect for cb and args
- Exception handling with engine.report_exception()
- GC safety validation in deinit()

**Out of Scope:**
- Microtask queue (Plan 011d)
- Full event loop semantics (Plan 011d)

## Data Structures

### Timer Extension
```zig
const Timer = struct {
    // ... fields from Plan 011a/b ...
    
    // Remove native_cb, add JS callback
    cb: c.JSObjectRef,          // Protected from GC
    args: []c.JSValueRef,       // Each protected from GC
};
```

### Runtime Extension
```zig
const Runtime = struct {
    // ... fields from Plan 011b ...
    
    engine: *Engine,            // Engine reference
    
    // Debug: track protection count
    protected_count: usize,
};
```

## Implementation Steps

### 1. Timer API Installation

**installGlobals()**
```zig
pub fn installGlobals(self: *Runtime) !void {
    const ctx = self.engine.get_context();
    const global = c.JSContextGetGlobalObject(ctx);
    
    // Create timer functions
    const set_timeout = try self.engine.create_function(
        "setTimeout",
        setTimeoutCallback,
        self,
    );
    const clear_timeout = try self.engine.create_function(
        "clearTimeout",
        clearTimeoutCallback,
        self,
    );
    const set_interval = try self.engine.create_function(
        "setInterval",
        setIntervalCallback,
        self,
    );
    const clear_interval = try self.engine.create_function(
        "clearInterval",
        clearIntervalCallback,
        self,
    );
    
    // Install on globalThis
    try self.engine.set_global_property(global, "setTimeout", set_timeout);
    try self.engine.set_global_property(global, "clearTimeout", clear_timeout);
    try self.engine.set_global_property(global, "setInterval", set_interval);
    try self.engine.set_global_property(global, "clearInterval", clear_interval);
}
```

### 2. setTimeout Implementation

**setTimeoutCallback(ctx, function, thisObject, argumentCount, arguments, exception)**
```zig
fn setTimeoutCallback(
    ctx: c.JSContextRef,
    function: c.JSObjectRef,
    thisObject: c.JSObjectRef,
    argumentCount: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.C) c.JSValueRef {
    _ = function;
    _ = thisObject;
    
    const runtime = getUserData(ctx);  // Extract Runtime from context
    
    // Validate arguments
    if (argumentCount < 1) {
        setException(ctx, exception, "setTimeout requires at least 1 argument");
        return c.JSValueMakeUndefined(ctx);
    }
    
    // Validate callback is function
    const cb = arguments[0];
    if (!c.JSValueIsObject(ctx, cb)) {
        setException(ctx, exception, "Callback must be a function");
        return c.JSValueMakeUndefined(ctx);
    }
    const cb_obj = c.JSValueToObject(ctx, cb, exception);
    if (!c.JSObjectIsFunction(ctx, cb_obj)) {
        setException(ctx, exception, "Callback must be a function");
        return c.JSValueMakeUndefined(ctx);
    }
    
    // Coerce delay to u64 (default 0)
    const delay_ms: u64 = if (argumentCount >= 2)
        jsValueToU64(ctx, arguments[1]) orelse 0
    else
        0;
    
    // Capture variadic args (skip callback and delay)
    const args_start: usize = 2;
    const args_count = if (argumentCount > args_start) 
        argumentCount - args_start 
    else 
        0;
    const args = runtime.allocator.alloc(c.JSValueRef, args_count) catch {
        setException(ctx, exception, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    for (args, 0..) |*arg, i| {
        arg.* = arguments[args_start + i];
    }
    
    // Protect callback and args from GC
    c.JSValueProtect(ctx, cb_obj);
    runtime.protected_count += 1;
    for (args) |arg| {
        c.JSValueProtect(ctx, arg);
        runtime.protected_count += 1;
    }
    
    // Schedule timer
    const timer_id = runtime.schedule(cb_obj, args, delay_ms, 0) catch {
        // Unprotect on error
        c.JSValueUnprotect(ctx, cb_obj);
        runtime.protected_count -= 1;
        for (args) |arg| {
            c.JSValueUnprotect(ctx, arg);
            runtime.protected_count -= 1;
        }
        runtime.allocator.free(args);
        setException(ctx, exception, "Failed to schedule timer");
        return c.JSValueMakeUndefined(ctx);
    };
    
    // Return timer ID as number
    return c.JSValueMakeNumber(ctx, @floatFromInt(timer_id));
}
```

### 3. clearTimeout Implementation

**clearTimeoutCallback()**
```zig
fn clearTimeoutCallback(
    ctx: c.JSContextRef,
    function: c.JSObjectRef,
    thisObject: c.JSObjectRef,
    argumentCount: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.C) c.JSValueRef {
    _ = function;
    _ = thisObject;
    
    const runtime = getUserData(ctx);
    
    if (argumentCount < 1) {
        return c.JSValueMakeUndefined(ctx);
    }
    
    const timer_id = jsValueToU64(ctx, arguments[0]) orelse {
        return c.JSValueMakeUndefined(ctx);
    };
    
    runtime.cancel(timer_id);
    
    return c.JSValueMakeUndefined(ctx);
}
```

### 4. setInterval Implementation

**setIntervalCallback()**
```zig
fn setIntervalCallback(
    ctx: c.JSContextRef,
    function: c.JSObjectRef,
    thisObject: c.JSObjectRef,
    argumentCount: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.C) c.JSValueRef {
    // Same as setTimeout but interval_ms = delay_ms
    // Copy setTimeout logic, replace:
    // runtime.schedule(cb_obj, args, delay_ms, 0)
    // with:
    // runtime.schedule(cb_obj, args, interval_ms, interval_ms)
}
```

### 5. GC Protection Management

**schedule(cb, args, delay_ms, interval_ms) -> !u64**
```zig
fn schedule(
    self: *Runtime,
    cb: c.JSObjectRef,
    args: []c.JSValueRef,
    delay_ms: u64,
    interval_ms: u32,
) !u64 {
    const timer = try self.allocator.create(Timer);
    timer.* = .{
        .id = self.scheduler.next_id,
        .due_ns = calculateDue(std.time.nanoTimestamp(), delay_ms),
        .interval_ms = interval_ms,
        .seq = self.scheduler.next_seq,
        .canceled = false,
        .cb = cb,
        .args = args,
    };
    
    self.scheduler.next_id += 1;
    self.scheduler.next_seq += 1;
    
    try self.scheduler.heap.add(timer.*);
    try self.scheduler.timers.put(timer.id, timer);
    
    self.armDriver();
    
    return timer.id;
}
```

**cancel(id)**
```zig
pub fn cancel(self: *Runtime, id: u64) void {
    const maybe_timer = self.scheduler.timers.get(id);
    if (maybe_timer) |timer| {
        timer.canceled = true;
        
        // Unprotect immediately
        self.unprotectTimer(timer);
    }
}
```

**unprotectTimer(timer)**
```zig
fn unprotectTimer(self: *Runtime, timer: *Timer) void {
    const ctx = self.engine.get_context();
    
    c.JSValueUnprotect(ctx, timer.cb);
    self.protected_count -= 1;
    
    for (timer.args) |arg| {
        c.JSValueUnprotect(ctx, arg);
        self.protected_count -= 1;
    }
    
    self.allocator.free(timer.args);
}
```

### 6. Timer Invocation with Exception Handling

**invoke(timer)**
```zig
fn invoke(self: *Runtime, timer: *Timer) void {
    const ctx = self.engine.get_context();
    
    var exception: c.JSValueRef = null;
    
    const result = c.JSObjectCallAsFunction(
        ctx,
        timer.cb,
        null,  // thisObject
        timer.args.len,
        timer.args.ptr,
        &exception,
    );
    _ = result;
    
    if (exception != null) {
        self.engine.report_exception(exception);
        // Continue processing other timers
    }
}
```

### 7. Updated fireDue

**fireDue(now_ns)**
```zig
fn fireDue(self: *Runtime, now_ns: u64) void {
    const due_timers = self.scheduler.popDue(now_ns);
    defer due_timers.deinit();
    
    for (due_timers.items) |timer| {
        if (timer.canceled) {
            self.allocator.destroy(timer);
            continue;
        }
        
        // Invoke callback
        self.invoke(timer);
        
        // Handle one-shot vs interval
        if (timer.interval_ms == 0) {
            // One-shot: unprotect and free
            self.unprotectTimer(timer);
            self.allocator.destroy(timer);
        } else {
            // Interval: reschedule
            self.scheduler.reschedule(timer, now_ns);
        }
    }
}
```

### 8. Updated deinit

**deinit()**
```zig
pub fn deinit(self: *Runtime) void {
    // Unprotect all remaining timers
    var it = self.scheduler.heap.iterator();
    while (it.next()) |timer| {
        self.unprotectTimer(timer);
        self.allocator.destroy(timer);
    }
    
    // Assert no leaks
    std.debug.assert(self.protected_count == 0);
    
    // ... rest of cleanup ...
}
```

## Testing Strategy

**Test Cases**
1. **setTimeout fires**: Schedule with callback, verify invocation
2. **Arguments passed**: Schedule with args, verify callback receives them
3. **clearTimeout cancels**: Schedule, clear, verify no invocation
4. **setInterval repeats**: Schedule interval, verify multiple fires
5. **clearInterval stops**: Schedule interval, clear after 2 fires
6. **GC safety**: Schedule many timers, cancel some, verify protected_count = 0 at end
7. **Exception handling**: Callback throws, verify:
   - Error printed to stderr
   - Subsequent timers still fire
   - Event loop continues
8. **Invalid callback**: Call setTimeout with non-function, verify exception

**Example Test Script**
```js
let fired = false;
setTimeout(() => {
    fired = true;
    console.log("Timer fired");
}, 10);

setTimeout(() => {
    if (!fired) throw new Error("Timer did not fire");
}, 50);
```

## Success Criteria
- All timer APIs callable from JavaScript
- Callbacks invoke with correct arguments
- Cancel prevents execution
- Exceptions reported but don't crash loop
- No GC leaks (protected_count = 0 in deinit)
- Invalid arguments throw proper exceptions

## Dependencies
- Plan 011a (scheduler)
- Plan 011b (driver)
- engine.zig (create_function, set_global_property, report_exception)

## Deliverables
- Updated runtime.zig with JS bindings
- GC protection/unprotection logic
- Exception handling in invoke()
- Test scripts for validation

## Effort Estimate
2-4 hours

## Next Steps
After completion, proceed to Plan 011d (event loop semantics).
