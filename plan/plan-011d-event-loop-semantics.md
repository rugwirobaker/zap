# Plan 011d: Event Loop Semantics

## Overview
Implement proper macrotask ordering, microtask stub hooks, re-entrancy safety, and edge cases like 0ms timers and same-due FIFO behavior.

## Prerequisites
- Plan 011a completed (scheduler)
- Plan 011b completed (driver)
- Plan 011c completed (JS bindings)

## Goals
- Ensure macrotask semantics (timers run as macrotasks)
- Add drainMicrotasks() stub with proper call points
- Guarantee re-entrancy safety (callbacks can schedule/cancel)
- Verify FIFO ordering for same-due timers
- Handle 0ms timers correctly (run after current turn)
- Exception in one callback doesn't affect others

## Scope
**In Scope:**
- drainMicrotasks() stub function
- Call drainMicrotasks() after each callback
- Call drainMicrotasks() before blocking in run()
- Call drainMicrotasks() after tick() processes timers
- Re-entrancy tests (schedule/cancel from callback)
- FIFO ordering tests
- 0ms timer tests
- Exception resilience tests

**Out of Scope:**
- Actual microtask queue implementation (future)
- Promise integration (future)

## Implementation Steps

### 1. Microtask Stub

**drainMicrotasks()**
```zig
fn drainMicrotasks(self: *Runtime) void {
    // Stub for future Promise integration
    // TODO: Call JSC microtask drain API
    
    // For now, increment a debug counter to verify call points
    self.microtask_drain_count += 1;
}
```

**Add to Runtime struct:**
```zig
const Runtime = struct {
    // ... existing fields ...
    
    // Debug: track microtask drain calls
    microtask_drain_count: usize,
};
```

### 2. Macrotask Semantics

**Update fireDue()**
```zig
fn fireDue(self: *Runtime, now_ns: u64) void {
    // Pop all due timers into snapshot (re-entrancy safety)
    const due_timers = self.scheduler.popDue(now_ns);
    defer due_timers.deinit();
    
    // Process each timer as separate macrotask
    for (due_timers.items) |timer| {
        if (timer.canceled) {
            self.allocator.destroy(timer);
            continue;
        }
        
        // Invoke callback
        self.invoke(timer);
        
        // Drain microtasks after each macrotask
        self.drainMicrotasks();
        
        // Handle one-shot vs interval
        if (timer.interval_ms == 0) {
            self.unprotectTimer(timer);
            self.allocator.destroy(timer);
        } else {
            self.scheduler.reschedule(timer, now_ns);
        }
    }
}
```

**Update run()**
```zig
pub fn run(self: *Runtime) void {
    self.running = true;
    
    while (self.running and self.scheduler.heap.count() > 0) {
        // Drain microtasks before blocking
        self.drainMicrotasks();
        
        if (!self.driver_armed) {
            self.armDriver();
        }
        
        // Block until driver fires
        self.loop.run(.until_done);
        
        // Fire due timers
        const now = std.time.nanoTimestamp();
        self.fireDue(now);
    }
    
    // Final microtask drain
    self.drainMicrotasks();
    
    self.running = false;
}
```

**Update tick()**
```zig
pub fn tick(self: *Runtime) bool {
    const now = std.time.nanoTimestamp();
    const initial_count = self.invoke_counter;
    
    // Fire due timers
    self.fireDue(now);
    
    // Drain microtasks after processing
    self.drainMicrotasks();
    
    // Re-arm driver
    self.armDriver();
    
    return self.invoke_counter > initial_count;
}
```

### 3. Re-entrancy Safety

**Verify popDue() creates snapshot**
```zig
// Already implemented in Plan 011a:
// popDue() removes all due timers from heap into ArrayList
// Callbacks can safely call schedule/cancel without affecting
// current batch iteration
```

**Test case:**
```js
// Timer schedules another timer from callback
setTimeout(() => {
    console.log("First");
    setTimeout(() => {
        console.log("Nested");
    }, 0);
}, 10);

setTimeout(() => {
    console.log("Second");
}, 10);

// Expected output: First, Second, Nested
// (Nested runs in next turn, not during current batch)
```

### 4. FIFO Ordering for Same-Due Timers

**Verify scheduler uses seq for tie-breaking**
```zig
// Already implemented in Plan 011a:
fn timerLess(context: void, a: Timer, b: Timer) bool {
    if (a.due_ns != b.due_ns) return a.due_ns < b.due_ns;
    return a.seq < b.seq;  // FIFO
}
```

