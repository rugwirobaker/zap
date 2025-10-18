# TCP Sockets Design for Zap

## 1. Architecture Overview

**Goal:** Implement Bun-compatible TCP API using libxev primitives with JavaScriptCore bindings.

**Key Principles:**
- **Shared handlers pattern**: One set of handlers per server (not per connection) for reduced GC pressure
- **libxev completion/callback model**: Each async operation has a context struct with completion
- **GC safety**: Protect all JS callbacks and user data from garbage collection
- **Zero-copy reads**: Transfer buffers to JS via ArrayBuffer ownership
- **Centralized I/O**: All libxev operations submitted through Runtime methods

## 2. Core Data Structures

### 2.1 ServerContext

Represents a listening TCP server created by `Zap.listen()`.

```zig
pub const ServerContext = struct {
    runtime: *Runtime,
    tcp: xev.TCP,                    // Listening socket (bound + listening)
    accept_completion: xev.Completion = .{},  // Reused via .rearm for accept loop
    bound_address: std.net.Address,  // Bound address (for server.hostname/port properties)

    // JavaScript handlers (all GC-protected)
    // These serve as a template, shared by all connections accepted by this server
    handler_data: c.JSObjectRef,     // Required: data(connection, data)
    handler_open: ?c.JSObjectRef,    // Optional: open(connection)
    handler_close: ?c.JSObjectRef,   // Optional: close(connection)
    handler_drain: ?c.JSObjectRef,   // Optional: drain(connection)
    handler_error: ?c.JSObjectRef,   // Optional: error(connection, error)

    // Server state
    active: bool,                    // Server is actively accepting connections
    referenced: bool = true,         // If true, contributes to runtime ref_count (default: true)
    active_connections: std.ArrayList(*ConnectionContext) = .{},

    pub fn deinit(self: *ServerContext) void {
        const allocator = self.runtime.allocator;

        // Stop accepting new connections if active
        // Unprotect all handlers from GC
        // Close listening socket (if still open)
        // Close all active connections
        self.active_connections.deinit(allocator);
        // Free self
    }
};
```

### 2.2 ConnectionContext

Represents an active TCP connection (from `accept()` or `connect()`).

```zig
pub const ConnectionContext = struct {
    runtime: *Runtime,
    tcp: xev.TCP,                    // Connected socket
    js_object: c.JSObjectRef,        // JS Connection object wrapping this context (GC-protected)

    // JavaScript handlers (all GC-protected, copied from server or provided directly)
    handler_data: c.JSObjectRef,     // Required: data(connection, data)
    handler_open: ?c.JSObjectRef,    // Optional: open(connection)
    handler_close: ?c.JSObjectRef,   // Optional: close(connection)
    handler_drain: ?c.JSObjectRef,   // Optional: drain(connection)
    handler_error: ?c.JSObjectRef,   // Optional: error(connection, error)

    // Client-only handlers (only for connections from Zap.connect)
    handler_connect_error: ?c.JSObjectRef,  // Optional: connectError(connection, error)
    handler_end: ?c.JSObjectRef,            // Optional: end(connection)
    handler_timeout: ?c.JSObjectRef,        // Optional: timeout(connection)

    // User data (socket.data property, accessible from JS)
    user_data: c.JSValueRef,         // GC-protected, mutable from JS (initialized to undefined)

    // Connection state
    is_client: bool,                 // true = from connect(), false = from accept()
    server_ctx: ?*ServerContext,     // Parent server (null if client connection)

    // I/O state
    read_buffer: []u8,               // Heap-allocated 64KB buffer, reused for all reads
    read_completion: xev.Completion = .{},  // Reused via .rearm for read loop
    write_queue: xev.WriteQueue = .{},      // Per-connection queue for ordered writes
    reading: bool = false,           // Read operation is active
    closing: bool = false,           // Shutdown has been initiated
    closed: bool = false,            // Connection is fully closed

    pub fn deinit(self: *ConnectionContext) void {
        const allocator = self.runtime.allocator;

        // Stop read loop if active
        // Unprotect js_object from GC
        // Unprotect all handlers (data, open, close, drain, error, etc.) from GC
        // Unprotect user_data from GC
        // Close socket if not already closed
        allocator.free(self.read_buffer);  // Free 64KB read buffer
        // Remove from server's active_connections list (if server connection)
        // Free self
    }
};
```

### 2.3 Operation Contexts

Each async operation needs a completion and userdata. Here's how we structure them:

