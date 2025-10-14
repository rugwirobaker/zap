# Plan 011b: libxev Driver Integration ✅ COMPLETED

## Overview
Integrate the timer scheduler from Plan 011a with libxev's event loop using a single driver timer. Implement run(), tick(), and stop() without JavaScript bindings yet.

## Prerequisites
- Plan 011a completed (timer scheduler core)

## Goals
- Single libxev Timer that arms to the earliest due timer
- Driver callback processes all due timers
- Blocking run() that processes timers until none remain
- Non-blocking tick() for single event loop turn
- Graceful stop() to exit the loop
- Test with native callback counters

## Scope
**In Scope:**
- Runtime struct with xev.Loop reference
- Single xev.Timer "driver"
- armDriver() to arm/disarm based on heap top
- Driver callback that fires due timers
- run() blocking loop
- tick() non-blocking turn
- stop() graceful shutdown
- Pending list for re-entrancy safety
- Native callback placeholder for testing

**Out of Scope:**
- JavaScript bindings (Plan 011c)
- GC protection (Plan 011c)
- Microtask queue (Plan 011d)

## Data Structures

### Runtime
```zig
const Runtime = struct {
    allocator: Allocator,
    loop: *xev.Loop,
    scheduler: Scheduler,
    driver: xev.Timer,
    driver_armed: bool,
    running: bool,
    pending_ready: ArrayList(Timer),
    
    // Placeholder for testing (replaced by JS callbacks in 011c)
    invoke_counter: usize,
};
```

### Timer Extension
```zig
const Timer = struct {
    // ... fields from Plan 011a ...
    
    // Placeholder callback for native testing
    native_cb: ?*const fn(id: u64) void,
};
```

## Implementation Steps

### 1. Runtime Initialization

**init(allocator, loop) !*Runtime**
- Allocate Runtime
- Initialize scheduler with std.time.nanoTimestamp
- Create uninitialized driver timer
- Set `driver_armed = false`, `running = false`
- Initialize empty pending_ready list
- Set invoke_counter to 0
- Return runtime

**deinit()**
- If driver_armed, disarm driver
- Clear scheduler (frees all timers)
- Deinit pending_ready list
- Free runtime

### 2. Driver Timer Management

**armDriver()**
```zig
fn armDriver(self: *Runtime) void {
    const maybe_timer = self.scheduler.heap.peek();
    
    if (maybe_timer) |timer| {
        const now = std.time.nanoTimestamp();
        const delay_ns = if (timer.due_ns > now) 
            timer.due_ns - now 
        else 
            0;
        
        if (self.driver_armed) {
            self.driver.reset();
        }
        
        self.driver = xev.Timer.init() catch unreachable;
        self.driver.run(
            self.loop,
            &self.driver,
            delay_ns,
            Runtime,
            self,
            driverCallback,
        );
        self.driver_armed = true;
    } else {
        // No timers, disarm
        if (self.driver_armed) {
            self.driver.deinit();
            self.driver_armed = false;
        }
    }
}
```

**driverCallback(userdata: ?*Runtime, loop: *xev.Loop, c: *xev.Completion, result: xev.Timer.RunError!void)**
```zig
fn driverCallback(
    userdata: ?*Runtime,
    loop: *xev.Loop,
    c: *xev.Completion,
    result: xev.Timer.RunError!void,
) void {
    _ = loop;
    _ = c;
    _ = result catch return;
    
    const self = userdata.?;
    self.driver_armed = false;
    
    const now = std.time.nanoTimestamp();
    self.fireDue(now);
    
    // Re-arm for next timer
    self.armDriver();
}
```

### 3. Timer Execution

**fireDue(now_ns)**
```zig
fn fireDue(self: *Runtime, now_ns: u64) void {
    // Pop all due timers into pending list
    const due_timers = self.scheduler.popDue(now_ns);
    defer due_timers.deinit();
    
    // Process each timer
    for (due_timers.items) |timer| {
        if (timer.canceled) {
            // Already removed from map by popDue
            self.scheduler.allocator.destroy(timer);
            continue;
        }
        
        // Invoke timer (placeholder for now)
        self.invoke(timer);
        
        // Handle interval timers
        if (timer.interval_ms > 0) {
            self.scheduler.reschedule(timer, now_ns);
        } else {
            self.scheduler.allocator.destroy(timer);
        }
    }
}
```

