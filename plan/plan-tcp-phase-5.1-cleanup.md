# Phase 5.1: TCP Completion Cancellation and Proper Cleanup

## Overview

The current TCP implementation (Phase 1-5) provides full functionality for servers and clients but lacks proper cleanup mechanisms due to libxev's limited completion cancellation API. This phase will implement graceful shutdown and resource cleanup.

## Current Limitations

### 1. Accept Loop Cannot Be Fully Stopped
**Issue**: `server.stop()` sets `active=false` flag but cannot cancel the pending accept completion.

**Current Behavior**:
- Accept callback checks `active` flag and returns `.disarm` when stopped
- Event loop continues running because accept completion is still armed
- Tests hang unless they maintain active connections or use workarounds

**Impact**:
- Server cannot be cleanly shut down
- Event loop won't exit even with `unref()`
- Tests require timeouts or staying alive with timers

### 2. Read Loop Cannot Be Cancelled
**Issue**: `connection.close()` or `server.stop(true)` cannot cancel pending read completions.

**Current Behavior**:
- Read operations continue until they complete naturally (data or EOF)
- Setting `reading=false` flag prevents re-arming but doesn't cancel
- Connection cleanup is deferred

**Impact**:
- Connections can't be forcibly closed
- Resources linger until natural EOF
- Graceful shutdown is slow

### 3. No Explicit Socket Close
**Issue**: TCP sockets are not explicitly closed, relying on libxev cleanup at loop stop.

**Current Behavior**:
- Comment: "TCP socket cleanup is handled by libxev when event loop stops"
- Sockets remain open until process exit or loop shutdown
- No way to free OS resources proactively

**Impact**:
- File descriptor exhaustion in long-running servers with many connections
- Port remains bound until process exit
- Cannot quickly recycle ports in tests

## Phase 5.1 Requirements

### 1. Completion Cancellation API

**Investigate libxev cancellation**:
```zig
// Check if libxev provides:
xev.Completion.cancel()
// or
xev.TCP.cancel_accept()
xev.TCP.cancel_read()
```

**If libxev doesn't provide**:
- File upstream feature request
- Implement wrapper that tracks completions and marks them cancelled
- Modify callbacks to check cancellation flag and return `.disarm`

### 2. Server Shutdown Flow

**Implement `server.close([callback])`** (Node.js compatible):
```zig
pub fn server_close_callback(...) {
    // 1. Set active=false (already done)
    // 2. Cancel accept completion
    server_ctx.tcp.cancel_accept(&server_ctx.accept_completion);

    // 3. Optionally close active connections
    if (close_connections) {
        for (server_ctx.active_connections.items) |conn| {
            connection_force_close(conn);
        }
    }

    // 4. Store callback for later invocation
    server_ctx.close_callback = callback;

    // 5. Check if all connections closed, invoke callback
    if (server_ctx.active_connections.items.len == 0) {
        invoke_close_callback(server_ctx);
    }
}
```

**Track server state**:
```zig
pub const ServerContext = struct {
    // ...
    close_callback: ?c.JSObjectRef = null, // GC-protected
    closing: bool = false,
};
```

### 3. Connection Shutdown Flow

**Enhance `connection.close()`**:
```zig
pub fn connection_close_callback(...) {
    if (conn_ctx.closed) return;

    // 1. Cancel pending read
    conn_ctx.tcp.cancel_read(&conn_ctx.read_completion);

    // 2. Shutdown write side (already done via shutdown())
    if (!conn_ctx.closing) {
        conn_ctx.closing = true;
        conn_ctx.tcp.shutdown(...);
    }

    // 3. Close socket
    conn_ctx.tcp.close();
    conn_ctx.closed = true;

    // 4. Notify server if this is last connection closing
    if (conn_ctx.server_ctx) |server| {
        check_server_close_complete(server);
    }
}
```

### 4. Explicit Socket Close

**Add `xev.TCP.close()` calls**:
```zig
// In shutdown_callback after shutdown completes:
conn_ctx.tcp.close();

// In server cleanup:
server_ctx.tcp.close();
```

**Handle close errors**:
- Log errors but don't crash
- Ensure cleanup continues even if close fails