```zig
// ============================================================================
// Accept operation (embedded completion, ServerContext is userdata)
// ============================================================================
// Completion: ServerContext.accept_completion (reused via .rearm)
// Userdata:   *ServerContext (passed directly to libxev)
//
// Flow:
//   server.tcp.accept(&loop, &server.accept_completion, ServerContext, server, accept_callback)
//   - Callback receives: ud: ?*ServerContext
//   - On success: create ConnectionContext, return .rearm to continue accepting
//   - On error: log error, return .rearm to continue accepting


// ============================================================================
// Connect operation (temporary context, freed after Promise resolves/rejects)
// ============================================================================
pub const ConnectContext = struct {
    connection_ctx: *ConnectionContext,  // The connection being established
    completion: xev.Completion = .{},    // One-shot completion
    promise_resolve: c.JSObjectRef,      // GC-protected
    promise_reject: c.JSObjectRef,       // GC-protected
};
//
// Lifecycle:
//   1. Allocate: conn_ctx = create ConnectionContext
//   2. Allocate: connect_ctx = create ConnectContext{ .connection_ctx = conn_ctx, ... }
//   3. Protect promise resolve/reject from GC
//   4. tcp.connect(&loop, &connect_ctx.completion, addr, ConnectContext, connect_ctx, callback)
//   5. Callback: resolve/reject promise, unprotect, destroy connect_ctx
//   6. ConnectionContext survives (freed when connection closes)


// ============================================================================
// Read operation (embedded completion, ConnectionContext is userdata)
// ============================================================================
// Completion: ConnectionContext.read_completion (reused via .rearm)
// Userdata:   *ConnectionContext (passed directly to libxev)
//
// Flow:
//   conn.tcp.read(&loop, &conn.read_completion, .{ .slice = &conn.read_buffer },
//                 ConnectionContext, conn, read_callback)
//   - Callback receives: ud: ?*ConnectionContext
//   - On data: invoke handler_data(js_object, ArrayBuffer), return .rearm
//   - On EOF: invoke handler_close/handler_end, cleanup, return .disarm


// ============================================================================
// Write operation (uses xev.WriteRequest, custom userdata per write)
// ============================================================================
pub const WriteContext = struct {
    connection_ctx: *ConnectionContext,  // Owner connection
    data: []u8,                          // Owned write buffer (freed on completion)
};
//
// Lifecycle:
//   1. Allocate write buffer (copy from JS)
//   2. Allocate WriteContext: write_ctx = create WriteContext{ .connection_ctx = conn, .data = buffer }
//   3. Allocate xev.WriteRequest: write_req = create xev.WriteRequest
//   4. conn.tcp.queueWrite(&loop, &conn.write_queue, write_req, .{ .slice = buffer },
//                          WriteContext, write_ctx, write_callback)
//      - WriteRequest.userdata = write_ctx (libxev stores this)
//   5. Callback: free write_ctx.data, destroy write_ctx, destroy write_req
//
// Note: WriteRequest contains the completion, we don't allocate one separately


// ============================================================================
// Close operation (one-shot, embedded or temporary completion)
// ============================================================================
// Option A: Embed in ConnectionContext (if we want async close)
//   conn.close_completion: xev.Completion = .{}
//   Userdata: *ConnectionContext
//
// Option B: Stack-allocated in deinit (synchronous close acceptable)
//   var close_completion: xev.Completion = .{}
//   conn.tcp.close(&loop, &close_completion, ConnectionContext, conn, close_callback)
//
// Decision: Use Option B (simpler, close is usually final operation)


// ============================================================================
// Shutdown operation (one-shot, stack or heap allocated)
// ============================================================================
// For graceful shutdown (write-side only), can be stack-allocated:
//   var shutdown_completion: xev.Completion = .{}
//   conn.tcp.shutdown(&loop, &shutdown_completion, ConnectionContext, conn, shutdown_callback)
//
// Userdata: *ConnectionContext
```

## 3. JavaScript API Surface

### 3.1 Server API

```javascript
// Create server
const server = Zap.listen({
  hostname: "localhost",  // Required
  port: 8080,            // Required
  socket: {              // Required
    data(connection, data) {      // Required - ArrayBuffer
      console.log('received', data.byteLength, 'bytes');
    },
    open(connection) {            // Optional - new connection accepted
      connection.data = { id: Math.random() };
    },
    close(connection) {},         // Optional - connection closed
    drain(connection) {},         // Optional - socket writable again
    error(connection, error) {},  // Optional - error on connection
  },
});

// Server methods
server.stop(closeActiveConnections?: boolean);  // Stop accepting
server.unref();  // Don't keep process alive

// Server properties (read-only)
server.port      // Bound port number
server.hostname  // Bound hostname
```

### 3.2 Client API

```javascript
// Connect to server (returns Promise<Connection>)
const connection = await Zap.connect({
  hostname: "localhost",  // Required
  port: 8080,            // Required
  socket: {              // Required
    data(connection, data) {           // Required
      console.log('received', data);
    },
    open(connection) {},               // Optional - connection established
    close(connection) {},              // Optional - connection closed
    drain(connection) {},              // Optional - socket writable
    error(connection, error) {},       // Optional - error

    // Client-only handlers
    connectError(connection, error) {},  // Connection failed
    end(connection) {},                  // Server closed connection
    timeout(connection) {},              // Connection timeout
  },
  timeout?: 30000,  // Optional timeout in ms
});
```

### 3.3 Connection API

```javascript
// Both server-side and client-side connections have:

// Write data (returns bytes written - always full buffer length)
// Uses queueWrite() internally, so writes are guaranteed to complete fully
// Handles partial writes and backpressure automatically
const n = connection.write(data);  // data: string | ArrayBuffer | Uint8Array
// Returns: number (full length of data written, blocks until complete)

// User context (mutable, defaults to undefined)
connection.data = { userId: 123 };

// Reload handlers (hot reload support - future)
connection.reload({ data(connection, data) { ... } });
```

