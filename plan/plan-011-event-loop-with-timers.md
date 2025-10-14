# Plan 011: Event Loop with Timers

## Overview
Implement a timer-based event loop using libxev to support asynchronous JavaScript execution. This is the foundation for future async features (Promises, async I/O).

## Goals
- Single-threaded event loop with timer support only
- Expose `setTimeout`, `clearTimeout`, `setInterval`, `clearInterval` to JavaScript
- Create `runtime.zig` module for runtime APIs and metadata
- Proper macrotask semantics (timers are macrotasks)
- Microtask hook stub (for future Promise integration)

## Architecture

### Module Structure
```
src/
├── runtime.zig          # New: Runtime metadata + timer APIs + event loop
├── engine.zig           # Existing: JavaScriptCore wrapper
└── main.zig             # Updated: Initialize runtime + run event loop
```

### Data Structures

**Runtime**
- Metadata: name="Zap", version="0.1.0", engine="JavaScriptCore"
- Engine reference (from engine.zig)
- libxev loop reference
- Single driver timer (xev.Timer)
- Min-heap of scheduled timers (PriorityQueue by due_ns, then seq)
- HashMap for timer ID lookup
- Timer ID counter (u64, monotonic)
- Sequence counter (u64, for stable ordering)

**Timer**
- id: u64 (unique identifier returned to JS)
- due_ns: u64 (monotonic nanoseconds when timer fires)
- interval_ms: u32 (0 for setTimeout, >0 for setInterval)
- seq: u64 (insertion order for breaking ties)
- cb: c.JSObjectRef (protected from GC via JSValueProtect)
- args: []c.JSValueRef (each protected from GC)
- canceled: bool (lazy removal flag)

## Implementation Steps

### 1. Create runtime.zig

**Public API**
```zig
pub const Name = "Zap";
pub const Version = "0.1.0";
pub const Engine = "JavaScriptCore";

pub const Runtime = struct {
    pub fn init(allocator, loop: *xev.Loop, engine: *Engine) !*Runtime
    pub fn deinit(self: *Runtime) void
    pub fn installGlobals(self: *Runtime) !void
    pub fn run(self: *Runtime) void      // Blocking: runs until no timers
    pub fn tick(self: *Runtime) bool     // Non-blocking: single turn
    pub fn stop(self: *Runtime) void     // Stop the event loop
};
```

**Internal Methods**
- `schedule(cb, delay_ms, interval_ms, args) -> u64`: Add timer to heap
- `cancel(id) -> bool`: Mark timer as canceled
- `armDriver()`: Arm/disarm xev timer to next due timer
- `fireDue(now_ns)`: Pop and execute all due timers
- `invoke(timer)`: Call JS callback with error handling via c.JSObjectCallAsFunction
- `drainMicrotasks()`: Stub for future Promise integration

**Notes on Engine usage**
- Runtime stores `*Engine` reference, not raw JSC context
- Access JSC context via `self.engine.get_context()` when calling JSC APIs directly
- Use `engine.create_function()` to create native timer functions
- Use `engine.set_global_object()` to install timer APIs on globalThis
- Use `engine.report_exception()` for error formatting

### 2. Timer Scheduling Strategy

**Single Driver Approach**
- Maintain all timers in a min-heap sorted by `due_ns` (break ties with `seq`)
- Use one libxev Timer ("driver") armed to the earliest timer
- On driver fire:
  1. Get current monotonic time
  2. Pop all timers with `due_ns <= now` into pending list
  3. For each pending timer:
     - If canceled, skip and unprotect
     - If one-shot (`interval_ms == 0`), invoke and destroy
     - If interval, invoke and reschedule (`due_ns += interval_ns`)
     - After each callback: call `drainMicrotasks()` stub
  4. Re-arm driver to new heap top (or disarm if empty)

**Time Handling**
- Use `std.time.nanoTimestamp()` (monotonic)
- Convert ms → ns with saturating arithmetic to prevent overflow
- Calculate `due_ns = now + (delay_ms * 1_000_000)`

### 3. JavaScript API Bindings

**setTimeout(callback, delay, ...args) → id**
- Validate: callback must be function
- Coerce delay to u64 milliseconds (default 0)
- Capture variadic args
- `JSValueProtect` callback and each arg
- Schedule with `interval_ms = 0`
- Return timer ID as JSNumber

