# Plan 006: Remove Trailing "undefined" from Script Execution

## Problem
The runtime currently prints "undefined" after script execution, mimicking browser console behavior. This is appropriate for a REPL but annoying for script execution.

**Current behavior:**
```
zig build run -- run examples/hello.js
Hello from zap!
undefined
```

**Desired behavior:**
```
zig build run -- run examples/hello.js
Hello from zap!
```

## Analysis
- Node.js, Deno, and Bun don't print the last expression value when running scripts
- They DO print it in REPL mode for interactive use
- We're likely printing the return value of the entire script execution unconditionally

## Implementation Plan

### Phase 1: Locate the Print Statement (Investigation)
Search for where the final value is printed:
- `std.debug.print` calls with result/value formatting
- `std.log.*` calls
- Custom `printValue`, `toString`, or similar functions
- Check likely files: `src/main.zig`, `src/cli.zig`, `src/runtime.zig`, `src/vm.zig`

**Verification test:**
- Script with `1+1;` → should currently print "2"
- Script with `console.log('x')` → should currently print "x\nundefined"

### Phase 2: Add Execution Mode Flag
Introduce a simple flag to distinguish script vs REPL execution:
- Option A: `bool print_last_value` (simple)
- Option B: `enum ExecutionMode { script, repl }` (future-proof)

**Implementation:**
- Pass flag from CLI entrypoint (`main.zig`/`cli.zig`)
- For `zap run <file>` → set `print_last_value = false`
- For future `zap repl` → set `print_last_value = true`

### Phase 3: Guard the Print
Wrap the final value print statement:
```zig
if (print_last_value) {
    // existing print code
}
```

If the print is deep in the VM/interpreter, plumb the flag through function parameters.

### Phase 4: Verification
Test cases:
1. `examples/hello.js` with `console.log("Hello from zap!")` → prints only "Hello from zap!"
2. Script with just `1+1` → no output in script mode
3. Future REPL: `1+1` → prints "2", `console.log("x")` → prints "x\nundefined"

## Future Enhancements (Not in Scope)
- `-p`/`--print-last` flag for explicit eval mode (like Node's `-p`)
- Auto-detect TTY for interactive mode
- Top-level await support in REPL
- Rich object preview/formatting

## Estimated Effort
- Small: ≤1h if print is in main/cli
- Medium: 1-3h if refactoring needed to thread flag through VM

## Risks & Mitigations
- **Risk:** Breaking console.log output
  - **Mitigation:** Only guard the final result print, not console.log implementation
- **Risk:** Breaking error reporting
  - **Mitigation:** Keep exception/error printing unchanged
- **Risk:** Future REPL needs
  - **Mitigation:** Use a flag/enum structure that's easy to extend

## Success Criteria
✅ `examples/hello.js` produces only user output (no "undefined")  
✅ Scripts with only expressions (no console.log) produce no output  
✅ Error messages still print correctly  
✅ Code is ready to add REPL mode later