## 4. libxev Integration

### 4.0 API Fundamentals

**Critical Implementation Details:**

1. **Socket Blocking Mode (Backend-Specific)**:
   - **io_uring**: Uses **BLOCKING** sockets (no SOCK.NONBLOCK flag)
   - **epoll/kqueue/iocp**: Uses **NON-BLOCKING** sockets (SOCK.NONBLOCK set)
   - libxev handles this automatically in `TCP.init()`

2. **Completion Reuse**:
   - Completions can be reused via `.rearm` callback return
   - Accept loop: callback returns `.rearm` to keep accepting
   - Read loop: callback returns `.rearm` to keep reading
   - Write/connect: usually `.disarm` (one-shot operations)

3. **Error Types** (from io_uring backend):
   - `AcceptError`: `Canceled`, `Again`, `Unexpected`
   - `ConnectError`: `Canceled`, `Unexpected`, `ConnectionRefused`
   - `ReadError`: `EOF`, `Canceled`, `Unexpected`
   - `WriteError`: `Canceled`, `BrokenPipe`, `ConnectionResetByPeer`, `Unexpected`
   - `ShutdownError`: `Canceled`, `Unexpected`
   - `CloseError`: Always succeeds (may return error on some backends)

4. **Partial Writes**:
   - `TCP.write()` can write fewer bytes than requested
   - Callback receives `WriteError!usize` (bytes actually written)
   - For guaranteed full writes, use `TCP.queueWrite()` which handles retries automatically

5. **bind() Auto-Configuration**:
   - Automatically sets `SO_REUSEADDR` to `1`
   - This is hardcoded in libxev's TCP.bind()

6. **shutdown() Semantics**:
   - `TCP.shutdown()` only shuts down the **write side** (.send)
   - Read side remains open to receive remaining data
   - Hardcoded in libxev (`.how = .send`)

### 4.1 Server Lifecycle

**Actual API Signatures:**

```zig
// 1. Initialize TCP socket (creates file descriptor)
const server = try xev.TCP.init(address);
// - address: std.net.Address (only .family is used for socket())
// - Creates socket with SOCK.STREAM
// - Sets SOCK.CLOEXEC
// - Sets SOCK.NONBLOCK (except on io_uring)
// - Returns TCP{ .fd = socket_fd }

// 2. Bind to address
try server.bind(address);
// - Automatically calls setsockopt(SO_REUSEADDR, 1)
// - Calls posix.bind(fd, &addr.any, addr.getOsSockLen())

// 3. Start listening
try server.listen(backlog);
// - backlog: u31 (max pending connections)
// - Calls posix.listen(fd, backlog)

// 4. Accept connections (async, reusable with .rearm)
server.accept(
    &loop,
    &completion,
    ServerContext,
    &server_ctx,
    accept_callback,
);
// Callback signature:
fn accept_callback(
    ud: ?*ServerContext,
    l: *xev.Loop,
    c: *xev.Completion,
    r: xev.AcceptError!xev.TCP,  // ← New socket directly in result
) xev.CallbackAction {
    const client = r catch |err| {
        // Handle AcceptError (log and rearm)
        return .rearm;  // Keep accepting despite error
    };

    // client is xev.TCP{ .fd = client_fd }
    // Create ConnectionContext, start read loop

    return .rearm;  // ← Continue accepting (recursive)
}
```

**Flow:**

```
Zap.listen()
    ↓
TCP.init(address)        // Create socket (blocking or non-blocking based on backend)
    ↓
TCP.bind(address)        // Bind + auto-set SO_REUSEADDR
    ↓
TCP.listen(128)          // Start listening (backlog=128)
    ↓
[Accept Loop - uses ONE completion with .rearm]
server.accept(&loop, &c_accept, ..., accept_callback)
    ↓
accept_callback()        // libxev fires on new connection
    ↓
Result: AcceptError!TCP (socket is in result, NOT via callback parameter)
    ↓
Create ConnectionContext with client.fd
Call handler_open(connection)
Start read loop
    ↓
return .rearm            // Resubmits accept with SAME completion
```

### 4.2 Client Lifecycle

**Actual API Signatures:**

```zig
// 1. Initialize TCP socket
const client = try xev.TCP.init(address);

// 2. Connect (async, one-shot)
client.connect(
    &loop,
    &completion,
    address,           // ← Target address
    ConnectContext,
    &connect_ctx,
    connect_callback,
);
// Callback signature:
fn connect_callback(
    ud: ?*ConnectContext,
    l: *xev.Loop,
    c: *xev.Completion,
    s: xev.TCP,        // ← Socket (same as self, for convenience)
    r: xev.ConnectError!void,  // ← Success or error
) xev.CallbackAction {
    r catch |err| {
        // Handle ConnectError (ConnectionRefused, etc.)
        // Call handler_connect_error()
        // Reject Promise
        return .disarm;
    };

    // Success: resolve Promise, call handler_open(), start read loop
    return .disarm;  // ← One-shot operation
}
```

