# TCP Integration Test Suite

Comprehensive adversarial test suite for the Zap TCP module (`src/sys/tcp.zig`).

## Overview

This test suite contains 40+ integration tests that exercise the TCP API through realistic JavaScript scenarios. Tests are designed to be adversarial, exploring edge cases, error conditions, and race conditions that could cause failures.

## Test Categories

### Server Lifecycle (Tests 1-9)
- Basic server creation and property verification
- Server stop with and without active connections
- Server unref behavior
- Port binding conflicts
- Invalid port/hostname validation
- Missing handler validation

### Client Connection (Tests 10-15)
- Successful connection with Promise resolution
- Connection timeout handling
- Connection refused errors
- Multiple concurrent clients
- Invalid address validation

### I/O - Write Operations (Tests 16-22)
- String write with byte count verification
- ArrayBuffer writes
- Multiple sequential writes (ordering)
- Large data writes (>64KB buffer size)
- Empty string edge case
- Invalid argument validation
- Write after connection close

### I/O - Read Operations (Tests 23-27)
- Data handler ArrayBuffer verification
- Multiple chunk reads
- EOF/close detection
- Error handling
- Zero-length read handling

### Bidirectional Communication (Tests 28-31)
- Echo server pattern
- Concurrent bidirectional writes
- Request-response pattern
- Independent multi-connection state

### Advanced Edge Cases (Tests 32-40)
- Connection.data property get/set
- Rapid connect/disconnect stress test
- Write burst (many rapid writes)
- Close during active write
- Double close detection
- Server double stop
- Handler exception handling
- Connection after server.stop()
- Missing socket config validation

## Running Tests

### Run All Tests
```bash
./run_all_tests.sh
```

### Run Individual Test
```bash
zap run test_server_basic_listen.js
zap run test_echo_server.js
```

### Build Zap First
```bash
cd /home/rugwiro/zap
zig build
```

## Test Design Principles

1. **Self-contained**: Each test can run independently
2. **Deterministic**: Tests use timeouts to coordinate async operations
3. **Clear output**: Pass/fail clearly indicated with ✓/✗ markers
4. **Port isolation**: Each test uses unique port (13001-13040) to avoid conflicts
5. **Cleanup**: Tests close connections and stop servers before exit
6. **Adversarial**: Tests explore error paths, invalid inputs, and race conditions

## Expected Behavior

### Known Limitations (Phase 5.1 TODOs)
- Server `stop()` doesn't immediately cancel accept operations (event loop cooperation needed)
- Connection cleanup on close is deferred to event loop stop
- Explicit socket close/shutdown operations are partial

### GC Safety
All tests verify that:
- No protected value leaks (runtime.protected_count == 0 after cleanup)
- Handlers are properly protected during async operations
- Connection objects remain valid during I/O

## Test Output Format

Each test prints:
- Test name and description
- Intermediate progress messages (prefixed with "  ")
- Final result: `✓ PASSED` or `✗ FAILED` with reason

Example:
```
Test 28: Echo Server
  Client: Sending 'hello'
  Server: Echoing: hello
  Client: Received echo: hello
✓ PASSED: Echo server works correctly
```

## Adding New Tests

1. Create `test_<name>.js` in this directory
2. Use unique port number (next available: 13041+)
3. Follow naming convention: `test_<category>_<description>.js`
4. Include clear pass/fail output with ✓/✗
5. Clean up resources (close connections, stop servers)
6. Add test number and description to this README

## Common Test Patterns

### Basic Server Test
```javascript
const server = Zap.listen({
  hostname: "127.0.0.1",
  port: 13000,
  socket: {
    data(connection, buffer) {
      // Handle data
    }
  }
});

// ... test logic ...

server.stop(); // Cleanup
```

### Client Connection Test
```javascript
Zap.connect({
  hostname: "127.0.0.1",
  port: 13000,
  socket: {
    data(connection, buffer) {},
    open(connection) {
      // Connection established
    }
  }
}).then((conn) => {
  // Promise resolved
}).catch((err) => {
  // Connection failed
});
```

### Echo Pattern
```javascript
// Server echoes data back
socket: {
  data(connection, buffer) {
    connection.write(buffer); // Echo
  }
}

// Client verifies echo
socket: {
  data(connection, buffer) {
    const decoder = new TextDecoder();
    const msg = decoder.decode(buffer);
    // Verify msg matches what was sent
  }
}
```

## Debugging Failed Tests

1. Run individual test to see full output:
   ```bash
   zap run test_<name>.js
   ```

2. Check for exceptions in runtime:
   ```bash
   zap run test_<name>.js 2>&1 | grep -i error
   ```

3. Verify GC protection counts (should be 0):
   - Runtime tracks protected_count internally
   - Assertion fires on deinit if leak detected

4. Add debug output:
   ```javascript
   console.log("Debug:", JSON.stringify(value));
   ```

## Contributing

When adding tests:
- Focus on edge cases and error conditions
- Test one behavior per file
- Use descriptive test names
- Document expected vs actual behavior
- Consider timing/race conditions
- Verify no memory leaks (GC protection)