### 5. Graceful Shutdown Helper

**Implement helper for clean shutdown**:
```zig
fn check_server_close_complete(server_ctx: *ServerContext) void {
    if (!server_ctx.closing) return;

    // Check all connections closed
    if (server_ctx.active_connections.items.len > 0) return;

    // Close server socket
    server_ctx.tcp.close();

    // Invoke close callback if provided
    if (server_ctx.close_callback) |callback| {
        const args = [_]c.JSValueRef{};
        var exception: c.JSValueRef = null;
        _ = c.JSObjectCallAsFunction(
            server_ctx.runtime.engine.ctx,
            callback,
            null,
            0,
            &args,
            &exception
        );

        // Unprotect callback
        c.JSValueUnprotect(server_ctx.runtime.engine.ctx, callback);
        server_ctx.runtime.protected_count -= 1;
        server_ctx.close_callback = null;
    }

    // Decrement ref count if still referenced
    if (server_ctx.referenced) {
        server_ctx.runtime.active_tcp_handles -= 1;
        server_ctx.referenced = false;
    }
}
```

## Implementation Steps

### Step 1: Research libxev APIs
- [ ] Read libxev source for cancellation APIs
- [ ] Check libxev issue tracker for planned features
- [ ] Document available mechanisms

### Step 2: Implement Cancellation Wrapper (if needed)
- [ ] Add cancellation flags to completions
- [ ] Modify callbacks to check flags
- [ ] Implement cancel functions

### Step 3: Add Socket Close Calls
- [ ] Add `tcp.close()` to connection cleanup
- [ ] Add `tcp.close()` to server cleanup
- [ ] Handle close errors gracefully

### Step 4: Implement `server.close(callback)`
- [ ] Add close_callback field to ServerContext
- [ ] Implement server_close_callback
- [ ] Add check_server_close_complete helper
- [ ] Update connection cleanup to notify server

### Step 5: Update Connection Close
- [ ] Cancel read completion in connection_close
- [ ] Ensure socket is closed explicitly
- [ ] Notify server of connection closure

### Step 6: Testing
- [ ] Test server.close() with no connections
- [ ] Test server.close() with active connections
- [ ] Test server.close(callback) callback invocation
- [ ] Test connection.close() cancels reads
- [ ] Test graceful shutdown in all scenarios
- [ ] Verify no file descriptor leaks

### Step 7: Documentation
- [ ] Update API docs for server.close()
- [ ] Document shutdown semantics
- [ ] Add examples of graceful shutdown
- [ ] Update CLAUDE.md with completion status

## Testing Workarounds (Until Phase 5.1)

### For Current Tests

**Option 1: Keep event loop alive with timers**:
```javascript
// Keep loop running briefly then exit
setTimeout(() => {
  server.stop();
  setTimeout(() => {}, 100); // Keep alive briefly
}, 100);
```

**Option 2: Use `unref()` and maintain a connection**:
```javascript
const server = Zap.listen({...});
server.unref(); // Allow exit when no other handles

// Make a client connection to test, then close
const conn = await Zap.connect({...});
conn.close();
// Loop exits naturally when conn closes
```

**Option 3: Accept incomplete cleanup**:
```javascript
// Just test functionality, let process exit cleanup
const server = Zap.listen({...});
// Test properties, methods
// Process exit will clean up
```

## Success Criteria

Phase 5.1 is complete when:
- [ ] `server.stop()` allows event loop to exit immediately
- [ ] `server.close(callback)` waits for connections and invokes callback
- [ ] `connection.close()` immediately closes socket and cancels I/O
- [ ] No file descriptors leak in long-running tests
- [ ] All TCP tests pass without timeouts or workarounds
- [ ] Graceful shutdown completes in <100ms
- [ ] Can bind same port immediately after server.close()

## References

- libxev completion API: `~/.cache/zig/p/libxev-*/src/completion.zig`
- Node.js server.close(): https://nodejs.org/api/net.html#serverclosecallback
- Current TCP implementation: `src/sys/tcp.zig`
- Related issue: Phase 5.1 TODOs in tcp.zig comments