**Flow:**

```
Zap.connect()
    ↓
TCP.init(address)        // Create socket
    ↓
client.connect(&loop, &c_connect, target_addr, ..., callback)
    ↓
connect_callback()       // libxev fires on connect/error
    ↓
Result: ConnectError!void (check via r catch)
    ↓
[Success Path]
Call handler_open(connection)
Start read loop (client.read(...))
Resolve Promise with connection
    ↓
[Error Path]
Call handler_connect_error(connection, error)
Reject Promise
Cleanup (unprotect, free)
```

### 4.3 Read Loop (per connection)

**Actual API Signatures:**

```zig
// Read from TCP socket (uses recv() syscall, NOT read())
socket.read(
    &loop,
    &completion,
    .{ .slice = &buffer },  // ReadBuffer (slice or array)
    ConnectionContext,
    &conn_ctx,
    read_callback,
);
// Callback signature:
fn read_callback(
    ud: ?*ConnectionContext,
    l: *xev.Loop,
    c: *xev.Completion,
    s: xev.TCP,             // ← Socket
    buf: xev.ReadBuffer,    // ← Buffer that was read into
    r: xev.ReadError!usize, // ← Bytes read or error
) xev.CallbackAction {
    const n = r catch |err| switch (err) {
        error.EOF => {
            // Connection closed by peer
            // Call handler_close() or handler_end()
            return .disarm;
        },
        error.Canceled => {
            // Operation was canceled
            return .disarm;
        },
        else => {
            // Other errors (log, call handler_error())
            return .disarm;
        },
    };

    // n = bytes read (> 0)
    const data = buf.slice[0..n];  // Actual data
    // Create JS ArrayBuffer from data
    // Call handler_data(connection, arrayBuffer)

    return .rearm;  // ← Continue reading (recursive)
}
```

**Important Notes:**

- **recv() vs read()**: libxev TCP uses `recv()` (`.read = .recv` in stream options), not `read()`
- **EOF Handling**: `ReadError.EOF` means peer closed connection (not an error, handle gracefully)
- **Rearm for Loop**: Return `.rearm` to automatically resubmit read with same buffer/completion
- **Buffer Reuse**: Same buffer is reused on `.rearm` (must be stable across callbacks)

**Flow:**

```
[Read Loop - continuous, ONE completion with .rearm]
socket.read(&loop, &c_read, .{ .slice = &buffer }, ..., callback)
    ↓
read_callback()          // libxev fires on data/EOF
    ↓
Result: ReadError!usize (bytes read, or EOF/error)
    ↓
[Data received: n > 0]
Extract slice: buffer[0..n]
Create ArrayBuffer (zero-copy via JSValueMakeArrayBufferWithDeallocator)
Call handler_data(connection, arrayBuffer)
    ↓
return .rearm            // Resubmits read with SAME completion and buffer
    ↓
[EOF/Error]
Call handler_close() or handler_error()
Cleanup connection (unprotect, free, close socket)
return .disarm
```

### 4.4 Write Operation

**Actual API Signatures:**

```zig
// Write to TCP socket (uses send() syscall, NOT write())
socket.write(
    &loop,
    &completion,
    .{ .slice = data },     // WriteBuffer (data to send)
    WriteContext,
    &write_ctx,
    write_callback,
);
// Callback signature:
fn write_callback(
    ud: ?*WriteContext,
    l: *xev.Loop,
    c: *xev.Completion,
    s: xev.TCP,              // ← Socket
    buf: xev.WriteBuffer,    // ← Original buffer
    r: xev.WriteError!usize, // ← Bytes written or error
) xev.CallbackAction {
    const n = r catch |err| switch (err) {
        error.BrokenPipe => {
            // Peer closed connection during write
            return .disarm;
        },
        error.ConnectionResetByPeer => {
            // Connection reset
            return .disarm;
        },
        else => {
            // Other errors
            return .disarm;
        },
    };

    // n = bytes written (may be < buf.slice.len for partial writes!)
    // Free write buffer
    // If write_pending flag was set, call handler_drain()

    return .disarm;  // ← One-shot operation
}
```

**Partial Writes Problem:**

libxev's basic `TCP.write()` can return **partial writes** (`n < buf.len`). You must handle this yourself by:
1. Detecting partial write: `n < original_len`
2. Resubmitting remainder: `write(&loop, &c, .{ .slice = buf[n..] }, ...)`

**Solution: queueWrite()**

For guaranteed full writes with automatic retry, use `TCP.queueWrite()`:

```zig
var write_queue: xev.WriteQueue = .{};
var write_req: xev.WriteRequest = undefined;

socket.queueWrite(
    &loop,
    &write_queue,       // Queue manages ordering
    &write_req,         // Request wrapper around completion
    .{ .slice = data }, // Full buffer
    WriteContext,
    &write_ctx,
    write_callback,
);
// Callback receives full buffer length on success, even if multiple syscalls needed
// Handles partial writes internally by resubmitting remainder
```