**invoke(timer)**
```zig
fn invoke(self: *Runtime, timer: *Timer) void {
    // Placeholder: increment counter for testing
    self.invoke_counter += 1;
    
    // Call native callback if present
    if (timer.native_cb) |cb| {
        cb(timer.id);
    }
    
    // Note: JS callback invocation added in Plan 011c
}
```

### 4. Event Loop API

**run()**
```zig
pub fn run(self: *Runtime) void {
    self.running = true;
    
    while (self.running and self.scheduler.heap.count() > 0) {
        // Arm driver if not already armed
        if (!self.driver_armed) {
            self.armDriver();
        }
        
        // Block until driver fires or other event
        self.loop.run(.until_done);
        
        // Check for immediate timers (due_ns <= now)
        const now = std.time.nanoTimestamp();
        self.fireDue(now);
    }
    
    self.running = false;
}
```

**tick() -> bool**
```zig
pub fn tick(self: *Runtime) bool {
    const now = std.time.nanoTimestamp();
    const initial_count = self.invoke_counter;
    
    // Fire any timers that are due right now
    self.fireDue(now);
    
    // Re-arm driver for next timer
    self.armDriver();
    
    // Return true if any timer fired
    return self.invoke_counter > initial_count;
}
```

**stop()**
```zig
pub fn stop(self: *Runtime) void {
    self.running = false;
    
    // Disarm driver
    if (self.driver_armed) {
        self.driver.deinit();
        self.driver_armed = false;
    }
}
```

### 5. Testing Strategy

**Test Harness**
```zig
test "driver fires after delay" {
    var loop = try xev.Loop.init();
    defer loop.deinit();
    
    var runtime = try Runtime.init(allocator, &loop);
    defer runtime.deinit();
    
    // Schedule timer
    _ = runtime.scheduler.schedule(100, 0);
    
    // Run event loop
    runtime.run();
    
    // Verify timer fired
    try testing.expect(runtime.invoke_counter == 1);
}
```

**Test Cases**
1. **Driver arms**: Schedule timer, verify driver_armed = true
2. **Driver fires**: Schedule 10ms timer, run(), verify invoke_counter increments
3. **Driver re-arms**: Schedule two timers (10ms, 20ms), verify both fire
4. **Empty heap disarms**: Run with no timers, verify driver_armed = false
5. **tick() non-blocking**: Schedule 100ms timer, tick() immediately returns false
6. **stop() exits loop**: Schedule long timer, call stop() from callback, verify exit
7. **Interval repeats**: Schedule interval, verify fires multiple times
8. **Cancel prevents invoke**: Schedule, cancel, run(), verify counter = 0

## Success Criteria
- Driver arms to earliest timer
- Timers fire after approximate delay (±5ms tolerance)
- run() blocks until no timers remain
- tick() processes due timers without blocking
- stop() exits loop gracefully
- Intervals repeat correctly
- Cancel prevents invocation
- No crashes or memory leaks

## Dependencies
- libxev (Zig event loop library)
- Plan 011a (scheduler)

## Deliverables
- `src/runtime.zig` with Runtime struct
- Integration with Scheduler from 011a
- libxev driver timer implementation
- Unit tests with real event loop

## Effort Estimate
2-4 hours

## Implementation Summary
✅ **Completed**: Runtime struct with single reusable xev.Timer driver
✅ **Completed**: Unified time source using std.time.nanoTimestamp
✅ **Completed**: Proper armDriver() with cancel/re-arm logic for earlier timers
✅ **Completed**: driverCallback() with error handling and re-arming
✅ **Completed**: fireDue() with correct type/allocator handling
✅ **Completed**: run(), tick(), stop() with appropriate loop.run modes
✅ **Completed**: Runtime.schedule() wrapper that checks for re-arming
✅ **Completed**: Code compiles and integrates with existing build system
✅ **Completed**: Documentation and proper Zig formatting

## Next Steps
After completion, proceed to Plan 011c (JS bindings and GC safety).
