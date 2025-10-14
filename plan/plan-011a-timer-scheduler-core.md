# Plan 011a: Timer Scheduler Core

## Overview
Implement the pure timer scheduling logic (heap + cancel + ID management) without libxev or JS bindings. Focus on deterministic, testable core data structures.

## Goals
- Timer struct with all metadata (id, due_ns, interval_ms, seq, canceled flag)
- Min-heap sorted by due_ns, break ties with seq for FIFO ordering
- HashMap for O(1) timer lookup by ID
- Lazy cancellation (mark flag, skip when popped)
- Saturating ms→ns conversion to prevent overflow
- Injectable time source for deterministic testing

## Scope
**In Scope:**
- Timer struct definition
- Scheduler state: PriorityQueue, AutoHashMap, ID/seq counters
- `schedule(delay_ms, interval_ms) -> u64`: Add timer to heap
- `cancel(id) -> bool`: Mark timer as canceled
- `popDue(now_ns) -> []Timer`: Pop all timers with due_ns <= now
- `reschedule(timer, now_ns)`: Update due_ns for intervals
- Fake clock abstraction: `type NowFn = fn() u64`
- Unit tests with simulated time

**Out of Scope:**
- libxev integration (Plan 011b)
- JavaScript bindings (Plan 011c)
- Actual callback invocation (placeholder only)

## Data Structures

### Timer
```zig
const Timer = struct {
    id: u64,                    // Unique identifier
    due_ns: u64,                // Absolute monotonic time when timer fires
    interval_ms: u32,           // 0 = one-shot, >0 = interval
    seq: u64,                   // Insertion order for FIFO tie-breaking
    canceled: bool,             // Lazy removal flag
    
    // Note: cb/args added in Plan 011c (JS bindings)
};
```

### Scheduler
```zig
const Scheduler = struct {
    allocator: Allocator,
    heap: PriorityQueue(Timer, void, timerLess),  // Min-heap
    timers: AutoHashMap(u64, *Timer),              // ID -> Timer lookup
    next_id: u64,                                  // Monotonic ID counter
    next_seq: u64,                                 // Monotonic sequence counter
    now_fn: NowFn,                                 // Injectable time source
    
    fn timerLess(context: void, a: Timer, b: Timer) bool {
        if (a.due_ns != b.due_ns) return a.due_ns < b.due_ns;
        return a.seq < b.seq;  // FIFO for same due time
    }
};
```

## Implementation Steps

### 1. Time Utilities
```zig
// Saturating ms -> ns conversion
fn msToNs(ms: u64) u64 {
    const max_ms = std.math.maxInt(u64) / 1_000_000;
    if (ms > max_ms) return std.math.maxInt(u64);
    return ms * 1_000_000;
}

// Calculate due time
fn calculateDue(now_ns: u64, delay_ms: u64) u64 {
    const delay_ns = msToNs(delay_ms);
    return std.math.add(u64, now_ns, delay_ns) catch std.math.maxInt(u64);
}
```

### 2. Scheduler API

**init(allocator, now_fn)**
- Initialize empty heap and map
- Set ID/seq counters to 1
- Store time source function

**schedule(delay_ms, interval_ms) -> u64**
- Allocate Timer
- Assign `id = next_id++`, `seq = next_seq++`
- Calculate `due_ns = now_fn() + msToNs(delay_ms)`
- Set `canceled = false`
- Insert into heap
- Store in map: `timers.put(id, timer)`
- Return id

**cancel(id) -> bool**
- Lookup timer in map
- If not found, return false
- Set `timer.canceled = true`
- Return true
- Note: Keep in heap for lazy removal

**popDue(now_ns) -> ArrayList(Timer)**
- Create result list
- While heap not empty AND heap.peek().due_ns <= now_ns:
  - Pop timer from heap
  - If timer.canceled:
    - Remove from map
    - Free timer
    - Continue
  - Remove from map (will be freed or rescheduled by caller)
  - Add to result list
- Return list

**reschedule(timer, now_ns)**
- Assert `timer.interval_ms > 0`
- Calculate new `due_ns = now_ns + msToNs(interval_ms)`
- Assign new `seq = next_seq++`
- Insert back into heap
- Re-add to map

**deinit()**
- Iterate heap, free all timers
- Deinit heap and map

### 3. Testing Strategy

**Fake Clock**
```zig
const FakeClock = struct {
    now: u64 = 0,
    
    fn advance(self: *FakeClock, ms: u64) void {
        self.now += ms * 1_000_000;
    }
    
    fn nowFn(self: *FakeClock) u64 {
        return self.now;
    }
};
```

**Test Cases**
1. **Single timer**: Schedule 100ms, advance clock, popDue returns it
2. **FIFO ordering**: Schedule two timers at same delay, verify seq ordering
3. **Cancel prevents execution**: Schedule, cancel, popDue returns empty
4. **Interval reschedule**: Pop interval timer, reschedule, verify new due_ns
5. **Saturating conversion**: Schedule with maxInt delay, verify no overflow
6. **Lazy removal**: Cancel timer, verify still in heap, popDue removes it
7. **Multiple timers**: Schedule at 50ms, 100ms, 150ms; pop at each milestone
8. **Empty heap**: popDue on empty returns empty list

## Success Criteria
- All unit tests pass with FakeClock
- Timers fire in correct order (due_ns, then seq)
- Cancel prevents future execution
- Interval timers reschedule correctly
- No memory leaks (valgrind clean)
- Saturating arithmetic prevents overflow

## Dependencies
- std.PriorityQueue
- std.AutoHashMap
- std.time.nanoTimestamp (for default now_fn)

## Deliverables
- `src/scheduler.zig` or scheduler logic in `src/runtime.zig`
- Unit tests in same file or separate test file
- No external dependencies on libxev or JSC yet

## Effort Estimate
2-4 hours

## Next Steps
After completion, proceed to Plan 011b (libxev driver integration).