**Flow (using queueWrite for guaranteed full writes):**

```
connection.write(data)  // JS call
    ↓
Allocate write buffer (copy JS data to owned Zig buffer)
    ↓
Allocate WriteContext{ .connection_ctx = conn, .data = buffer }
    ↓
Allocate xev.WriteRequest
    ↓
socket.queueWrite(&loop, &conn.write_queue, write_req, .{ .slice = buffer },
                  WriteContext, write_ctx, write_callback)
    ↓
write_callback()         // libxev fires when FULL write completes
    ↓
Result: WriteError!usize (ALWAYS full buffer length, queueWrite handles partials)
    ↓
Free write buffer (write_ctx.data)
Free WriteContext
Free WriteRequest
    ↓
If drain handler exists AND write_queue is now empty:
  Call handler_drain(connection)  // Signal that backpressure cleared
    ↓
return .disarm
```

### 4.5 Close and Shutdown

**Shutdown (graceful write-side close):**

```zig
socket.shutdown(
    &loop,
    &completion,
    ShutdownContext,
    &ctx,
    shutdown_callback,
);
// Callback signature:
fn shutdown_callback(
    ud: ?*ShutdownContext,
    l: *xev.Loop,
    c: *xev.Completion,
    s: xev.TCP,
    r: xev.ShutdownError!void,
) xev.CallbackAction {
    r catch |err| {
        // Handle shutdown error
        return .disarm;
    };

    // Write side closed, read side still open
    // Can continue reading until EOF
    return .disarm;
}
```

**Close (full socket close):**

```zig
socket.close(
    &loop,
    &completion,
    CloseContext,
    &ctx,
    close_callback,
);
// Callback signature:
fn close_callback(
    ud: ?*CloseContext,
    l: *xev.Loop,
    c: *xev.Completion,
    s: xev.TCP,
    r: xev.CloseError!void,
) xev.CallbackAction {
    r catch |err| {
        // Close errors are rare, usually ignored
        return .disarm;
    };

    // Socket fully closed
    // Safe to free ConnectionContext
    return .disarm;
}
```

### 4.6 Critical Gotchas

1. **Accept result is `AcceptError!TCP`**: The new client socket is in the error union, NOT a separate parameter. Use `const client = r catch |err| ...`.

2. **Partial writes are real**: `TCP.write()` returns bytes written, which may be less than buffer length. Use `queueWrite()` for ordered, complete writes.

3. **Completion lifetime**: Completions must have stable pointers while active. Embed in context structs, don't use stack-local variables that go out of scope.

4. **recv() not read()**: TCP uses `recv()` syscall, which has slightly different semantics (MSG_NOSIGNAL, etc.).

5. **shutdown() is write-only**: `TCP.shutdown()` hardcodes `.how = .send`, only closes write side. Read side stays open until EOF or close().

6. **SO_REUSEADDR is automatic**: `TCP.bind()` always sets this, no need to configure manually.

7. **Buffer ownership**: Read buffers must outlive `.rearm` callbacks. Write buffers must outlive write completion.

8. **EOF is not an error**: `ReadError.EOF` is expected when peer closes, handle gracefully (not via error handler).

9. **Backend socket modes differ**: io_uring uses blocking sockets, others use non-blocking. libxev abstracts this, but be aware for raw fd operations.

## 5. Data Flow Examples

### 5.1 Echo Server

```javascript
Zap.listen({
  hostname: "0.0.0.0",
  port: 8080,
  socket: {
    data(connection, data) {
      connection.write(data);  // Echo back
    },
  },
});
```

**Flow:**
1. Client connects → `accept_callback` → create `ConnectionContext` → start read loop
2. Client sends data → `read_callback` → invoke `data(connection, ArrayBuffer)`
3. Handler calls `write()` → allocate buffer, submit write
4. Write completes → `write_callback` → free buffer
5. Read loop continues → `TCP.read()` resubmitted

### 5.2 HTTP Client (simplified)

```javascript
const conn = await Zap.connect({
  hostname: "example.com",
  port: 80,
  socket: {
    open(connection) {
      connection.write("GET / HTTP/1.0\r\n\r\n");
    },
    data(connection, data) {
      console.log(new TextDecoder().decode(data));
    },
  },
});
```

**Flow:**
1. `Zap.connect()` → `TCP.connect()` → async
2. Connect succeeds → `connect_callback` → invoke `open()`
3. `open()` calls `write()` → submit write
4. Server responds → `read_callback` → invoke `data(connection, ArrayBuffer)`

## 6. Memory Management

### 6.1 GC Protection Strategy

**Per ServerContext:**
- Protect 1-5 handler functions (depending on which are provided)
- Track count: `runtime.protected_count += handler_count`

**Per ConnectionContext:**
- Protect `js_object` (the JS Connection wrapper)
- Protect 1-5 base handlers + 0-3 client handlers (depending on which are provided)
- Protect `user_data` (connection.data, initialized to undefined)
- Track count: `runtime.protected_count += 1 + handler_count + 1` (js_object + handlers + user_data)