**clearTimeout(id)**
- Convert id to u64
- Mark timer as canceled in HashMap
- Unprotect callback and args immediately
- Lazy removal from heap (skip when popped)

**setInterval(callback, interval, ...args) → id**
- Same as setTimeout but with `interval_ms > 0`
- Timer re-schedules itself after each fire

**clearInterval(id)**
- Same as clearTimeout

### 4. Memory Management (GC Safety)

**Protect/Unprotect Rules**
- Protect: when scheduling timer (cb + args)
- Unprotect: 
  - When `clearTimeout/clearInterval` called
  - After one-shot timer fires
  - When `deinit()` cleans up remaining timers
- Use canceled flag for lazy heap removal (avoid O(n) removal)

### 5. Event Loop API

**run(): Blocking execution**
- Loop while timers exist and not stopped
- Block on libxev until driver fires
- Process due timers via driver callback
- Exit when heap empty or `stop()` called

**tick(): Non-blocking turn**
- Check current time against heap top
- Fire all due timers without blocking
- Return true if any timer fired, false otherwise
- Useful for embedding into external loops

**stop(): Graceful shutdown**
- Set running flag to false
- Disarm driver timer
- Event loop exits on next iteration

### 6. Error Handling

**Callback Exceptions**
- Use `c.JSObjectCallAsFunction` with exception parameter
- If exception set:
  - Use `engine.report_exception()` to format and print to stderr
  - Do NOT stop the event loop
  - Continue to next timer
- Still call `drainMicrotasks()` after exception

### 7. Microtask Integration (Stub)

**drainMicrotasks()**
- Empty function for now (no-op)
- TODO: Wire to JSC microtask API when Promises added
- Call points:
  - After each timer callback fires
  - Before blocking in `run()`
  - After `tick()` processes due timers

### 8. Integration with main.zig

```zig
const xev = @import("libxev");
const Engine = @import("engine.zig").Engine;
const Runtime = @import("runtime.zig").Runtime;

pub fn main() !void {
    var loop = try xev.Loop.init();
    defer loop.deinit();
    
    var engine = Engine.init();
    defer engine.deinit();
    
    var runtime = try Runtime.init(allocator, &loop, &engine);
    defer runtime.deinit();
    
    try runtime.installGlobals();
    
    // Execute user script
    try engine.eval_script(allocator, script, "main.js", false);
    
    // Run event loop until no timers
    runtime.run();
}
```

### 9. Testing

**Test Cases**
- setTimeout fires once after delay (~ms accuracy)
- setTimeout with 0 delay runs after current turn
- clearTimeout prevents execution
- setInterval fires repeatedly
- clearInterval stops repetition
- Multiple timers with same delay fire in schedule order (FIFO)
- Exception in callback doesn't crash loop
- Subsequent timers still execute after exception
- Timer can schedule another timer from callback

**Example Script**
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

## Dependencies
- libxev (Zig event loop library)
- JavaScriptCore (existing)
- std.PriorityQueue (timer heap)
- std.AutoHashMap (timer ID lookup)

## Future Extensions
- Promise microtask queue integration
- Async file I/O
- Network I/O
- Child processes
- Multiple event loop phases
- Web-compatible timer clamping (4ms nesting)

## Risks & Mitigations

**GC Leaks**
- Risk: Forgetting to unprotect JS values
- Mitigation: Assert in deinit that all timers unprotected; clear ownership rules

**Re-entrancy**
- Risk: Timer callback schedules/cancels timers while iterating heap
- Mitigation: Use pending_ready list; modifications only affect heap, not current batch

**Time Overflow**
- Risk: Large delay values overflow u64 nanoseconds
- Mitigation: Saturating arithmetic for ms→ns conversion

**Driver Re-arm**
- Risk: Forgetting to re-arm after heap changes
- Mitigation: Always call armDriver() after schedule/cancel/fire operations

## Effort Estimate
- Module scaffolding: 2-3 hours
- Heap + driver timer logic: 4-6 hours
- JS bindings: 2-3 hours
- Testing + debugging: 2-4 hours
- **Total: 1-2 days**