**Test case:**
```js
setTimeout(() => console.log("First"), 100);
setTimeout(() => console.log("Second"), 100);
setTimeout(() => console.log("Third"), 100);

// Expected output: First, Second, Third
```

### 5. Zero-Millisecond Timers

**Verify 0ms timers run after current turn**

The scheduler already handles this correctly:
- `due_ns = now + 0` means timer is immediately eligible
- But it's placed in heap during current synchronous execution
- Only fires when event loop processes due timers

**Test case:**
```js
console.log("Start");

setTimeout(() => {
    console.log("Timeout");
}, 0);

console.log("End");

// Expected output: Start, End, Timeout
// (Not: Start, Timeout, End)
```

### 6. Exception Resilience

**Verify invoke() handles exceptions**
```zig
// Already implemented in Plan 011c:
// - invoke() catches exceptions with JSObjectCallAsFunction
// - Exceptions are reported but don't throw
// - Loop continues to next timer
```

**Test case:**
```js
setTimeout(() => {
    console.log("Before exception");
    throw new Error("Test error");
}, 10);

setTimeout(() => {
    console.log("After exception");
}, 20);

// Expected: both messages print, error reported to stderr
```

**Test exception doesn't skip microtask drain:**
```zig
// In fireDue(), drainMicrotasks() is called even if invoke() threw:
self.invoke(timer);  // May throw
self.drainMicrotasks();  // Still called
```

### 7. Cancel During Callback

**Test cancel from within callback**
```js
let id2;

const id1 = setTimeout(() => {
    console.log("Timer 1");
    clearTimeout(id2);  // Cancel timer 2 from callback
}, 10);

id2 = setTimeout(() => {
    console.log("Timer 2");
}, 10);

// Expected output: Timer 1
// (Timer 2 is marked canceled but still in due_timers snapshot,
//  skipped when processed due to canceled flag)
```

### 8. Schedule During Callback

**Test schedule from within callback**
```js
setTimeout(() => {
    console.log("Outer");
    setTimeout(() => {
        console.log("Inner");
    }, 0);
}, 10);

// Expected output: Outer, Inner
// (Inner is added to heap, not current batch)
```

## Testing Strategy

### Test Cases

**Ordering Tests**
1. Same-due timers fire in schedule order (FIFO)
2. 0ms timer runs after current turn, not during
3. Nested setTimeout schedules for next turn

**Re-entrancy Tests**
4. Cancel from callback prevents later execution
5. Schedule from callback works correctly
6. Cancel same-due timer from earlier callback in batch

**Exception Tests**
7. Exception in callback doesn't crash loop
8. Subsequent timers still fire after exception
9. drainMicrotasks() still called after exception

**Microtask Tests**
10. Verify drainMicrotasks() called after each timer
11. Verify drainMicrotasks() called before blocking in run()
12. Verify drainMicrotasks() called after tick()

**Edge Cases**
13. Empty heap after processing all timers
14. stop() during callback exits loop
15. Multiple intervals with different periods

### Example Test Script
```js
console.log("1: Start");

setTimeout(() => {
    console.log("3: Timeout 1 (100ms)");
}, 100);

setTimeout(() => {
    console.log("4: Timeout 2 (100ms)");
    
    // Schedule from callback
    setTimeout(() => {
        console.log("6: Nested timeout");
    }, 0);
}, 100);

let count = 0;
const id = setInterval(() => {
    count++;
    console.log(`5: Interval ${count} (50ms)`);
    if (count === 3) clearInterval(id);
}, 50);

console.log("2: End");

// Expected output order:
// 1: Start
// 2: End
// 5: Interval 1 (50ms)
// 5: Interval 2 (50ms)
// 3: Timeout 1 (100ms)
// 4: Timeout 2 (100ms)
// 5: Interval 3 (50ms)
// 6: Nested timeout
```

## Success Criteria
- All ordering tests pass (FIFO, 0ms, nested)
- Re-entrancy safe (schedule/cancel from callbacks)
- Exceptions don't crash loop or affect other timers
- drainMicrotasks() called at correct points
- No panics or undefined behavior

## Dependencies
- Plan 011a (scheduler with seq-based ordering)
- Plan 011b (driver with fireDue)
- Plan 011c (JS bindings with exception handling)

## Deliverables
- drainMicrotasks() stub function
- Updated run/tick/fireDue with microtask hooks
- Comprehensive test suite for edge cases
- Documentation of event loop semantics

## Effort Estimate
2-4 hours

## Next Steps
After completion, proceed to Plan 011e (integration + E2E tests).