**Per ConnectContext (temporary):**
- Protect `promise_resolve`, `promise_reject` (2)
- Unprotect on callback (success or error)
- Track count: `runtime.protected_count += 2` (when allocated), `-= 2` (in callback)

**Cleanup:**
- `ServerContext.deinit()`: unprotect all handlers
- `ConnectionContext.deinit()`: unprotect `js_object`, all handlers, and `user_data`
- Assert `runtime.protected_count == 0` on Runtime.deinit()

### 6.2 Buffer Lifecycle

**Read buffers:**
- Allocated once per connection (64KB)
- Reused for all reads on that connection
- Freed on connection close

**Write buffers:**
- Allocated per write operation
- Ownership: context owns until callback fires
- Freed in `write_callback`

**Data passed to JS:**
- Read: create `ArrayBuffer` with zero-copy (transfer ownership via deallocator)
- Write: copy JS data to owned buffer

### 6.3 Context Lifecycle

```
ServerContext:
  Created: Zap.listen()
  Destroyed: server.stop() + all connections closed

ConnectionContext:
  Created: accept_callback() or Zap.connect()
  Destroyed: close_callback() or error_callback()

Operation contexts (Accept/Read/Write/Close):
  Created: before submission
  Destroyed: in callback (usually stack-allocated or part of parent context)
```

## 7. Runtime Integration

### 7.1 Direct libxev Calls (Different from file.zig)

**Design Decision**: Unlike `src/sys/file.zig` which uses `runtime.submit_file_read()` wrapper methods, TCP will call libxev **directly** to compare approaches.

**Rationale**:
- Simpler code (no intermediate layer)
- Less indirection (easier to follow in debugger)
- Experiment to see if Runtime wrappers are worth the complexity

**Pattern** - All operations in `src/sys/tcp.zig` call libxev directly:

```zig
// Accept loop
fn start_accept(server_ctx: *ServerContext) void {
    server_ctx.tcp.accept(
        &server_ctx.runtime.loop,        // Access loop via runtime
        &server_ctx.accept_completion,   // Embedded completion
        ServerContext,                    // Userdata type
        server_ctx,                       // Userdata pointer
        accept_callback,                  // Callback
    );
}

// Connect
fn start_connect(connect_ctx: *ConnectContext, addr: std.net.Address) void {
    connect_ctx.connection_ctx.tcp.connect(
        &connect_ctx.connection_ctx.runtime.loop,
        &connect_ctx.completion,
        addr,                             // Target address
        ConnectContext,
        connect_ctx,
        connect_callback,
    );
}

// Read loop
fn start_read(conn_ctx: *ConnectionContext) void {
    conn_ctx.tcp.read(
        &conn_ctx.runtime.loop,
        &conn_ctx.read_completion,       // Embedded, reused via .rearm
        .{ .slice = conn_ctx.read_buffer },  // 64KB persistent buffer
        ConnectionContext,
        conn_ctx,
        read_callback,
    );
}

// Write (using queueWrite for guaranteed full write)
fn queue_write(
    conn_ctx: *ConnectionContext,
    write_ctx: *WriteContext,
    write_req: *xev.WriteRequest,
) void {
    conn_ctx.tcp.queueWrite(
        &conn_ctx.runtime.loop,
        &conn_ctx.write_queue,           // Per-connection queue
        write_req,                        // Allocated per write
        .{ .slice = write_ctx.data },    // Write buffer
        WriteContext,
        write_ctx,
        write_callback,
    );
}

// Close (stack-allocated completion, called from deinit or error paths)
fn close_socket(conn_ctx: *ConnectionContext) void {
    var close_completion: xev.Completion = .{};
    conn_ctx.tcp.close(
        &conn_ctx.runtime.loop,
        &close_completion,
        ConnectionContext,
        conn_ctx,
        close_callback,
    );
}

// Shutdown (graceful, write-side only, for server.stop())
fn shutdown_socket(conn_ctx: *ConnectionContext) void {
    var shutdown_completion: xev.Completion = .{};
    conn_ctx.tcp.shutdown(
        &conn_ctx.runtime.loop,
        &shutdown_completion,
        ConnectionContext,
        conn_ctx,
        shutdown_callback,
    );
}
```

**Comparison to file.zig**:

| Aspect | file.zig (Runtime wrappers) | tcp.zig (Direct calls) |
|--------|----------------------------|------------------------|
| **Call site** | `runtime.submit_file_read(ctx)` | `ctx.tcp.read(&loop, &completion, ...)` |
| **Lines of code** | Shorter at call site | Longer at call site (7 params) |
| **Debugging** | Centralized breakpoint in Runtime | Breakpoint at each call site |
| **Logging** | Easy to add in one place | Would need to add at each call |
| **Indirection** | One extra function call | Direct to libxev |
| **Flexibility** | Can intercept all operations | No interception point |

**Trade-offs**:
- ✅ **Pro**: Simpler, more explicit, easier to understand control flow
- ✅ **Pro**: No runtime function additions needed
- ❌ **Con**: No central logging/instrumentation point
- ❌ **Con**: More verbose at call sites
- ❌ **Con**: Harder to add cross-cutting concerns later

