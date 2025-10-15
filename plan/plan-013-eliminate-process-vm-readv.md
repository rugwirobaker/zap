# Plan 002: Eliminate process_vm_readv Syscalls

## Problem
Despite fast-path optimizations for console.log primitives, we still see 459-882 `process_vm_readv` syscalls in strace. These are not from string conversions but from JavaScriptCore's built-in sampling profiler thread that periodically reads thread stacks.

## Root Cause
JSC's Linux sampling profiler uses `process_vm_readv` to read thread stacks without ptrace overhead. The profiler runs continuously in a background thread, causing syscalls even when console.log uses fast paths.

## Solution Strategy

### Phase 1: Disable Sampling Profiler (Immediate - eliminates all process_vm_readv)
1. Set environment variables before any JSC context creation:
   - `JSC_useSamplingProfiler=0`
   - `JSC_enableProfiler=0`
2. Alternative: Build JSC with `-DENABLE_SAMPLING_PROFILER=OFF` if env vars don't work

### Phase 2: Complete Fast Path Coverage (Avoids slow ToString)
Extend `Engine.write_value` to never call `JSValueToStringCopy` except for actual JS strings:

1. **Strings**: Add fast path with `JSValueIsString` check
2. **Objects/Arrays/Functions**: Print minimal summaries without user code:
   - Objects: `[object Object]`
   - Arrays: `[Array]`
   - Functions: `[Function name]`
3. **BigInt/Symbol**: Add dedicated fast paths or minimal summaries

### Phase 3: Micro-optimizations
1. Use stack buffer (512-2048 bytes) for small strings
2. Skip `JSStringGetMaximumUTF8CStringSize` for stack buffer path
3. Only heap allocate for large strings

## Benefits
- Eliminates all `process_vm_readv` syscalls (like Bun)
- Prevents arbitrary user code execution in console.log (no toString/getters)
- Faster console.log with no JSC string conversions for non-strings
- More predictable, deterministic logging behavior

## Trade-offs
- Lose JSC's built-in sampling profiler
- Can re-enable via flag for development/profiling when needed
- Object inspection less detailed than Node/Bun (can enhance later)

## Verification
Run strace after each phase:
```bash
strace -c ./zig-out/bin/zap examples/literals.js 2>&1 | grep process_vm_readv
strace -c ./zig-out/bin/zap examples/numbers.js 2>&1 | grep process_vm_readv
```

Expected: Zero or near-zero `process_vm_readv` calls after Phase 1.
