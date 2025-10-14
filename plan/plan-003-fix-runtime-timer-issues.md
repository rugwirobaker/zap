# Plan 003: Fix Runtime Timer Critical Issues

## Overview
Fix three critical bugs in the timer runtime that cause test hangs and potential memory corruption.

## Problems Identified

### 1. Unit Conversion Bug
- `armDriver()` computes `delay_ns` in nanoseconds but passes it to `xev.Timer.run()` expecting milliseconds
- Causes "setTimeout fires callback once" test to hang
- **Solution**: Convert ns → ms using ceiling division before calling run()

### 2. Unsafe Completion Zeroing
- Code does `self.driver_completion = .{}` while timer may still be in-flight
- Can corrupt completion struct and cause undefined behavior
- **Solution**: Only reset completion in the timer callback after operation completes

### 3. Improper Re-arming Logic
- Currently re-arms by zeroing completion when earlier timer arrives
- Should use proper cancellation and defer re-arming until current operation completes
- **Solution**: Cancel properly and wait for callback before re-arming

## Implementation Steps

### Step 1: Add Helper Functions and State
- Add `driver_cancelling: bool = false` field to Runtime struct
- Add time conversion helper: `fn nsToMsCeil(ns: u64) u64`
- Add safe cancellation helper: `fn cancelDriver(self: *Runtime) void`

### Step 2: Fix Unit Conversion in armDriver()
- Compute `delay_ns` as before
- If `delay_ns == 0`, return without arming (let run() loop drain)
- Otherwise convert: `delay_ms = nsToMsCeil(delay_ns)`
- Pass `delay_ms` to `xev.Timer.run()`

### Step 3: Remove Unsafe Completion Resets
- Remove all `self.driver_completion = .{}` except in timer callback
- Places to fix:
  - `armDriver()` re-arm path
  - `cancelTimer()` disarm path
  - Empty queue disarm in `armDriver()`

### Step 4: Implement Proper Re-arming Logic
In `armDriver()`:
- If no timers: cancel driver if armed/cancelling, return null
- If armed:
  - If new timer is later/same: keep current arm
  - If new timer is earlier: cancel driver, store target time, return (callback will re-arm)
- If not armed and not cancelling: arm driver with converted milliseconds

### Step 5: Implement Timer Callback
Create `onDriver()` callback that:
- Sets `driver_armed = false` and `driver_cancelling = false`
- Safely resets completion: `self.driver_completion = .{}`
- Drains due timers with `fireDue()`
- Re-arms for next timer with `armDriver()`

### Step 6: Update Cleanup Paths
- In `stop()`: call `cancelDriver()` to unblock run()
- In `deinit()`: ensure driver is canceled if armed/cancelling
- In `cancelTimer()`: use `cancelDriver()` when last timer removed

## Expected Outcomes
- "setTimeout fires callback once" test passes
- No undefined behavior from completion corruption
- Earlier timers properly preempt later ones
- All GC protections properly cleaned up

## Testing Strategy
Run existing tests in order:
1. `setTimeout fires callback once` - should no longer hang
2. `clearTimeout cancels pending timer` - verify cancellation works
3. `setInterval fires repeatedly` - verify re-arming logic
4. All other tests should continue passing