**Note**: After implementation, compare real-world experience with file.zig to decide which pattern to standardize on.

### 7.2 Global Installation

Add to `src/runtime.zig`:

```zig
pub fn install_globals(self: *Runtime) !void {
    // ... existing code (console, timers, file, etc.) ...

    // Install TCP API (Zap.listen, Zap.connect)
    try tcp.install(self);
}
```

In `src/sys/tcp.zig`:

```zig
/// Install TCP API on Runtime
/// Adds Zap.listen() and Zap.connect() to global Zap object
pub fn install(runtime: *Runtime) !void {
    const engine = runtime.engine;
    const ctx = engine.ctx;

    // Get or create Zap global object
    const global = c.JSContextGetGlobalObject(ctx);
    const zap_name = c.JSStringCreateWithUTF8CString("Zap");
    defer c.JSStringRelease(zap_name);

    var exception: c.JSValueRef = null;
    var zap_value = c.JSObjectGetProperty(ctx, global, zap_name, &exception);

    const zap_obj = if (zap_value == null or !c.JSValueIsObject(ctx, zap_value)) blk: {
        // Create Zap object if it doesn't exist
        const obj = c.JSObjectMake(ctx, null, null);
        c.JSObjectSetProperty(ctx, global, zap_name, obj,
            c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
            &exception);
        break :blk obj;
    } else blk: {
        break :blk c.JSValueToObject(ctx, zap_value, &exception);
    };

    // Add Zap.listen(config) -> Server
    const listen_fn = engine.create_function("listen", zap_listen_callback);
    try engine.set_property(zap_obj, "listen", listen_fn,
        c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);

    // Add Zap.connect(config) -> Promise<Connection>
    const connect_fn = engine.create_function("connect", zap_connect_callback);
    try engine.set_property(zap_obj, "connect", connect_fn,
        c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);
}
```

## 8. Implementation Phases

### Phase 1: Core structures (`src/sys/tcp.zig`)
- Define `ServerContext`, `ConnectionContext`, operation contexts
- Implement `deinit()` with GC cleanup
- Helper functions for handler extraction from JS objects

### Phase 2: Server API - `Zap.listen()`
- JS binding: parse config, extract handlers
- Create `ServerContext`, bind, listen
- Start accept loop
- Implement `accept_callback` (create connection, invoke open, start read)
- Implement `server.stop()`

### Phase 3: Connection I/O
- Implement read loop with `read_callback`
- Implement `connection.write()` with backpressure
- Implement `write_callback` with drain event
- Buffer management (allocation, zero-copy transfer)

### Phase 4: Client API - `Zap.connect()`
- JS binding: parse config, create Promise
- Implement `connect_callback` (resolve/reject Promise)
- Client-only handlers (connectError, end, timeout)
- Timeout support

### Phase 5: Connection lifecycle
- Implement close/shutdown operations
- Error propagation to handlers
- Connection cleanup on close
- Server tracking of active connections

### Phase 6: Polish & testing
- `connection.data` property (getter/setter)
- `server.unref()` implementation
- Integration tests (echo server, HTTP client)
- GC safety verification
- Memory leak detection

### Phase 7: Advanced (future)
- Hot reload (`server.reload()`, `connection.reload()`)
- TLS support (`tls: { key, cert }`)
- Unix domain sockets
- Backpressure queue (optional buffering)

## 9. Open Questions & Decisions

### Resolved (from libxev exploration):

1. **✅ Write return value**:
   - **Decision**: Return bytes written (like Bun and libxev)
   - **Rationale**: libxev returns `WriteError!usize`, matches Bun's API, allows caller to detect backpressure
   - **Note**: Can be partial write, must handle in JS layer or use internal queueWrite for guaranteed full write

2. **✅ Backlog**:
   - **Decision**: Default to 128 (standard), not configurable initially
   - **Rationale**: Bun doesn't expose it, libxev accepts u31 but 128 is conventional default
   - **Future**: Could add to config if needed

3. **✅ Buffer size**:
   - **Decision**: 64KB per connection
   - **Rationale**: Matches Bun, common MTU-friendly size, good balance of memory vs syscall overhead
   - **Implementation**: Allocate once on connection create, reuse with `.rearm`

4. **✅ Error types**:
   - **Decision**: Expose structured error names to JS
   - **Rationale**: libxev provides specific errors (EOF, BrokenPipe, ConnectionResetByPeer, etc.)
   - **Mapping**: Map xev errors to JS Error objects with `.code` property
     - `ReadError.EOF` → no error, triggers `close` or `end` handler
     - `WriteError.BrokenPipe` → Error with `code: "EPIPE"`
     - `ConnectError.ConnectionRefused` → Error with `code: "ECONNREFUSED"`

5. **✅ Shutdown semantics**:
   - **Decision**: Use `TCP.shutdown()` (write-side only), read side stays open
   - **Rationale**: libxev's `shutdown()` hardcodes `.how = .send`, matches TCP half-close semantics
   - **server.stop()**: Call shutdown on all connections, allow read to drain, then close

### Resolved (implementation decisions):

6. **✅ Ref counting**:
   - **Decision**: Option A - Only server contributes to ref_count
   - **Rationale**: Matches Bun, prevents connection leaks from keeping process alive
   - **Implementation**: Server increments ref_count on listen, connections don't
   - **Future**: Can add `connection.unref()` if needed

7. **✅ Partial write handling**:
   - **Decision**: Option B - Use `TCP.queueWrite()` internally
   - **Rationale**: Simpler for JS users, handles edge cases correctly, guarantees full write
   - **Trade-off**: Slightly more memory (WriteQueue + WriteRequest per write)
   - **Benefit**: JS callers don't need to handle partial writes manually

8. **✅ Write queueing per connection**:
   - **Decision**: One `WriteQueue` per connection (embedded in `ConnectionContext`)
   - **WriteRequest allocation**: Allocate per write (heap), free in callback
   - **Rationale**: Simple, no artificial limits, low overhead

   **Implementation**:
   ```zig
   pub const ConnectionContext = struct {
       write_queue: xev.WriteQueue = .{},  // Per-connection for ordering
       // ... other fields
   };

   fn jsConnectionWrite(...) {
       const write_req = try allocator.create(xev.WriteRequest);
       socket.queueWrite(&loop, &conn.write_queue, write_req, ...);
   }

   fn write_callback(...) {
       defer allocator.destroy(write_req);  // Free when done
       // ...
   }
   ```

   **Future Optimization** (if needed):
   - Pre-allocate pool of `WriteRequest` per connection (e.g., `[8]WriteRequest`)
   - Track free slots with free list
   - Trade-off: More complex, fixed limit, but fewer allocations
   - Consider if profiling shows write allocation as bottleneck

9. **✅ connection.data initialization**:
   - **Decision**: Default to `undefined`
   - **Rationale**: Matches Bun, less allocation, user sets in `open()` handler if needed
   - **Implementation**: Initialize `user_data` to `JSValueMakeUndefined()`, protect it

10. **✅ Error handler behavior**:
    - **Decision**: Option A - Log to stderr and close connection
    - **Rationale**: Matches console behavior for unhandled promise rejections, aids debugging
    - **Implementation**: If `handler_error` is null, log error message to stderr, then close connection

---

## 10. Implementation-Ready Summary

### Validated Design Points

**We have validated that our design is realistic and matches libxev's capabilities:**

✅ **Server lifecycle** matches libxev's `accept()` with `.rearm` pattern
✅ **Client lifecycle** matches libxev's `connect()` one-shot pattern
✅ **Read loop** uses `.rearm` for continuous reading, handles EOF correctly
✅ **Write operation** uses `queueWrite()` for guaranteed full writes
✅ **Error types** map cleanly to libxev's error unions
✅ **Completion management** understood (stable pointers, embed in contexts)
✅ **Buffer lifecycle** clear (persistent read buffers, owned write buffers)

### Key Implementation Decisions

**Architecture:**
- ✅ One `ServerContext` per `Zap.listen()` call
- ✅ One `ConnectionContext` per accepted/connected socket
- ✅ Handlers shared from server to connections (reference, not copy)
- ✅ `accept_completion` embedded in `ServerContext`, reused via `.rearm`
- ✅ `read_completion` embedded in `ConnectionContext`, reused via `.rearm`
- ✅ `write_queue` embedded in `ConnectionContext` for write ordering

**Memory Management:**
- ✅ `WriteRequest` allocated per write, freed in callback (simple, no limits)
- ✅ Read buffer: 64KB, allocated once per connection, reused
- ✅ Write buffer: allocated per write (copy from JS), freed after completion
- ✅ `connection.data` defaults to `undefined` (no allocation until set)
- ✅ Future optimization: pre-allocated `WriteRequest` pool if profiling shows need

**Behavior:**
- ✅ Partial writes handled by `queueWrite()` (automatic retry for full write)
- ✅ Ref counting: only server contributes (connections don't keep process alive)
- ✅ Missing error handler: log to stderr, close connection
- ✅ EOF handling: graceful, triggers `close`/`end` handler (not error handler)

**libxev Integration Insights:**
- Accept callback receives `AcceptError!TCP` (socket in result, not parameter)
- EOF is graceful close, not an error (triggers `close`/`end` handler)
- Partial writes are real, `queueWrite()` handles automatically
- SO_REUSEADDR is automatic in `bind()`
- `shutdown()` is write-only (`.how = .send` hardcoded)
- Backend handles socket blocking modes transparently
- Use `.rearm` for accept and read loops (one completion, recursive)

### Next Steps

The design is **fully validated and decision-complete**. Ready for implementation planning:

1. **Phase 1**: Core data structures (`ServerContext`, `ConnectionContext`)
2. **Phase 2**: Server API (`Zap.listen()`, accept loop, basic I/O)
3. **Phase 3**: Client API (`Zap.connect()`, Promise resolution)
4. **Phase 4**: Connection lifecycle (close, shutdown, cleanup)
5. **Phase 5**: Testing (echo server, HTTP client, edge cases)
6. **Phase 6**: Polish (error messages, documentation, examples)
